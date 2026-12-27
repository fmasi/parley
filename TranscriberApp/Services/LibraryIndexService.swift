import Foundation
import Observation
import TranscriberCore

/// The library index as the app holds it (#152): the one writing connection, its indexer and coordinator, the keeper that
/// keeps it current (`LibraryIndexKeeper`), the recordings folder's FSEvents watcher, the window's read-only connection,
/// and the window's one detail reader (one `FolderReads` queue for the app's life, so a read a hung share holds is never
/// repeated by every reopened window). Built once, kept for the app's life, never in a CLI process.
///
/// `start` (at launch, after recovery and the permission gate; or the Meetings window's first open, whichever comes
/// first) makes the keeper follow Parley's phase and its start in flight (the index gate and the watcher: closed while it
/// records, starts or transcribes; the return to idle reconciles everything) and the recordings folder in Settings. The
/// triggers of spec §4.2 reach it from the app: a recording presented (`presentTranscript`), every `TranscriptWrites`
/// write, the end of an auto-summary, a mount or a wake, FSEvents, and `captureWillStart` before the helper captures.
@MainActor
final class LibraryIndexService {
    /// The service once something built it; nil before (nothing to pause or tell yet).
    private(set) static var built: LibraryIndexService?

    static var shared: LibraryIndexService {
        if let built { return built }
        let service = LibraryIndexService()
        built = service
        return service
    }

    let coordinator: LibraryIndexCoordinator
    /// Open only while Parley neither records nor transcribes: the library index's gate, and speaker memory's
    /// back-fill and a Save's archive extraction (#68, spec §4.9.5).
    let gate: LibraryIndexGate
    let keeper: LibraryIndexKeeper
    let reader: LibraryReader
    let details = MeetingDetailReader()
    private let watcher: LibraryFolderWatcher
    private var started = false

    private init() {
        // `AppPaths.dataDirectory` is resolved once at launch (`ConfigManager`); the index sits beside config.json.
        let folder = AppPaths.dataDirectory
        let url = LibraryDatabase.url(in: folder)
        let gate = LibraryIndexGate()
        self.gate = gate
        let indexer = LibraryIndexer(index: LibraryIndexConnection(url: url, mode: .writer), gate: gate)
        let coordinator = LibraryIndexCoordinator(indexer: indexer, gate: gate, root: nil)
        self.coordinator = coordinator
        watcher = LibraryFolderWatcher(onChange: { coordinator.request($0) }, onLive: { coordinator.watcherLive() })
        keeper = LibraryIndexKeeper(coordinator: coordinator, watcher: watcher, indexFolder: folder)
        reader = LibraryReader(url: url)
        // Every speaker rename, re-detect, session rename, storage-limit mark and audio-path reconcile, for the app's life.
        _ = keeper.followTranscriptWrites()
    }

    /// From now on the keeper follows the recordings folder in `config`, `appState`'s phase and `recording`'s start in
    /// flight. Once; later calls do nothing.
    func start(config: ConfigManager, appState: AppState, recording: RecordingCoordinator) {
        guard !started else { return }
        started = true
        followRoot(config)
        followActivity(appState, recording)
    }

    /// A capture is about to start: the watcher stops and no pass may read or write into it (a pass under way stops after
    /// its file).
    func captureWillStart() {
        keeper.captureWillStart()
    }

    /// The app wrote or presented `file` (a transcript, its summary): its day folder may have changed.
    func fileChanged(_ file: URL) {
        keeper.fileChanged(file)
    }

    /// A wake, or a volume mounted: everything may have changed.
    func folderMayHaveChanged(volumeMounted: Bool) {
        keeper.folderMayHaveChanged(volumeMounted: volumeMounted)
    }

    private func followRoot(_ config: ConfigManager) {
        let path = withObservationTracking { config.config.recordingDirectory } onChange: { [weak self] in
            // onChange fires before the new value lands: read it on the next main-actor turn.
            Task { @MainActor in self?.followRoot(config) }
        }
        keeper.setRoot(path.isEmpty ? nil : URL(fileURLWithPath: path, isDirectory: true))
    }

    private func followActivity(_ appState: AppState, _ recording: RecordingCoordinator) {
        let (phase, starting) = withObservationTracking { (appState.phase, recording.isStartInFlight) } onChange: { [weak self] in
            Task { @MainActor in self?.followActivity(appState, recording) }
        }
        keeper.setActivity(phase, startInFlight: starting)
    }
}
