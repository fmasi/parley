import Foundation
import os

/// Carries out `ProcessingPolicy` for the whole process: the current `DeviceConditions`, a slot per running piece of work
/// (so a kind with a limit waits its turn), the optional work deferred until the Mac cools, and observers told of every
/// change (the menu's line, `ProcessingNotice`).
///
/// A wait here is only ever behind work of the same kind and the same group that is running (a group is one
/// recording: `ChunkProcessor` passes its own), never behind a lock or a timer, and ends as soon as that work ends or
/// the conditions lift the limit. Work of another group never waits for it: a chunk a timed-out Stop left running holds
/// its own recording's place only. Holding a slot never waits for another slot. Cancellation does not end a wait: only
/// required work waits here, and it has to run.
///
/// `@unchecked Sendable`: every stored property but `lock` is read and written only under `lock`; continuations are
/// resumed and observers called after it is released.
public final class ProcessingThrottle: @unchecked Sendable {
    /// The process's throttle, fed by the Mac's own state (`SystemDeviceConditions`). In the test process it stays at
    /// `.normal`: a hot CI runner, or a laptop in Low Power Mode, must not change what a test sees.
    public static let shared: ProcessingThrottle = {
        let throttle = ProcessingThrottle(conditions: .normal)
        if !KeychainStore.isTestProcess { sharedFeed = SystemDeviceConditions.start(feeding: throttle) }
        return throttle
    }()
    /// Kept for the life of the process: the shared throttle's feed is never cancelled.
    nonisolated(unsafe) private static var sharedFeed: SystemDeviceConditions.Feed?

    /// What the throttle holds now, for the menu and the tests.
    public struct Snapshot: Equatable, Sendable {
        public var conditions: DeviceConditions
        /// Work that is ready and waits for a slot, by kind.
        public var waiting: [ProcessingWork: Int]
        /// Work holding a slot, by kind.
        public var running: [ProcessingWork: Int]
        /// Optional work the policy holds until the Mac cools.
        public var deferred: Set<ProcessingWork>

        public init(conditions: DeviceConditions, waiting: [ProcessingWork: Int], running: [ProcessingWork: Int],
                    deferred: Set<ProcessingWork>) {
            self.conditions = conditions
            self.waiting = waiting
            self.running = running
            self.deferred = deferred
        }
    }

    /// One piece of work's place. `release` gives it back, once; later calls do nothing.
    ///
    /// `@unchecked Sendable`: `released` is read and written only under `lock`; the rest is immutable.
    public final class Slot: @unchecked Sendable {
        private weak var throttle: ProcessingThrottle?
        private let lane: Lane
        private let lock = NSLock()
        private var released = false

        fileprivate init(throttle: ProcessingThrottle, lane: Lane) {
            self.throttle = throttle
            self.lane = lane
        }

        public func release() {
            let first = lock.withLock { () -> Bool in
                defer { released = true }
                return !released
            }
            if first { throttle?.release(lane) }
        }

        deinit { release() }
    }

    /// An observer's registration; `cancel` ends it.
    ///
    /// `@unchecked Sendable`: `cancelled` is read and written only under `lock`; `cancelAction` is immutable and only
    /// ever called once.
    public final class Observation: @unchecked Sendable {
        private let cancelAction: () -> Void
        private let lock = NSLock()
        private var cancelled = false
        fileprivate init(_ cancel: @escaping () -> Void) { cancelAction = cancel }
        public func cancel() {
            let first = lock.withLock { () -> Bool in
                defer { cancelled = true }
                return !cancelled
            }
            if first { cancelAction() }
        }
    }

    /// Where a limit is counted: one kind of work within one group (nil: the process's).
    fileprivate struct Lane: Hashable {
        let work: ProcessingWork
        let group: UUID?
    }

    private struct Waiter {
        let lane: Lane
        let continuation: CheckedContinuation<Void, Never>
    }

    private let lock = NSLock()
    private var current: DeviceConditions
    private var running: [Lane: Int] = [:]
    private var waiters: [Waiter] = []
    private var deferredWork: Set<ProcessingWork> = []
    private var observers: [UInt64: @Sendable (Snapshot) -> Void] = [:]
    private var nextObserver: UInt64 = 0

