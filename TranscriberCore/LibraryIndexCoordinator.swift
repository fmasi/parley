import Foundation

/// The app's gate on the library index (#152): open only while Parley is idle. It starts CLOSED — until the app says it
/// is idle, it is not, and the index never scans on a guess. The app flips it from `AppState`'s phase (a later PR wires
/// that); the indexer only reads it.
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
    private let root: @Sendable () -> URL?

    private let lock = NSLock()
    private var pending: LibraryReconcile.Scope?
    private var running = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// `root`: the recordings folder now (`recording_directory`); nil when there is none to read.
    public init(indexer: any LibraryIndexing, gate: LibraryIndexGate, root: @escaping @Sendable () -> URL?) {
        self.indexer = indexer
        self.gate = gate
        self.root = root
    }

    /// A day folder (or everything) may have changed.
    public func request(_ scope: LibraryReconcile.Scope = .all) {
        lock.withLock { pending = pending?.union(scope) ?? scope }
        startIfPossible()
    }

    /// Parley became idle, or stopped being idle. The return to idle runs one full reconcile.
    public func setIdle(_ idle: Bool) {
        guard gate.set(idle: idle), idle else { return }
        request(.all)
    }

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

    private func startIfPossible() {
        let start = lock.withLock { () -> (URL, LibraryReconcile.Scope)? in
            guard !running, let scope = pending, gate.mayIndex else { return nil }
            pending = nil
            // No recordings folder: there is nothing to reconcile, and nothing to keep asking about.
            guard let root = root() else { return nil }
            running = true
            return (root, scope)
        }
        guard let (root, scope) = start else {
            wakeIfSettled()
            return
        }
        Task.detached(priority: .utility) { [self] in
            let outcome = await indexer.reconcile(root: root, scope: scope)
            lock.withLock {
                running = false
                // Stopped by a recording: what it was asked stays asked, for the return to idle.
                if outcome.end == .paused { pending = pending?.union(scope) ?? scope }
            }
            startIfPossible()
        }
    }

    private func wakeIfSettled() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard !running else { return [] }
            defer { waiters = [] }
            return waiters
        }
        waiting.forEach { $0.resume() }
    }
}
