import Foundation

/// One read an agent made through the MCP server (#152): who, when, by which tool, what kind of content and of which
/// meetings. Never the query, never any text: the log says that a meeting was read, not what it says.
public struct AgentAccessEntry: Equatable, Sendable {
    /// What the read returned.
    public enum Kind: String, Equatable, Sendable, CaseIterable {
        /// Names, dates, people, counts: a listing, not what was said. Logged, never stamped into a transcript.
        case metadata
        /// Search hits or a summary excerpt: some lines of what was said.
        case excerpt
        case summary
        case transcript
        /// Images of a meeting's screenshots (#209): content, re-encoded as JPEG, never with a title, a path or metadata.
        case screenshot

        /// Whether the read returned what was said. `fsync`ed before it is returned; the app stamps these into
        /// `metadata.disclosure` (`AgentAccessStamp`).
        public var isContent: Bool { self != .metadata }
    }

    /// The client as it reported itself (self-reported, so only ever a label): trimmed to 64 printable characters, nil
    /// when it said nothing printable.
    public struct Client: Equatable, Sendable {
        public static let maxLength = 64

        public let name: String?
        public let version: String?

        public init(reportedName: String?, reportedVersion: String?) {
            name = Self.printable(reportedName)
            version = Self.printable(reportedVersion)
        }

        /// Control and format characters dropped (no newline, no escape sequence, no zero-width character), white space
        /// trimmed, at most `maxLength` characters; nil when nothing is left.
        static func printable(_ raw: String?) -> String? {
            guard let raw else { return nil }
            var kept = String.UnicodeScalarView()
            for scalar in raw.unicodeScalars {
                switch scalar.properties.generalCategory {
                case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator: continue
                default: kept.append(scalar)
                }
            }
            let trimmed = String(kept).trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(maxLength))
        }
    }

    public let at: Date
    public let client: Client
    /// The protocol revision the read was made under.
    public let protocolVersion: String
    public let tool: String
    public let kind: Kind
    /// The meetings whose content or listing was returned.
    public let meetings: [MeetingKey]
    /// Transcript lines returned (hits and their neighbours, or a page).
    public let lines: Int
    /// Search hits returned; a search that found nothing is a 0 here (the zero-result count, never the query).
    public let hits: Int
    /// Screenshot images returned (#209): the count, never their numbers. Written only on a `screenshot` read.
    public let images: Int

    public init(at: Date, client: Client, protocolVersion: String, tool: String, kind: Kind, meetings: [MeetingKey],
                lines: Int, hits: Int, images: Int = 0) {
        self.at = at
        self.client = client
        self.protocolVersion = protocolVersion
        self.tool = tool
        self.kind = kind
        self.meetings = meetings
        self.lines = lines
        self.hits = hits
        self.images = images
    }

    /// The log line's object: `at`, `client {name, version}`, `protocol`, `tool`, `kind`, `meetings`, `lines`, `hits`.
    var jsonObject: [String: Any] {
        var client: [String: Any] = [:]
        if let name = self.client.name { client["name"] = name }
        if let version = self.client.version { client["version"] = version }
        var object: [String: Any] = ["at": MCPDates.string(at), "client": client, "protocol": protocolVersion, "tool": tool,
                                     "kind": kind.rawValue, "meetings": meetings.map(\.rawValue), "lines": lines, "hits": hits]
        if kind == .screenshot { object["images"] = images }
        return object
    }
}

/// Where the MCP server records each read before returning it (#152). If the line cannot be written, the server returns
/// nothing: `append` throws, and the read did not happen.
public protocol AgentAccessLogging: Sendable {
    func append(_ entry: AgentAccessEntry) throws
}

