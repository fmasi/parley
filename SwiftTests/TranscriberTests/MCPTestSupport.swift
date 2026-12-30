import Foundation
@testable import TranscriberCore

/// Test doubles for the MCP server (#152): an in-memory library, a gate and an access log. Synthetic meetings only.

/// A library held in memory, which records what it was asked. Lookups follow `MeetingKey.resolve`, as the index does.
final class FakeMeetingLibrary: AgentLibraryReading, @unchecked Sendable {
    private let lock = NSLock()

    var statusValue = LibraryStatus(state: .current, meetings: 2, onDisk: 2,
                                    newestMeetingAt: Date(timeIntervalSince1970: 1_796_000_000),
                                    checkedAt: Date(timeIntervalSince1970: 1_796_100_000),
                                    unreadRecordings: 0, searchAvailable: true)
    var details: [MeetingKey: MeetingDetail] = [:]
    var lineStore: [MeetingKey: [MeetingRecord.Line]] = [:]
    var summaries: [MeetingKey: String] = [:]
    var searchResults: [MeetingSearchResult] = []
    var searchError: Error?
    var peopleList: [PersonListing] = []
    /// What the index could not read, and the files it skipped: both are counted in `statusValue.unreadRecordings`.
    var failureList: [LibraryFailure] = []
    var skippedList: [LibrarySkippedFile] = []
    var coverageError: Error?
    /// The recordings folder `get_screenshots` builds image paths from (#209).
    var root: URL?

    private var _calls: [String] = []
    private var _lastList: MeetingListRequest?
    private var _lastSearch: MeetingSearchRequest?
    private var _lastLines: MeetingLinesRequest?

    var calls: [String] { lock.withLock { _calls } }
    var lastList: MeetingListRequest? { lock.withLock { _lastList } }
    var lastSearch: MeetingSearchRequest? { lock.withLock { _lastSearch } }
    var lastLines: MeetingLinesRequest? { lock.withLock { _lastLines } }

    private func note(_ call: String) { lock.withLock { _calls.append(call) } }

    func status() async throws -> LibraryStatus { note("status"); return statusValue }

    func list(_ request: MeetingListRequest) async throws -> MeetingListPage {
        note("list")
        lock.withLock { _lastList = request }
        let all = details.values.map(\.listing).sorted { $0.key > $1.key }
        let page = Array(all.dropFirst(request.offset).prefix(request.limit))
        return MeetingListPage(meetings: page, total: all.count)
    }

    func search(_ request: MeetingSearchRequest) async throws -> [MeetingSearchResult] {
        note("search")
        lock.withLock { _lastSearch = request }
        if let searchError { throw searchError }
        return searchResults
    }

    func meeting(_ key: MeetingKey) async throws -> MeetingLookup<MeetingDetail> {
        note("meeting")
        return MeetingKey.resolve(key, among: details.keys).map { details[$0]! }
    }

    func lines(_ request: MeetingLinesRequest) async throws -> MeetingLookup<MeetingLinesPage> {
        note("lines")
        lock.withLock { _lastLines = request }
        return MeetingKey.resolve(request.key, among: details.keys).map { key in
            let all = lineStore[key] ?? []
            let wanted = all.filter { line in
                line.ordinal >= request.fromLine
                    && (request.startSeconds.map { line.end > $0 } ?? true)
                    && (request.endSeconds.map { line.start < $0 } ?? true)
            }
            let page = Array(wanted.prefix(request.maxLines))
            let next = wanted.count > page.count ? wanted[page.count].ordinal : nil
            var result = MeetingLinesPage(key: key, totalLines: all.count, lines: page, nextFromLine: next,
                                          hiddenLines: details[key]!.hiddenLines, source: details[key]!.source)
            result.screenshots = details[key]!.screenshots
            result.marks = details[key]!.marks
            return result
        }
    }

    func summary(of key: MeetingKey) async throws -> MeetingLookup<MeetingSummaryText> {
        note("summary")
        return MeetingKey.resolve(key, among: details.keys).map { key in
            let markdown = summaries[key]
            return MeetingSummaryText(key: key, hasSummary: markdown != nil,
                                      source: markdown == nil ? nil : SourceStamp(size: 10, modifiedNanoseconds: 1_796_000_500_000_000_000),
                                      markdown: markdown)
        }
    }

    func people(limit: Int) async throws -> [PersonListing] { note("people"); return Array(peopleList.prefix(limit)) }

