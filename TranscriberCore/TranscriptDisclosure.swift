import Foundation

/// The one writer of a transcript's `metadata.disclosure` once the transcript exists (#138, #152): the block that says
/// whether its contents left this Mac — through the summary endpoint, or because an AI agent read them over MCP.
///
/// Two things add to that block, the summary (`MeetingSummarizer`) and the agent-access stamp (`AgentAccessStamp`), and
/// both go through `add`:
/// - **Under the transcript's lock** (`TranscriptWrites.exclusive`): a rename, a re-detect, the storage limit's mark and
///   the other stamp each read the file, change it and replace it; two interleaved, the later replace drops the earlier
///   one.
/// - **Additions only.** `merged` can turn a `false` into `true`, lengthen a list and move `first_at` earlier. It has no
///   way to state "not transmitted", remove a host or a client, or drop a key it does not know: a stamp once written is
///   never removed or weakened, whichever of the two writes next.
public enum TranscriptDisclosure {

    /// What agents read of one transcript: the `agent_access` block.
    public struct AgentReads: Equatable, Sendable {
        /// The earliest content read.
        public var firstAt: Date
        /// The clients as they reported themselves, in order of first read, once each.
        public var clients: [String]
        /// What they were given (`AgentAccessEntry.Kind` raw values: excerpt, summary, transcript), once each.
        public var kinds: [String]

        public init(firstAt: Date, clients: [String], kinds: [String]) {
            self.firstAt = firstAt
            self.clients = clients
            self.kinds = kinds
        }
    }

    /// Facts to add to a transcript's disclosure.
    public struct Addition: Equatable, Sendable {
        public var summary: SummaryDisclosure?
        public var agent: AgentReads?

        public init(summary: SummaryDisclosure? = nil, agent: AgentReads? = nil) {
            self.summary = summary
            self.agent = agent
        }
    }

    public enum Outcome: Equatable, Sendable {
        /// The block changed and the transcript was replaced.
        case written
        /// The block already said all of it: the file was not touched.
        case unchanged
        /// The file's JSON is not an object: nothing to stamp.
        case notATranscript
    }

    /// The file calls a stamp makes, so a failing write can be tested.
    public struct IO: Sendable {
        public var read: @Sendable (URL) throws -> Data
        public var replace: @Sendable (URL, Data) throws -> Void

        public init(read: @escaping @Sendable (URL) throws -> Data, replace: @escaping @Sendable (URL, Data) throws -> Void) {
            self.read = read
            self.replace = replace
        }

        /// The disk: a durable, atomic replace (`DurableFile`), as every other transcript rewrite.
        public static let disk = IO(read: { try Data(contentsOf: URL(fileURLWithPath: $0.path, isDirectory: false)) },
                                    replace: { try DurableFile.replace($0, with: $1) })
    }

    /// How an agent is named among `transcript_transmitted_to`'s hosts: Parley cannot see where the agent sends what it
    /// reads, so a content read counts as transmitted, to that client.
    public static func transmittedLabel(agent client: String) -> String { "agent (\(client))" }

    /// `screenshots_transmitted`: an agent was given images of this meeting's screenshots (#209).
    public static let screenshotsTransmittedKey = "screenshots_transmitted"
    static let screenshotKind = AgentAccessEntry.Kind.screenshot.rawValue