/// `<Application Support>/Parley/agent-access.jsonl`: the complete record of agent reads, one JSON object per line. Not
/// part of the rebuildable index, never rotated or cleared by the server. Mode 0600, opened `O_APPEND` (lines from two
/// servers never interleave inside a line: each is one `write`), never through a symbolic link, and `fsync`ed for a
/// content read before the content is returned. The server never creates the folder: Application Support/Parley exists
/// once Parley has run, and without it the read fails closed.
public struct AgentAccessLog: AgentAccessLogging {
    public static let fileName = "agent-access.jsonl"

    public struct WriteFailed: Error, Equatable {
        public let step: String
        public let errno: Int32
    }

    /// The file-system calls the log makes, so a short write and a failed sync can be tested.
    public struct IO: Sendable {
        /// `write(2)`: may write less than asked.
        public var write: @Sendable (Int32, UnsafeRawPointer?, Int) -> Int
        /// To the disk itself: `fcntl(F_FULLFSYNC)`, as `ChunkSession` does (a plain `fsync` stops at the drive's cache).
        public var fullSync: @Sendable (Int32) -> Int32
        /// `fsync(2)`, where the volume refuses `F_FULLFSYNC` (some network and FAT volumes).
        public var sync: @Sendable (Int32) -> Int32

        public init(write: @escaping @Sendable (Int32, UnsafeRawPointer?, Int) -> Int, fullSync: @escaping @Sendable (Int32) -> Int32,
                    sync: @escaping @Sendable (Int32) -> Int32) {
            self.write = write
            self.fullSync = fullSync
            self.sync = sync
        }

        public static let system = IO(write: { Darwin.write($0, $1, $2) }, fullSync: { fcntl($0, F_FULLFSYNC) },
                                      sync: { fsync($0) })
    }

    public let file: URL
    let io: IO

    public init(file: URL, io: IO = .system) {
        self.file = file
        self.io = io
    }

    /// The log in Parley's data folder.
    public static func file(in dataDirectory: URL) -> URL {
        dataDirectory.appendingPathComponent(fileName, isDirectory: false)
    }

    public func append(_ entry: AgentAccessEntry) throws {
        guard JSONSerialization.isValidJSONObject(entry.jsonObject),
              var line = try? JSONSerialization.data(withJSONObject: entry.jsonObject, options: [.sortedKeys, .withoutEscapingSlashes])
        else { throw WriteFailed(step: "encode", errno: 0) }
        line.append(0x0A)

        // Read and write: the last byte is read to close a torn line (`pread` ignores O_APPEND's offset).
        let fd = open(file.path, O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw WriteFailed(step: "open", errno: errno) }
        defer { close(fd) }
        // One writer at a time from the size check to the last byte (two agents each run a server): a line written in
        // pieces is never interleaved with another, and the torn-line check reads the end this line goes after. The
        // lock is released by the close.
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { throw WriteFailed(step: "lock", errno: errno) }
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw WriteFailed(step: "stat", errno: errno) }
        if info.st_mode & 0o777 != 0o600, fchmod(fd, 0o600) != 0 { throw WriteFailed(step: "chmod", errno: errno) }

        // A line a crash or a full disk left without its newline is closed first, so this one is never glued to it.
        if info.st_size > 0 {
            var last: UInt8 = 0
            guard pread(fd, &last, 1, off_t(info.st_size) - 1) == 1 else { throw WriteFailed(step: "read", errno: errno) }
            if last != 0x0A { line.insert(0x0A, at: line.startIndex) }
        }

        // All of it: a short write is continued (with O_APPEND each piece lands at the end), a write that makes no
        // progress is a failure, never a spin.
        try line.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = io.write(fd, buffer.baseAddress.map { $0 + offset }, buffer.count - offset)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { throw WriteFailed(step: "write", errno: written < 0 ? errno : 0) }
                offset += written
            }
        }
        if entry.kind.isContent, io.fullSync(fd) != 0, io.sync(fd) != 0 {
            throw WriteFailed(step: "sync", errno: errno)
        }
    }
}

/// The one date format of the MCP wire and the access log: ISO 8601 in UTC, to the second.
enum MCPDates {
    static func string(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }
}
