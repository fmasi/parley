import Foundation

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
/// - A folder that did not answer is not retried on a timer: the next event does.
public final class LibraryIndexCoordinator: @unchecked Sendable {
    private let indexer: any LibraryIndexing
    private let gate: LibraryIndexGate

    private let lock = NSLock()
    /// The recordings folder, as the app last set it. A value: a pass never reads the app's configuration.
    private var root: URL?
    private var pending: LibraryReconcile.Scope?
    private var running = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// `root`: the recordings folder (`recording_directory`) as it is now; nil when there is none to read. The app's
    /// configuration lives on the main actor and a pass does not: the coordinator is handed the folder as a value, here
    /// and by `setRoot` whenever it changes, and never asks for it.
    public init(indexer: any LibraryIndexing, gate: LibraryIndexGate, root: URL?) {
        self.indexer = indexer
        self.gate = gate
        self.root = root
    }

    /// A day folder (or everything) may have changed.
    public func request(_ scope: LibraryReconcile.Scope = .all) {
        lock.withLock { pending = pending?.union(scope) ?? scope }
        advance()
    }

    /// The app wrote `file` (a transcript, its summary): its day folder may have changed. Nothing for a file outside the
    /// recordings folder's day folders (`LibraryReconcile.scope(ofFile:root:)`). From any thread; never blocks.
    public func fileChanged(_ file: URL) {
        guard let root = lock.withLock({ root }), let scope = LibraryReconcile.scope(ofFile: file, root: root) else { return }
        request(scope)
    }

    /// The recordings folder changed (Settings, or the first launch that has one). Another folder is another library:
    /// one full reconcile, once idle. The same folder asks for nothing.
    public func setRoot(_ root: URL?) {
        let changed = lock.withLock { () -> Bool in
            defer { self.root = root }
            return self.root != root
        }
        if changed, root != nil { request(.all) }
    }

    /// Parley became idle, or stopped being idle. The return to idle runs one full reconcile.
    public func setIdle(_ idle: Bool) {
        guard gate.set(idle: idle), idle else { return }
        request(.all)
    }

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
    private func advance(finished: Bool = false) {
        var settledWaiters: [CheckedContinuation<Void, Never>] = []
        let start = lock.withLock { () -> (URL, LibraryReconcile.Scope)? in
            // A pass a recording stopped (`.paused`) asks for nothing here: the return to idle reconciles everything.
            if finished { running = false }
            guard !running else { return nil }
            if let scope = pending, gate.mayIndex {
                pending = nil
                // No recordings folder: nothing to reconcile, and nothing to keep asking about.
                if let root {
                    running = true
                    return (root, scope)
                }
            }
            settledWaiters = waiters
            waiters = []
            return nil
        }
        settledWaiters.forEach { $0.resume() }
        guard let (root, scope) = start else { return }
        Task.detached(priority: .utility) { [self] in
            _ = await indexer.reconcile(root: root, scope: scope)
            advance(finished: true)
        }
    }
}
