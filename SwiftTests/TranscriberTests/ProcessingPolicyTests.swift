import Foundation
import Testing
@testable import TranscriberCore

/// The thermal and Low Power policy for Parley's own processing: what may start, how many at once, at what QoS.
/// Required work (a recording's chunks, a file transcription, a re-detect, the summary) is never deferred; only optional
/// work waits, and only while the Mac is hot.
@Suite struct ProcessingPolicyTests {

    private static let everyCondition: [DeviceConditions] = ThermalLevel.allCases.flatMap { thermal in
        [false, true].map { DeviceConditions(thermal: thermal, lowPowerMode: $0) }
    }
    private static let everyQoS: [DispatchQoS.QoSClass] = [.background, .utility, .default, .userInitiated, .userInteractive]

    // MARK: - Conditions

    @Test func thermalLevelsFollowProcessInfo() {
        #expect(ThermalLevel(ProcessInfo.ThermalState.nominal) == .nominal)
        #expect(ThermalLevel(ProcessInfo.ThermalState.fair) == .fair)
        #expect(ThermalLevel(ProcessInfo.ThermalState.serious) == .serious)
        #expect(ThermalLevel(ProcessInfo.ThermalState.critical) == .critical)
        #expect(ThermalLevel.nominal < .fair && .fair < .serious && .serious < .critical)
    }

    @Test func onlySeriousAndCriticalAreHotAndLowPowerIsConstrained() {
        #expect(!DeviceConditions(thermal: .nominal).isConstrained)
        #expect(!DeviceConditions(thermal: .fair).isConstrained, "fair is a normal working state")
        #expect(DeviceConditions(thermal: .serious).isHot && DeviceConditions(thermal: .serious).isConstrained)
        #expect(DeviceConditions(thermal: .critical).isHot)
        let lowPower = DeviceConditions(thermal: .nominal, lowPowerMode: true)
        #expect(lowPower.isConstrained && !lowPower.isHot)
        #expect(DeviceConditions.normal == DeviceConditions(thermal: .nominal, lowPowerMode: false))
    }

    // MARK: - Invariants over every state × every kind of work

    /// Required work starts now in every state, may always run (a limit is at least one) and never drops below what
    /// was configured, nor below utility unless configured so: a Stop finishes within its bound, nothing is skipped.
    @Test(arguments: everyCondition)
    func requiredWorkIsNeverDeferredInAnyState(_ conditions: DeviceConditions) {
        for work in ProcessingWork.allCases where work.isRequired {
            for configured in Self.everyQoS {
                let plan = ProcessingPolicy.plan(for: work, under: conditions, configuredQoS: configured)
                #expect(plan.start == .now, "\(work) is required and never waits for a cooler Mac")
                #expect((plan.maxConcurrent ?? 1) >= 1, "\(work) may always run")
                let floor = min(ProcessingPolicy.rank(configured), ProcessingPolicy.rank(.utility))
                #expect(ProcessingPolicy.rank(plan.qos) >= floor, "\(work) never drops below utility unless configured so")
            }
        }
    }

    /// No state raises the priority of any work above where it would run on a cool Mac on mains power.
    @Test(arguments: everyCondition)
    func noStateRaisesAPriority(_ conditions: DeviceConditions) {
        for work in ProcessingWork.allCases {
            for configured in Self.everyQoS {
                let cool = ProcessingPolicy.plan(for: work, under: .normal, configuredQoS: configured)
                let now = ProcessingPolicy.plan(for: work, under: conditions, configuredQoS: configured)
                #expect(ProcessingPolicy.rank(now.qos) <= ProcessingPolicy.rank(cool.qos))
            }
        }
    }

