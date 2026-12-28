import Foundation

/// The index's state and what of the recordings folder it does not hold, by cause, from ONE snapshot of the index
/// (#152): what the MCP server tells an agent with every answer. `LibraryStatus.unreadRecordings` is one number for all
/// of it; an agent needs to know which part is worth waiting for.
public struct LibraryCoverage: Equatable, Sendable {
    public let status: LibraryStatus
    /// Recordings on disk a later pass will read.
    public let toRead: Int
    /// Transcripts in the folder the index could not read (not JSON, not a transcript, a read error): not searchable
    /// until the file changes.
    public let unreadable: Int
    /// `.json` files in day folders not named like a recording: never read as a meeting.
    public let skipped: Int
    /// Meetings in the index only up to its line limit (`LibraryFailure.Reason.partlyRead`).
    public let partlyRead: Int

    public init(status: LibraryStatus, toRead: Int, unreadable: Int, skipped: Int, partlyRead: Int) {
        self.status = status
        self.toRead = toRead
        self.unreadable = unreadable
        self.skipped = skipped
        self.partlyRead = partlyRead
    }

    /// Files that will not become searchable by waiting.
    public var notSearchable: Int { unreadable + skipped }
    /// Nothing in the folder is missing from the index, whole.
    public var isComplete: Bool { toRead == 0 && notSearchable == 0 && partlyRead == 0 }
}

/// The library as the MCP server reads it: `MeetingLibraryReading`, and its coverage in one read.
public protocol AgentLibraryReading: MeetingLibraryReading {
    func coverage() async throws -> LibraryCoverage
    /// The recordings folder the index was built from: where `get_screenshots` builds an image's path (#209). nil when
    /// the index does not say.
    func libraryRoot() async throws -> URL?
}

extension AgentLibraryReading {
    public func libraryRoot() async throws -> URL? { nil }
}

extension LibraryReader: AgentLibraryReading {
    public func coverage() async throws -> LibraryCoverage { try await read { try $0.coverage() } }
    public func libraryRoot() async throws -> URL? {
        try await read { try $0.indexedRoot() }.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
}

extension LibraryDatabase {
    /// The status and its gaps over one snapshot, so the counts cannot disagree with each other. Attributed per day
    /// folder: there, `missing` recordings are on disk with no row, and a failure row accounts for one of them only while
    /// one is missing THERE — a row left from a file that is gone (or of a folder no longer listed) never makes a
    /// recording another folder still has to read look read.
    func coverage() throws -> LibraryCoverage {
        try reading {
            let status = try self.status()
            let folders = try query("""
                SELECT coalesce(sum(min(missing, unreadable)), 0), coalesce(sum(missing - min(missing, unreadable)), 0)
                FROM (SELECT max(0, f.on_disk - (SELECT count(*) FROM meetings m WHERE m.day = f.day)) AS missing,
                             (SELECT count(*) FROM failures x WHERE x.day = f.day AND x.reason != ?
                                 AND NOT EXISTS (SELECT 1 FROM meetings m WHERE m.key = x.key)) AS unreadable
                      FROM folders f)
                """, [.text(LibraryFailure.Reason.partlyRead.rawValue)]) { (Int($0.int(0)), Int($0.int(1))) }.first ?? (0, 0)
            let partly = try query("""
                SELECT count(*) FROM failures x WHERE x.reason = ? AND EXISTS (SELECT 1 FROM meetings m WHERE m.key = x.key)
                """, [.text(LibraryFailure.Reason.partlyRead.rawValue)]) { Int($0.int(0)) }.first ?? 0
            return LibraryCoverage(status: status, toRead: folders.1, unreadable: folders.0, skipped: try skipped().count, partlyRead: partly)
        }
    }
}
