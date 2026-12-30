import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import TranscriberCore

/// `get_screenshots` and the screenshots in the other tools (#209, spec §7.1): gated, logged before the answer, stamped;
/// JPEG only, capped; never a path, a file name, a digest or a title; a tampered name, a link or a changed file refused.
struct MCPScreenshotTests {
    let folder: TemporaryFolder
    let library: FakeMeetingLibrary
    let shots: [MeetingScreenshot]
    static let key = MCPFixtures.budgetKey

    init() throws {
        folder = try TemporaryFolder()
        let day = folder.url.appendingPathComponent(Self.key.day)
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        var shots: [MeetingScreenshot] = []
        for n in 1...5 {
            let encoded = try ScreenshotEncoder.heic(ScreenshotEncoderTests.image(width: 2560, height: 1440))
            let name = ScreenshotFiles.imageName(sessionID: Self.key.sessionId, number: n)
            try encoded.data.write(to: day.appendingPathComponent(name))
            shots.append(MeetingScreenshot(number: n, file: name, offsetSeconds: Double(n) * 2, line: n == 1 ? 0 : 2,
                                           app: "us.zoom.xos", pixelWidth: 2560, pixelHeight: 1440,
                                           bytes: encoded.data.count, sha256: encoded.sha256, timeSource: "clock"))
        }
        self.shots = shots
        library = MCPFixtures.library()
        library.root = folder.url
        library.details[Self.key]!.screenshots = shots
        library.details[Self.key]!.marks = [MeetingMark(number: 1, offsetSeconds: 1923.4, line: 3)]
    }

    func imageItems(_ reply: ToolReply) -> [[String: Any]] {
        ((reply.result["content"] as? [[String: Any]]) ?? []).filter { $0["type"] as? String == "image" }
    }

    @Test func itAnswersJPEGImagesWithTheirPlaceAndLogsThemFirst() async throws {
        let harness = MCPHarness(library: library)
        let reply = try await harness.call("get_screenshots", ["id": Self.key.rawValue])
        #expect(!reply.isError)
        let images = imageItems(reply)
        #expect(images.count == 2, "the default limit")
        for image in images {
            #expect(image["mimeType"] as? String == "image/jpeg")
            let base64 = try #require(image["data"] as? String)
            let data = try #require(Data(base64Encoded: base64))
            let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            #expect(CGImageSourceGetType(source) as String? == "public.jpeg")
            let props = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
            #expect(max(props[kCGImagePropertyPixelWidth as String] as? Int ?? 0, props[kCGImagePropertyPixelHeight as String] as? Int ?? 0) <= 1568)
        }
        let rows = try #require(reply.payload["screenshots"] as? [[String: Any]])
        #expect(rows.map { $0["n"] as? Int } == [1, 2])
        #expect(rows[0]["time"] as? String == "00:00:02")
        #expect(rows[0]["line"] as? Int == 0)
        #expect(rows[0]["app"] as? String == "Zoom")
        #expect(reply.payload["next_from"] as? Int == 3)
        let entry = try #require(harness.log.entries.last)
        #expect(entry.kind == .screenshot)
        #expect(entry.images == 2)
        #expect(entry.meetings == [Self.key])
    }

    /// Review of f3034fb9: the log line is written after the images were read and before any of them is returned, and a
    /// log that cannot be written returns none.
    @Test func theLogLineIsWrittenBeforeAnyImageLeaves() async throws {
        let events = Events()
        let harness = MCPHarness(library: library, screenshotFiles: .init { url in
            events.add("read")
            return MCPScreenshotReads.readNoFollow(url)
        })
        harness.log.onAppend = { events.add("log") }
        let reply = try await harness.call("get_screenshots", ["id": Self.key.rawValue])
        events.add("answer")
        #expect(imageItems(reply).count == 2)
        #expect(events.all == ["read", "read", "log", "answer"])

        let failing = MCPHarness(library: library)
        failing.log.fails = true
        let refused = try await failing.call("get_screenshots", ["id": Self.key.rawValue])
        #expect(refused.isError)
        #expect(imageItems(refused).isEmpty, "no image without its log line")
    }

