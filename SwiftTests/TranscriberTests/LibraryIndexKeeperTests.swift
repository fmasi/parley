import Foundation
import Testing
@testable import TranscriberCore

/// What keeps the library index current while Parley runs (#152, spec §4.2 and §4.3): the app's phase, its recordings
/// folder, the start of a capture, a transcript written, a mount or a wake, all reach the index through
/// `LibraryIndexKeeper`. While Parley records or transcribes nothing scans, nothing writes and nothing watches the folder
/// (the helper rewrites WAV headers every 0.5 s); the return to idle runs one reconcile.
@MainActor @Suite struct LibraryIndexKeeperTests {
    private typealias Scope = LibraryReconcile.Scope
    private static let root = URL(fileURLWithPath: "/Users/ana/Recordings", isDirectory: true)
    private static let indexFolder = URL(fileURLWithPath: "/Users/ana/Library/Application Support/Parley", isDirectory: true)

    /// The FSEvents stream, as calls.
    private final class FakeWatcher: LibraryFolderWatching {
        var calls: [URL?] = []
        func watch(_ root: URL?) { calls.append(root) }
        var watching: URL? { calls.last ?? nil }
    }

    /// Records the passes it was asked for and runs them at once.
    private final class FakeIndexer: LibraryIndexing, @unchecked Sendable {
        private let lock = NSLock()
        private var scopes: [Scope] = []
        private var passRoots: [URL] = []
        var passes: [Scope] { lock.withLock { scopes } }
        var roots: [URL] { lock.withLock { passRoots } }
        func reconcile(root: URL, scope: Scope) async -> LibraryIndexer.Outcome {
            lock.withLock {
                scopes.append(scope)
                passRoots.append(root)
            }
            return LibraryIndexer.Outcome(end: .finished)
        }
    }

    private struct Harness {
        let indexer = FakeIndexer()
        let watcher = FakeWatcher()
        let coordinator: LibraryIndexCoordinator
        let keeper: LibraryIndexKeeper

        @MainActor init() {
            coordinator = LibraryIndexCoordinator(indexer: indexer, gate: LibraryIndexGate(), root: nil)
            keeper = LibraryIndexKeeper(coordinator: coordinator, watcher: watcher, indexFolder: LibraryIndexKeeperTests.indexFolder)
        }

        /// The app at launch, idle, over the recordings folder.
        @MainActor static func idle() async -> Harness {
            let h = Harness()
            h.keeper.setRoot(LibraryIndexKeeperTests.root)
            h.keeper.setActivity(.idle, startInFlight: false)
            await h.coordinator.settled()
            return h
        }
    }

    private func file(_ relative: String) -> URL { Self.root.appendingPathComponent(relative) }

    // MARK: - Launch and the phase

    /// At launch the keeper knows nothing of the phase yet: nothing is scanned or watched until it is told Parley is idle.
    /// Then ONE full reconcile, however the folder and the phase arrived.
    @Test func atLaunchTheIndexIsBuiltOnceParleyIsIdle() async {
        let h = Harness()
        h.keeper.setRoot(Self.root)
        await h.coordinator.settled()
        #expect(h.indexer.passes.isEmpty, "not known to be idle yet")
        #expect(h.watcher.calls.isEmpty)

        h.keeper.setActivity(.idle, startInFlight: false)
        await h.coordinator.settled()
        #expect(h.indexer.passes == [.all])
        #expect(h.indexer.roots == [Self.root])
        #expect(h.watcher.calls == [Self.root])
    }

    @Test func aLaunchIntoARecordingBuildsNothingUntilItEnds() async {
        let h = Harness()
        h.keeper.setActivity(.recording(since: Date(timeIntervalSince1970: 0)), startInFlight: false)
        h.keeper.setRoot(Self.root)
        await h.coordinator.settled()
        #expect(h.indexer.passes.isEmpty)
        #expect(h.watcher.watching == nil)
        h.keeper.setActivity(.transcribing(progress: ""), startInFlight: false)
        await h.coordinator.settled()
        #expect(h.indexer.passes.isEmpty)
        h.keeper.setActivity(.idle, startInFlight: false)
        await h.coordinator.settled()
        #expect(h.indexer.passes == [.all])
        #expect(h.watcher.watching == Self.root)
    }