    public init(conditions: DeviceConditions) {
        current = conditions
    }

    /// The conditions now.
    public var conditions: DeviceConditions { lock.withLock { current } }

    /// The policy's answer for `work` under the conditions now.
    public func plan(for work: ProcessingWork, configuredQoS: DispatchQoS.QoSClass = .utility) -> ProcessingPlan {
        ProcessingPolicy.plan(for: work, under: conditions, configuredQoS: configuredQoS)
    }

    public var snapshot: Snapshot { lock.withLock { makeSnapshot() } }

    /// The Mac's state changed. Work waiting for a slot that the new conditions allow starts now; observers are told.
    /// The same conditions again change nothing.
    public func update(_ conditions: DeviceConditions) {
        let (admitted, snapshot, observers) = lock.withLock { () -> ([CheckedContinuation<Void, Never>], Snapshot?, [@Sendable (Snapshot) -> Void]) in
            guard conditions != current else { return ([], nil, []) }
            current = conditions
            return (admitWaiters(), makeSnapshot(), Array(self.observers.values))
        }
        guard let snapshot else { return }
        // A status, no path or error: the level's name and on/off (`RecordLogPrivacyTests` reads `.description` as an
        // error's, so the two are logged apart).
        let thermal = conditions.thermal.description, lowPower = conditions.lowPowerMode ? "on" : "off"
        Logger.transcription.notice(
            "Processing conditions: thermal \(thermal, privacy: .public), Low Power Mode \(lowPower, privacy: .public)")
        admitted.forEach { $0.resume() }
        observers.forEach { $0(snapshot) }
    }

    /// A slot for `work` in `group`: at once when the policy sets no limit or fewer than its limit run in that group,
    /// else once one of them ends or the conditions lift the limit. The caller releases it when the work ends (dropping
    /// it releases it too). `group` scopes the limit (a recording's chunks: its `ChunkProcessor`); nil is the process's.
    public func acquire(_ work: ProcessingWork, group: UUID? = nil) async -> Slot {
        let lane = Lane(work: work, group: group)
        let admittedNow = lock.withLock { () -> Bool in
            guard mayStart(lane) else { return false }
            running[lane, default: 0] += 1
            return true
        }
        if admittedNow {
            notify()
            return Slot(throttle: self, lane: lane)
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            // Checked again under the lock: a release or an update between the two may have made room.
            let now = lock.withLock { () -> Bool in
                if mayStart(lane) {
                    running[lane, default: 0] += 1
                    return true
                }
                waiters.append(Waiter(lane: lane, continuation: continuation))
                return false
            }
            if now { continuation.resume() }
            notify()
        }
        return Slot(throttle: self, lane: lane)
    }

    /// Optional work says it is waiting for a cooler Mac (`true`), or no longer is. Observers are told of a change only.
    public func setDeferred(_ work: ProcessingWork, _ isDeferred: Bool) {
        let changed = lock.withLock { () -> Bool in
            isDeferred ? deferredWork.insert(work).inserted : deferredWork.remove(work) != nil
        }
        if changed { notify() }
    }

    /// `onChange` is called with a snapshot after every change (conditions, waiting, running, deferred), on the thread
    /// that made it, until the observation is cancelled. It must not block.
    public func observe(_ onChange: @escaping @Sendable (Snapshot) -> Void) -> Observation {
        let id = lock.withLock { () -> UInt64 in
            nextObserver += 1
            observers[nextObserver] = onChange
            return nextObserver
        }
        return Observation { [weak self] in
            guard let self else { return }
            _ = self.lock.withLock { self.observers.removeValue(forKey: id) }
        }
    }

    // MARK: - Private

