import CoreServices
import Foundation

/// The recordings folder's change stream: the app's FSEvents stream (`LibraryFolderWatcher`); tests use a fake.
public protocol LibraryFolderWatching: AnyObject {
    /// Watch `root` from now on, or nothing (nil), replacing whatever was watched. Returns at once: the stream is
    /// created and stopped on the watcher's own queue, never the caller's. Watching a folder, it tells the coordinator
    /// once its stream is live — or could not start — (`LibraryIndexCoordinator.watcherLive`), which runs the full
    /// reconcile the keeper left to it (`holdForWatcher`).
    func watch(_ root: URL?)
}

/// What is watched (#152, spec §4.3): the recordings folder, and only while Parley is idle — the helper rewrites its WAV
/// headers every 0.5 s while it records, and a live stream would wake the app all recording long. Never the folder the
/// index itself lives in: its own writes would wake the watcher, which would ask for a pass, which writes.
public enum LibraryFolderWatch {
    public static func target(idle: Bool, root: URL?, indexFolder: URL) -> URL? {
        guard idle, let root else { return nil }
        let rootPath = URL(fileURLWithPath: root.path, isDirectory: true).standardized.path
        let indexPath = URL(fileURLWithPath: indexFolder.path, isDirectory: true).standardized.path
        return rootPath == indexPath ? nil : root
    }
}

/// What FSEvents reported on the recordings folder, as the day folders that may have changed (#152, spec §4.2). The stream
/// is directory level: each path is a folder whose contents changed.
public enum LibraryFolderEvents {
    /// - A day folder (or anything inside one): that day.
    /// - The root itself: everything (a day folder came, went or was renamed).
    /// - A folder under the root that is not a day folder: nothing — never the library's.
    /// - A path that cannot be placed under any form of the root, or a stream that asks for a rescan: everything. A pass
    ///   over an unchanged folder only lists it; a change missed is a wrong answer.
    ///
    /// `roots`: the recordings folder as the app knows it and as it is on disk (its real path); matched case-insensitively,
    /// component by component (`LibraryReconcile.placed`, the rule a file the app wrote is placed by).
    public static func scope(paths: [String], rescan: Bool, roots: [String]) -> LibraryReconcile.Scope? {
        if rescan { return .all }
        var days: Set<String> = []
        for path in paths {
            guard let rest = LibraryReconcile.placed(path, under: roots), let first = rest.first else { return .all }
            if StorageManager.isDayFolderName(first) { days.insert(first) }
        }
        return days.isEmpty ? nil : .days(days)
    }

    /// Whether any event's flags say the stream lost track: events dropped, ids wrapped, the root moved, a volume came or went.
    public static func needsRescan(flags: [UInt32]) -> Bool {
        let rescan = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                            | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped
                            | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount)
        return flags.contains { $0 & rescan != 0 }
    }

}

/// Keeps the library index current while Parley runs (#152, spec §4.2 and §4.3, PR 5). Every trigger lands here and only
/// says "this day folder (or everything) may have changed"; the coordinator runs the pass and the reconcile decides.
///
/// - The app's phase (`setActivity`): idle opens the index gate and watches the recordings folder; recording,
///   transcribing or a start in flight closes the gate and stops the watcher. The return to idle runs one reconcile.
/// - A capture about to start (`captureWillStart`, from `RecordingCoordinator.onCaptureWillStart`): the same, at once,
///   before the phase says so.
/// - The recordings folder (`setRoot`), a file the app wrote (`fileChanged`: a recording finished, a rename, a summary,
///   every `TranscriptWrites` write), a wake or a mount (`folderMayHaveChanged`).
///
/// No timer, no polling. Main actor, but for `fileChanged` (from any thread: `TranscriptWrites` observers run on the
/// writer's).
@MainActor public final class LibraryIndexKeeper {
    public nonisolated let coordinator: LibraryIndexCoordinator
    private let watcher: any LibraryFolderWatching
    private let indexFolder: URL

    public private(set) var root: URL?
    /// Starts false: until the app says Parley is idle, it is not.
    public private(set) var isIdle = false
    /// What the watcher was last told to watch.
    private var watched: URL?

    public init(coordinator: LibraryIndexCoordinator, watcher: any LibraryFolderWatching, indexFolder: URL) {
        self.coordinator = coordinator
        self.watcher = watcher
        self.indexFolder = indexFolder
    }

    /// The recordings folder (`recording_directory`), whenever it is set or changes.
    /// Another folder is one full reconcile: while idle and watched, held for the watcher's on the new folder.
    public func setRoot(_ root: URL?) {
        self.root = root
        holdIfTheWatcherStarts()
        // The coordinator has the new folder before the watcher can ask for a pass over it.
        coordinator.setRoot(root)
        updateWatch()
    }

    /// Parley's phase and its start in flight (`LibraryPause`): idle only when there is no pause. The return to idle
    /// reconciles everything ONCE: when the watcher starts, the pass waits until its stream is live (a pass before that
    /// would be followed by the watcher's own anyway).
    public func setActivity(_ phase: AppState.Phase, startInFlight: Bool) {
        isIdle = LibraryPause(phase, startInFlight: startInFlight) == nil
        holdIfTheWatcherStarts()
        // The watcher first: stopped before anything else when a recording begins.
        updateWatch()
        coordinator.setIdle(isIdle)
    }

    /// A capture is about to start: the gate closes now, synchronously, before the helper is asked — no pass reads or
    /// writes from here on (one under way stops after its file). The watcher's stop is queued on its own queue: a batch it
    /// delivers meanwhile only asks the closed gate, and waits. The phase reopens both once Parley is idle again.
    public func captureWillStart() {
        isIdle = false
        updateWatch()
        coordinator.setIdle(false)
    }

    /// The app wrote `file`; its day folder may have changed. From any thread.
    public nonisolated func fileChanged(_ file: URL) {
        coordinator.fileChanged(file)
    }

    /// A wake or a volume mount (main actor: `SystemEventObserver`): everything may have changed (a share is back, a drive
    /// was plugged in). A mount also re-arms the watcher: a stream over a volume that went away is not trusted to deliver
    /// again.
    public func folderMayHaveChanged(volumeMounted: Bool = false) {
        if volumeMounted, let watching = watched {
            // The restarted stream asks for the full reconcile once live: the one below waits for it.
            coordinator.holdForWatcher()
            watcher.watch(nil)
            watcher.watch(watching)
        }
        coordinator.request(.all)
    }

    /// Every `TranscriptWrites` write from now on reaches `fileChanged`. The token removes it.
    public nonisolated func followTranscriptWrites() -> TranscriptWrites.ObserverToken {
        let coordinator = coordinator
        return TranscriptWrites.addObserver { coordinator.fileChanged($0) }
    }

    /// When `updateWatch` is about to start the watcher on a folder, the coordinator holds its passes for the reconcile
    /// the watcher asks for once live.
    private func holdIfTheWatcherStarts() {
        let target = LibraryFolderWatch.target(idle: isIdle, root: root, indexFolder: indexFolder)
        guard target != nil, target != watched else { return }
        coordinator.holdForWatcher()
    }

    private func updateWatch() {
        let target = LibraryFolderWatch.target(idle: isIdle, root: root, indexFolder: indexFolder)
        guard target != watched else { return }
        watched = target
        watcher.watch(target)
    }
}