    /// On a cool Mac on mains power the policy changes nothing: the configured QoS, no limit, nothing deferred.
    @Test(arguments: [ThermalLevel.nominal, .fair])
    func aCoolMacChangesNothing(_ thermal: ThermalLevel) {
        let conditions = DeviceConditions(thermal: thermal)
        for work in ProcessingWork.allCases {
            let plan = ProcessingPolicy.plan(for: work, under: conditions, configuredQoS: .userInitiated)
            #expect(plan.start == .now)
            #expect(plan.maxConcurrent == nil)
        }
        #expect(ProcessingPolicy.plan(for: .recordingChunk, under: conditions, configuredQoS: .userInitiated).qos == .userInitiated)
        #expect(ProcessingPolicy.plan(for: .recordingChunk, under: conditions, configuredQoS: .background).qos == .background)
        #expect(ProcessingPolicy.plan(for: .fileTranscription, under: conditions, configuredQoS: .userInitiated).qos == .userInitiated)
        #expect(ProcessingPolicy.plan(for: .redetect, under: conditions).qos == .userInitiated)
        #expect(ProcessingPolicy.plan(for: .redetect, under: conditions).taskPriority == .userInitiated,
                "a re-detect starts where it always did: user-initiated")
        #expect(ProcessingPolicy.plan(for: .libraryIndex, under: conditions).qos == .utility)
        #expect(ProcessingPolicy.plan(for: .speakerBackfill, under: conditions).qos == .utility)
        #expect(ProcessingPolicy.plan(for: .summary, under: conditions).qos == .utility)
    }

    // MARK: - Each constrained state, each kind

    private static let constrained: [DeviceConditions] = [
        DeviceConditions(thermal: .nominal, lowPowerMode: true), DeviceConditions(thermal: .fair, lowPowerMode: true),
        DeviceConditions(thermal: .serious), DeviceConditions(thermal: .serious, lowPowerMode: true),
        DeviceConditions(thermal: .critical), DeviceConditions(thermal: .critical, lowPowerMode: true),
    ]

    /// Hot or on Low Power, a recording's chunks run one at a time, at utility at most (never lowered below it).
    @Test(arguments: constrained)
    func constrainedChunksRunOneAtATimeAtUtilityAtMost(_ conditions: DeviceConditions) {
        let plan = ProcessingPolicy.plan(for: .recordingChunk, under: conditions, configuredQoS: .userInitiated)
        #expect(plan == ProcessingPlan(start: .now, maxConcurrent: 1, qos: .utility))
        #expect(ProcessingPolicy.plan(for: .recordingChunk, under: conditions, configuredQoS: .utility).qos == .utility)
        #expect(ProcessingPolicy.plan(for: .recordingChunk, under: conditions, configuredQoS: .background).qos == .background,
                "a configured background QoS is the user's and is kept")
    }

    /// A file's transcription (its echo cancellation and far-end lift) and a re-detect are capped at utility, never
    /// serialised nor deferred.
    @Test(arguments: constrained)
    func otherRequiredWorkIsCappedAtUtility(_ conditions: DeviceConditions) {
        #expect(ProcessingPolicy.plan(for: .fileTranscription, under: conditions, configuredQoS: .userInitiated)
                == ProcessingPlan(start: .now, maxConcurrent: nil, qos: .utility))
        #expect(ProcessingPolicy.plan(for: .redetect, under: conditions) == ProcessingPlan(start: .now, maxConcurrent: nil, qos: .utility))
        #expect(ProcessingPolicy.plan(for: .redetect, under: conditions).taskPriority == .utility)
    }

    /// Optional work waits while the Mac is hot, and resumes when it cools.
    @Test(arguments: [ThermalLevel.serious, .critical], [false, true])
    func optionalWorkWaitsWhileHot(_ thermal: ThermalLevel, _ lowPower: Bool) {
        let conditions = DeviceConditions(thermal: thermal, lowPowerMode: lowPower)
        for work in [ProcessingWork.libraryIndex, .speakerBackfill] {
            #expect(ProcessingPolicy.plan(for: work, under: conditions).start == .untilCooler)
            #expect(!work.isRequired)
        }
    }

    /// Low Power Mode alone does not defer optional work (some people leave it on for good, and the Meetings list must
    /// still update): it runs in the background instead.
    @Test func lowPowerAloneRunsOptionalWorkInTheBackground() {
        let conditions = DeviceConditions(thermal: .fair, lowPowerMode: true)
        for work in [ProcessingWork.libraryIndex, .speakerBackfill] {
            #expect(ProcessingPolicy.plan(for: work, under: conditions) == ProcessingPlan(start: .now, maxConcurrent: nil, qos: .background))
        }
    }

    /// The summary is never deferred: once the rename dialog closes it runs once, and the model runs in another process
    /// (a local server or macOS), where Parley's QoS does not reach (see docs/pipeline.md, "Thermal and Low Power").
    @Test(arguments: everyCondition)
    func theSummaryIsNeverDeferred(_ conditions: DeviceConditions) {
        #expect(ProcessingPolicy.plan(for: .summary, under: conditions) == ProcessingPlan(start: .now, maxConcurrent: nil, qos: .utility))
    }

    @Test func requiredAndOptionalWorkAreClassified() {
        #expect(Set(ProcessingWork.allCases.filter(\.isRequired))
                == [.recordingChunk, .fileTranscription, .redetect, .summary])
    }

    @Test func taskPriorityFollowsTheQoS() {
        #expect(ProcessingPlan(start: .now, maxConcurrent: nil, qos: .userInitiated).taskPriority == .userInitiated)
        #expect(ProcessingPlan(start: .now, maxConcurrent: nil, qos: .userInteractive).taskPriority == .high)
        #expect(ProcessingPlan(start: .now, maxConcurrent: nil, qos: .utility).taskPriority == .utility)
        #expect(ProcessingPlan(start: .now, maxConcurrent: nil, qos: .background).taskPriority == .background)
    }

    // MARK: - The menu's line

    @Test func nothingWaitingSaysNothingEvenWhenHot() {
        let snapshot = ProcessingThrottle.Snapshot(conditions: DeviceConditions(thermal: .critical), waiting: [:], running: [.recordingChunk: 1], deferred: [])
        #expect(ProcessingNotice.menuLine(snapshot) == nil)
        #expect(ProcessingNotice.menuLine(ProcessingThrottle.Snapshot(conditions: .normal, waiting: [:], running: [:], deferred: [])) == nil)
    }

    @Test func aWaitingChunkIsSaidWithItsCause() {
        let hot = ProcessingThrottle.Snapshot(conditions: DeviceConditions(thermal: .serious), waiting: [.recordingChunk: 1], running: [.recordingChunk: 1], deferred: [])
        #expect(ProcessingNotice.menuLine(hot) == "The Mac is hot: transcribing one part of the recording at a time.")
        let lowPower = ProcessingThrottle.Snapshot(conditions: DeviceConditions(lowPowerMode: true), waiting: [.recordingChunk: 2], running: [.recordingChunk: 1], deferred: [])
        #expect(ProcessingNotice.menuLine(lowPower) == "Low Power Mode: transcribing one part of the recording at a time.")
    }

    @Test func deferredWorkIsSaidUntilTheMacCools() {
        let library = ProcessingThrottle.Snapshot(conditions: DeviceConditions(thermal: .critical), waiting: [:], running: [:], deferred: [.libraryIndex])
        #expect(ProcessingNotice.menuLine(library)
                == "The Mac is hot: the Meetings list’s full check waits until it cools down (10 minutes at most).")
        let both = ProcessingThrottle.Snapshot(conditions: DeviceConditions(thermal: .serious, lowPowerMode: true),
                                               waiting: [.recordingChunk: 1], running: [.recordingChunk: 1], deferred: [.libraryIndex, .speakerBackfill])
        #expect(ProcessingNotice.menuLine(both)
                == "The Mac is hot: transcribing one part of the recording at a time; the Meetings list’s full check waits until it cools down (10 minutes at most); voice learning waits until it cools down.")
    }
}

