import Foundation
import Testing
@testable import TranscriberCore

/// When the library index's passes run (#152): never while Parley records or transcribes, one reconcile on the return to
/// idle, triggers that arrive together run as one pass, and a folder that did not answer is not retried on a timer.
/// The app's triggers reach it through `LibraryIndexKeeper` (its own suite); here they are calls.
@Suite struct LibraryIndexCoordinatorTests {

    private typealias F = LibraryFixture
    private typealias Scope = LibraryReconcile.Scope

    /// An indexer that records its passes, can be held inside one, and answers what it is told to.
    private final class FakeIndexer: LibraryIndexing, @unchecked Sendable {
        private let lock = NSLock()
        private var scopes: [Scope] = []
        private var passRoots: [URL] = []
        private var ends: [LibraryIndexer.Outcome.End] = []
        private var held: [CheckedContinuation<Void, Never>] = []
        private var holding = false
        private var mainThreadPasses = 0
        private var passPriorities: [TaskPriority] = []
        private var deferralNotes: [Date] = []
        var duringPass: (@Sendable () -> Void)?

        /// Every `noteFullCheckDeferred` the coordinator made (what the index records for the window and agents).
        var deferredNotes: [Date] { lock.withLock { deferralNotes } }
        func noteFullCheckDeferred(since: Date) async { lock.withLock { deferralNotes.append(since) } }

        var passes: [Scope] { lock.withLock { scopes } }
        var roots: [URL] { lock.withLock { passRoots } }
        var passesOnMain: Int { lock.withLock { mainThreadPasses } }
        var priorities: [TaskPriority] { lock.withLock { passPriorities } }
        func answer(_ ends: LibraryIndexer.Outcome.End...) { lock.withLock { self.ends = ends } }
        func hold() { lock.withLock { holding = true } }
        func release() {
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                holding = false
                defer { held = [] }
                return held
            }
            waiting.forEach { $0.resume() }
        }

