import Foundation
import Testing
@testable import TranscriberCore

/// What the library index's tests stand on (#152): synthetic transcripts written by the real writer
/// (`TranscriptAssembler.assemble`), a throwaway folder for every database, and an in-memory recordings folder that can
/// fail to list, change a file under a read, or hang. Never a real recording, never the app's own index.
enum LibraryFixture {

    static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    /// A new, empty folder under the temporary directory; the caller removes it.
    static func temporaryFolder(_ name: String = "library") throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func line(_ speaker: String, _ text: String, at start: Double, for seconds: Double = 2, source: String = "remote",
                     filtered: Bool = false, echo: Bool = false, duplicate: Bool = false) -> LabeledSegment {
        LabeledSegment(start: start, end: start + seconds, speaker: speaker, text: text, source: source,
                       filtered: filtered, echo: echo, duplicate: duplicate)
    }

    /// A transcript as the app writes it.
    static func transcript(_ lines: [LabeledSegment], recordedAt: Date? = nil, language: String = "en") -> [String: Any] {
        TranscriptAssembler.assemble(segments: lines, audioPaths: [], outputFormat: "json", language: language, numSpeakers: nil,
                                     diarization: true, dualStream: true, recordedAt: recordedAt)
    }

    static func data(_ json: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
    }

    static func key(_ raw: String) throws -> MeetingKey { try #require(MeetingKey(rawValue: raw)) }

    static func record(_ key: String, _ lines: [LabeledSegment], recordedAt: Date? = nil, language: String = "en") throws -> MeetingRecord {
        try MeetingRecord.make(json: transcript(lines, recordedAt: recordedAt, language: language),
                               transcript: try self.key(key).transcript(in: URL(fileURLWithPath: "/lib", isDirectory: true)),
                               fileExists: { _ in true }, calendar: utc)
    }

    /// One meeting as the indexer hands it to the database.
    static func entry(_ key: String, _ lines: [LabeledSegment], recordedAt: Date? = nil, summary: String? = nil,
                      stamp: SourceStamp = SourceStamp(size: 100, modifiedNanoseconds: 1_000)) throws -> LibraryEntry {
        LibraryEntry(record: try record(key, lines, recordedAt: recordedAt), source: stamp,
                     summary: summary.map { LibraryEntry.Summary(stamp: SourceStamp(size: Int64($0.utf8.count), modifiedNanoseconds: 2_000), markdown: $0) })
    }

    static let indexedAt = Date(timeIntervalSince1970: 1_780_000_000)

    /// A read-write index in a new temporary folder.
    static func database(in folder: URL) throws -> LibraryDatabase {
        try LibraryDatabase(url: LibraryDatabase.url(in: folder), access: .readWrite)
    }

    /// The current dispatch queue's label: where a seam was called.
    static var queueLabel: String { String(cString: __dispatch_queue_get_label(nil)) }
}

/// An in-memory recordings folder behind the `LibraryFolder` seam.
final class FakeLibraryFolder: LibraryFolder, @unchecked Sendable {
    static let root = URL(fileURLWithPath: "/lib", isDirectory: true)

    /// The recordings folder this fake holds.
    let base: URL
    private let lock = NSLock()
    private var files: [String: (data: Data, stamp: SourceStamp)] = [:]
    private var emptyFolders: Set<String>
    private var unlistable: Set<String> = []
    private var clock: Int64 = 1_000_000
    private var listedFolders: [String] = []
    private var readFiles: [String] = []
    private var labels: Set<String> = []
    private var mainThreadCalls = 0
    /// Called with the path before a file's contents are returned, outside the lock: change the file, close the gate.
    var beforeContents: (@Sendable (String) -> Void)?
    /// Called with the folder's path before it is listed, outside the lock.
    var beforeNames: (@Sendable (String) -> Void)?
    private var volumeName: String? = "disk-A"
    /// The volume the folder is on, as the seam reports it; nil for a volume that has no identity.
    var volume: String? {
        get { lock.withLock { volumeName } }
        set { lock.withLock { volumeName = newValue } }
    }

    init(root: URL = FakeLibraryFolder.root) {
        base = root
        emptyFolders = [root.path]
    }