    /// Adds `addition` to the disclosure of the transcript at `transcript`, under its lock. Throws when the file cannot be
    /// read, is not JSON, or cannot be replaced: the caller then knows the record does not say it.
    @discardableResult
    public static func add(_ addition: Addition, to transcript: URL, io: IO = .disk) throws -> Outcome {
        try TranscriptWrites.exclusive(transcript) {
            let data = try io.read(transcript)
            guard var json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .notATranscript }
            var metadata = (json["metadata"] as? [String: Any]) ?? [:]
            let previous = metadata["disclosure"] as? [String: Any]
            let next = merged(previous, adding: addition)
            if let previous, NSDictionary(dictionary: previous).isEqual(to: next) { return .unchanged }
            metadata["disclosure"] = next
            json["metadata"] = metadata
            let out = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
            try io.replace(transcript, out)   // durable: round 4 item 6
            return .written
        }
    }

    /// `previous` with `addition` joined in. Every key `previous` holds is kept; see the type's rules.
    static func merged(_ previous: [String: Any]?, adding addition: Addition) -> [String: Any] {
        var block = previous ?? [:]
        let wasTransmitted = previous?["transcript_transmitted"] as? Bool == true
        let wasGenerated = previous?["summary_generated"] as? Bool == true
        let previousEndpoint = previous?["summary_endpoint"] as? String
        // A disclosure written before the host list existed: its endpoint is where it was sent.
        var hosts = strings(previous?["transcript_transmitted_to"])
            ?? (wasTransmitted ? [previousEndpoint].compactMap { $0 } : [])
        var transmitted = wasTransmitted

        if let summary = addition.summary {
            block["summary_generated"] = summary.summaryGenerated || wasGenerated
            // The endpoint that GENERATED the summary on disk: changed only by a generation (R2b item 6). Where the
            // transcript was sent is the host list's fact, and that only grows.
            let endpoint = summary.summaryGenerated ? summary.summaryEndpoint : (wasGenerated ? previousEndpoint : nil)
            if let endpoint { block["summary_endpoint"] = endpoint } else { block["summary_endpoint"] = nil }
            for host in summary.transcriptTransmittedTo where !hosts.contains(host) { hosts.append(host) }
            transmitted = transmitted || summary.transcriptTransmitted
        }

        if let agent = addition.agent {
            var access = (previous?["agent_access"] as? [String: Any]) ?? [:]
            var clients = strings(access["clients"]) ?? []
            for client in agent.clients where !clients.contains(client) { clients.append(client) }
            var kinds = strings(access["kinds"]) ?? []
            for kind in agent.kinds where !kinds.contains(kind) { kinds.append(kind) }
            // Earlier only: a first read is never moved later.
            let recorded = (access["first_at"] as? String).flatMap(AgentAccessDates.date)
            access["first_at"] = AgentAccessDates.string(recorded.map { min($0, agent.firstAt) } ?? agent.firstAt)
            access["clients"] = clients
            access["kinds"] = kinds
            block["agent_access"] = access
            // Screenshots left with an agent's read (#209): only ever goes from absent to true.
            if kinds.contains(screenshotKind) { block[screenshotsTransmittedKey] = true }
            for client in clients where !hosts.contains(transmittedLabel(agent: client)) {
                hosts.append(transmittedLabel(agent: client))
            }
            transmitted = true
        }

        block["transcript_transmitted"] = transmitted || !hosts.isEmpty
        block["transcript_transmitted_to"] = hosts
        return block
    }

    // MARK: - A writer that read the transcript earlier than it writes it

    /// For a writer that read the transcript before long work (a re-detect diarizes for minutes) and writes it now, under
    /// the lock: `metadata`'s disclosure becomes everything it held and everything the file's holds NOW — a summary or an
    /// agent's read stamped meanwhile is kept. `diskMetadata` is the `metadata` of the file as read under the lock.
    /// Neither holds a block: `metadata` is left as it is.
    static func carry(onDisk diskMetadata: [String: Any]?, into metadata: inout [String: Any]) {
        guard let joined = union(diskMetadata?["disclosure"] as? [String: Any], metadata["disclosure"] as? [String: Any]) else { return }
        metadata["disclosure"] = joined
    }

    /// Two versions of one transcript's block, joined: everything either says, by `merged`'s rules (`true` wins, hosts,
    /// clients and kinds are unions, the first read is the earlier, every key of either is kept). Where both hold a
    /// value this build does not join, `newer`'s is kept. nil when there is neither.
    static func union(_ newer: [String: Any]?, _ older: [String: Any]?) -> [String: Any]? {
        guard let newer else { return older }
        guard let older else { return newer }
        var block = newer
        for (key, value) in older where block[key] == nil { block[key] = value }

        let newerGenerated = newer["summary_generated"] as? Bool == true, olderGenerated = older["summary_generated"] as? Bool == true
        if newer["summary_generated"] != nil || older["summary_generated"] != nil {
            block["summary_generated"] = newerGenerated || olderGenerated
        }

        var hosts = transmittedHosts(newer)
        for host in transmittedHosts(older) where !hosts.contains(host) { hosts.append(host) }

        let newerAccess = newer["agent_access"] as? [String: Any], olderAccess = older["agent_access"] as? [String: Any]
        if newerAccess != nil || olderAccess != nil {
            var access = newerAccess ?? [:]
            for (key, value) in olderAccess ?? [:] where access[key] == nil { access[key] = value }
            for list in ["clients", "kinds"] {
                var all = strings(newerAccess?[list]) ?? []
                for item in strings(olderAccess?[list]) ?? [] where !all.contains(item) { all.append(item) }
                access[list] = all
            }
            let firsts = [newerAccess, olderAccess].compactMap { ($0?["first_at"] as? String).flatMap(AgentAccessDates.date) }
            if let first = firsts.min() { access["first_at"] = AgentAccessDates.string(first) }
            block["agent_access"] = access
        }

        if newer[screenshotsTransmittedKey] as? Bool == true || older[screenshotsTransmittedKey] as? Bool == true {
            block[screenshotsTransmittedKey] = true
        }
        let transmitted = newer["transcript_transmitted"] as? Bool == true || older["transcript_transmitted"] as? Bool == true
        block["transcript_transmitted"] = transmitted || !hosts.isEmpty
        block["transcript_transmitted_to"] = hosts
        return block
    }

    /// Where a block says the transcript went. A disclosure written before the host list existed: its endpoint.
    private static func transmittedHosts(_ block: [String: Any]) -> [String] {
        strings(block["transcript_transmitted_to"])
            ?? (block["transcript_transmitted"] as? Bool == true ? [block["summary_endpoint"] as? String].compactMap { $0 } : [])
    }

    /// The strings of a JSON array; nil when `raw` is not an array (another element type is skipped, never the list).
    private static func strings(_ raw: Any?) -> [String]? {
        (raw as? [Any])?.compactMap { $0 as? String }
    }
}

/// The agent-access dates as text: ISO 8601 in UTC to the second, the access log's own format.
enum AgentAccessDates {
    static func string(_ date: Date) -> String { MCPDates.string(date) }

    static func date(_ text: String) -> Date? { MeetingSummarizer.parseISODate(text) }
}
