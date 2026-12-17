import Foundation

/// A meeting's id everywhere the library is read (#152) — the index, the Meetings window and the MCP server:
/// `<yyyy-MM-dd>/<HHMMSS[-name]>`, its day folder and its session id (`SessionRenamer.sessionId`). It names a recording's
/// transcript, `<root>/<day>/<sessionId>.json`, by the one rule `PastRecordings.transcripts(in:)` uses for "what is a
/// transcript": never a session file, a sidecar or a hidden file.
///
/// An id can come from an agent: `init?(rawValue:)` accepts nothing that could name another file or folder (no `/`
/// inside the session id, no `..`, a real day-folder name).
public struct MeetingKey: Hashable, Comparable, Sendable, Codable, CustomStringConvertible {
    /// The day folder's name, `yyyy-MM-dd`.
    public let day: String
    /// The transcript's file name without `.json`: `HHMMSS` or `HHMMSS-<name>`.
    public let sessionId: String

    /// nil unless `day` is a day folder's name and `sessionId` a recording's session id. The id must read back as itself
    /// from a file name: that refuses a `/` (only the last path component would read back) and a hidden name (an id
    /// starts with six digits).
    public init?(day: String, sessionId: String) {
        // No line break or control character: an id is quoted on a line of its own (a search body's `# <id>`), and a
        // name with a newline would forge lines there.
        guard StorageManager.isDayFolderName(day),
              !sessionId.contains(where: \.isNewline),
              !sessionId.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
              SessionRenamer.sessionId(ofTranscript: URL(fileURLWithPath: sessionId + ".json", isDirectory: false)) == sessionId,
              !PastRecordings.isSidecar(sessionId)
        else { return nil }
        self.day = day
        self.sessionId = sessionId
    }

    /// From `<day>/<sessionId>`; nil for anything else.
    public init?(rawValue: String) {
        let parts = rawValue.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        self.init(day: String(parts[0]), sessionId: String(parts[1]))
    }

    /// The key of a recording's transcript, from its path alone (no file access); nil when it is not one.
    public init?(transcript: URL) {
        let file = transcript.lastPathComponent
        guard file.hasSuffix(".json") else { return nil }
        self.init(day: transcript.deletingLastPathComponent().lastPathComponent, sessionId: String(file.dropLast(".json".count)))
    }

    /// `<day>/<sessionId>`: the id as it is stored and shown.
    public var rawValue: String { "\(day)/\(sessionId)" }
    public var description: String { rawValue }

    /// When the recording started, `HHMMSS` (`PastRecording.time`).
    public var time: String { String(sessionId.prefix(SessionRenamer.timestampLength)) }
    /// The name part (`SessionRenamer.sessionName`): `""` for a recording started without one.
    public var name: String { String(sessionId.dropFirst(SessionRenamer.timestampLength).dropFirst()) }
    /// `<day>/<HHMMSS>`: the part a rename never changes (`SessionRenamer` keeps the timestamp).
    public var stamp: String { "\(day)/\(time)" }

    /// The transcript under the recordings folder `root`.
    public func transcript(in root: URL) -> URL {
        root.appendingPathComponent(day, isDirectory: true).appendingPathComponent(sessionId + ".json", isDirectory: false)
    }

    /// Its summary under `root` (`MeetingSummarizer` writes `<sessionId>-summary.md` beside the transcript).
    public func summary(in root: URL) -> URL {
        root.appendingPathComponent(day, isDirectory: true).appendingPathComponent(sessionId + "-summary.md", isDirectory: false)
    }

    /// Oldest first: by day, then start time, then name.
    public static func < (a: MeetingKey, b: MeetingKey) -> Bool {
        (a.day, a.time, a.name) < (b.day, b.time, b.name)
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let key = MeetingKey(rawValue: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not a meeting id"))
        }
        self = key
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// Which of `keys` an asked-for key names: the same key; else — the meeting was renamed since the asker saw its id —
    /// the one with the same day and start time (`stamp`), reported with the key it was asked as; two or more such is
    /// ambiguous (listed oldest first), never a guess.
    public static func resolve(_ requested: MeetingKey, among keys: some Sequence<MeetingKey>) -> MeetingLookup<MeetingKey> {
        var candidates: [MeetingKey] = []
        for key in keys {
            if key == requested { return .found(key, renamedFrom: nil) }
            if key.stamp == requested.stamp { candidates.append(key) }
        }
        switch candidates.count {
        case 0: return .notFound(requested)
        case 1: return .found(candidates[0], renamedFrom: requested)
        default: return .ambiguous(candidates.sorted())
        }
    }
}

/// The answer to a lookup by `MeetingKey` (`MeetingKey.resolve`): found — maybe under the new id of a renamed meeting —,
/// not found, or ambiguous. Not found is a normal answer, not an error: the MCP server says it beside the index's state,
/// so "not read yet" is never "no such meeting".
public enum MeetingLookup<Value> {
    /// `renamedFrom`: the key that was asked for, when the meeting is now under another (it was renamed).
    case found(Value, renamedFrom: MeetingKey?)
    case notFound(MeetingKey)
    /// Every meeting the asked-for key could mean.
    case ambiguous([MeetingKey])

    /// The found value; nil otherwise.
    public var value: Value? {
        if case .found(let value, _) = self { return value }
        return nil
    }

    /// The same lookup with the found value transformed.
    public func map<T>(_ transform: (Value) throws -> T) rethrows -> MeetingLookup<T> {
        switch self {
        case .found(let value, let from): return .found(try transform(value), renamedFrom: from)
        case .notFound(let key): return .notFound(key)
        case .ambiguous(let keys): return .ambiguous(keys)
        }
    }
}

extension MeetingLookup: Equatable where Value: Equatable {}
extension MeetingLookup: Sendable where Value: Sendable {}