    // MARK: Arranging

    func put(_ relative: String, _ data: Data) {
        lock.withLock {
            clock += 1_000
            files[base.appendingPathComponent(relative).path] = (data, SourceStamp(size: Int64(data.count), modifiedNanoseconds: clock))
        }
    }

    func put(_ relative: String, text: String) { put(relative, Data(text.utf8)) }

    /// Says `relative` is `size` bytes long (its contents unchanged): a file too large to read, without the bytes.
    func claimSize(_ relative: String, _ size: Int64) {
        lock.withLock {
            let path = base.appendingPathComponent(relative).path
            if let file = files[path] {
                files[path] = (file.data, SourceStamp(size: size, modifiedNanoseconds: file.stamp.modifiedNanoseconds))
            }
        }
    }

    func put(_ relative: String, transcript lines: [LabeledSegment], recordedAt: Date? = nil) throws {
        put(relative, try LibraryFixture.data(LibraryFixture.transcript(lines, recordedAt: recordedAt)))
    }

    func remove(_ relative: String) {
        lock.withLock { _ = files.removeValue(forKey: base.appendingPathComponent(relative).path) }
    }

    /// Moves a file, keeping its bytes and its stamp (a rename changes neither).
    func rename(_ from: String, to: String) {
        lock.withLock {
            let old = base.appendingPathComponent(from).path
            files[base.appendingPathComponent(to).path] = files.removeValue(forKey: old)
        }
    }

    func addFolder(_ relative: String) { lock.withLock { _ = emptyFolders.insert(base.appendingPathComponent(relative).path) } }

    /// `relative` (`""` is the root) can no longer be listed, or can again.
    func setListable(_ relative: String, _ listable: Bool) {
        let path = relative.isEmpty ? base.path : base.appendingPathComponent(relative).path
        lock.withLock { if listable { unlistable.remove(path) } else { unlistable.insert(path) } }
    }

    // MARK: Observing

    var listed: [String] { lock.withLock { listedFolders } }
    var read: [String] { lock.withLock { readFiles.map { String($0.dropFirst(base.path.count + 1)) } } }
    var queueLabels: Set<String> { lock.withLock { labels } }
    var callsOnMain: Int { lock.withLock { mainThreadCalls } }
    func forget() { lock.withLock { listedFolders = []; readFiles = [] } }

    private func note() {
        labels.insert(LibraryFixture.queueLabel)
        if Thread.isMainThread { mainThreadCalls += 1 }
    }

    // MARK: LibraryFolder

    func names(in folder: URL) -> [String]? {
        beforeNames?(folder.path)
        return lock.withLock {
            note()
            let path = folder.path
            listedFolders.append(path)
            guard !unlistable.contains(path) else { return nil }
            let prefix = path + "/"
            let children = Set((Array(files.keys) + Array(emptyFolders)).filter { $0.hasPrefix(prefix) }
                .map { String($0.dropFirst(prefix.count).prefix { $0 != "/" }) })
            guard !children.isEmpty || emptyFolders.contains(path) else { return nil }
            return children.sorted()
        }
    }

    func volumeIdentity(of folder: URL) -> String? { lock.withLock { note(); return volumeName } }

    func stamp(of file: URL) -> SourceStamp? {
        lock.withLock { note(); return files[file.path]?.stamp }
    }

    func contents(of file: URL) -> Data? {
        beforeContents?(file.path)
        return lock.withLock {
            note()
            readFiles.append(file.path)
            return files[file.path]?.data
        }
    }

    /// A file, or a folder (one that holds something, or was added empty) — as `FileManager.fileExists` answers.
    func fileExists(_ path: String) -> Bool {
        lock.withLock { files[path] != nil || emptyFolders.contains(path) || files.keys.contains { $0.hasPrefix(path + "/") } }
    }
}

/// The gate the indexer and the coordinator ask before scanning or writing: open while Parley is idle.
final class FakeGate: LibraryIndexGating, @unchecked Sendable {
    private let lock = NSLock()
    private var open: Bool
    init(open: Bool = true) { self.open = open }
    var mayIndex: Bool { lock.withLock { open } }
    func set(_ open: Bool) { lock.withLock { self.open = open } }
}
