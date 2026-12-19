import Foundation
import os

/// The launch sweep of decoded audio a crashed (or killed) run left in the temp folder.
///
/// Parley decodes audio to scratch files in `FileManager.temporaryDirectory`: FluidAudio's disk-backed copy of a whole
/// channel (`fluidaudio-streaming-<UUID>.raw`, 16 kHz Float32: 0.23 GB an hour), a Parley archive split to WAVs
/// (`parley-<stem>_split_mic.wav` / `…_split_system.wav` from a re-detect, and the `parley-archive-<UUID>` folder a chunk's
/// split goes into),
/// and a chunk's echo-cancelled mic (`parley-mic-aec-…`, and the canceller's `parley-aec-…` passes). On the normal path every one is removed by its owner (a `defer`,
/// FluidAudio's `cleanup()`); a crash, a force-quit or a power loss mid-decode leaves them, up to ~2.3 GB for a two-hour
/// call's re-detect with echo cancellation (both 48 kHz splits, 0.69 GB each, and the canceller's 16 kHz copies, 0.46 GB
/// each; `TranscriptRediarizer.scratchBytesNeeded`), 0.7 GB without it, and macOS purges the temp folder only after days. Left to pile up they fill the disk of a Mac whose app is meant
/// to run for months.
///
/// What may go is decided here, purely, over a listing:
/// - only the exact names above, in the temp folder only (one level, no recursion except inside an archive scratch
///   folder) — never anything under the recordings folder: an import's work files live there, and `ImportRecord`'s
///   sweep (`sweepImportLeftAtLaunch`) owns them;
/// - only what was last modified BEFORE this process started: anything this run made, an import or a recovery included
///   (they start after launch), is newer by construction;
/// - nothing while any run holds the scratch lease (`ScratchLease`): a CLI transcription, a dev build or the test runner
///   started before this launch owns files older than it, whatever executable it is;
/// - never a link.
public enum TemporaryAudioSweep {
    public struct Entry: Equatable, Sendable {
        public let name: String
        public let isDirectory: Bool
        public let isSymlink: Bool
        public let modified: Date?

        public init(name: String, isDirectory: Bool, isSymlink: Bool, modified: Date?) {
            self.name = name
            self.isDirectory = isDirectory
            self.isSymlink = isSymlink
            self.modified = modified
        }
    }

    public struct Outcome: Equatable, Sendable {
        public var removed = 0
        public var bytes: Int64 = 0
    }

    private static let uuid = "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"
    private static let filePatterns = [
        "^fluidaudio-streaming-\(uuid)\\.raw$",
        "^parley-[^/]+_split_(mic|system)\\.wav$",
        "^parley-mic-aec-([0-9]+-)?\(uuid)\\.wav$",
        "^parley-aec-(mic16|ref16|clean)-\(uuid)\\.wav$",
    ]
    private static let folderPattern = "^parley-archive-\(uuid)$"

    private static func matches(_ name: String, _ pattern: String) -> Bool {
        name.range(of: pattern, options: .regularExpression) != nil
    }

    /// Whether `name` is one of the scratch names above (a file, or for the archive scratch a folder).
    public static func isOwned(name: String, isDirectory: Bool) -> Bool {
        guard !name.contains("/") else { return false }
        if isDirectory { return matches(name, folderPattern) }
        return filePatterns.contains { matches(name, $0) }
    }

    /// The file stem a re-detect's temp channel splits are made under (`parley-redetect-<UUID>`, so they are told from any
    /// other `_split_mic.wav` in the temp folder).
    public static func scratchStem() -> String { "parley-redetect-\(UUID().uuidString)" }

    /// The names of `entries` to remove.
    public static func removable(_ entries: [Entry], processStart: Date) -> [String] {
        entries.compactMap { entry in
            guard !entry.isSymlink, isOwned(name: entry.name, isDirectory: entry.isDirectory),
                  let modified = entry.modified, modified < processStart else { return nil }
            return entry.name
        }
    }

    /// Lists `directory` (the temp folder), removes what `removable` says and counts it. A folder that cannot be read,
    /// or a file that cannot be removed, is left: the next launch looks again.
    @discardableResult
    public static func sweep(directory: URL, processStart: Date, fileManager: FileManager = .default) -> Outcome {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]
        guard let urls = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return Outcome() }
        var byName: [String: URL] = [:]
        let entries: [Entry] = urls.map { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            byName[url.lastPathComponent] = url
            return Entry(name: url.lastPathComponent, isDirectory: values?.isDirectory == true,
                         isSymlink: values?.isSymbolicLink == true, modified: values?.contentModificationDate)
        }
        var outcome = Outcome()
        for name in removable(entries, processStart: processStart) {
            guard let url = byName[name] else { continue }
            let size = bytes(at: url, fileManager: fileManager)
            do {
                try fileManager.removeItem(at: url)
                outcome.removed += 1
                outcome.bytes += size
            } catch {
                continue
            }
        }
        return outcome
    }

    private static func bytes(at url: URL, fileManager: FileManager) -> Int64 {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .isDirectoryKey]
        if (try? url.resourceValues(forKeys: keys))?.isDirectory == true {
            var total: Int64 = 0
            if let inside = fileManager.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) {
                for case let file as URL in inside { total += Int64((try? file.resourceValues(forKeys: keys))?.fileSize ?? 0) }
            }
            return total
        }
        return Int64((try? url.resourceValues(forKeys: keys))?.fileSize ?? 0)
    }

    /// The launch's sweep of the real temp folder, to be run off the main actor. Says what it removed (counts only).
    public static func runAtLaunch() {
        guard let started = ProcessInspection.startTime() else {
            Logger.files.info("Temp sweep: this process's start time is unknown — nothing swept")
            return
        }
        // Only when no run holds the lease: its scratch may be older than this process.
        let temp = FileManager.default.temporaryDirectory
        guard let outcome = ScratchLease.process.tryExclusive({ sweep(directory: temp, processStart: started) }) else {
            Logger.files.info("Temp sweep: another run is using scratch — left for a later launch")
            return
        }
        if outcome.removed > 0 {
            Logger.files.info("Temp sweep: removed \(outcome.removed, privacy: .public) decoded-audio scratch item(s) a previous run left (\(outcome.bytes / 1_000_000, privacy: .public) MB)")
        }
    }
}
