import Foundation
import os

/// The app's gate on the library index (#152): open only while Parley is idle. It starts CLOSED — until the app says it
/// is idle, it is not, and the index never scans on a guess. The app flips it through
/// `LibraryIndexCoordinator.setIdle` from `AppState`'s phase and its start in flight (`LibraryIndexKeeper.setActivity`),
/// which is also what runs the reconcile on the return to idle; the indexer only reads it.
public final class LibraryIndexGate: LibraryIndexGating, @unchecked Sendable {
    private let lock = NSLock()
    private var idle: Bool

    public init(idle: Bool = false) {
        self.idle = idle
    }

    public var mayIndex: Bool { lock.withLock { idle } }

    /// Returns whether the gate changed.
    @discardableResult
    public func set(idle: Bool) -> Bool {
        lock.withLock {
            defer { self.idle = idle }
            return self.idle != idle
        }
    }
}

/// When the library index's passes run (#152). Every trigger is an event — a recording finished, a transcript written,
/// the window opened, a drive mounted — and only says which day folder may have changed; the reconcile decides. No
/// timer, no polling.
///
/// - One pass at a time, on a detached task at utility priority: never the caller's thread.
/// - Triggers that arrive during a pass run as ONE pass after it, over all their folders.
/// - Nothing runs while the gate is closed (Parley records or transcribes). The return to idle runs one full reconcile,
///   whatever was asked for meanwhile: a pass a recording stopped is finished by it.
/// - A folder that did not answer is not retried on a timer: the next event does — and, after any pass that did not
///   finish, that next pass lists everything, whatever the event named (#152 PR 5 review).
/// - Every pass that ends is announced (`passesEnded`): the Meetings window follows the index while it is open, whoever
///   asked for the pass.
public final class LibraryIndexCoordinator: @unchecked Sendable {
    private let indexer: any LibraryIndexing
    private let gate: LibraryIndexGate
    /// The thermal and Low Power policy (`ProcessingThrottle`): hot, passes wait until the Mac cools; Low Power Mode, they
    /// run at background priority.
    private let throttle: ProcessingThrottle
    /// The throttle's word on a change; held for the coordinator's life.
    private var conditionsObservation: ProcessingThrottle.Observation?
    /// The conditions a pass was last decided under: only their change re-runs `advance`.
    private var lastConditions: DeviceConditions?

    private let lock = NSLock()
    /// The recordings folder, as the app last set it. A value: a pass never reads the app's configuration.
    private var root: URL?
    /// `root` as it is on disk (a symlink, `/var` → `/private/var`), once resolved: a file the app names by it is the
    /// library's too.
    private var realRoot: URL?
    private var pending: LibraryReconcile.Scope?
    private var running = false
    /// The last pass did not finish (a folder did not answer, the index could not be written, a recording stopped it):
    /// the next one lists everything.
    private var widen = false
    /// The folder's watcher is starting and asks for the full reconcile once its stream is live (`watcherLive`): until
    /// then no pass starts, and what is asked for meanwhile waits for that one pass. A pass before the stream is live
    /// would be followed by the watcher's anyway (it lists what changed before it went live), so the return to idle
    /// would read the whole library twice.
    private var waitingForWatcher = false
    /// Which hold is current: a bound that fires for an older one does nothing.
    private var holdGeneration: UInt64 = 0
    /// How long a hold waits for the watcher, and how the wait sleeps (awake time; a test's stand-in).
    private let holdBound: Duration
    private let sleep: @Sendable (Duration) async -> Void
    static let defaultHoldBound: Duration = .seconds(10)
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var listeners: [UInt64: AsyncStream<Void>.Continuation] = [:]
    private var nextListener: UInt64 = 0
    /// Resolves the root's real path: a share that does not answer holds this queue, never the caller nor the pool.
    let resolver = DispatchQueue(label: "eu.fmasi.parley.library-root", qos: .utility)

    /// `root`: the recordings folder (`recording_directory`) as it is now; nil when there is none to read. The app's
    /// configuration lives on the main actor and a pass does not: the coordinator is handed the folder as a value, here
    /// and by `setRoot` whenever it changes, and never asks for it.
    public convenience init(indexer: any LibraryIndexing, gate: LibraryIndexGate, root: URL?, throttle: ProcessingThrottle = .shared) {
        self.init(indexer: indexer, gate: gate, root: root, holdBound: Self.defaultHoldBound,
                  sleep: { try? await SuspendingClock().sleep(for: $0) }, throttle: throttle)
    }

