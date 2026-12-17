import Foundation
import Testing
@testable import TranscriberCore

/// Where an agent's read shows (#152, spec §4.7 and §5): the Meetings window's detail line, Settings → Agents' last
/// read, what the MCP server says when the index is behind or a search was cut off — and the whole path once, from a
/// real index through the server and the real log into the transcript on disk.
@Suite struct AgentAccessRecordTests {

    static let gb = Locale(identifier: "en_GB")
    static let utc = TimeZone(identifier: "UTC")!
    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        calendar.locale = gb
        return calendar
    }

    private func json(_ block: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: block, options: [.sortedKeys]), as: UTF8.self)
    }

    // MARK: - The detail's "Read by an agent" line

    @Test func theDetailLineNamesTheClientAndTheFirstRead() throws {
        let one = try json(["transcript_transmitted": true,
                            "agent_access": ["first_at": "2026-12-16T14:02:11Z", "clients": ["Claude Desktop"], "kinds": ["excerpt"]]])
        #expect(LibraryWindowText.readByAgent(disclosure: one, locale: Self.gb, timeZone: Self.utc)
                == "Read by an agent: Claude Desktop, first on 16 Dec 2026.")
        let two = try json(["agent_access": ["first_at": "2026-12-16T14:02:11Z", "clients": ["Claude Desktop", "Claude Code"]]])
        #expect(LibraryWindowText.readByAgent(disclosure: two, locale: Self.gb, timeZone: Self.utc)
                == "Read by an agent: Claude Desktop, Claude Code, first on 16 Dec 2026.")
        let unnamed = try json(["agent_access": ["first_at": "2026-12-16T14:02:11Z", "clients": ["unknown"]]])
        #expect(LibraryWindowText.readByAgent(disclosure: unnamed, locale: Self.gb, timeZone: Self.utc)
                == "Read by an agent: a client that gave no name, first on 16 Dec 2026.")
        let undated = try json(["agent_access": ["clients": ["Claude Desktop"], "first_at": "sometime"]])
        #expect(LibraryWindowText.readByAgent(disclosure: undated, locale: Self.gb, timeZone: Self.utc) == "Read by an agent: Claude Desktop.")
        let bare = try json(["agent_access": [String: Any]()])
        #expect(LibraryWindowText.readByAgent(disclosure: bare, locale: Self.gb, timeZone: Self.utc) == "Read by an agent.")
    }

    /// No `agent_access` means none folded in yet: the window says nothing, never "no agent read it".
    @Test func aTranscriptNoAgentReadHasNoLine() throws {
        #expect(LibraryWindowText.readByAgent(disclosure: nil) == nil)
        #expect(LibraryWindowText.readByAgent(disclosure: "not json") == nil)
        #expect(LibraryWindowText.readByAgent(disclosure: try json(SummaryDisclosure.airgapped.asMetadataDictionary())) == nil)
        #expect(LibraryWindowText.readByAgent(disclosure: try json(["agent_access": "yes"])) == nil)
        // A summary sent to a remote endpoint is the header's other fact, not this line's.
        #expect(LibraryWindowText.readByAgent(disclosure: try json(SummaryDisclosure.generated(endpoint: "https://api.example.com").asMetadataDictionary())) == nil)
    }

    // MARK: - Settings → Agents: the last read

    private func read(_ at: String, client: String = "Claude Desktop", meetings: [String] = ["2026-12-16/140211-weekly"],
                      kind: String = "excerpt") throws -> AgentAccessStamp.LoggedRead {
        AgentAccessStamp.LoggedRead(at: try #require(AgentAccessDates.date(at)), client: client, kind: kind,
                                    meetings: try meetings.map(LibraryFixture.key))
    }

    @Test func theLastReadSaysWhoWhenAndHowManyMeetings() throws {
        let now = try #require(AgentAccessDates.date("2026-12-16T18:00:00Z"))
        func line(_ read: AgentAccessStamp.LoggedRead?) -> String {
            AgentAccessSetup.lastRead(read, now: now, calendar: Self.calendar, locale: Self.gb)
        }
        let three = ["2026-12-16/140211-weekly", "2026-12-15/093000-budget", "2026-12-14/100000"]
        #expect(line(try read("2026-12-16T14:02:00Z", meetings: three)) == "Last read: Claude Desktop, today 14:02 · 3 meetings")
        #expect(line(try read("2026-12-15T23:59:00Z")) == "Last read: Claude Desktop, yesterday 23:59 · 1 meeting")
        #expect(line(try read("2026-11-02T09:05:00Z", client: "Claude Code")) == "Last read: Claude Code, 2 Nov 09:05 · 1 meeting")
        #expect(line(try read("2025-11-02T09:05:00Z")) == "Last read: Claude Desktop, 2 Nov 2025 09:05 · 1 meeting")
        #expect(line(try read("2026-12-16T14:02:00Z", meetings: [], kind: "metadata")) == "Last read: Claude Desktop, today 14:02",
                "a listing of people names no meeting")
        #expect(line(try read("2026-12-16T14:02:00Z", client: AgentAccessStamp.unknownClient))
                == "Last read: a client that gave no name, today 14:02 · 1 meeting")
        #expect(line(nil) == "No agent has read your meetings yet.")
    }

    /// A read whose transcript does not say so yet is not hidden: Settings counts it, and the caption promises no more
    /// than Parley does.
    @Test func settingsSaysHowManyReadsAreNotMarkedYet() {
        #expect(AgentAccessSetup.owed(0) == nil)
        #expect(AgentAccessSetup.owed(1) == "1 meeting an agent read is not marked in its transcript yet: its recording is not in the recordings folder, or is still being written. The access log has the read.")
        #expect(AgentAccessSetup.owed(3) == "3 meetings an agent read are not marked in their transcripts yet: their recordings are not in the recordings folder, or are still being written. The access log has the reads.")
        #expect(AgentAccessSetup.accessLogCaption == "Every read an agent makes is written here first. Parley then marks the transcript it read as transmitted.")
        #expect(!AgentAccessSetup.accessLogCaption.contains("Each transcript an agent read says so"))
    }

    @Test func theLastReadIsTheLogsLastWholeLine() throws {
        let folder = try LibraryFixture.temporaryFolder("agent-last-read")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = AgentAccessLog.file(in: folder)
        #expect(AgentAccessLog.lastRead(in: file) == nil, "no log yet")

        let log = AgentAccessLog(file: file)
        func entry(_ client: String, _ kind: AgentAccessEntry.Kind, _ keys: [String], _ at: TimeInterval) throws -> AgentAccessEntry {
            AgentAccessEntry(at: Date(timeIntervalSince1970: at), client: .init(reportedName: client, reportedVersion: nil),
                             protocolVersion: "2026-07-28", tool: "search_meetings", kind: kind,
                             meetings: try keys.map(LibraryFixture.key), lines: 0, hits: 0)
        }
        try log.append(entry("Claude Desktop", .excerpt, ["2026-12-16/140211-weekly"], 1_797_430_000))
        try log.append(entry("Claude Code", .metadata, ["2026-12-16/140211-weekly", "2026-12-15/093000-budget"], 1_797_430_500))
        let last = try #require(AgentAccessLog.lastRead(in: file))
        #expect(last.client == "Claude Code" && last.kind == "metadata" && last.meetings.count == 2)
        #expect(last.at == Date(timeIntervalSince1970: 1_797_430_500))
        #expect(!last.isContent)

        // A line still being written, and one that is not the server's, are passed over.
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("someone typed here\n{\"at\":\"2026-12-16T15:00:00Z\",\"client\":{\"name\":\"Half".utf8))
        try handle.close()
        #expect(AgentAccessLog.lastRead(in: file)?.client == "Claude Code")
        // Only the tail is read: a long log costs the same.
        #expect(AgentAccessLog.lastRead(in: file, tailBytes: 120)?.client == nil, "a tail holding no whole line names nobody")
        try Data("garbage only\n".utf8).write(to: file)
        #expect(AgentAccessLog.lastRead(in: file) == nil)
    }

    // MARK: - What the server says when the index is not the whole answer

    /// A search cut off at its bound is no answer: never an empty result an agent would read as "nothing found".
    @Test func aSearchThatTookTooLongIsAnErrorThatSaysSo() async throws {
        let harness = MCPHarness()
        harness.library.searchError = MeetingLibraryError.searchTookTooLong
        let reply = try await harness.call("search_meetings", ["query": "a"])
        #expect(reply.isError)
        #expect(reply.payload["meetings"] == nil && reply.body == nil)
        let sentence = try #require(reply.error)
        #expect(sentence.contains("took too long") && sentence.contains("does not mean nothing matches") && sentence.contains("narrow"))
        #expect(reply.index != nil, "and still says what the index holds")
        #expect(harness.log.entries.map(\.kind) == [.metadata], "nothing of a meeting was returned")
    }

    @Test func anIndexWhoseFolderWasNotReachableSaysSoInEveryAnswer() async throws {
        let harness = MCPHarness()
        harness.library.statusValue = LibraryStatus(state: .folderUnreachable, meetings: 2, onDisk: 2, newestMeetingAt: MCPFixtures.start,
                                                    checkedAt: MCPFixtures.start, unreadRecordings: 0, searchAvailable: true)
        let found = try await harness.call("search_meetings", ["query": "budget"])
        #expect(!found.isError)
        #expect(found.index?["state"] as? String == "folder_unreachable")
        let note = try #require(found.index?["note"] as? String)
        #expect(note.contains("could not reach the recordings folder") && note.contains("Do not tell the user a meeting does not exist"))
        #expect(found.payload["note"] == nil, "meetings were found: the index's note is enough")

        // Nothing matched: the answer itself carries the note, so empty is never read as "nothing found".
        harness.library.searchResults = []
        let empty = try await harness.call("search_meetings", ["query": "zebra"])
        #expect(!empty.isError && (empty.payload["meetings"] as? [Any])?.isEmpty == true)
        #expect(empty.payload["note"] as? String == note)

        harness.library.details = [:]
        let list = try await harness.call("list_meetings")
        #expect((list.payload["meetings"] as? [Any])?.isEmpty == true && list.payload["note"] as? String == note)
    }

    @Test func anIndexStillReadingSaysWhatItHasNotRead() async throws {
        let harness = MCPHarness()
        harness.library.searchResults = []
        harness.library.statusValue = LibraryStatus(state: .building, meetings: 1, onDisk: 5, newestMeetingAt: nil, checkedAt: nil,
                                                    unreadRecordings: 4, searchAvailable: true)
        let building = try await harness.call("search_meetings", ["query": "zebra"])
        let note = try #require(building.payload["note"] as? String)
        #expect(note.contains("still reading") && note.contains("4 recordings in the folder have not been read yet")
                && note.contains("do not report it as nonexistent"))
        #expect(building.index?["note"] as? String == note)
        #expect(building.index?["unread_recordings"] as? Int == 4 && building.index?["not_searchable_files"] as? Int == 0)

        harness.library.statusValue = LibraryStatus(state: .current, meetings: 9, onDisk: 10, newestMeetingAt: nil, checkedAt: nil,
                                                    unreadRecordings: 1, searchAvailable: true)
        let unread = try #require(try await harness.call("search_meetings", ["query": "zebra"]).payload["note"] as? String)
        #expect(unread.hasPrefix("1 recording in the folder has not been read yet"))
    }

    private func failure(_ key: String, _ reason: LibraryFailure.Reason) throws -> LibraryFailure {
        LibraryFailure(key: try LibraryFixture.key(key), reason: reason, source: nil, seenAt: nil)
    }

    /// A file the index could not read, or skipped, is not "not read yet": waiting will not make it searchable, and the
    /// agent is told which is which. Either way the answer is never presented as complete.
    @Test func filesTheIndexCouldNotReadAreReportedApartFromThoseItHasNotReadYet() async throws {
        let harness = MCPHarness()
        harness.library.searchResults = []
        // Five recordings on disk are not in the index: two unreadable, one skipped, two a later pass will read. One
        // more is in the index, but only its first lines.
        harness.library.statusValue = LibraryStatus(state: .current, meetings: 9, onDisk: 13, newestMeetingAt: nil, checkedAt: nil,
                                                    unreadRecordings: 5, searchAvailable: true)
        harness.library.failureList = [try failure("2026-12-01/100000-a", .notJSON), try failure("2026-12-01/110000-b", .unreadable),
                                       try failure("2026-12-02/090000-long", .partlyRead)]
        harness.library.skippedList = [LibrarySkippedFile(day: "2026-12-03", name: "notes.json")]

        let reply = try await harness.call("search_meetings", ["query": "zebra"])
        let index = try #require(reply.index)
        #expect(index["unread_recordings"] as? Int == 2, "only what a later pass will read is 'unread'")
        #expect(index["not_searchable_files"] as? Int == 3)
        #expect(index["partly_searchable_meetings"] as? Int == 1)
        let note = try #require(index["note"] as? String)
        #expect(note.contains("2 recordings in the folder have not been read yet"))
        #expect(note.contains("3 files in the recordings folder could not be read as meetings and are not searchable"))
        #expect(note.contains("waiting will not change that"))
        #expect(note.contains("1 meeting is too long to index whole"))
        #expect(!note.contains("5 "), "the five are never reported as one number of unread recordings")
        #expect(reply.payload["note"] as? String == note, "nothing matched: the answer itself says the index is partial")
    }

    @Test func aSkippedFileAloneIsNeverCalledUnreadNorTheIndexComplete() async throws {
        let harness = MCPHarness()
        harness.library.searchResults = []
        harness.library.statusValue = LibraryStatus(state: .current, meetings: 9, onDisk: 9, newestMeetingAt: nil, checkedAt: nil,
                                                    unreadRecordings: 1, searchAvailable: true)
        harness.library.skippedList = [LibrarySkippedFile(day: "2026-12-03", name: "renamed by hand.json")]
        let reply = try await harness.call("search_meetings", ["query": "zebra"])
        #expect(reply.index?["unread_recordings"] as? Int == 0 && reply.index?["not_searchable_files"] as? Int == 1)
        let note = try #require(reply.payload["note"] as? String, "an index with a file it skipped is not presented as complete")
        #expect(note.hasPrefix("1 file in the recordings folder could not be read as a meeting and is not searchable"))
        #expect(!note.contains("not been read yet") && !note.contains("try again"), "it is not 'not yet indexed'")
        #expect(!note.contains("renamed by hand"), "counts only: no file name")

        // A meeting only partly in the index, with nothing unread, is still said.
        harness.library.statusValue = LibraryStatus(state: .current, meetings: 9, onDisk: 9, newestMeetingAt: nil, checkedAt: nil,
                                                    unreadRecordings: 0, searchAvailable: true)
        harness.library.skippedList = []
        harness.library.failureList = [try failure("2026-12-02/090000-long", .partlyRead)]
        let partly = try await harness.call("list_meetings")
        #expect(partly.index?["partly_searchable_meetings"] as? Int == 1)
        #expect((partly.index?["note"] as? String)?.contains("only its first lines") == true)
    }

    /// What the index could not read is part of every answer: when it cannot be told, there is no answer.
    @Test func anIndexThatCannotSayWhatItMissedAnswersNothing() async throws {
        let harness = MCPHarness()
        harness.library.coverageError = MeetingLibraryError.indexUnreadable
        let reply = try await harness.call("search_meetings", ["query": "budget"])
        #expect(reply.isError && reply.payload["meetings"] == nil && reply.body == nil)
        #expect(harness.log.entries.isEmpty, "nothing of the library was returned")
    }

    /// The status and what it does not cover are one read of the index: counts taken apart could disagree.
    @Test func theIndexStateIsOneReadPerCall() async throws {
        let harness = MCPHarness()
        harness.library.searchResults = []
        harness.library.statusValue = LibraryStatus(state: .current, meetings: 9, onDisk: 10, newestMeetingAt: nil, checkedAt: nil,
                                                    unreadRecordings: 1, searchAvailable: true)
        _ = try await harness.call("search_meetings", ["query": "zebra"])
        #expect(harness.library.calls == ["coverage", "search"])
    }

    /// An index that covers its folder adds nothing: an empty answer then does mean nothing matched.
    @Test func aCurrentIndexAddsNoNote() async throws {
        let harness = MCPHarness()
        harness.library.searchResults = []
        let reply = try await harness.call("search_meetings", ["query": "zebra"])
        #expect(!reply.isError && reply.payload["note"] == nil && reply.index?["note"] == nil)
        #expect(MCPTools.incompleteNote(LibraryCoverage(status: harness.library.statusValue, toRead: 0, unreadable: 0, skipped: 0, partlyRead: 0)) == nil)
    }

    // MARK: - The whole path: index → server → log → transcript

    /// The real index behind the real server: an agent's read is refused while access is off, logged before it is
    /// returned once it is on, and then stamped into the transcript on disk — which the Meetings window's detail reads.
    @Test func aReadThroughTheServerEndsInTheTranscript() async throws {
        let folder = try LibraryFixture.temporaryFolder("agent-path")
        defer { try? FileManager.default.removeItem(at: folder) }
        let data = folder.appendingPathComponent("data", isDirectory: true), root = folder.appendingPathComponent("recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let key = try LibraryFixture.key("2026-12-16/140211-weekly")
        let transcript = key.transcript(in: root)
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try LibraryFixture.data(LibraryFixture.transcript([LibraryFixture.line("Ana", "the rollout moves to March", at: 3)],
                                                           recordedAt: Date(timeIntervalSince1970: 1_797_429_731))).write(to: transcript)

        // The app's side: the index is built from the folder.
        let index = LibraryDatabase.url(in: data)
        let writer = LibraryIndexConnection(url: index, mode: .writer)
        let indexer = LibraryIndexer(index: writer, reads: LibraryFolderReads(folder: DiskLibraryFolder(), calendar: LibraryFixture.utc),
                                     gate: FakeGate())
        // Beside it: a file renamed by hand (the index cannot key it) and a transcript that is not JSON.
        try Data("{}".utf8).write(to: transcript.deletingLastPathComponent().appendingPathComponent("notes from the call.json"))
        try Data("not json".utf8).write(to: try LibraryFixture.key("2026-12-16/150000-broken").transcript(in: root))
        #expect(await indexer.reconcile(root: root, scope: .all).read == 1)
        await writer.close()

        // The server's side: the index only, read-only, opened per call; the real log.
        let gate = FixedGate(.off)
        let logFile = AgentAccessLog.file(in: data)
        let server = MCPServer(MCPServer.Environment(
            library: { LibraryReader(url: index, perCall: true) }, gate: gate, log: AgentAccessLog(file: logFile),
            now: { Date(timeIntervalSince1970: 1_797_430_931) }, recordingInProgressSince: { nil }, fenceID: { "f00d" },
            serverVersion: "9.9.9", calendar: LibraryFixture.utc))
        func call(_ tool: String, _ arguments: [String: Any]) async throws -> ToolReply {
            var params: [String: Any] = ["name": tool, "arguments": arguments]
            params["_meta"] = MCPHarness.modernMeta
            let line = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": params])
            let reply = try #require(await server.handle(line))
            return try ToolReply(try JSONSerialization.jsonObject(with: reply) as? [String: Any])
        }
        let stamper = AgentAccessStamper(AgentAccessStamper.Environment(
            logFile: logFile, stateFile: AgentAccessStamp.stateFile(in: data), root: { root }, isIdle: { true }, isInFlight: { _ in false }))
        let untouched = try Data(contentsOf: transcript)

        // Off: refused, nothing logged, nothing stamped.
        let refused = try await call("get_transcript", ["id": key.rawValue])
        #expect(refused.isError && refused.body == nil)
        #expect(!FileManager.default.fileExists(atPath: logFile.path))
        #expect(try #require(await stamper.request(verifyAll: true)).written == 0)
        #expect(try Data(contentsOf: transcript) == untouched)

        // On: a listing is logged and stamps nothing.
        gate.value = .read
        let listed = try await call("list_meetings", [:])
        #expect(listed.payload["total"] as? Int == 1)
        // The real index counts the two files it could not make searchable; the server says so, apart from "unread".
        #expect(listed.index?["unread_recordings"] as? Int == 0 && listed.index?["not_searchable_files"] as? Int == 2)
        #expect((listed.index?["note"] as? String)?.contains("2 files in the recordings folder could not be read as meetings") == true)
        #expect(try #require(await stamper.request(verifyAll: false)).written == 0)
        #expect(try Data(contentsOf: transcript) == untouched)

        // A search finds it in the real index, and what was said is a content read.
        let found = try await call("search_meetings", ["query": "rollout march"])
        #expect(try #require(found.body).contains("the rollout moves to March"))
        let outcome = try #require(await stamper.request(verifyAll: false))
        #expect(outcome.written == 1 && outcome.pending == 0)

        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: transcript)) as? [String: Any])
        let block = try #require((json["metadata"] as? [String: Any])?["disclosure"] as? [String: Any])
        #expect(block["transcript_transmitted"] as? Bool == true)
        #expect(block["transcript_transmitted_to"] as? [String] == ["agent (Claude Code)"])
        let access = try #require(block["agent_access"] as? [String: Any])
        #expect(access["clients"] as? [String] == ["Claude Code"] && access["kinds"] as? [String] == ["excerpt"])
        #expect(access["first_at"] as? String == "2026-12-16T14:22:11Z")
        #expect((json["segments"] as? [[String: Any]])?.first?["text"] as? String == "the rollout moves to March", "the record itself is untouched")

        // The window's detail, read from disk, says it.
        let loaded = MeetingDetailReader.read(key, in: root, folder: DiskLibraryFolder(), calendar: LibraryFixture.utc)
        guard case .loaded(let content)? = loaded else { Issue.record("the stamped transcript no longer loads: \(String(describing: loaded))"); return }
        let shown = MeetingDetailPresentation.make(content, indexed: nil, locale: Self.gb, timeZone: Self.utc)
        #expect(shown.agentRead == "Read by an agent: Claude Code, first on 16 Dec 2026.")
        let before = try Self.unread(key, root: root, from: untouched)
        #expect(MeetingDetailPresentation.make(before, indexed: nil, locale: Self.gb, timeZone: Self.utc).agentRead == nil)
    }

    /// The same meeting as it was before any agent read it.
    private static func unread(_ key: MeetingKey, root: URL, from data: Data) throws -> MeetingDetailContent {
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let record = try MeetingRecord.make(json: json, transcript: key.transcript(in: root), fileExists: { _ in false }, calendar: LibraryFixture.utc)
        return MeetingDetailContent(record: record, source: SourceStamp(size: 1, modifiedNanoseconds: 1), summary: nil, summarySource: nil,
                                    timeline: LibraryPlaybackTimeline(metadata: json["metadata"] as? [String: Any]))
    }
}
