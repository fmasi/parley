import CoreServices
import Foundation
import os
import TranscriberCore

/// FSEvents on the recordings folder (#152, spec §4.2): files changed outside the app (a transcript renamed in Finder, a
/// summary written by the CLI, a folder synced in). Directory level, 3 s latency. `LibraryIndexKeeper` decides when it
/// runs: only while Parley is idle, never while it records (the helper rewrites WAV headers every 0.5 s) and never on the
/// index's own folder. Each batch becomes "these day folders may have changed" (`LibraryFolderEvents.scope`, Core) and
/// goes to the index's coordinator; the reconcile decides.
///
/// Everything runs on the watcher's own serial queue: the stream is created there (resolving the root's real path can
/// stall on a share that does not answer: never on main), delivers there, and is stopped there. No timer.
final class LibraryFolderWatcher: LibraryFolderWatching, @unchecked Sendable {
    /// Events within this many seconds arrive as one batch.
    static let latencySeconds: CFTimeInterval = 3

    private static let log = Logger(subsystem: "eu.fmasi.parley", category: "library")

    private let queue = DispatchQueue(label: "eu.fmasi.parley.library-watch", qos: .utility)
    private let onChange: @Sendable (LibraryReconcile.Scope) -> Void
    /// The stream is live, or could not start: the full reconcile the keeper left to the watcher.
    private let onLive: @Sendable () -> Void
    // Confined to `queue`.
    private var stream: FSEventStreamRef?
    /// The root as the app knows it and as it is on disk: FSEvents reports the real path.
    private var roots: [String] = []

    init(onChange: @escaping @Sendable (LibraryReconcile.Scope) -> Void, onLive: @escaping @Sendable () -> Void) {
        self.onChange = onChange
        self.onLive = onLive
    }

    func watch(_ root: URL?) {
        let path = root?.path
        queue.async { [self] in
            stop()
            if let path { start(path) }
        }
    }

    private func start(_ path: String) {
        var forms = [path]
        if let real = realpath(path, nil) {
            forms.append(String(cString: real))
            free(real)
        }
        roots = forms
        // The stream is made on the real path: FSEvents reports real paths (`/private/tmp/…/2026-01-05/`, with a trailing
        // slash), and it is not promised to follow a symlink in the path asked for (a recordings folder linked to another
        // drive). Both forms are matched (`LibraryFolderEvents.scope`).
        let watched = forms.last ?? path
        // The watcher lives as long as the app (`LibraryIndexService`): the stream holds it unretained.
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot)
        guard let created = FSEventStreamCreate(kCFAllocatorDefault, Self.callback, &context, [watched] as CFArray,
                                                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), Self.latencySeconds, flags) else {
            Self.log.error("Library watcher: FSEvents refused a stream on the recordings folder; changes made outside Parley wait for the next launch, mount or wake")
            onLive()  // the reconcile the return to idle left to the watcher runs all the same
            return
        }
        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            Self.log.error("Library watcher: the FSEvents stream did not start; changes made outside Parley wait for the next launch, mount or wake")
            onLive()
            return
        }
        stream = created
        Self.log.info("Library watcher: watching the recordings folder \(path, privacy: .sensitive)")
        // The stream reports only what happens from now: whatever changed between the last listing and now (a pass may have
        // listed a day folder just before the stream went live) is found by one full reconcile (#152 PR 5 review) — the
        // return to idle's: the coordinator holds its passes until now, so the library is read once, not twice.
        onLive()
    }

    private func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
        Self.log.info("Library watcher: stopped")
    }

    /// On `queue` (the stream's dispatch queue).
    private func deliver(paths: [String], flags: [UInt32]) {
        guard stream != nil,
              let scope = LibraryFolderEvents.scope(paths: paths, rescan: LibraryFolderEvents.needsRescan(flags: flags), roots: roots)
        else { return }
        onChange(scope)
    }

    private static let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
        guard let info else { return }
        let watcher = Unmanaged<LibraryFolderWatcher>.fromOpaque(info).takeUnretainedValue()
        // `kFSEventStreamCreateFlagUseCFTypes`: the paths are a CFArray of CFString.
        let list = (Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as NSArray) as? [String] ?? []
        let flagList = (0..<count).map { UInt32(flags[$0]) }
        watcher.deliver(paths: list, flags: flagList)
    }
}
