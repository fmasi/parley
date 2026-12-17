import Foundation
import Testing
@testable import TranscriberCore

/// The index as the Meetings window and the MCP server read it (#152): `MeetingLibraryReading` over the database, on a
/// queue of its own. Not found, not read yet, no index and an index this build cannot read are four different answers.
@Suite struct LibraryReaderTests {

    private typealias F = LibraryFixture

    private static func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    private let weekly = "2026-01-05/100000-weekly", review = "2026-01-05/110000-review", later = "2026-01-06/090000"

    private func library() async throws -> (reader: LibraryReader, writer: LibraryIndexConnection, folder: URL) {
        let folder = try F.temporaryFolder("library-reader")
        let writer = LibraryIndexConnection(url: LibraryDatabase.url(in: folder), mode: .writer)
        let entries = [
            try F.entry(weekly, [F.line("Ana", "the budget is approved", at: 0, for: 4),
                                 F.line("Ana", "noise", at: 5, filtered: true),
                                 F.line("Local Speaker 1", "good news", at: 7, source: "local"),
                                 F.line("Ana", "see you next week", at: 10)],
                        recordedAt: Self.date("2026-01-05T10:00:00Z"), summary: "# Weekly\nApproved.",
                        stamp: SourceStamp(size: 512, modifiedNanoseconds: 1_767_610_000_123_456_789)),
            try F.entry(review, [F.line("ana", "second meeting", at: 0), F.line("Marc", "yes", at: 3)],
                        recordedAt: Self.date("2026-01-05T11:00:00Z")),
            try F.entry(later, [F.line("Marc", "third meeting", at: 0), F.line("Remote Speaker 2", "hello", at: 3)],
                        recordedAt: Self.date("2026-01-06T09:00:00Z")),
        ]
        try await writer.perform { database in
            for entry in entries { try database.replace(entry, indexedAt: LibraryFixture.indexedAt) }
        }
        return (LibraryReader(url: LibraryDatabase.url(in: folder)), writer, folder)
    }

    private func close(_ library: (reader: LibraryReader, writer: LibraryIndexConnection, folder: URL)) async {
        await library.reader.close()
        await library.writer.close()
        try? FileManager.default.removeItem(at: library.folder)
    }

    // MARK: - List