    /// `holdBound` / `sleep`: how long `holdForWatcher` waits for the watcher, on what clock (tests).
    init(indexer: any LibraryIndexing, gate: LibraryIndexGate, root: URL?, holdBound: Duration,
         sleep: @escaping @Sendable (Duration) async -> Void, throttle: ProcessingThrottle = .shared) {
        self.indexer = indexer
        self.gate = gate
        self.throttle = throttle
        self.root = root
        self.holdBound = holdBound
        self.sleep = sleep
        resolveRealPath(of: root)
        // The Mac cooling (or heating) decides again: a pass deferred while hot starts once it is not.
        conditionsObservation = throttle.observe { [weak self] snapshot in
            guard let self else { return }
            let changed = self.lock.withLock { () -> Bool in
                defer { self.lastConditions = snapshot.conditions }
                return self.lastConditions != snapshot.conditions
            }
            if changed { self.advance() }
        }
    }

    deinit {
        conditionsObservation?.cancel()
    }

    /// A day folder (or everything) may have changed.
    public func request(_ scope: LibraryReconcile.Scope = .all) {
        lock.withLock { pending = pending?.union(scope) ?? scope }
        advance()
    }

    /// The app wrote `file` (a transcript, its summary): its day folder may have changed. Nothing for a file outside the
    /// recordings folder's day folders, named by the root as set or by its real path (`LibraryReconcile.scope(ofFile:roots:)`).
    /// From any thread; never blocks.
    public func fileChanged(_ file: URL) {
        let roots = lock.withLock { [root, realRoot].compactMap { $0 } }
        guard let scope = LibraryReconcile.scope(ofFile: file, roots: roots) else { return }
        request(scope)
    }

    /// The recordings folder changed (Settings, or the first launch that has one). Another folder is another library:
    /// one full reconcile, once idle. The same folder asks for nothing.
    public func setRoot(_ root: URL?) {
        let changed = lock.withLock { () -> Bool in
            defer { self.root = root }
            guard self.root != root else { return false }
            realRoot = nil
            return true
        }
        guard changed else { return }
        resolveRealPath(of: root)
        if root != nil { request(.all) }
    }