/// The throttle that carries the policy out: slots per kind of work, the deferred set, and what it tells observers.
@Suite struct ProcessingThrottleTests {

    /// Bounded: a condition that never holds ends the test (`#require` throws), so a waiter the throttle never admits
    /// fails it instead of hanging the suite.
    private func waitUntil(_ condition: @Sendable () -> Bool) async throws {
        for _ in 0..<5_000 where !condition() { try await Task.sleep(for: .milliseconds(2)) }
        try #require(condition(), "the condition never held")
    }

    /// The slot a waiting acquire got, once the throttle has admitted it; bounded like `waitUntil`.
    private func admitted(_ task: Task<ProcessingThrottle.Slot, Never>, by throttle: ProcessingThrottle,
                          _ work: ProcessingWork = .recordingChunk) async throws -> ProcessingThrottle.Slot {
        try await waitUntil { throttle.snapshot.waiting[work, default: 0] == 0 }
        return await task.value
    }

    @Test func aCoolMacAdmitsEveryChunkAtOnce() async {
        let throttle = ProcessingThrottle(conditions: .normal)
        let first = await throttle.acquire(.recordingChunk)
        let second = await throttle.acquire(.recordingChunk)
        #expect(throttle.snapshot.running[.recordingChunk] == 2)
        first.release(); second.release()
        #expect(throttle.snapshot.running[.recordingChunk, default: 0] == 0)
    }

    @Test func aHotMacAdmitsOneChunkAndTheNextWhenItEnds() async throws {
        let throttle = ProcessingThrottle(conditions: DeviceConditions(thermal: .serious))
        let first = await throttle.acquire(.recordingChunk)
        let admitted = ThrottleTestFlag()
        let second = Task { let slot = await throttle.acquire(.recordingChunk); admitted.set(); return slot }
        try await waitUntil { throttle.snapshot.waiting[.recordingChunk] == 1 }
        #expect(!admitted.value)
        first.release()
        let slot = try await self.admitted(second, by: throttle)
        #expect(admitted.value)
        #expect(throttle.snapshot.waiting[.recordingChunk, default: 0] == 0)
        slot.release()
    }