    fileprivate func release(_ lane: Lane) {
        let admitted = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            let left = running[lane, default: 0] - 1
            running[lane] = left > 0 ? left : nil
            return admitWaiters()
        }
        admitted.forEach { $0.resume() }
        notify()
    }

    /// Under the lock: whether one more may run in `lane` now.
    private func mayStart(_ lane: Lane) -> Bool {
        guard let limit = ProcessingPolicy.plan(for: lane.work, under: current).maxConcurrent else { return true }
        return running[lane, default: 0] < limit
    }

    /// Under the lock: the waiters that may run now, in the order they came, counted as running.
    private func admitWaiters() -> [CheckedContinuation<Void, Never>] {
        var admitted: [CheckedContinuation<Void, Never>] = []
        var still: [Waiter] = []
        for waiter in waiters {
            if mayStart(waiter.lane) {
                running[waiter.lane, default: 0] += 1
                admitted.append(waiter.continuation)
            } else {
                still.append(waiter)
            }
        }
        waiters = still
        return admitted
    }

    private func makeSnapshot() -> Snapshot {
        var waiting: [ProcessingWork: Int] = [:], byWork: [ProcessingWork: Int] = [:]
        for waiter in waiters { waiting[waiter.lane.work, default: 0] += 1 }
        for (lane, count) in running { byWork[lane.work, default: 0] += count }
        return Snapshot(conditions: current, waiting: waiting, running: byWork, deferred: deferredWork)
    }

    private func notify() {
        let (snapshot, observers) = lock.withLock { (makeSnapshot(), Array(self.observers.values)) }
        observers.forEach { $0(snapshot) }
    }
}

/// Feeds a throttle the Mac's thermal state and Low Power Mode, read at start and again on each of their notifications
/// (`ProcessInfo.thermalStateDidChangeNotification`, `.NSProcessInfoPowerStateDidChange`; posted on any thread). Every
/// read and the update it makes run on one serial queue, in the order the notifications came, so an older read never
/// lands after a newer one. No polling, no timer.
public enum SystemDeviceConditions {
    /// The conditions now, from `ProcessInfo`.
    public static func read() -> DeviceConditions {
        let info = ProcessInfo.processInfo
        return DeviceConditions(thermal: ThermalLevel(info.thermalState), lowPowerMode: info.isLowPowerModeEnabled)
    }

    /// One throttle's feed. `cancel` stops it: no read is made after it returns.
    ///
    /// `@unchecked Sendable`: the tokens and the cancelled flag live in an `OSAllocatedUnfairLock`; the queue and the
    /// centre are immutable and thread-safe.
    public final class Feed: @unchecked Sendable {
        private let queue = DispatchQueue(label: "eu.fmasi.parley.device-conditions", qos: .utility)
        private let center: NotificationCenter
        private let state = OSAllocatedUnfairLock<(tokens: [NSObjectProtocol], cancelled: Bool)>(initialState: ([], false))

        fileprivate init(center: NotificationCenter) { self.center = center }

        fileprivate func start(_ throttle: ProcessingThrottle, read: @escaping @Sendable () -> DeviceConditions) {
            let refresh: @Sendable () -> Void = { [weak self, weak throttle] in
                guard let self, let throttle, !self.isCancelled else { return }
                throttle.update(read())
            }
            let enqueue: @Sendable (Notification) -> Void = { [queue] _ in queue.async(execute: refresh) }
            let tokens = [
                center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil, using: enqueue),
                center.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: nil, using: enqueue),
            ]
            state.withLock { $0.tokens = tokens }
            queue.async(execute: refresh)
        }

        private var isCancelled: Bool { state.withLock { $0.cancelled } }

        /// Waits for the reads already asked for (tests).
        func drain() { queue.sync {} }

        public func cancel() {
            let tokens = state.withLock { s -> [NSObjectProtocol] in
                defer { s = ([], true) }
                return s.tokens
            }
            tokens.forEach(center.removeObserver)
        }
    }

    /// Starts feeding `throttle` from `center`'s notifications, each answered by `read` (the Mac's state in the app).
    @discardableResult
    static func start(feeding throttle: ProcessingThrottle, center: NotificationCenter = .default,
                      read: @escaping @Sendable () -> DeviceConditions = { SystemDeviceConditions.read() }) -> Feed {
        let feed = Feed(center: center)
        feed.start(throttle, read: read)
        return feed
    }
}
