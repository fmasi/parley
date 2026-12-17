import Foundation

/// Every file-system call the library index makes on the recordings folder (#152): list a folder, stat a file, read it.
/// A seam: tests run the indexer against a folder in memory that fails to list, changes a file under a read, or hangs.
/// Blocking — production (`DiskLibraryFolder`) is only ever called through `LibraryFolderReads`, bounded and off the
/// main thread and the cooperative pool.
public protocol LibraryFolder: Sendable {
    /// The names in `folder`; nil when it cannot be listed (missing, a permission, an unmounted drive).
    func names(in folder: URL) -> [String]?
    /// The stamp of the regular file at `file`; nil when there is none.
    func stamp(of file: URL) -> SourceStamp?
    /// The file's bytes; nil when it cannot be read.
    func contents(of file: URL) -> Data?
    /// Whether an audio file a transcript lists is on disk (`RecordingAudioAvailability`).
    func fileExists(_ path: String) -> Bool
    /// Which volume `folder` is on, as an identity that survives a remount and a restart; nil when the volume has none
    /// (some network shares). The same path on another volume is another folder.
    func volumeIdentity(of folder: URL) -> String?
}

/// The recordings folder on disk. Every stamp is read by path (`SourceStamp.read`: gotcha 106, never a cached `URL`).
public struct DiskLibraryFolder: LibraryFolder {
    public init() {}

    public func names(in folder: URL) -> [String]? { try? FileManager.default.contentsOfDirectory(atPath: folder.path) }
    public func stamp(of file: URL) -> SourceStamp? { SourceStamp.read(path: file.path) }
    public func contents(of file: URL) -> Data? { try? Data(contentsOf: URL(fileURLWithPath: file.path, isDirectory: false)) }
    public func fileExists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    /// The volume's UUID — not `st_dev` and not `volumeIdentifier`, which are given at mount time and differ after a
    /// remount or a restart. Read through a new `URL` every time (gotcha 106: a `URL` caches its resource values).
    public func volumeIdentity(of folder: URL) -> String? {
        try? URL(fileURLWithPath: folder.path, isDirectory: true).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }
}

/// What reading one transcript for the index gave.
public enum LibraryLoad: Sendable {
    case entry(LibraryEntry)
    /// It could not be read or is not a transcript; its stamp, so the same file is not parsed again.
    case failure(LibraryFailure.Reason, SourceStamp)
    /// The transcript or its summary changed while it was being read: nothing is taken from this read; the next pass
    /// reads it.
    case moved
    /// No such file any more.
    case gone
}

/// The index's reads of the recordings folder (#152): each on a folder reader of the library's OWN
/// (`eu.fmasi.parley.library-reads`, as `RenameReads` has its own — never the coordinator's `FolderReads.shared`, so an
/// index pass over a slow share never makes a recovery read "not answering"), one serial queue per volume, bounded on
/// awake time. A read that does not answer is `timedOut`: the pass ends there and nothing retries on a timer.
public struct LibraryFolderReads: Sendable {
    public enum Answer<T: Sendable>: Sendable {
        case answered(T)
        case timedOut
    }

    /// How long listing a folder (and reading its stamps) may take.
    public static let listDeadlineSeconds: Double = 10
    /// How long reading and parsing one transcript may take.
    public static let parseDeadlineSeconds: Double = 10
    /// A `.json` larger than this is not read into memory (an hour of meeting is under 1 MB): listed as unreadable.
    public static let maximumTranscriptBytes: Int64 = 256 << 20

    let folder: any LibraryFolder
    let reads: FolderReads
    let listSeconds: Double
    let parseSeconds: Double
    /// Dates a transcript with no `recorded_at` (`MeetingRecord.startedAt`). Tests pin it.
    let calendar: Calendar
    let maximumBytes: Int64

    /// The recordings folder on disk.
    public init() {
        self.init(folder: DiskLibraryFolder())
    }

    init(folder: any LibraryFolder, reads: FolderReads = FolderReads(label: "eu.fmasi.parley.library-reads"),
         listSeconds: Double = LibraryFolderReads.listDeadlineSeconds, parseSeconds: Double = LibraryFolderReads.parseDeadlineSeconds,
         calendar: Calendar = .current, maximumBytes: Int64 = LibraryFolderReads.maximumTranscriptBytes) {
        self.folder = folder
        self.reads = reads
        self.listSeconds = listSeconds
        self.parseSeconds = parseSeconds
        self.calendar = calendar
        self.maximumBytes = maximumBytes
    }