    func failures() async throws -> [LibraryFailure] { note("failures"); return failureList }

    func libraryRoot() async throws -> URL? { note("root"); return root }

    /// One snapshot: the status, and what it counts as unread by cause.
    func coverage() async throws -> LibraryCoverage {
        note("coverage")
        if let coverageError { throw coverageError }
        let partly = failureList.filter { $0.reason == .partlyRead }.count
        let unreadable = failureList.count - partly
        return LibraryCoverage(status: statusValue, toRead: max(0, statusValue.unreadRecordings - unreadable - skippedList.count),
                               unreadable: unreadable, skipped: skippedList.count, partlyRead: partly)
    }
}

/// A gate set by the test.
final class FixedGate: AgentAccessReading, @unchecked Sendable {
    var value: AgentAccessMode
    init(_ value: AgentAccessMode) { self.value = value }
    func mode() -> AgentAccessMode { value }
}

/// An access log in memory; it can be told to fail, and records the order of events against `events`.
final class MemoryAccessLog: AgentAccessLogging, @unchecked Sendable {
    private let lock = NSLock()
    private var _entries: [AgentAccessEntry] = []
    var fails = false
    /// Called at every append, before it lands (a test's ordering probe).
    var onAppend: (() -> Void)?
    var entries: [AgentAccessEntry] { lock.withLock { _entries } }

    struct WriteFailed: Error {}

    func append(_ entry: AgentAccessEntry) throws {
        onAppend?()
        if fails { throw WriteFailed() }
        lock.withLock { _entries.append(entry) }
    }
}

enum MCPFixtures {
    static let budgetKey = MeetingKey(rawValue: "2026-12-01/140000-budget")!
    static let standupKey = MeetingKey(rawValue: "2026-12-02/093000")!
    static let start = Date(timeIntervalSince1970: 1_796_133_600)   // 2026-12-01T14:00:00Z

    static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    static let budgetLines: [MeetingRecord.Line] = [
        .init(ordinal: 0, start: 0, end: 4, speaker: "Ana", source: "remote", text: "the budget is approved"),
        .init(ordinal: 2, start: 7, end: 9, speaker: "Marc", source: "local", text: "good news for the rollout"),
        .init(ordinal: 3, start: 754.4, end: 758, speaker: "Ana", source: "remote", text: "we ship in March"),
    ]

    static func person(_ label: String, source: String = "remote") -> MeetingRecord.Person {
        MeetingRecord.Person(label: label, isNamed: true, source: source, seconds: 10)
    }

    static func library() -> FakeMeetingLibrary {
        let library = FakeMeetingLibrary()
        let budget = MeetingListing(key: budgetKey, title: "Budget review", startedAt: start, durationSeconds: 758,
                                    people: [person("Ana"), person("Marc", source: "local")], hasSummary: true, lineCount: 3)
        let standup = MeetingListing(key: standupKey, title: MeetingRecord.unnamedTitle,
                                     startedAt: start.addingTimeInterval(70_200), durationSeconds: 60,
                                     people: [], hasSummary: false, lineCount: 0)
        library.details[budgetKey] = MeetingDetail(
            listing: budget, language: "en", hiddenLines: 1, quality: "1 capture anomaly recorded; audio may be affected",
            audio: .available, disclosure: nil, source: SourceStamp(size: 2_048, modifiedNanoseconds: 1_796_140_000_000_000_000),
            indexedAt: Date(timeIntervalSince1970: 1_796_150_000))
        library.details[standupKey] = MeetingDetail(
            listing: standup, language: nil, hiddenLines: 0, quality: nil,
            audio: RecordingAudioAvailability(status: .removedByStorageLimit(all: true), redetectable: []),
            disclosure: nil, source: nil, indexedAt: nil)
        library.lineStore[budgetKey] = budgetLines
        library.summaries[budgetKey] = "# Budget review\n\n- Approved the budget.\n"
        library.peopleList = [PersonListing(name: "Ana", named: true, meetings: 4, lastMeetingAt: start),
                              PersonListing(name: "Remote Speaker 2", named: false, meetings: 1, lastMeetingAt: nil)]
        library.searchResults = [MeetingSearchResult(
            meeting: budget, matchedIn: [.transcript, .title],
            hits: [MeetingLineHit(line: budgetLines[1], before: budgetLines[0], after: budgetLines[2], highlights: [13..<20])],
            summaryExcerpt: nil)]
        return library
    }
}

