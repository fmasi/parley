import Foundation
import Observation
import TranscriberCore

/// The library index as the app holds it (#152): the one writing connection, its indexer and coordinator, the window's
/// read-only connection, and the window's one detail reader (one `FolderReads` queue for the app's life, so a read a hung
/// share holds is never repeated by every reopened window). Built on first use — the Meetings window's first open — and kept
/// for the app's life. The index gate follows Parley from then on: closed while it records or transcribes AND while a
/// start is in flight (`LibraryPause`), and closed synchronously by `captureWillStart` before the helper is asked to
/// capture; the return to idle reconciles everything (`LibraryIndexCoordinator.setIdle`).
///
/// The triggers that keep the index current without the window (a recording finished, a rename, a summary, launch, a
/// mount, FSEvents) are the next slice's (spec §8, PR 5), which also builds this at launch.
@MainActor
final class LibraryIndexService {
    /// The service once something built it; nil before (nothing to pause yet).
    private(set) static var built: LibraryIndexService?

    static var shared: LibraryIndexService {
        if let built { return built }
        let service = LibraryIndexService()
        built = service
        return service
    }

    let coordinator: LibraryIndexCoordinator
    let reader: LibraryReader
    let details = MeetingDetailReader()
    private let gate = LibraryIndexGate()
    private var following = false

    private init() {
        // `AppPaths.dataDirectory` is resolved once at launch (`ConfigManager`); the index sits beside config.json.
        let url = LibraryDatabase.url(in: AppPaths.dataDirectory)
        let indexer = LibraryIndexer(index: LibraryIndexConnection(url: url, mode: .writer), gate: gate)
        coordinator = LibraryIndexCoordinator(indexer: indexer, gate: gate, root: nil)
        reader = LibraryReader(url: url)
    }

    /// From now on the gate follows `appState`'s phase and `recording`'s start in flight. Once; later calls do nothing.
    func follow(_ appState: AppState, recording: RecordingCoordinator) {
        guard !following else { return }
        following = true
        observe(appState, recording)
    }

    /// A capture is about to start: no pass may read or write into it (a pass under way stops after its file).
    func captureWillStart() {
        coordinator.setIdle(false)
    }

    private func observe(_ appState: AppState, _ recording: RecordingCoordinator) {
        let idle = withObservationTracking {
            LibraryPause(appState.phase, startInFlight: recording.isStartInFlight) == nil
        } onChange: { [weak self] in
            // onChange fires before the new value lands: read it on the next main-actor turn.
            Task { @MainActor in self?.observe(appState, recording) }
        }
        coordinator.setIdle(idle)
    }
}
