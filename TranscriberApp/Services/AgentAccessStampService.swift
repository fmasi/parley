import Foundation
import Observation
import TranscriberCore

/// Agent access in the record, as the app runs it (#152, spec §4.7): when `AgentAccessStamper`'s passes happen. The
/// rules — which reads, the one writer, never un-saying — are Core's and tested there; this only says when.
///
/// - **At launch** (after crash recovery) and **on every return to idle**: a pass that also checks every transcript
///   already stamped, so a read made while Parley was not running, or was recording, is in the record now.
/// - **When the access log changes**, while idle and agent access is on: a pass over the new lines. A vnode source on
///   the log (on Parley's data folder until the log exists), never a timer. With access off no line can be added, so
///   nothing is watched; and it is cancelled while Parley records or transcribes: the recovery file beside it is
///   rewritten all recording long, and nothing is stamped then anyway.
///
/// - **When a transcript is written** by anything (`TranscriptWrites.addObserver`), or the summary that kept it in use
///   ends (`TranscriptsInUse.addEndObserver`): a pass over that day folder's stamped transcripts.
///
/// The app is the only writer of a transcript; the MCP server only appends to the log.
@MainActor
final class AgentAccessStampService {
    static let shared = AgentAccessStampService()

    private let dataDirectory = AppPaths.dataDirectory
    private var stamper: AgentAccessStamper?
    private var watcher: DispatchSourceFileSystemObject?
    /// Whether `watcher` is on the log itself; otherwise on its folder, waiting for the log to appear.
    private var watchingLog = false
    private var idle = false

    private init() {}

    /// From now on, for the app's life. Once; later calls do nothing.
    func start(appState: AppState, recording: RecordingCoordinator, configManager: ConfigManager) {
        guard stamper == nil else { return }
        stamper = AgentAccessStamper(AgentAccessStamper.Environment(
            logFile: AgentAccessLog.file(in: dataDirectory),
            stateFile: AgentAccessStamp.stateFile(in: dataDirectory),
            root: { @MainActor in URL(fileURLWithPath: configManager.config.recordingDirectory, isDirectory: true) },
            isIdle: { @MainActor in LibraryPause(appState.phase, startInFlight: recording.isStartInFlight) == nil },
            isInFlight: { @MainActor transcript in recording.isSessionInFlight(transcript: transcript) }
        ))
        // A transcript another writer just wrote is looked at again at once (one that dropped the stamp is answered now,
        // not at the next launch), and one left alone while its summary ran when that ends. Both are told on the
        // writer's thread and must not block: the pass runs on its own.
        if let stamper {
            TranscriptWrites.addObserver { file in
                Task.detached(priority: .utility) { await stamper.transcriptWritten(file) }
            }
            TranscriptsInUse.shared.addEndObserver { file in
                Task.detached(priority: .utility) { await stamper.transcriptWritten(file) }
            }
        }
        observe(appState, recording, configManager)
    }

    private func observe(_ appState: AppState, _ recording: RecordingCoordinator, _ configManager: ConfigManager) {
        let (nowIdle, accessOn) = withObservationTracking {
            (LibraryPause(appState.phase, startInFlight: recording.isStartInFlight) == nil, configManager.config.agentAccess == .read)
        } onChange: { [weak self] in
            // onChange fires before the new value lands: read it on the next main-actor turn.
            Task { @MainActor in self?.observe(appState, recording, configManager) }
        }
        let becameIdle = nowIdle && !idle
        idle = nowIdle
        // Launch, and every return to idle: reads made meanwhile, and every transcript already stamped.
        if becameIdle { request(verifyAll: true) }
        let shouldWatch = nowIdle && accessOn
        if shouldWatch != (watcher != nil) {
            if shouldWatch { watch() } else { unwatch() }
        }
    }

    private func request(verifyAll: Bool) {
        guard let stamper else { return }
        Task.detached(priority: .utility) { await stamper.request(verifyAll: verifyAll) }
    }

    // MARK: - The log

    private func watch(lookAgain: Bool = true) {
        unwatch()
        let log = AgentAccessLog.file(in: dataDirectory)
        var descriptor = open(log.path, O_EVTONLY | O_CLOEXEC)
        watchingLog = descriptor >= 0
        if descriptor < 0 { descriptor = open(dataDirectory.path, O_EVTONLY | O_CLOEXEC) }
        guard descriptor >= 0 else { return }
        let fd = descriptor
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: watchingLog ? [.extend, .write, .delete, .rename] : [.write], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.changed(source.data) }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        watcher = source
        // The log's first line may have been written between the open above and the source: look once more.
        if !watchingLog, lookAgain, FileManager.default.fileExists(atPath: log.path) {
            watch(lookAgain: false)
            request(verifyAll: false)
        }
    }

    private func unwatch() {
        watcher?.cancel()
        watcher = nil
    }

    private func changed(_ events: DispatchSource.FileSystemEvent) {
        guard idle else { return }
        if watchingLog {
            // Removed or replaced: watch whatever is at the path now.
            if !events.isDisjoint(with: [.delete, .rename]) { watch() }
            request(verifyAll: false)
        } else if FileManager.default.fileExists(atPath: AgentAccessLog.file(in: dataDirectory).path) {
            // The log's first line: from here on, the log itself.
            watch()
            request(verifyAll: false)
        }
    }
}