    @Test func theListIsNewestFirstPagedAndCounted() async throws {
        let library = try await library()
        let reader: any MeetingLibraryReading = library.reader
        let all = try await reader.list(MeetingListRequest())
        #expect(all.meetings.map(\.key.rawValue) == [later, review, weekly])
        #expect(all.total == 3)
        #expect(all.meetings.map(\.title) == ["Unnamed recording", "review", "weekly"])

        let page = try await reader.list(MeetingListRequest(limit: 2, offset: 1))
        #expect(page.meetings.map(\.key.rawValue) == [review, weekly] && page.total == 3)
        #expect(try await reader.list(MeetingListRequest(limit: 2, offset: 3)).meetings.isEmpty)
        #expect(try await reader.list(MeetingListRequest(limit: 0)).total == 3)

        let row = try #require(all.meetings.last)
        #expect(row == MeetingListing(key: try F.key(weekly), title: "weekly", startedAt: Self.date("2026-01-05T10:00:00Z"),
                                      durationSeconds: 12, people: [
                                        MeetingRecord.Person(label: "Ana", isNamed: true, source: "remote", seconds: 6),
                                        MeetingRecord.Person(label: "Local Speaker 1", isNamed: false, source: "local", seconds: 2),
                                      ], hasSummary: true, lineCount: 3))
        await close(library)
    }

    @Test func theListFiltersByPersonAndDate() async throws {
        let library = try await library()
        let reader = library.reader
        #expect(try await reader.list(MeetingListRequest(person: "ANA")).meetings.map(\.key.rawValue) == [review, weekly],
                "the folded name: Ana and ana are one person")
        let marc = try await reader.list(MeetingListRequest(limit: 1, person: "marc"))
        #expect(marc.meetings.map(\.key.rawValue) == [later] && marc.total == 2)
        #expect(try await reader.list(MeetingListRequest(person: "an")).total == 0, "never a part of a name")
        #expect(try await reader.list(MeetingListRequest(person: "  ")).total == 0)
        let range = MeetingDateRange(after: Self.date("2026-01-05T11:00:00Z"), before: Self.date("2026-01-06T09:00:00Z"))
        #expect(try await reader.list(MeetingListRequest(dates: range)).meetings.map(\.key.rawValue) == [review])
        #expect(try await reader.list(MeetingListRequest(dates: MeetingDateRange(after: Self.date("2026-01-06T00:00:00Z")), person: "marc"))
            .meetings.map(\.key.rawValue) == [later])
        await close(library)
    }

    // MARK: - One meeting

    @Test func aMeetingIsFoundByItsIdOrByItsStartTimeOnceRenamed() async throws {
        let library = try await library()
        let reader = library.reader
        let found = try await reader.meeting(try F.key(weekly))
        let detail = try #require(found.value)
        #expect(detail.listing.title == "weekly" && detail.language == "en" && detail.hiddenLines == 1)
        #expect(detail.source == SourceStamp(size: 512, modifiedNanoseconds: 1_767_610_000_123_456_789), "the stamp to the nanosecond")
        #expect(detail.indexedAt == F.indexedAt)
        #expect(detail.audio == RecordingAudioAvailability(status: .notListed, redetectable: []))
        if case .found(_, let from) = found { #expect(from == nil) }

        let old = try F.key("2026-01-05/100000-before the rename")
        let renamed = try await reader.meeting(old)
        #expect(renamed.value?.listing.key.rawValue == weekly)
        if case .found(_, let from) = renamed { #expect(from == old) } else { Issue.record("expected the renamed meeting") }

        let missing = try F.key("2026-01-07/100000-nope")
        #expect(try await reader.meeting(missing) == .notFound(missing))
        #expect(try await reader.lines(MeetingLinesRequest(key: missing)) == .notFound(missing))
        #expect(try await reader.summary(of: missing) == .notFound(missing))

        // Two recordings started in the same second: an id that is neither is never guessed.
        try await library.writer.perform { database in
            try database.replace(try LibraryFixture.entry("2026-01-05/100000-twin", [LibraryFixture.line("Ana", "twin", at: 0)]),
                                 indexedAt: LibraryFixture.indexedAt)
        }
        #expect(try await reader.meeting(old) == .ambiguous([try F.key("2026-01-05/100000-twin"), try F.key(weekly)]))
        #expect(try await reader.meeting(try F.key(weekly)).value?.listing.title == "weekly", "its own id still names it")
        await close(library)
    }

    @Test func aMeetingsLinesArePagedByTheirNumberInTheTranscript() async throws {
        let library = try await library()
        let reader = library.reader
        let key = try F.key(weekly)
        let all = try #require(try await reader.lines(MeetingLinesRequest(key: key)).value)
        #expect(all.lines.map(\.ordinal) == [0, 2, 3], "line 1 is hidden")
        #expect(all.totalLines == 3 && all.hiddenLines == 1 && all.nextFromLine == nil && all.key == key)
        #expect(all.source == SourceStamp(size: 512, modifiedNanoseconds: 1_767_610_000_123_456_789))
        #expect(all.lines[1] == MeetingRecord.Line(ordinal: 2, start: 7, end: 9, speaker: "Local Speaker 1", source: "local", text: "good news"))

        let first = try #require(try await reader.lines(MeetingLinesRequest(key: key, maxLines: 2)).value)
        #expect(first.lines.map(\.ordinal) == [0, 2] && first.nextFromLine == 3)
        let rest = try #require(try await reader.lines(MeetingLinesRequest(key: key, fromLine: 3, maxLines: 2)).value)
        #expect(rest.lines.map(\.ordinal) == [3] && rest.nextFromLine == nil && rest.totalLines == 3)
        #expect(try await reader.lines(MeetingLinesRequest(key: key, fromLine: 1, maxLines: 1)).value?.lines.map(\.ordinal) == [2])
        #expect(try await reader.lines(MeetingLinesRequest(key: key, fromLine: 4)).value?.lines.isEmpty == true)
        #expect(try await reader.lines(MeetingLinesRequest(key: key, maxLines: 0)).value?.lines.isEmpty == true)

        // A span of the meeting: the lines that overlap it.
        let span = try #require(try await reader.lines(MeetingLinesRequest(key: key, startSeconds: 4, endSeconds: 8)).value)
        #expect(span.lines.map(\.ordinal) == [0, 2])
        #expect(try await reader.lines(MeetingLinesRequest(key: key, startSeconds: 9.5)).value?.lines.map(\.ordinal) == [3])
        #expect(try await reader.lines(MeetingLinesRequest(key: key, endSeconds: 3)).value?.lines.map(\.ordinal) == [0])

        // Asked by an old id, the page says the id it has now.
        let renamed = try await reader.lines(MeetingLinesRequest(key: try F.key("2026-01-05/100000-old")))
        #expect(renamed.value?.key == key)
        await close(library)
    }

    @Test func aMeetingWithNoSummaryIsFoundWithoutOne() async throws {
        let library = try await library()
        let reader = library.reader
        let with = try #require(try await reader.summary(of: try F.key(weekly)).value)
        #expect(with.hasSummary && with.markdown == "# Weekly\nApproved." && with.source?.size == 18 && with.key.rawValue == weekly)
        let without = try #require(try await reader.summary(of: try F.key(review)).value)
        #expect(without == MeetingSummaryText(key: try F.key(review), hasSummary: false, source: nil, markdown: nil))
        await close(library)
    }

    /// One person per folded name, the most recently heard first.
    @Test func peopleAreListedByTheirFoldedNameMostRecentFirst() async throws {
        let library = try await library()
        let reader = library.reader
        let people = try await reader.people(limit: 50)
        #expect(people == [
            PersonListing(name: "Marc", named: true, meetings: 2, lastMeetingAt: Self.date("2026-01-06T09:00:00Z")),
            PersonListing(name: "Remote Speaker 2", named: false, meetings: 1, lastMeetingAt: Self.date("2026-01-06T09:00:00Z")),
            PersonListing(name: "ana", named: true, meetings: 2, lastMeetingAt: Self.date("2026-01-05T11:00:00Z")),
            PersonListing(name: "Local Speaker 1", named: false, meetings: 1, lastMeetingAt: Self.date("2026-01-05T10:00:00Z")),
        ])
        #expect(try await reader.people(limit: 1).map(\.name) == ["Marc"])
        #expect(try await reader.people(limit: 0).isEmpty)
        await close(library)
    }

    @Test func searchGoesThroughTheContractAndCanBePaged() async throws {
        let library = try await library()
        let reader: any MeetingLibraryReading = library.reader
        #expect(try await reader.search(MeetingSearchRequest(query: "meeting", limit: 1)).map(\.meeting.key.rawValue) == [later])
        let page = try await library.reader.searchPage(MeetingSearchRequest(query: "meeting", limit: 1), offset: 1)
        #expect(page.results.map(\.meeting.key.rawValue) == [review] && page.total == 2)
        await close(library)
    }

    // MARK: - The index's state

    @Test func anIndexNoPassHasCheckedSaysSo() async throws {
        let library = try await library()
        let status = try await library.reader.status()
        #expect(status == LibraryStatus(state: .building, meetings: 3, onDisk: nil, newestMeetingAt: Self.date("2026-01-06T09:00:00Z"),
                                        checkedAt: nil, unreadRecordings: 0, searchAvailable: true))
        #expect(try await library.reader.failures().isEmpty)
        await close(library)
    }

    /// No index yet is its own answer — and reading never makes one.
    @Test func withNoIndexEveryCallSaysSoAndMakesNone() async throws {
        let folder = try F.temporaryFolder("library-reader-none")
        defer { try? FileManager.default.removeItem(at: folder) }
        let reader = LibraryReader(url: LibraryDatabase.url(in: folder))
        let key = try F.key(weekly)
        await #expect(throws: MeetingLibraryError.indexMissing) { try await reader.status() }
        await #expect(throws: MeetingLibraryError.indexMissing) { try await reader.list(MeetingListRequest()) }
        await #expect(throws: MeetingLibraryError.indexMissing) { try await reader.search(MeetingSearchRequest(query: "x")) }
        await #expect(throws: MeetingLibraryError.indexMissing) { try await reader.meeting(key) }
        await #expect(throws: MeetingLibraryError.indexMissing) { try await reader.lines(MeetingLinesRequest(key: key)) }
        await #expect(throws: MeetingLibraryError.indexMissing) { try await reader.summary(of: key) }
        await #expect(throws: MeetingLibraryError.indexMissing) { try await reader.people(limit: 5) }
        await #expect(throws: MeetingLibraryError.indexMissing) { try await reader.failures() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        await reader.close()
    }

    @Test func anIndexThisBuildCannotReadIsNamed() async throws {
        let folder = try F.temporaryFolder("library-reader-bad")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = LibraryDatabase.url(in: folder)
        try Data(repeating: 0x5A, count: 8_192).write(to: url)
        let corrupt = LibraryReader(url: url)
        await #expect(throws: MeetingLibraryError.indexUnreadable) { try await corrupt.status() }
        await corrupt.close()
        #expect(try Data(contentsOf: url).count == 8_192, "the reader never repairs it: Parley does")

        try FileManager.default.removeItem(at: url)
        try LibraryDatabase(url: url, access: .readWrite, schemaVersion: LibraryDatabase.schemaVersion + 1).close()
        let newer = LibraryReader(url: url)
        await #expect(throws: MeetingLibraryError.indexNewerThanThisBuild) { try await newer.list(MeetingListRequest()) }
        await newer.close()

        try LibraryDatabase(url: url, access: .readWrite, schemaVersion: LibraryDatabase.schemaVersion - 1).close()
        let older = LibraryReader(url: url)
        await #expect(throws: MeetingLibraryError.indexUnreadable) { try await older.list(MeetingListRequest()) }
        await older.close()
    }

    /// The MCP server opens the index per call: an index made, changed or rebuilt after the server started is what the
    /// next call reads. The window's reader stays open and sees each commit.
    @Test(arguments: [true, false])
    func aReaderSeesWhatWasWrittenAfterItStarted(perCall: Bool) async throws {
        let folder = try F.temporaryFolder("library-reader-live")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = LibraryDatabase.url(in: folder)
        let reader = LibraryReader(url: url, perCall: perCall)
        await #expect(throws: MeetingLibraryError.indexMissing) { try await reader.status() }

        let writer = LibraryIndexConnection(url: url, mode: .writer)
        let first = try F.entry(weekly, [F.line("Ana", "one", at: 0)])
        try await writer.perform { try $0.replace(first, indexedAt: LibraryFixture.indexedAt) }
        #expect(try await reader.list(MeetingListRequest()).total == 1, "made after the reader was")
        let second = try F.entry(review, [F.line("Ana", "two", at: 0)])
        try await writer.perform { try $0.replace(second, indexedAt: LibraryFixture.indexedAt) }
        #expect(try await reader.list(MeetingListRequest()).total == 2)
        #expect(try await reader.search(MeetingSearchRequest(query: "two")).count == 1)
        await writer.close()
        await reader.close()
    }

    /// The writer threw a corrupt index away and started another: the window's open reader must not go on reading the
    /// deleted file for ever.
    @Test func aKeptReaderFollowsAnIndexThatWasStartedAgain() async throws {
        let folder = try F.temporaryFolder("library-reader-replaced")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = LibraryDatabase.url(in: folder)
        let first = LibraryIndexConnection(url: url, mode: .writer)
        let old = try F.entry(weekly, [F.line("Ana", "the old index", at: 0)])
        try await first.perform { try $0.replace(old, indexedAt: LibraryFixture.indexedAt) }
        let reader = LibraryReader(url: url)
        #expect(try await reader.list(MeetingListRequest()).meetings.map(\.key.rawValue) == [weekly])
        await first.close()

        LibraryDatabase.deleteFiles(at: url)
        let second = LibraryIndexConnection(url: url, mode: .writer)
        let new = try F.entry(review, [F.line("Ana", "the new index", at: 0)])
        try await second.perform { try $0.replace(new, indexedAt: LibraryFixture.indexedAt) }
        #expect(try await reader.list(MeetingListRequest()).meetings.map(\.key.rawValue) == [review])
        await second.close()
        await reader.close()
    }

    /// A search cut off at its bound reaches the window and the agent as what it is, not as an unreadable index.
    @Test func aSearchPastItsBoundIsItsOwnError() async throws {
        let folder = try F.temporaryFolder("library-reader-bound")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = LibraryDatabase.url(in: folder)
        let writer = LibraryIndexConnection(url: url, mode: .writer)
        let entry = try F.entry(weekly, [F.line("Ana", "the budget", at: 0)])
        try await writer.perform { try $0.replace(entry, indexedAt: LibraryFixture.indexedAt) }
        let reader = LibraryReader(url: url, searchDeadlineSeconds: -1)
        await #expect(throws: MeetingLibraryError.searchTookTooLong) { try await reader.search(MeetingSearchRequest(query: "budget")) }
        #expect(try await reader.list(MeetingListRequest()).total == 1, "only the search is bounded")
        await writer.close()
        await reader.close()
    }

    @Test func aReaderOpenedPerCallSeesAnIndexFromANewerParley() async throws {
        let folder = try F.temporaryFolder("library-reader-updated")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = LibraryDatabase.url(in: folder)
        try LibraryDatabase(url: url, access: .readWrite).close()
        let reader = LibraryReader(url: url, perCall: true)
        #expect(try await reader.list(MeetingListRequest()).total == 0)
        // The app is updated under the running server and rebuilds its index under a schema this server does not know.
        try LibraryDatabase(url: url, access: .readWrite, schemaVersion: LibraryDatabase.schemaVersion + 1).close()
        await #expect(throws: MeetingLibraryError.indexNewerThanThisBuild) { try await reader.list(MeetingListRequest()) }
        await reader.close()
    }

    /// The database is never read on the caller's thread: main never waits on it.
    @MainActor @Test func everyReadRunsOnTheReadersOwnQueue() async throws {
        let library = try await library()
        let label = try await library.reader.connection.perform { _ in LibraryFixture.queueLabel }
        #expect(label == "eu.fmasi.parley.library-db.read")
        let onMain = try await library.reader.connection.perform { _ in Thread.isMainThread }
        #expect(!onMain)
        await close(library)
    }
}