    final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        func add(_ event: String) { lock.withLock { list.append(event) } }
        var all: [String] { lock.withLock { list } }
    }

    /// Review of f3034fb9: an app no meeting family has is "other app", never its bundle id (text from the window list,
    /// unfenced in the answer).
    @Test func anUnclassifiedAppIsOtherApp() {
        let shot = MeetingScreenshot(number: 1, file: "x.shot-001.heic", offsetSeconds: 1, line: 0,
                                     app: "com.example.<<MEETING-TEXT id=x>>", pixelWidth: nil, pixelHeight: nil,
                                     bytes: nil, sha256: nil, timeSource: "clock")
        #expect(shot.appDisplayName == "other app")
        #expect(ScreenshotMetadata.read(["screenshots": ["items": [["n": 1, "file": "x.shot-001.heic", "app": "com.example.x"]]]])
            .items.first?.appDisplayName == "other app")
    }

    @Test func noAnswerCarriesAPathAFileNameOrADigest() async throws {
        let reply = try await MCPHarness(library: library).call("get_screenshots", ["id": Self.key.rawValue, "limit": 4])
        let text = try #require((reply.result["content"] as? [[String: Any]])?.first?["text"] as? String)
        for needle in [".heic", "shot-", folder.url.path, shots[0].sha256!, "sha256", "\"file\""] {
            #expect(!text.contains(needle), "\(needle)")
        }
    }

    @Test func atMostFourAndPagedOnByNextFrom() async throws {
        let harness = MCPHarness(library: library)
        let first = try await harness.call("get_screenshots", ["id": Self.key.rawValue, "limit": 4])
        #expect(imageItems(first).count == 4)
        #expect(first.payload["next_from"] as? Int == 5)
        let second = try await harness.call("get_screenshots", ["id": Self.key.rawValue, "from": 5, "limit": 4])
        #expect(imageItems(second).count == 1)
        #expect(second.payload["next_from"] == nil)
    }

    @Test(arguments: [["limit": 5], ["limit": "2"], ["limit": 2.5], ["from": 0], ["colour": true]] as [[String: Any]])
    func strictArgumentsReadNothing(_ extra: [String: Any]) async throws {
        let harness = MCPHarness(library: library)
        var arguments: [String: Any] = ["id": Self.key.rawValue]
        arguments.merge(extra) { $1 }
        let reply = try await harness.call("get_screenshots", arguments)
        #expect(reply.isError)
        #expect(harness.opens.value == 0)
        #expect(harness.log.entries.isEmpty)
    }

    @Test func accessOffOpensNothingAndReadsNoImage() async throws {
        let reads = MCPHarness.Counter()
        let harness = MCPHarness(library: library, access: .off, screenshotFiles: .init { url in
            reads.increment()
            return MCPScreenshotReads.readNoFollow(url)
        })
        let reply = try await harness.call("get_screenshots", ["id": Self.key.rawValue])
        #expect(reply.isError)
        #expect(reads.value == 0)
        #expect(harness.opens.value == 0)
        #expect(imageItems(reply).isEmpty)
    }

    @Test func aLogThatCannotBeWrittenSendsNoImage() async throws {
        let harness = MCPHarness(library: library)
        harness.log.fails = true
        let reply = try await harness.call("get_screenshots", ["id": Self.key.rawValue])
        #expect(reply.isError)
        #expect(imageItems(reply).isEmpty)
    }

    @Test func aTamperedNameALinkAChangedFileAndAMissingOneAreNotServed() async throws {
        let day = folder.url.appendingPathComponent(Self.key.day)
        var tampered = shots
        tampered[0] = MeetingScreenshot(number: 1, file: "../../etc/passwd", offsetSeconds: 1, line: 0, app: nil, pixelWidth: nil,
                                        pixelHeight: nil, bytes: nil, sha256: shots[0].sha256, timeSource: "clock")
        // 2: a symbolic link where the image was.
        let second = day.appendingPathComponent(shots[1].file)
        try FileManager.default.removeItem(at: second)
        try FileManager.default.createSymbolicLink(at: second, withDestinationURL: day.appendingPathComponent(shots[2].file))
        // 3: changed since it was taken.
        try Data("other".utf8).write(to: day.appendingPathComponent(shots[2].file))
        // 4: gone.
        try FileManager.default.removeItem(at: day.appendingPathComponent(shots[3].file))
        library.details[Self.key]!.screenshots = tampered
        let reply = try await MCPHarness(library: library).call("get_screenshots", ["id": Self.key.rawValue, "limit": 4])
        #expect(!reply.isError, "one bad file is reported, not an error for the whole answer")
        let rows = try #require(reply.payload["screenshots"] as? [[String: Any]])
        #expect(rows.map { $0["cut"] as? String } == ["not_readable", "not_readable", "changed_since_taken", "missing"])
        #expect(imageItems(reply).isEmpty)
        #expect(reply.payload["next_from"] as? Int == 5)
    }

    @Test func anotherSessionsNameIsRefusedLexically() {
        let root = URL(fileURLWithPath: "/r")
        #expect(MCPScreenshotReads.path(root: root, key: Self.key, file: "140000-budget.shot-001.heic")?.path
                == "/r/2026-12-01/140000-budget.shot-001.heic")
        for bad in ["093000.shot-001.heic", "/abs/140000-budget.shot-001.heic", "140000-budget.shot-001.heic/..", ""] {
            #expect(MCPScreenshotReads.path(root: root, key: Self.key, file: bad) == nil, "\(bad)")
        }
    }

    @Test func everyProtocolEraCarriesTheImagesTheSameWay() async throws {
        let modern = try await MCPHarness(library: library).call("get_screenshots", ["id": Self.key.rawValue])
        for version in MCPServer.legacyVersions {
            let harness = MCPHarness(library: library)
            try await harness.initialize(version: version)
            let reply = try ToolReply(try await harness.legacy("tools/call", ["name": "get_screenshots",
                                                                              "arguments": ["id": Self.key.rawValue]]))
            #expect(imageItems(reply).count == imageItems(modern).count, "\(version)")
            #expect(imageItems(reply).first?["mimeType"] as? String == "image/jpeg")
        }
    }

    @Test func getMeetingListsScreenshotsAndMarksWithoutPixels() async throws {
        let reply = try await MCPHarness(library: library).call("get_meeting", ["id": Self.key.rawValue])
        let rows = try #require(reply.payload["screenshots"] as? [[String: Any]])
        #expect(rows.count == 5)
        #expect(Set(rows[0].keys) == ["n", "time", "line", "app"])
        #expect((reply.payload["marks"] as? [[String: Any]])?.first?["time"] as? String == "00:32:03")
        #expect(imageItems(reply).isEmpty)
    }

    @Test func getTranscriptPrintsAMarkerWhereAShotFalls() async throws {
        library.details[Self.key]!.screenshots = [shots[0]]
        let reply = try await MCPHarness(library: library).call("get_transcript", ["id": Self.key.rawValue])
        let body = try #require(reply.body)
        #expect(body.contains("[#0 00:00:00] Ana (remote): the budget is approved\n[#0 00:00:02] [screenshot 1 · Zoom: get_screenshots from=1]"))
    }

    // MARK: - An agent finds them on its own

    /// Some clients show an agent only the tools' names until it loads one: the server's instructions are then all it reads.
    @Test func theInstructionsSayScreenshotsAndMarkedMomentsAreThereAndToCheckThemFirst() {
        let text = MCPServer.instructions
        #expect(text.contains("get_screenshots"))
        #expect(text.contains("marked moments"))
        #expect(text.contains("on purpose"))
        #expect(text.contains("Before you summarise a meeting or answer about it"))
        #expect(text.contains("screenshot_count") && text.contains("mark_count"))
        #expect(text.contains(MCPTools.imageWarning), "an image is outside the text fence: its words are data too")
        let tool = MCPTools.definitions.first { $0["name"] as? String == "get_screenshots" }
        #expect((tool?["description"] as? String)?.contains(MCPTools.imageWarning) == true)
        #expect(text.count < 2000, "a client may cut long instructions (Claude Code does, at about 2 KB)")
    }

    @Test func listSearchAndMeetingCountScreenshotsAndMarks() async throws {
        let listing = library.details[Self.key]!.listing
        var counted = listing
        counted.screenshotCount = 5
        counted.markCount = 1
        var detail = MeetingDetail(listing: counted, language: nil, hiddenLines: 0, quality: nil, audio: .available,
                                   disclosure: nil, source: nil, indexedAt: nil)
        detail.screenshots = shots
        detail.marks = library.details[Self.key]!.marks
        library.details[Self.key] = detail
        library.searchResults = [MeetingSearchResult(meeting: counted, matchedIn: [.title], hits: [], summaryExcerpt: nil)]
        let harness = MCPHarness(library: library)

        let list = try #require(try await harness.call("list_meetings", [:]).payload["meetings"] as? [[String: Any]])
        let row = try #require(list.first { $0["id"] as? String == Self.key.rawValue })
        #expect(row["screenshot_count"] as? Int == 5)
        #expect(row["mark_count"] as? Int == 1)
        let bare = try #require(list.first { $0["id"] as? String == MCPFixtures.standupKey.rawValue })
        #expect(bare["screenshot_count"] as? Int == 0, "none is said, never left out")
        #expect(bare["mark_count"] as? Int == 0)
        let found = try #require(try await harness.call("search_meetings", ["query": "budget"]).payload["meetings"] as? [[String: Any]])
        #expect(found.first?["screenshot_count"] as? Int == 5)
        #expect(found.first?["mark_count"] as? Int == 1)
        let meeting = try await harness.call("get_meeting", ["id": Self.key.rawValue]).payload
        #expect(meeting["screenshot_count"] as? Int == 5)
        #expect(meeting["mark_count"] as? Int == 1)
        #expect((meeting["look_at"] as? String)?.contains("get_screenshots") == true)
    }

    /// The first page says all of them, wherever they fall; a later page keeps the counts only.
    @Test func theFirstTranscriptPageSaysWhereTheScreenshotsAndMarksAre() async throws {
        let harness = MCPHarness(library: library)
        let first = try await harness.call("get_transcript", ["id": Self.key.rawValue, "max_lines": 1])
        #expect(first.payload["look_at"] as? String ==
            "The user took 5 screenshots during this meeting, at lines 0, 2: look at them with get_screenshots before you summarise or answer. The user marked 1 moment as important, at line 3: read the lines around it.")
        #expect(first.payload["screenshot_count"] as? Int == 5)
        #expect(first.payload["mark_count"] as? Int == 1)
        let later = try await harness.call("get_transcript", ["id": Self.key.rawValue, "from_line": 2])
        #expect(later.payload["look_at"] == nil)
        #expect(later.payload["screenshot_count"] as? Int == 5)
        #expect(later.payload["mark_count"] as? Int == 1)
        // It is Parley's sentence, not something said in the meeting: outside the fence.
        #expect(first.body?.contains("The user took") == false)
    }

    @Test func aMeetingWithNeitherSaysNothingToLookAt() async throws {
        library.details[Self.key]!.screenshots = []
        library.details[Self.key]!.marks = []
        let harness = MCPHarness(library: library)
        for tool in ["get_transcript", "get_meeting"] {
            let payload = try await harness.call(tool, ["id": Self.key.rawValue]).payload
            #expect(payload["look_at"] == nil)
            #expect(payload["screenshot_count"] as? Int == 0)
        }
    }

    @Test func whatToLookAtHandlesOneUnplacedAndVeryMany() {
        func shot(_ n: Int, _ line: Int?) -> MeetingScreenshot {
            MeetingScreenshot(number: n, file: "x", offsetSeconds: nil, line: line, app: nil, pixelWidth: nil, pixelHeight: nil,
                              bytes: nil, sha256: nil, timeSource: "unplaced")
        }
        #expect(MCPTools.lookAt([shot(1, 7)], []) ==
            "The user took 1 screenshot during this meeting, at line 7: look at it with get_screenshots before you summarise or answer.")
        #expect(MCPTools.lookAt([shot(1, nil)], []) ==
            "The user took 1 screenshot during this meeting: look at it with get_screenshots before you summarise or answer.")
        let many = MCPTools.lookAt((1...100).map { shot($0, 100 - $0) }, [])
        #expect(many?.contains("at lines 0, 1, 2") == true, "in line order")
        #expect(many?.contains("38, 39 and 60 more:") == true, "the list is bounded")
        #expect(MCPTools.lookAt([], [MeetingMark(number: 1, offsetSeconds: nil, line: nil), MeetingMark(number: 2, offsetSeconds: 1, line: 4)]) ==
            "The user marked 2 moments as important, at line 4 (1 has no known line): read the lines around them.")
        #expect(MCPTools.lookAt([], []) == nil)
    }

    @Test func getTranscriptPrintsMarksAndScreenshotsInTimeOrder() async throws {
        library.details[Self.key]!.screenshots = [shots[0]]   // 2 s, line 0
        library.details[Self.key]!.marks = [MeetingMark(number: 1, offsetSeconds: 1, line: 0),
                                            MeetingMark(number: 2, offsetSeconds: 3, line: 0),
                                            MeetingMark(number: 3, offsetSeconds: nil, line: nil)]
        let reply = try await MCPHarness(library: library).call("get_transcript", ["id": Self.key.rawValue])
        let body = try #require(reply.body)
        #expect(body.contains("""
            [#0 00:00:00] Ana (remote): the budget is approved
            [#0 00:00:01] [marked moment 1]
            [#0 00:00:02] [screenshot 1 · Zoom: get_screenshots from=1]
            [#0 00:00:03] [marked moment 2]
            [#2 
            """))
        #expect(!body.contains("marked moment 3"), "no known line: never placed on a guess")
        #expect(reply.payload["returned"] as? Int == 3, "markers are not lines")
    }

    /// The call a marker names returns that screenshot first.
    @Test func theCallAMarkerNamesOpensThatScreenshot() async throws {
        let harness = MCPHarness(library: library)
        let body = try #require(try await harness.call("get_transcript", ["id": Self.key.rawValue]).body)
        #expect(body.contains("[screenshot 4 · Zoom: get_screenshots from=4]"))
        let reply = try await harness.call("get_screenshots", ["id": Self.key.rawValue, "from": 4])
        #expect((reply.payload["screenshots"] as? [[String: Any]])?.first?["n"] as? Int == 4)
    }
}

struct ScreenshotAgentAccessTests {
    @Test func theScreenshotKindIsContentAndItsImagesAreLoggedOnlyForIt() throws {
        #expect(AgentAccessEntry.Kind.allCases.contains(.screenshot))
        #expect(AgentAccessEntry.Kind.screenshot.isContent)
        let client = AgentAccessEntry.Client(reportedName: "Claude Desktop", reportedVersion: "1")
        let shot = AgentAccessEntry(at: Date(timeIntervalSince1970: 0), client: client, protocolVersion: "x", tool: "get_screenshots",
                                    kind: .screenshot, meetings: [MCPFixtures.budgetKey], lines: 0, hits: 0, images: 3)
        #expect(shot.jsonObject["images"] as? Int == 3)
        let text = AgentAccessEntry(at: Date(timeIntervalSince1970: 0), client: client, protocolVersion: "x", tool: "get_transcript",
                                    kind: .transcript, meetings: [MCPFixtures.budgetKey], lines: 4, hits: 0)
        #expect(text.jsonObject["images"] == nil, "absent on text reads")
    }

    @Test func aScreenshotReadSetsScreenshotsTransmittedAndNeverClearsIt() {
        let read = TranscriptDisclosure.AgentReads(firstAt: Date(timeIntervalSince1970: 100), clients: ["Claude Desktop"],
                                                   kinds: ["screenshot"])
        let block = TranscriptDisclosure.merged(nil, adding: .init(agent: read))
        #expect(block["screenshots_transmitted"] as? Bool == true)
        #expect((block["agent_access"] as? [String: Any])?["kinds"] as? [String] == ["screenshot"])
        #expect(block["transcript_transmitted_to"] as? [String] == ["agent (Claude Desktop)"])
        let later = TranscriptDisclosure.merged(block, adding: .init(agent: .init(firstAt: Date(timeIntervalSince1970: 200),
                                                                                    clients: ["Claude Desktop"], kinds: ["transcript"])))
        #expect(later["screenshots_transmitted"] as? Bool == true)
        let text = TranscriptDisclosure.merged(nil, adding: .init(agent: .init(firstAt: Date(), clients: ["x"], kinds: ["transcript"])))
        #expect(text["screenshots_transmitted"] == nil)
        #expect(TranscriptDisclosure.union(["screenshots_transmitted": false], block)?["screenshots_transmitted"] as? Bool == true)
    }

    /// An older build's stamper reads a `screenshot` line as content (an unknown kind counts as content).
    @Test func aScreenshotLogLineIsContentToTheStamp() throws {
        let line = #"{"at":"2026-12-26T10:00:00Z","client":{"name":"Claude Desktop"},"hits":0,"images":2,"kind":"screenshot","lines":0,"meetings":["2026-12-01/140000-budget"],"protocol":"2026-07-28","tool":"get_screenshots"}"#
        let read = try #require(AgentAccessStamp.read(line: Data(line.utf8)))
        #expect(read.isContent)
        #expect(read.kind == "screenshot")
    }

    @Test func theMeetingsWindowSaysScreenshotsWereRead() {
        let disclosure = #"{"agent_access":{"clients":["Claude Desktop"],"first_at":"2026-12-16T10:00:00Z","kinds":["screenshot"]},"screenshots_transmitted":true}"#
        let line = LibraryWindowText.readByAgent(disclosure: disclosure, locale: Locale(identifier: "en_GB"),
                                                 timeZone: TimeZone(identifier: "UTC")!)
        #expect(line == "Read by an agent: Claude Desktop (transcript, screenshots), first on 16 Dec 2026.")
    }

    @Test func theConfirmationNamesTheScreenshots() {
        #expect(AgentAccessSetup.confirmMessage.contains("and the screenshots taken in your meetings"))
    }
}

/// The index keeps a meeting's screenshots and marks (#209): written with the meeting, read back in the detail and the
/// transcript page, removed with it. Never an image or a title.
struct ScreenshotIndexTests {
    private typealias F = LibraryFixture

    @Test func theIndexKeepsScreenshotsAndMarksAndDropsThemWithTheMeeting() async throws {
        let folder = try F.temporaryFolder("library-shots")
        defer { try? FileManager.default.removeItem(at: folder) }
        let writer = LibraryIndexConnection(url: LibraryDatabase.url(in: folder), mode: .writer)
        let base = try F.entry("2026-01-05/100000-weekly", [F.line("Ana", "the slide", at: 0, for: 4),
                                                             F.line("Marc", "next", at: 6)])
        var record = base.record
        record.screenshots = [
            MeetingScreenshot(number: 2, file: "100000-weekly.shot-002.heic", offsetSeconds: nil, line: nil, app: nil,
                              pixelWidth: nil, pixelHeight: nil, bytes: nil, sha256: nil, timeSource: "unplaced"),
            MeetingScreenshot(number: 1, file: "100000-weekly.shot-001.heic", offsetSeconds: 1.5, line: 0, app: "us.zoom.xos",
                              pixelWidth: 2560, pixelHeight: 1440, bytes: 400_000, sha256: "ab", timeSource: "clock"),
        ]
        record.marks = [MeetingMark(number: 1, offsetSeconds: 6.5, line: 1)]
        let entry = LibraryEntry(record: record, source: base.source, summary: nil)
        try await writer.perform { try $0.replace(entry, indexedAt: F.indexedAt) }
        let root = try await writer.perform { try $0.indexedRoot() }
        #expect(root == nil)
        let reader = LibraryReader(url: LibraryDatabase.url(in: folder))
        let key = try F.key("2026-01-05/100000-weekly")
        guard case .found(let detail, _) = try await reader.meeting(key) else { Issue.record("not found"); return }
        #expect(detail.screenshots.map(\.number) == [1, 2], "time order, unplaced last")
        #expect(detail.screenshots[0] == entry.record.screenshots[1])
        #expect(detail.marks == entry.record.marks)
        guard case .found(let page, _) = try await reader.lines(MeetingLinesRequest(key: key)) else { Issue.record("no lines"); return }
        #expect(page.screenshots.count == 2)
        #expect(page.marks == entry.record.marks)
        let listed = try #require(try await reader.list(MeetingListRequest()).meetings.first)
        #expect(listed.screenshotCount == 2)
        #expect(listed.markCount == 1)
        #expect(listed == MeetingListing(entry.record, hasSummary: false), "the index's row is the record's")
        let found = try await reader.search(MeetingSearchRequest(query: "slide"))
        #expect(found.first?.meeting.screenshotCount == 2)

        try await writer.perform { try $0.remove(key) }
        let left = try await writer.perform { database -> [Int64] in
            try database.query("SELECT count(*) FROM screenshots") { $0.int(0) } + database.query("SELECT count(*) FROM marks") { $0.int(0) }
        }
        #expect(left == [0, 0])
        await reader.close()
        await writer.close()
    }
}

/// The Meetings window's screenshots (#209): each at its line, marks and refused presses said there, the unplaced after
/// the transcript; a thumbnail read like the agent's, refused for a tampered name, said missing or changed.
struct ScreenshotMeetingsWindowTests {
    @Test func theDetailPlacesShotsMarksAndRefusalsOnTheirLines() throws {
        let json: [String: Any] = [
            "segments": [["start": 0.0, "end": 4.0, "speaker": "Ana", "text": "hello"],
                         ["start": 8.0, "end": 12.0, "speaker": "Bo", "text": "there"]],
            "metadata": ["screenshots": ["version": 1, "items": [
                ["n": 1, "file": "100000-x.shot-001.heic", "offset_seconds": 1.0, "time_source": "clock"],
                ["n": 2, "file": "100000-x.shot-002.heic", "time_source": "unplaced"],
            ], "refused": [["offset_seconds": 9.0, "reason": "disk_low"]]],
                         "marks": [["n": 1, "offset_seconds": 1923.4]]],
        ]
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let key = try #require(MeetingKey(rawValue: "2026-12-01/100000-x"))
        let record = try MeetingRecord.make(json: json, transcript: key.transcript(in: URL(fileURLWithPath: "/lib")),
                                            fileExists: { _ in true }, calendar: utc)
        let shown = MeetingDetailPresentation.make(
            MeetingDetailContent(record: record, source: SourceStamp(size: 1, modifiedNanoseconds: 1), summary: nil,
                                 summarySource: nil, timeline: LibraryPlaybackTimeline(metadata: nil)), indexed: nil)
        #expect(shown.screenshotsByLine[0]?.map(\.number) == [1])
        #expect(shown.unplacedScreenshots.map(\.number) == [2])
        #expect(shown.refusalsByLine[1]?.first?.text == "Screenshot not taken: the disk was almost full")
        #expect(shown.marksByLine[1]?.count == 1, "a mark after the last line sits on the last line")
        #expect(LibraryWindowText.marked(1923.4) == "Marked 00:32:03")
        #expect(LibraryWindowText.screenshotCaption(record.screenshots[0]) == "Screenshot 1 · whole display · 00:00:01")
    }

    @Test func aThumbnailIsReadLikeTheAgentsImage() async throws {
        let folder = try TemporaryFolder()
        let key = try #require(MeetingKey(rawValue: "2026-12-01/100000-x"))
        let day = folder.url.appendingPathComponent(key.day)
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let encoded = try ScreenshotEncoder.heic(ScreenshotEncoderTests.image(width: 800, height: 600))
        try encoded.data.write(to: day.appendingPathComponent("100000-x.shot-001.heic"))
        func shot(_ file: String, sha: String?) -> MeetingScreenshot {
            MeetingScreenshot(number: 1, file: file, offsetSeconds: 1, line: 0, app: nil, pixelWidth: nil, pixelHeight: nil,
                              bytes: nil, sha256: sha, timeSource: "clock")
        }
        guard case .image(let image) = await ScreenshotThumbnails.load(shot("100000-x.shot-001.heic", sha: encoded.sha256),
                                                                        key: key, root: folder.url, maxPixelSize: 200)
        else { Issue.record("no thumbnail"); return }
        #expect(max(image.width, image.height) <= 200)
        guard case .changed = await ScreenshotThumbnails.load(shot("100000-x.shot-001.heic", sha: "00"), key: key, root: folder.url)
        else { Issue.record("a changed file was shown"); return }
        guard case .missing = await ScreenshotThumbnails.load(shot("100000-x.shot-009.heic", sha: nil), key: key, root: folder.url)
        else { Issue.record("a missing file was not said"); return }
        guard case .unreadable = await ScreenshotThumbnails.load(shot("../x.shot-001.heic", sha: nil), key: key, root: folder.url)
        else { Issue.record("a tampered name was read"); return }
    }
}