    /// The Mac cools while a chunk waits: it starts at once, without waiting for the running one.
    @Test func coolingAdmitsTheWaitingChunks() async throws {
        let throttle = ProcessingThrottle(conditions: DeviceConditions(lowPowerMode: true))
        let first = await throttle.acquire(.recordingChunk)
        let second = Task { await throttle.acquire(.recordingChunk) }
        try await waitUntil { throttle.snapshot.waiting[.recordingChunk] == 1 }
        throttle.update(.normal)
        let slot = try await admitted(second, by: throttle)
        #expect(throttle.snapshot.running[.recordingChunk] == 2)
        first.release(); slot.release()
    }

    /// The Mac heats while two run: a third waits until fewer than the limit run.
    @Test func heatingHoldsTheNextUntilBelowTheLimit() async throws {
        let throttle = ProcessingThrottle(conditions: .normal)
        let first = await throttle.acquire(.recordingChunk)
        let second = await throttle.acquire(.recordingChunk)
        throttle.update(DeviceConditions(thermal: .critical))
        let third = Task { await throttle.acquire(.recordingChunk) }
        try await waitUntil { throttle.snapshot.waiting[.recordingChunk] == 1 }
        first.release()
        try await Task.sleep(for: .milliseconds(20))
        #expect(throttle.snapshot.waiting[.recordingChunk] == 1, "one still runs: the limit is one")
        second.release()
        let slot = try await admitted(third, by: throttle)
        slot.release()
        #expect(throttle.snapshot.running[.recordingChunk, default: 0] == 0)
    }

    /// Kinds without a limit are never held, whatever runs.
    @Test func workWithoutALimitIsNeverHeld() async {
        let throttle = ProcessingThrottle(conditions: DeviceConditions(thermal: .critical, lowPowerMode: true))
        let chunk = await throttle.acquire(.recordingChunk)
        let redetect = await throttle.acquire(.redetect)
        let file = await throttle.acquire(.fileTranscription)
        #expect(throttle.snapshot.waiting.values.allSatisfy { $0 == 0 })
        chunk.release(); redetect.release(); file.release()
    }

    /// The one-at-a-time limit is per recording (`group`): a chunk of one recording never waits behind another
    /// recording's, so a chunk a timed-out Stop left running cannot hold every later recording.
    @Test func theLimitIsPerGroup() async throws {
        let throttle = ProcessingThrottle(conditions: DeviceConditions(lowPowerMode: true))
        let first = UUID(), second = UUID()
        let stuck = await throttle.acquire(.recordingChunk, group: first)
        let admitted = ThrottleTestFlag()
        let other = Task { let slot = await throttle.acquire(.recordingChunk, group: second); admitted.set(); return slot }
        try await waitUntil { admitted.value }
        #expect(throttle.snapshot.running[.recordingChunk] == 2)
        let sameRecording = Task { await throttle.acquire(.recordingChunk, group: first) }
        try await waitUntil { throttle.snapshot.waiting[.recordingChunk] == 1 }
        stuck.release()
        try await self.admitted(sameRecording, by: throttle).release()
        (await other.value).release()
    }

    /// The Mac's state is read and applied on one serial queue, in the order the notifications came: the last read wins.
    @Test func theMacsStateIsFedInOrderFromItsNotifications() async throws {
        let center = NotificationCenter()
        let throttle = ProcessingThrottle(conditions: .normal)
        let state = ThrottleTestBox(DeviceConditions(thermal: .fair))
        let feed = SystemDeviceConditions.start(feeding: throttle, center: center, read: { state.value })
        feed.drain()
        #expect(throttle.conditions == DeviceConditions(thermal: .fair), "read once at start")
        state.mutate { $0 = DeviceConditions(thermal: .serious) }
        center.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        state.mutate { $0 = DeviceConditions(thermal: .serious, lowPowerMode: true) }
        center.post(name: .NSProcessInfoPowerStateDidChange, object: nil)
        feed.drain()
        #expect(throttle.conditions == DeviceConditions(thermal: .serious, lowPowerMode: true))
        feed.cancel()
        state.mutate { $0 = .normal }
        center.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        feed.drain()
        #expect(throttle.conditions == DeviceConditions(thermal: .serious, lowPowerMode: true), "a cancelled feed reads nothing")
    }