    /// Recording or transcribing: the watcher is stopped and nothing runs, whatever is asked; the return to idle watches
    /// again and runs one reconcile of everything.
    @Test func aRecordingStopsEverythingAndTheReturnToIdleReconcilesOnce() async {
        let h = await Harness.idle()
        h.keeper.setActivity(.recording(since: Date(timeIntervalSince1970: 0)), startInFlight: false)
        #expect(h.watcher.watching == nil)
        h.keeper.fileChanged(file("2026-01-05/100000-weekly.json"))
        h.keeper.folderMayHaveChanged()
        await h.coordinator.settled()
        #expect(h.indexer.passes == [.all], "nothing while recording")

        h.keeper.setActivity(.transcribing(progress: ""), startInFlight: false)
        await h.coordinator.settled()
        #expect(h.indexer.passes == [.all], "nothing while transcribing")
        #expect(h.watcher.watching == nil)

        h.keeper.setActivity(.idle, startInFlight: false)
        await h.coordinator.settled()
        #expect(h.indexer.passes == [.all, .all])
        #expect(h.watcher.calls == [Self.root, nil, Self.root], "stopped once, started once")
    }

    /// The phase is still `.idle` while a start awaits the helper: that is a recording already.
    @Test func aStartInFlightIsNotIdle() async {
        let h = await Harness.idle()
        h.keeper.setActivity(.idle, startInFlight: true)
        #expect(h.watcher.watching == nil)
        h.keeper.fileChanged(file("2026-01-05/100000-weekly.json"))
        await h.coordinator.settled()
        #expect(h.indexer.passes == [.all])
        h.keeper.setActivity(.idle, startInFlight: false)
        await h.coordinator.settled()
        #expect(h.indexer.passes == [.all, .all])
        #expect(h.watcher.watching == Self.root)
    }

    /// `RecordingCoordinator.onCaptureWillStart`: synchronously, before the helper is asked and before the phase says so,
    /// the watcher stops and the gate closes.
    @Test func aCaptureAboutToStartStopsTheWatcherAndTheIndexAtOnce() async {
        let h = await Harness.idle()
        h.keeper.captureWillStart()
        #expect(h.watcher.watching == nil, "synchronously")
        #expect(!h.keeper.isIdle)
        h.keeper.folderMayHaveChanged()
        await h.coordinator.settled()
        #expect(h.indexer.passes == [.all], "the gate closed with it")

        // The phase catches up (recording), then the start is declined and Parley is idle again.
        h.keeper.setActivity(.idle, startInFlight: true)
        h.keeper.setActivity(.idle, startInFlight: false)
        await h.coordinator.settled()
        #expect(h.indexer.passes == [.all, .all])
        #expect(h.watcher.calls == [Self.root, nil, Self.root])
    }

    @Test func theSamePhaseAgainChangesNothing() async {
        let h = await Harness.idle()
        h.keeper.setActivity(.idle, startInFlight: false)
        h.keeper.setRoot(Self.root)
        await h.coordinator.settled()
        #expect(h.indexer.passes == [.all])
        #expect(h.watcher.calls == [Self.root])
    }

    // MARK: - The recordings folder

    @Test func anotherRecordingsFolderIsWatchedAndReadInstead() async {
        let h = await Harness.idle()
        let other = URL(fileURLWithPath: "/Volumes/Archive/Recordings", isDirectory: true)
        h.keeper.setRoot(other)
        await h.coordinator.settled()
        #expect(h.watcher.calls == [Self.root, other])
        #expect(h.indexer.roots == [Self.root, other])

        h.keeper.setRoot(nil)
        #expect(h.watcher.watching == nil)
    }