/// Drives an `MCPServer` line by line, as `Parley mcp` does.
struct MCPHarness {
    let library: FakeMeetingLibrary
    let gate: FixedGate
    let log: MemoryAccessLog
    let server: MCPServer
    /// How many times the server opened the library.
    let opens: Counter

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var _value = 0
        var value: Int { lock.withLock { _value } }
        func increment() { lock.withLock { _value += 1 } }
    }

    init(library: FakeMeetingLibrary = MCPFixtures.library(), access: AgentAccessMode = .read,
         openError: (any Error & Sendable)? = nil, recordingSince: Date? = nil, fenceID: String = "f00d",
         screenshotFiles: MCPScreenshotReads.Files = .init { MCPScreenshotReads.readNoFollow($0) }) {
        self.library = library
        gate = FixedGate(access)
        log = MemoryAccessLog()
        let opens = Counter()
        self.opens = opens
        var environment = MCPServer.Environment(
            library: {
                opens.increment()
                if let openError { throw openError }
                return library
            },
            gate: gate, log: log,
            now: { Date(timeIntervalSince1970: 1_796_200_000) },
            recordingInProgressSince: { recordingSince },
            fenceID: { fenceID },
            serverVersion: "9.9.9",
            calendar: MCPFixtures.utc)
        environment.screenshotFiles = screenshotFiles
        server = MCPServer(environment)
    }

    /// Sends one line and parses the reply; nil when the server answered nothing.
    func send(_ line: String) async throws -> [String: Any]? {
        guard let reply = await server.handle(Data(line.utf8)) else { return nil }
        let text = String(decoding: reply, as: UTF8.self)
        precondition(!text.contains("\n"), "a reply must be one line")
        return try JSONSerialization.jsonObject(with: reply) as? [String: Any]
    }

    func send(_ message: [String: Any]) async throws -> [String: Any]? {
        try await send(String(decoding: try JSONSerialization.data(withJSONObject: message), as: UTF8.self))
    }

    static let modernMeta: [String: Any] = [
        "io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientInfo": ["name": "Claude Code", "version": "3.1"],
        "io.modelcontextprotocol/clientCapabilities": [String: Any](),
    ]

    /// A 2026-07-28 request: `_meta` on every one.
    func modern(_ method: String, _ params: [String: Any] = [:], id: Any = 1) async throws -> [String: Any]? {
        var params = params
        params["_meta"] = Self.modernMeta
        return try await send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
    }

    /// Opens a legacy session with `initialize`.
    @discardableResult
    func initialize(version: String = "2025-06-18", client: String = "Claude Desktop") async throws -> [String: Any]? {
        let reply = try await send(["jsonrpc": "2.0", "id": 0, "method": "initialize", "params": [
            "protocolVersion": version, "capabilities": [String: Any](),
            "clientInfo": ["name": client, "version": "1.2"],
        ]])
        _ = try await send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        return reply
    }

    func legacy(_ method: String, _ params: [String: Any] = [:], id: Any = 1) async throws -> [String: Any]? {
        try await send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
    }

    /// Calls a tool in the modern era and returns the result object.
    func call(_ tool: String, _ arguments: [String: Any] = [:]) async throws -> ToolReply {
        let reply = try await modern("tools/call", ["name": tool, "arguments": arguments])
        return try ToolReply(reply)
    }
}

/// A `tools/call` result, taken apart.
struct ToolReply {
    let result: [String: Any]
    let isError: Bool
    /// `content[0]`, parsed.
    let payload: [String: Any]
    /// `content[1]`'s text, when there is one.
    let body: String?

    struct NotAResult: Error { let reply: [String: Any]? }

    init(_ reply: [String: Any]?) throws {
        guard let result = reply?["result"] as? [String: Any],
              let content = result["content"] as? [[String: Any]],
              let first = content.first?["text"] as? String,
              let payload = try JSONSerialization.jsonObject(with: Data(first.utf8)) as? [String: Any]
        else { throw NotAResult(reply: reply) }
        self.result = result
        isError = result["isError"] as? Bool ?? false
        self.payload = payload
        body = content.count > 1 ? content[1]["text"] as? String : nil
    }

    var error: String? { payload["error"] as? String }
    var index: [String: Any]? { payload["index"] as? [String: Any] }
}