        func reconcile(root: URL, scope: Scope) async -> LibraryIndexer.Outcome {
            let end = lock.withLock { () -> LibraryIndexer.Outcome.End in
                scopes.append(scope)
                passRoots.append(root)
                if Thread.isMainThread { mainThreadPasses += 1 }
                passPriorities.append(Task.currentPriority)
                return ends.isEmpty ? .finished : ends.removeFirst()
            }
            duringPass?()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let wait = lock.withLock { () -> Bool in
                    if holding { held.append(continuation) }
                    return holding
                }
                if !wait { continuation.resume() }
            }
            return LibraryIndexer.Outcome(end: end)
        }
    }

    private func coordinator(_ indexer: any LibraryIndexing, gate: LibraryIndexGate = LibraryIndexGate(),
                             root: URL? = FakeLibraryFolder.root, throttle: ProcessingThrottle = .shared) -> LibraryIndexCoordinator {
        LibraryIndexCoordinator(indexer: indexer, gate: gate, root: root, throttle: throttle)
    }

    private func waitUntil(_ condition: @Sendable () -> Bool) async throws {
        for _ in 0..<1_000 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(condition(), "the condition never held")
    }

    /// The bound on a deferred full check, run out when the test says so.
    private final class ManualBound: @unchecked Sendable {
        private let lock = NSLock()
        private var sleepers: [CheckedContinuation<Void, Never>] = []
        private var asked: [Duration] = []
        var requested: [Duration] { lock.withLock { asked } }
        func sleep(_ duration: Duration) async {
            await withCheckedContinuation { continuation in lock.withLock { asked.append(duration); sleepers.append(continuation) } }
        }
        func runOut() {
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in defer { sleepers = [] }; return sleepers }
            waiting.forEach { $0.resume() }
        }
    }

    private func boundedCoordinator(_ indexer: FakeIndexer, bound: ManualBound, throttle: ProcessingThrottle,
                                    gate: LibraryIndexGate = LibraryIndexGate(idle: true)) -> LibraryIndexCoordinator {
        LibraryIndexCoordinator(indexer: indexer, gate: gate, root: FakeLibraryFolder.root, holdBound: .seconds(10),
                                sleep: { await bound.sleep($0) }, fullCheckBound: .seconds(600), throttle: throttle)
    }

    // MARK: - The gate

    /// Until the app says it is idle, it is not: the index never scans on a guess.
    @Test func theGateStartsClosed() {
        let gate = LibraryIndexGate()
        #expect(!gate.mayIndex)
        gate.set(idle: true)
        #expect(gate.mayIndex)
        gate.set(idle: false)
        #expect(!gate.mayIndex)
    }

    @Test func nothingRunsWhileParleyIsNotIdle() async {
        let indexer = FakeIndexer()
        let coordinator = coordinator(indexer)
        coordinator.request(.all)
        coordinator.request(.days(["2026-01-05"]))
        await coordinator.settled()
        #expect(indexer.passes.isEmpty)
    }

    /// Whatever was asked for while Parley recorded, the return to idle runs ONE reconcile, of everything.
    @Test func theReturnToIdleRunsOneFullReconcile() async {
        let indexer = FakeIndexer()
        let coordinator = coordinator(indexer)
        coordinator.request(.days(["2026-01-05"]))
        coordinator.request(.days(["2026-01-06"]))
        coordinator.setIdle(true)
        await coordinator.settled()
        #expect(indexer.passes == [.all])

        coordinator.setIdle(true)   // already idle: not a return
        await coordinator.settled()
        #expect(indexer.passes == [.all])

        coordinator.setIdle(false)
        coordinator.request(.all)
        await coordinator.settled()
        #expect(indexer.passes == [.all], "recording: nothing runs")
        coordinator.setIdle(true)
        await coordinator.settled()
        #expect(indexer.passes == [.all, .all])
    }

    // MARK: - Triggers

    @Test func aTriggerWhileIdleRunsAPassOfItsScope() async {
        let indexer = FakeIndexer()
        let coordinator = coordinator(indexer, gate: LibraryIndexGate(idle: true))
        coordinator.request(.days(["2026-01-05"]))
        await coordinator.settled()
        #expect(indexer.passes == [.days(["2026-01-05"])])
    }

    /// Triggers that arrive during a pass run as one pass after it, over all their folders: never one pass each.
    @Test func triggersDuringAPassCoalesceIntoOne() async throws {
        let indexer = FakeIndexer()
        let coordinator = coordinator(indexer, gate: LibraryIndexGate(idle: true))
        indexer.hold()
        coordinator.request(.days(["2026-01-05"]))
        try await waitUntil { indexer.passes.count == 1 }
        coordinator.request(.days(["2026-01-06"]))
        coordinator.request(.days(["2026-01-07"]))
        coordinator.request(.days(["2026-01-06"]))
        #expect(indexer.passes.count == 1, "one pass at a time")
        indexer.release()
        await coordinator.settled()
        #expect(indexer.passes == [.days(["2026-01-05"]), .days(["2026-01-06", "2026-01-07"])])
    }

    @Test func aFullRequestSwallowsTheScopedOnesWaitingWithIt() async throws {
        let indexer = FakeIndexer()
        let coordinator = coordinator(indexer, gate: LibraryIndexGate(idle: true))
        indexer.hold()
        coordinator.request(.all)
        try await waitUntil { indexer.passes.count == 1 }
        coordinator.request(.days(["2026-01-06"]))
        coordinator.request(.all)
        coordinator.request(.days(["2026-01-07"]))
        indexer.release()
        await coordinator.settled()
        #expect(indexer.passes == [.all, .all])
    }

    /// A pass a recording stopped is finished by the return to idle — not before, and once.
    @Test func aPassStoppedByARecordingWaitsForTheReturnToIdle() async {
        let indexer = FakeIndexer()
        let gate = LibraryIndexGate(idle: true)
        let coordinator = coordinator(indexer, gate: gate)
        indexer.answer(.paused)
        indexer.duringPass = { gate.set(idle: false) }
        coordinator.request(.days(["2026-01-05"]))
        await coordinator.settled()
        #expect(indexer.passes == [.days(["2026-01-05"])])

        indexer.duringPass = nil
        coordinator.request(.days(["2026-01-06"]))
        await coordinator.settled()
        #expect(indexer.passes.count == 1, "still recording")
        coordinator.setIdle(true)
        await coordinator.settled()
        #expect(indexer.passes == [.days(["2026-01-05"]), .all])
    }

    /// A folder that did not answer ends the pass. Nothing retries on a timer: the next event does.
    @Test func aFolderThatDidNotAnswerIsNotRetried() async throws {
        let indexer = FakeIndexer()
        let coordinator = coordinator(indexer, gate: LibraryIndexGate(idle: true))
        indexer.answer(.unreachable, .failed)
        coordinator.request(.all)
        await coordinator.settled()
        try await Task.sleep(for: .milliseconds(50))
        #expect(indexer.passes == [.all])
        coordinator.request(.all)
        await coordinator.settled()
        try await Task.sleep(for: .milliseconds(50))
        #expect(indexer.passes == [.all, .all])
    }

    @Test func withNoRecordingsFolderNothingRuns() async {
        let indexer = FakeIndexer()
        let coordinator = coordinator(indexer, gate: LibraryIndexGate(idle: true), root: nil)
        coordinator.request(.all)
        await coordinator.settled()
        #expect(indexer.passes.isEmpty)
    }

    @MainActor @Test func aPassNeverRunsOnTheMainThread() async {
        let indexer = FakeIndexer()
        let coordinator = coordinator(indexer, gate: LibraryIndexGate(idle: true))
        coordinator.request(.all)
        await coordinator.settled()
        #expect(indexer.passes == [.all])
        #expect(indexer.passesOnMain == 0)
    }

    /// A pass is background work whoever asks: a detached task at utility priority, not a child of the caller's task
    /// (asked from the main actor, it would inherit the user's priority and the actor).
    @MainActor @Test func aPassRunsAtUtilityPriorityWhateverTheCallers() async {
        let indexer = FakeIndexer()
        let coordinator = coordinator(indexer, gate: LibraryIndexGate(idle: true))
        await Task(priority: .userInitiated) { coordinator.request(.all) }.value
        await coordinator.settled()
        #expect(indexer.priorities == [.utility])
    }

    // MARK: - Thermal and Low Power (ProcessingPolicy)

    /// A hot Mac still reads the day folders it is told about (a stat and a parse: a recording that just finished must
    /// appear), in the background; only the full check of the whole folder waits.
    @Test func aHotMacStillReadsTheDayFoldersAskedFor() async {
        let indexer = FakeIndexer()
        let throttle = ProcessingThrottle(conditions: DeviceConditions(thermal: .serious))
        let coordinator = coordinator(indexer, gate: LibraryIndexGate(idle: true), throttle: throttle)
        coordinator.request(.days(["2026-01-05"]))
        await coordinator.settled()
        #expect(indexer.passes == [.days(["2026-01-05"])])
        #expect(indexer.priorities == [.background])
        #expect(throttle.snapshot.deferred.isEmpty)
        #expect(indexer.deferredNotes.isEmpty)
    }

    /// A hot Mac defers the full check: nothing starts, the wait is announced and recorded in the index (the window and
    /// agents say so), day folders asked for meanwhile are still read, and the full check runs once the Mac cools.
    @Test func aHotMacDefersTheFullCheckUntilItCools() async throws {
        let indexer = FakeIndexer()
        let bound = ManualBound()
        let throttle = ProcessingThrottle(conditions: DeviceConditions(thermal: .serious))
        let coordinator = boundedCoordinator(indexer, bound: bound, throttle: throttle)
        coordinator.request(.all)
        await coordinator.settled()
        #expect(indexer.passes.isEmpty)
        #expect(throttle.snapshot.deferred == [.libraryIndex])
        try await waitUntil { indexer.deferredNotes.count == 1 }
        coordinator.request(.days(["2026-01-05"]))
        try await waitUntil { indexer.passes == [.days(["2026-01-05"])] }
        await coordinator.settled()
        #expect(throttle.snapshot.deferred == [.libraryIndex], "the full check still waits")
        throttle.update(DeviceConditions(thermal: .critical))
        await coordinator.settled()
        #expect(indexer.passes == [.days(["2026-01-05"])], "hotter is still deferred")
        throttle.update(DeviceConditions(thermal: .fair))
        try await waitUntil { indexer.passes == [.days(["2026-01-05"]), .all] }
        await coordinator.settled()
        #expect(throttle.snapshot.deferred.isEmpty)
        #expect(indexer.deferredNotes.count == 1, "noted once per deferral")
    }

    /// The full check waits at most its bound (10 minutes): then it runs, in the background, hot or not.
    @Test func theFullCheckWaitsAtMostItsBound() async throws {
        let indexer = FakeIndexer()
        let bound = ManualBound()
        let throttle = ProcessingThrottle(conditions: DeviceConditions(thermal: .critical))
        let coordinator = boundedCoordinator(indexer, bound: bound, throttle: throttle)
        coordinator.request(.all)
        try await waitUntil { bound.requested == [.seconds(600)] }
        #expect(indexer.passes.isEmpty)
        bound.runOut()
        try await waitUntil { indexer.passes == [.all] }
        await coordinator.settled()
        #expect(indexer.priorities == [.background])
        #expect(throttle.snapshot.deferred.isEmpty)
        // A later full check while still hot waits its own bound again.
        coordinator.request(.all)
        try await waitUntil { bound.requested.count == 2 }
        #expect(indexer.passes == [.all])
        #expect(throttle.snapshot.deferred == [.libraryIndex])
    }

    /// The return to idle after a recording, while hot: the recording's day folder (its transcript was written while the
    /// gate was closed) is read at once; only the full reconcile waits.
    @Test func aRecordingFinishedWhileHotIsReadAtOnce() async throws {
        let indexer = FakeIndexer()
        let bound = ManualBound()
        let throttle = ProcessingThrottle(conditions: DeviceConditions(thermal: .serious))
        let gate = LibraryIndexGate()
        let coordinator = boundedCoordinator(indexer, bound: bound, throttle: throttle, gate: gate)
        coordinator.request(.days(["2026-01-05"]))   // the transcript, written while Parley was still transcribing
        coordinator.setIdle(true)                     // the return to idle asks for everything
        try await waitUntil { indexer.passes == [.days(["2026-01-05"])] }
        await coordinator.settled()
        #expect(throttle.snapshot.deferred == [.libraryIndex])
    }

    /// A pass that did not finish asks for a full one next: while hot that one waits, the day folder asked for runs.
    @Test func anUnfinishedPassWhileHotStillReadsTheDayAskedFor() async throws {
        let indexer = FakeIndexer()
        indexer.answer(.unreachable)
        let bound = ManualBound()
        let throttle = ProcessingThrottle(conditions: DeviceConditions(thermal: .serious))
        let coordinator = boundedCoordinator(indexer, bound: bound, throttle: throttle)
        coordinator.request(.days(["2026-01-05"]))
        try await waitUntil { indexer.passes.count == 1 }
        await coordinator.settled()
        coordinator.request(.days(["2026-01-06"]))
        try await waitUntil { indexer.passes == [.days(["2026-01-05"]), .days(["2026-01-06"])] }
        await coordinator.settled()
        #expect(throttle.snapshot.deferred == [.libraryIndex], "the widened full check waits for the Mac to cool")
        throttle.update(.normal)
        try await waitUntil { indexer.passes.last == .all }
    }

    /// Nothing asked for while hot: nothing is said to wait.
    @Test func aHotMacWithNothingToReadDefersNothing() async {
        let throttle = ProcessingThrottle(conditions: DeviceConditions(thermal: .critical))
        let coordinator = coordinator(FakeIndexer(), gate: LibraryIndexGate(idle: true), throttle: throttle)
        await coordinator.settled()
        #expect(throttle.snapshot.deferred.isEmpty)
    }

    /// While Parley records the gate holds the pass, not the heat: no deferral is announced for it.
    @Test func whileNotIdleTheWaitIsNotTheHeats() async {
        let throttle = ProcessingThrottle(conditions: DeviceConditions(thermal: .serious))
        let coordinator = coordinator(FakeIndexer(), throttle: throttle)
        coordinator.request(.all)
        await coordinator.settled()
        #expect(throttle.snapshot.deferred.isEmpty)
    }

    /// Low Power Mode alone runs the pass, at background priority.
    @MainActor @Test func lowPowerRunsPassesInTheBackground() async {
        let indexer = FakeIndexer()
        let throttle = ProcessingThrottle(conditions: DeviceConditions(lowPowerMode: true))
        let coordinator = coordinator(indexer, gate: LibraryIndexGate(idle: true), throttle: throttle)
        coordinator.request(.all)
        await coordinator.settled()
        #expect(indexer.passes == [.all])
        #expect(indexer.priorities == [.background])
        #expect(throttle.snapshot.deferred.isEmpty)
    }

    /// The recordings folder is a value the app hands over (from the main actor, where the configuration lives): a pass
    /// never asks for it. Another folder is another library: one full reconcile, once idle.
    @Test func theRootIsAValueTheAppSets() async {
        let indexer = FakeIndexer()
        let coordinator = coordinator(indexer, gate: LibraryIndexGate(idle: true), root: nil)
        coordinator.request(.all)
        await coordinator.settled()
        #expect(indexer.passes.isEmpty, "no folder, no pass")

        let first = URL(fileURLWithPath: "/first", isDirectory: true), second = URL(fileURLWithPath: "/second", isDirectory: true)
        coordinator.setRoot(first)
        await coordinator.settled()
        #expect(indexer.roots == [first] && indexer.passes == [.all])

        coordinator.setRoot(first)
        await coordinator.settled()
        #expect(indexer.roots == [first], "the same folder asks for nothing")

        coordinator.setIdle(false)
        coordinator.setRoot(second)
        await coordinator.settled()
        #expect(indexer.roots == [first], "not while recording")
        coordinator.setIdle(true)
        await coordinator.settled()
        #expect(indexer.roots == [first, second] && indexer.passes == [.all, .all])
    }

    // MARK: - After a pass that did not finish (#152 PR 5 review)

    /// A pass that did not finish — a folder that did not answer, an index that could not be written, a recording that
    /// stopped it — leaves part of the library unlisted. The next event, whatever it names, lists everything: a day
    /// folder's pass alone would leave the part that did not answer unread. Not on a timer: only when an event comes.
    @Test func aPassThatDidNotFinishMakesTheNextOneFull() async throws {
        let indexer = FakeIndexer()
        let coordinator = coordinator(indexer, gate: LibraryIndexGate(idle: true))
        indexer.answer(.unreachable, .finished, .failed, .finished, .finished)
        coordinator.request(.days(["2026-01-05"]))
        await coordinator.settled()
        try await Task.sleep(for: .milliseconds(50))
        #expect(indexer.passes == [.days(["2026-01-05"])], "nothing retries on its own")

        coordinator.request(.days(["2026-01-06"]))
        await coordinator.settled()
        #expect(indexer.passes == [.days(["2026-01-05"]), .all])

        coordinator.request(.days(["2026-01-07"]))
        await coordinator.settled()
        #expect(indexer.passes.last == .days(["2026-01-07"]), "after a full pass that finished, a day is a day")

        coordinator.request(.days(["2026-01-08"]))
        await coordinator.settled()
        #expect(indexer.passes.last == .all, "the index could not be written: everything again")

        coordinator.request(.days(["2026-01-09"]))
        await coordinator.settled()
        #expect(indexer.passes == [.days(["2026-01-05"]), .all, .days(["2026-01-07"]), .all, .days(["2026-01-09"])])
    }

    // MARK: - Every pass that ends is announced (#152 PR 5 review)

    /// The Meetings window follows the index while it is open, whoever asked for the pass: a recording finished, a rename,
    /// FSEvents, a mount — not only the passes it asked for.
    @Test func everyPassThatEndsIsAnnounced() async throws {
        let indexer = FakeIndexer()
        let coordinator = coordinator(indexer, gate: LibraryIndexGate(idle: true))
        let ends = coordinator.passesEnded(), heard = Counter()
        let listening = Task { for await _ in ends { heard.increment() } }
        defer { listening.cancel() }
        #expect(coordinator.passListeners == 1)

        coordinator.request(.days(["2026-01-05"]))
        try await waitUntil { heard.value == 1 }
        indexer.answer(.unreachable)
        coordinator.request(.all)
        try await waitUntil { heard.value == 2 }
        #expect(indexer.passes.count == 2, "a pass that did not finish is announced too")
    }

    /// A listener that stops listening (the window closed) is forgotten; nothing is announced while nothing runs.
    @Test func aListenerThatStopsIsForgotten() async throws {
        let indexer = FakeIndexer()
        let coordinator = coordinator(indexer, gate: LibraryIndexGate(idle: true))
        let ends = coordinator.passesEnded()
        let listening = Task { for await _ in ends {} }
        #expect(coordinator.passListeners == 1)
        listening.cancel()
        try await waitUntil { coordinator.passListeners == 0 }
        coordinator.request(.all)
        await coordinator.settled()
        #expect(indexer.passes == [.all], "and the pass runs as before")
    }

    // MARK: - A file the app wrote, under any form of the root (#152 PR 5 review)

    /// The recordings folder as configured (a symlink) and as it is on disk (its real path): a file the app names by
    /// either path is the library's. The real path is resolved off the caller's thread.
    @Test func aFileNamedByTheRootsRealPathAsksForItsDay() async throws {
        let scratch = try F.temporaryFolder("library-coordinator-root")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let target = scratch.appendingPathComponent("Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let lexical = scratch.appendingPathComponent("Linked", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: lexical, withDestinationURL: target)
        let real = try #require(realpath(lexical.path, nil).map { pointer in
            defer { free(pointer) }
            return URL(fileURLWithPath: String(cString: pointer), isDirectory: true)
        })
        #expect(real.lastPathComponent == "Recordings")

        let indexer = FakeIndexer()
        let coordinator = coordinator(indexer, gate: LibraryIndexGate(idle: true), root: lexical)
        await coordinator.rootResolved()
        coordinator.fileChanged(real.appendingPathComponent("2026-01-05/100000-weekly.json"))
        await coordinator.settled()
        #expect(indexer.passes == [.days(["2026-01-05"])])
        coordinator.fileChanged(lexical.appendingPathComponent("2026-01-06/100000-weekly.json"))
        await coordinator.settled()
        #expect(indexer.passes == [.days(["2026-01-05"]), .days(["2026-01-06"])])

        // Another folder: the old one's real path stops matching at once, before the new one's is resolved.
        let otherTarget = scratch.appendingPathComponent("OtherRecordings", isDirectory: true)
        try FileManager.default.createDirectory(at: otherTarget, withIntermediateDirectories: true)
        let other = scratch.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: other, withDestinationURL: otherTarget)
        let otherReal = try #require(realpath(other.path, nil).map { pointer in
            defer { free(pointer) }
            return URL(fileURLWithPath: String(cString: pointer), isDirectory: true)
        })
        coordinator.resolver.suspend()
        coordinator.setRoot(other)
        await coordinator.settled()
        let passes = indexer.passes.count
        coordinator.fileChanged(real.appendingPathComponent("2026-01-07/100000-weekly.json"))
        await coordinator.settled()
        coordinator.resolver.resume()
        #expect(indexer.passes.count == passes, "the old folder's real path is not the new library's")

        await coordinator.rootResolved()
        coordinator.fileChanged(otherReal.appendingPathComponent("2026-01-08/100000-weekly.json"))
        await coordinator.settled()
        #expect(indexer.passes.last == .days(["2026-01-08"]), "the new folder's real path, once resolved")
    }

    // MARK: - With the real indexer

    /// A recording starts while the library is being read: the pass stops after the file it is on, nothing more is read
    /// or written until Parley is idle again, and then one reconcile finishes the job.
    @Test func aRecordingThatStartsDuringAPassStopsItAndTheReturnToIdleFinishesIt() async throws {
        let scratch = try F.temporaryFolder("library-coordinator")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let folder = FakeLibraryFolder()
        for (file, word) in [("2026-01-05/100000-a", "alpha"), ("2026-01-05/110000-b", "bravo"), ("2026-01-06/090000-c", "charlie")] {
            try folder.put("\(file).json", transcript: [F.line("Ana", word, at: 0)])
        }
        let gate = LibraryIndexGate(idle: true)
        let index = LibraryIndexConnection(url: LibraryDatabase.url(in: scratch), mode: .writer)
        let reader = LibraryReader(url: LibraryDatabase.url(in: scratch))
        let indexer = LibraryIndexer(index: index, reads: LibraryFolderReads(folder: folder, calendar: F.utc), gate: gate)
        let coordinator = coordinator(indexer, gate: gate)
        let started = LibraryTestOnce()
        folder.beforeContents = { _ in if started.take() { coordinator.setIdle(false) } }

        coordinator.request(.all)
        await coordinator.settled()
        #expect(try await reader.list(MeetingListRequest()).total == 1)
        #expect(folder.read == ["2026-01-06/090000-c.json"], "the file it was on, and no other")
        #expect(try await reader.status().unreadRecordings == 2)

        folder.forget()
        coordinator.request(.all)
        await coordinator.settled()
        #expect(folder.listed.isEmpty && folder.read.isEmpty, "recording: no scan")

        coordinator.setIdle(true)
        await coordinator.settled()
        #expect(try await reader.list(MeetingListRequest()).total == 3)
        #expect(try await reader.status().state == .current)
        await index.close()
        await reader.close()
    }
}