    /// A read already queued when the feed is cancelled is not made: nothing reaches the throttle after `cancel`.
    @Test func aCancelledFeedDropsTheReadsItQueued() {
        let center = NotificationCenter()
        let throttle = ProcessingThrottle(conditions: .normal)
        let reads = ThrottleTestBox(0)
        let firstReadHeld = DispatchSemaphore(value: 0), firstReadStarted = DispatchSemaphore(value: 0)
        let feed = SystemDeviceConditions.start(feeding: throttle, center: center, read: {
            reads.mutate { $0 += 1 }
            if reads.value == 1 { firstReadStarted.signal(); firstReadHeld.wait() }
            return DeviceConditions(thermal: .critical)
        })
        firstReadStarted.wait()
        center.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)   // queued behind the held read
        feed.cancel()
        firstReadHeld.signal()
        feed.drain()
        #expect(reads.value == 1, "the queued read was dropped")
    }

    @Test func aSlotIsReleasedOnce() async throws {
        // Two chunks side by side on a cool Mac. The first is released twice, then dropped (its deinit releases
        // again): the second still holds its slot, so once the Mac is hot a third waits for it.
        let throttle = ProcessingThrottle(conditions: .normal)
        var first: ProcessingThrottle.Slot? = await throttle.acquire(.recordingChunk)
        let second = await throttle.acquire(.recordingChunk)
        first?.release(); first?.release()
        first = nil
        #expect(throttle.snapshot.running[.recordingChunk, default: 0] == 1)
        throttle.update(DeviceConditions(thermal: .serious))
        let admitted = ThrottleTestFlag()
        let third = Task { let slot = await throttle.acquire(.recordingChunk); admitted.set(); return slot }
        try await waitUntil { throttle.snapshot.waiting[.recordingChunk] == 1 }
        #expect(!admitted.value)
        second.release()
        try await self.admitted(third, by: throttle).release()
        #expect(throttle.snapshot.running[.recordingChunk, default: 0] == 0)
    }

    @Test func thePlanReadsTheCurrentConditions() {
        let throttle = ProcessingThrottle(conditions: .normal)
        #expect(throttle.plan(for: .libraryIndex).start == .now)
        throttle.update(DeviceConditions(thermal: .serious))
        #expect(throttle.plan(for: .libraryIndex).start == .untilCooler)
        #expect(throttle.plan(for: .recordingChunk, configuredQoS: .userInitiated).qos == .utility)
        #expect(throttle.conditions == DeviceConditions(thermal: .serious))
    }

    @Test func observersHearChangesUntilCancelled() async throws {
        let throttle = ProcessingThrottle(conditions: .normal)
        let heard = ThrottleTestBox<[ProcessingThrottle.Snapshot]>([])
        let observation = throttle.observe { snapshot in heard.mutate { $0.append(snapshot) } }
        throttle.update(DeviceConditions(thermal: .critical))
        throttle.setDeferred(.libraryIndex, true)
        throttle.setDeferred(.libraryIndex, true)  // no change, no word
        #expect(heard.value.map(\.conditions.thermal) == [.critical, .critical])
        #expect(heard.value.last?.deferred == [.libraryIndex])
        throttle.update(DeviceConditions(thermal: .critical))  // the same: no word
        #expect(heard.value.count == 2)
        observation.cancel()
        throttle.update(.normal)
        #expect(heard.value.count == 2)
    }

    @Test func aWaitingChunkIsAnnounced() async throws {
        let throttle = ProcessingThrottle(conditions: DeviceConditions(thermal: .serious))
        let heard = ThrottleTestBox<[Int]>([])
        let observation = throttle.observe { snapshot in heard.mutate { $0.append(snapshot.waiting[.recordingChunk, default: 0]) } }
        defer { observation.cancel() }
        let first = await throttle.acquire(.recordingChunk)
        let second = Task { await throttle.acquire(.recordingChunk) }
        try await waitUntil { heard.value.contains(1) }
        first.release()
        try await admitted(second, by: throttle).release()
        try await waitUntil { heard.value.last == 0 }
    }

    /// The test process never reads the machine's real state: a hot CI runner must not change what a test sees.
    @Test func theSharedThrottleIsCoolInTests() {
        #expect(ProcessingThrottle.shared.conditions == .normal)
    }
}

/// A thread-safe value for the tests' observers.
final class ThrottleTestBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func mutate(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}

private final class ThrottleTestFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    var value: Bool { lock.withLock { raised } }
    func set() { lock.withLock { raised = true } }
}