    /// Every pass that ends from now on, whoever asked for it, as one element; ends that pile up while nobody reads arrive
    /// as one. The stream ends when its reader stops (the window closed).
    public func passesEnded() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let id = lock.withLock { () -> UInt64 in
            nextListener += 1
            listeners[nextListener] = continuation
            return nextListener
        }
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            _ = self.lock.withLock { self.listeners.removeValue(forKey: id) }
        }
        return stream
    }

    /// Readers of `passesEnded` now. For tests.
    var passListeners: Int { lock.withLock { listeners.count } }

    /// Returns once the root's real path, as last set, is resolved (or found not to exist). For tests.
    func rootResolved() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in resolver.async { continuation.resume() } }
    }

    private func resolveRealPath(of root: URL?) {
        guard let root else { return }
        resolver.async { [weak self] in
            // `realpath(3)`: a symlink anywhere in the path, and `/var`, `/tmp` to `/private/…`. Nil when it is not there.
            let real = realpath(root.path, nil).map { pointer -> URL in
                defer { free(pointer) }
                return URL(fileURLWithPath: String(cString: pointer), isDirectory: true)
            }
            // In order on one serial queue: the last root set is the last resolved. (`setRoot` clears the old one at once.)
            guard let self else { return }
            self.lock.withLock { self.realRoot = real }
        }
    }

    /// Parley became idle, or stopped being idle. The return to idle runs one full reconcile (held for the watcher's,
    /// when it is starting: `holdForWatcher`).
    public func setIdle(_ idle: Bool) {
        guard gate.set(idle: idle), idle else { return }
        request(.all)
    }

    /// The folder's watcher is (re)starting and will ask for the full reconcile once its stream is live
    /// (`watcherLive`): no pass starts before that one, and everything asked for meanwhile — the return to idle's
    /// reconcile, another folder's, a file written — is part of it.
    ///
    /// Bounded: the watcher starts on its own queue, behind a `realpath` that a share that does not answer can hold for
    /// good (and behind it every later start, another folder's too). After `holdBound` of awake time with no word from
    /// it, the hold ends as if the stream were live: the index never waits on the watcher for longer.
    ///
    /// Two holds in quick succession (another folder chosen twice, a mount during a start) can still give two full
    /// passes: the first stream's word ends the hold before the second stream is live. Harmless, and rare.
    public func holdForWatcher() {
        let generation = lock.withLock { () -> UInt64 in
            waitingForWatcher = true
            holdGeneration += 1
            return holdGeneration
        }
        let bound = holdBound, sleep = sleep
        Task.detached(priority: .utility) { [weak self] in
            await sleep(bound)
            guard let self else { return }
            let expired = self.lock.withLock { self.waitingForWatcher && self.holdGeneration == generation }
            guard expired else { return }
            Logger.library.notice("Library index: the folder watcher did not start in time; reconciling without waiting for it")
            self.watcherLive()
        }
    }

    /// The folder's watcher is live (or could not start): one full reconcile, everything asked for while it was
    /// starting included. Its stream reports only what happens from now on.
    public func watcherLive() {
        lock.withLock {
            waitingForWatcher = false
            pending = .all
        }
        advance()
    }

    /// Whether passes wait for the watcher now (tests).
    var isHeldForWatcher: Bool { lock.withLock { waitingForWatcher } }

    /// Whether a pass is running now. The Meetings window reads the build's progress only while one is (#152 review).
    public var isRunning: Bool { lock.withLock { running } }

    /// Returns once no pass is running and none can start. For the window's "up to date", and for tests.
    public func settled() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let idle = lock.withLock { () -> Bool in
                if running { waiters.append(continuation) }
                return !running
            }
            if idle { continuation.resume() }
        }
    }

    /// The one place a pass ends and the next is decided, under one lock: there is never a moment where a finished pass
    /// has a follow-up waiting and the coordinator looks settled.
    private func advance(finished end: LibraryIndexer.Outcome.End? = nil) {
        var settledWaiters: [CheckedContinuation<Void, Never>] = []
        var announce: [AsyncStream<Void>.Continuation] = []
        // Hot: optional work waits until the Mac cools (`ProcessingPolicy`); in Low Power Mode it runs in the background.
        // Decided and recorded under the lock from one reading of the conditions: a change that lands after it is seen
        // by the observer as a change, and decides again.
        var plan = ProcessingPolicy.plan(for: .libraryIndex, under: .normal)
        var deferred = false
        let start = lock.withLock { () -> (URL, LibraryReconcile.Scope)? in
            let conditions = throttle.conditions
            lastConditions = conditions
            plan = ProcessingPolicy.plan(for: .libraryIndex, under: conditions)
            // A pass a recording stopped (`.paused`) asks for nothing here: the return to idle reconciles everything.
            // A pass that did not finish leaves part of the library unlisted: the next event lists everything.
            if let end {
                running = false
                if end != .finished { widen = true }
                announce = Array(listeners.values)
            }
            guard !running else { return nil }
            // Only a pass that would start now is said to wait for the heat: while Parley records, the gate holds it.
            if pending != nil, root != nil, gate.mayIndex, !waitingForWatcher, plan.start == .untilCooler {
                deferred = true
            } else if var scope = pending, gate.mayIndex, !waitingForWatcher {
                pending = nil
                // No recordings folder: nothing to reconcile, and nothing to keep asking about.
                if let root {
                    if widen { scope = .all }
                    widen = false
                    running = true
                    return (root, scope)
                }
            }
            settledWaiters = waiters
            waiters = []
            return nil
        }
        throttle.setDeferred(.libraryIndex, deferred)
        if deferred { Logger.library.info("Library index: the pass waits until the Mac cools down") }
        announce.forEach { $0.yield() }
        settledWaiters.forEach { $0.resume() }
        guard let (root, scope) = start else { return }
        Task.detached(priority: plan.taskPriority) { [self] in
            let outcome = await PerformanceSignposts.interval(PerformanceSignposts.Stage.libraryPass) {
                await indexer.reconcile(root: root, scope: scope)
            }
            advance(finished: outcome.end)
        }
    }
}
