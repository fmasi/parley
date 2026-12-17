import Foundation
import Testing
@testable import TranscriberCore

/// When the library index's passes run (#152): never while Parley records or transcribes, one reconcile on the return to
/// idle, triggers that arrive together run as one pass, and a folder that did not answer is not retried on a timer.
/// The triggers themselves are wired in a later PR; here they are calls.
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
        var duringPass: (@Sendable () -> Void)?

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
                             root: URL? = FakeLibraryFolder.root) -> LibraryIndexCoordinator {
        LibraryIndexCoordinator(indexer: indexer, gate: gate, root: root)
    }

    private func waitUntil(_ condition: @Sendable () -> Bool) async throws {
        for _ in 0..<1_000 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(condition(), "the condition never held")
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