    /// What listing the recordings folder gave: its day folders, and the volume it is on now.
    struct Root: Sendable {
        let dayFolders: Set<String>
        let volume: String?
    }

    /// The root's day folders and its volume; `.answered(nil)` when the root cannot be listed.
    func root(_ root: URL) async -> Answer<Root?> {
        reads.noteRecordingRoot(root.path)
        let folder = folder
        return Self.answer(await reads.outcome("library: recordings folder", folder: root.path, key: "library: root \(root.path)",
                                               seconds: listSeconds) {
            folder.names(in: root).map { Root(dayFolders: LibraryReconcile.dayFolders(among: $0), volume: folder.volumeIdentity(of: root)) }
        })
    }

    /// What listing one day folder found: its transcripts, and the `.json` files it skipped (`LibraryReconcile.skipped`).
    struct ScannedDay: Sendable {
        let day: LibraryReconcile.Day
        /// File names; empty when the folder could not be listed.
        let skipped: [String]
    }

    /// One day folder's transcripts with their stamps and their summaries', and the files it skipped.
    func scan(day: String, in root: URL) async -> Answer<ScannedDay> {
        let folder = folder
        let dayFolder = root.appendingPathComponent(day, isDirectory: true)
        return Self.answer(await reads.outcome("library: day folder", folder: dayFolder.path, key: "library: day \(dayFolder.path)",
                                               seconds: listSeconds) {
            guard let names = folder.names(in: dayFolder) else { return ScannedDay(day: .unreadable, skipped: []) }
            return ScannedDay(day: .listed(LibraryReconcile.transcripts(day: day, names: names).map { key in
                LibraryReconcile.OnDisk(key: key, source: folder.stamp(of: key.transcript(in: root)),
                                        summary: folder.stamp(of: key.summary(in: root)))
            }), skipped: LibraryReconcile.skipped(names: names))
        })
    }

    /// One transcript and its summary, read and parsed.
    func load(_ key: MeetingKey, in root: URL) async -> Answer<LibraryLoad> {
        let folder = folder, calendar = calendar, maximumBytes = maximumBytes
        let transcript = key.transcript(in: root)
        return Self.answer(await reads.outcome("library: transcript", folder: transcript.deletingLastPathComponent().path,
                                               key: "library: transcript \(transcript.path)", seconds: parseSeconds) {
            Self.load(key, in: root, folder: folder, calendar: calendar, maximumBytes: maximumBytes)
        })
    }

    /// Stat, read, parse, stat again. Every transcript write is an atomic replace, so the bytes read are a whole file;
    /// the second stat says whether they are still THE file. No lock is taken (`TranscriptWrites` is never the indexer's).
    static func load(_ key: MeetingKey, in root: URL, folder: any LibraryFolder, calendar: Calendar,
                     maximumBytes: Int64 = LibraryFolderReads.maximumTranscriptBytes) -> LibraryLoad {
        let transcript = key.transcript(in: root), summaryFile = key.summary(in: root)
        guard let stamp = folder.stamp(of: transcript) else { return .gone }
        // Not a transcript's size: never read into memory.
        guard stamp.size <= maximumBytes else { return .failure(.unreadable, stamp) }
        let summaryStamp = folder.stamp(of: summaryFile)
        let data = folder.contents(of: transcript)
        // A summary that is there and cannot be read is left out: the row's summary stamp then differs from the file's,
        // and the next pass reads the meeting again.
        let summary = summaryStamp.flatMap { stamp in
            stamp.size > maximumBytes ? nil : folder.contents(of: summaryFile).map { LibraryEntry.Summary(stamp: stamp, markdown: String(decoding: $0, as: UTF8.self)) }
        }

        let result: LibraryLoad
        if let data {
            if let parsed = try? JSONSerialization.jsonObject(with: data) {
                if let json = parsed as? [String: Any],
                   let record = try? MeetingRecord.make(json: json, transcript: transcript, fileExists: folder.fileExists, calendar: calendar) {
                    result = .entry(LibraryEntry(record: record, source: stamp, summary: summary))
                } else {
                    result = .failure(.notATranscript, stamp)
                }
            } else {
                result = .failure(.notJSON, stamp)
            }
        } else {
            result = .failure(.unreadable, stamp)
        }
        guard folder.stamp(of: transcript) == stamp, folder.stamp(of: summaryFile) == summaryStamp else { return .moved }
        return result
    }

    private static func answer<T>(_ outcome: FolderReads.Outcome<T>) -> Answer<T> {
        switch outcome {
        case .answered(let value): return .answered(value)
        case .timedOut: return .timedOut
        }
    }
}