    @Test func anotherFolderChosenWhileRecordingIsWatchedOnlyOnceIdle() async {
        let h = await Harness.idle()
        h.keeper.setActivity(.recording(since: Date(timeIntervalSince1970: 0)), startInFlight: false)
        let other = URL(fileURLWithPath: "/Volumes/Archive/Recordings", isDirectory: true)
        h.keeper.setRoot(other)
        #expect(h.watcher.watching == nil)
        h.keeper.setActivity(.idle, startInFlight: false)
        await h.coordinator.settled()
        #expect(h.watcher.watching == other)
        #expect(h.indexer.roots == [Self.root, other])
    }

    @Test func theIndexFolderIsIndexedButNeverWatched() async {
        let h = Harness()
        h.keeper.setRoot(Self.indexFolder)
        h.keeper.setActivity(.idle, startInFlight: false)
        await h.coordinator.settled()
        #expect(h.indexer.passes == [.all])
        #expect(h.watcher.watching == nil)
    }

    // MARK: - Triggers

    /// A transcript or a summary written in a day folder: that day only.
    @Test func aFileWrittenInTheLibraryReconcilesItsDay() async {
        let h = await Harness.idle()
        h.keeper.fileChanged(file("2026-01-05/100000-weekly.json"))
        await h.coordinator.settled()
        h.keeper.fileChanged(file("2026-01-06/100000-weekly-summary.md"))
        await h.coordinator.settled()
        #expect(h.indexer.passes == [.all, .days(["2026-01-05"]), .days(["2026-01-06"])])
    }

    @Test func aFileWrittenElsewhereAsksForNothing() async {
        let h = await Harness.idle()
        h.keeper.fileChanged(URL(fileURLWithPath: "/tmp/2026-01-05/100000.json"))
        h.keeper.fileChanged(file("100000.json"))
        h.keeper.fileChanged(file("Exports/100000.json"))
        await h.coordinator.settled()
        #expect(h.indexer.passes == [.all])
    }

    /// Called from any thread: a rename saved on the main actor, a storage-limit mark on its own queue.
    @Test func aFileWrittenOffTheMainActorIsHeard() async {
        let h = await Harness.idle()
        let keeper = h.keeper
        let url = file("2026-01-07/100000.json")
        await Task.detached { keeper.fileChanged(url) }.value
        await h.coordinator.settled()
        #expect(h.indexer.passes == [.all, .days(["2026-01-07"])])
    }

    /// A transcript the TranscriptWrites lock wrote reaches the index once the app followed the writes.
    @Test func aTranscriptWriteReachesTheIndex() async {
        let h = await Harness.idle()
        let token = h.keeper.followTranscriptWrites()
        defer { TranscriptWrites.removeObserver(token) }
        TranscriptWrites.exclusive(file("2026-01-08/100000-weekly.json")) {}
        await h.coordinator.settled()
        #expect(h.indexer.passes.contains(.days(["2026-01-08"])))
    }

    /// A wake: everything (a network share may be back). A mount also re-arms the watcher: the stream on a volume that
    /// went away is not trusted to deliver again.
    @Test func aWakeOrAMountReconcilesEverything() async {
        let h = await Harness.idle()
        h.keeper.folderMayHaveChanged()
        await h.coordinator.settled()
        #expect(h.indexer.passes == [.all, .all])
        #expect(h.watcher.calls == [Self.root], "a wake leaves the watcher as it is")

        h.keeper.folderMayHaveChanged(volumeMounted: true)
        await h.coordinator.settled()
        #expect(h.indexer.passes == [.all, .all, .all])
        #expect(h.watcher.calls == [Self.root, nil, Self.root], "a mount re-arms it")
    }

    @Test func aMountWhileRecordingWatchesNothing() async {
        let h = await Harness.idle()
        h.keeper.setActivity(.recording(since: Date(timeIntervalSince1970: 0)), startInFlight: false)
        h.keeper.folderMayHaveChanged(volumeMounted: true)
        #expect(h.watcher.calls == [Self.root, nil])
    }
}
