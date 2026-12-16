import Foundation
import Observation
import TranscriberCore

/// The library index as the app holds it (#152): the one writing connection, its indexer and coordinator, and the
/// window's read-only connection. Built on first use — the Meetings window's first open — and kept for the app's life.
/// The index gate follows Parley's phase from then on: closed while it records or transcribes, and the return to idle
/// reconciles everything (`LibraryIndexCoordinator.setIdle`).
///
/// The triggers that keep the index current without the window (a recording finished, a rename, a summary, launch, a
/// mount, FSEvents) are the next slice's (spec §8, PR 5), which also builds this at launch.
@MainActor
final class LibraryIndexService {
    static let shared = LibraryIndexService()

    let coordinator: LibraryIndexCoordinator
    let reader: LibraryReader
    private let gate = LibraryIndexGate()
    private var following = false

    private init() {
        // `AppPaths.dataDirectory` is resolved once at launch (`ConfigManager`); the index sits beside config.json.
        let url = LibraryDatabase.url(in: AppPaths.dataDirectory)
        let indexer = LibraryIndexer(index: LibraryIndexConnection(url: url, mode: .writer), gate: gate)
        coordinator = LibraryIndexCoordinator(indexer: indexer, gate: gate, root: nil)
        reader = LibraryReader(url: url)
    }

    /// From now on the gate follows `appState`'s phase. Once; later calls do nothing.
    func follow(_ appState: AppState) {
        guard !following else { return }
        following = true
        observePhase(appState)
    }

    private func observePhase(_ appState: AppState) {
        let idle = withObservationTracking { appState.isIdle } onChange: { [weak self] in
            // onChange fires before the new value lands: read it on the next main-actor turn.
            Task { @MainActor in self?.observePhase(appState) }
        }
        coordinator.setIdle(idle)
    }
}
