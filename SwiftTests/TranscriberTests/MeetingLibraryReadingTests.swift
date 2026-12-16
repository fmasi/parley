import Testing
import Foundation
@testable import TranscriberCore

/// The contract the Meetings window and the MCP server read the library through (#152): its value types, the rows a
/// `MeetingRecord` gives, the shared filter rules, and that a plain synchronous fake satisfies it — the window and the
/// server are built against such a fake while the index is built. Synthetic records only.
@Suite struct MeetingLibraryReadingTests {

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func record(_ file: String = "100000-weekly.json", day: String = "2026-01-05") throws -> MeetingRecord {
        let segments: [[String: Any]] = [
            ["start": 0.0, "end": 4.0, "speaker": "Ana", "source": "remote", "text": "the budget is approved"],
            ["start": 5.0, "end": 6.0, "speaker": "Ana", "source": "remote", "text": "noise", "filtered": true],
            ["start": 7.0, "end": 9.0, "speaker": "Local Speaker 1", "source": "local", "text": "good news"],
        ]
        let json: [String: Any] = ["metadata": ["language": "en", "capture_provenance": ["quality_anomaly_count": 1]],
                                   "segments": segments]
        return try MeetingRecord.make(json: json, transcript: URL(fileURLWithPath: "/r/\(day)/\(file)"),
                                      fileExists: { _ in true }, calendar: utc)
    }

    @Test func aListingIsTheRecordsRow() throws {
        let record = try record()
        let listing = MeetingListing(record, hasSummary: true)
        #expect(listing.key == record.key)
        #expect(listing.title == "weekly")
        #expect(listing.startedAt == record.startedAt)
        #expect(listing.durationSeconds == 9)
        #expect(listing.people.map(\.label) == ["Ana", "Local Speaker 1"])
        #expect(listing.hasSummary)
        #expect(listing.lineCount == 2, "visible lines only")
        let unnamed = MeetingListing(try self.record("100000.json"), hasSummary: false)
        #expect(unnamed.title == "Unnamed recording")
        #expect(!unnamed.hasSummary)
    }

    @Test func aDetailAddsWhatTheHeaderShows() throws {
        let record = try record()
        let modified = Date(timeIntervalSince1970: 1_767_610_000), indexed = Date(timeIntervalSince1970: 1_767_620_000)
        let detail = MeetingDetail(record, hasSummary: false, sourceModifiedAt: modified, indexedAt: indexed)
        #expect(detail.listing == MeetingListing(record, hasSummary: false))
        #expect(detail.language == "en")
        #expect(detail.hiddenLines == 1)
        #expect(detail.quality == "1 capture anomaly recorded; audio may be affected")
        #expect(detail.audio == record.audio)
        #expect(detail.disclosure == record.disclosure)
        #expect(detail.sourceModifiedAt == modified)
        #expect(detail.indexedAt == indexed)
    }

    @Test func theIndexStatesHaveTheirWireNames() {
        #expect(LibraryStatus.State.current.rawValue == "current")
        #expect(LibraryStatus.State.building.rawValue == "building")
        #expect(LibraryStatus.State.folderUnreachable.rawValue == "folder_unreachable")
        #expect(MeetingMatchField.allCases.map(\.rawValue) == ["title", "people", "summary", "transcript"])
        #expect(MeetingSearchRequest.Sort.relevance.rawValue == "relevance")
        #expect(MeetingSearchRequest.Sort.date.rawValue == "date")
    }

    @Test func theRequestsDefaultsAreTheDocumentedOnes() {
        let search = MeetingSearchRequest(query: "budget")
        #expect(search.limit == 10 && search.hitsPerMeeting == 3 && search.sort == .relevance)
        #expect(search.person == nil && search.dates == MeetingDateRange())
        #expect(!search.prefixLastWord)
        let list = MeetingListRequest()
        #expect(list.limit == 20 && list.offset == 0 && list.person == nil && list.dates == MeetingDateRange())
        let lines = MeetingLinesRequest(key: try! #require(MeetingKey(rawValue: "2026-01-05/100000")))
        #expect(lines.fromLine == 0 && lines.maxLines == 300 && lines.startSeconds == nil && lines.endSeconds == nil)
    }

    /// `after` is inclusive, `before` exclusive; a meeting with no known start is outside any bounded range.
    @Test func aDateRangeIncludesItsStartAndNotItsEnd() {
        let start = Date(timeIntervalSince1970: 1_000), end = Date(timeIntervalSince1970: 2_000)
        let range = MeetingDateRange(after: start, before: end)
        #expect(range.contains(start))
        #expect(range.contains(Date(timeIntervalSince1970: 1_999)))
        #expect(!range.contains(end))
        #expect(!range.contains(Date(timeIntervalSince1970: 999)))
        #expect(!range.contains(nil))
        #expect(MeetingDateRange(after: start).contains(Date(timeIntervalSince1970: 5_000)))
        #expect(!MeetingDateRange(after: start).contains(nil))
        #expect(MeetingDateRange(before: end).contains(Date(timeIntervalSince1970: 0)))
        #expect(MeetingDateRange().contains(nil), "an unbounded range holds every meeting, dated or not")
        #expect(MeetingDateRange().isUnbounded && !range.isUnbounded)
    }

    /// The person filter matches a label whatever its case, accents or surrounding spaces — never a part of it.
    @Test func aPersonMatchesIgnoringCaseAndAccents() {
        let person = MeetingRecord.Person(label: "José Álvarez", isNamed: true, source: "remote", seconds: 3)
        #expect(person.matches(person: "jose alvarez"))
        #expect(person.matches(person: "  JOSÉ ÁLVAREZ "))
        #expect(!person.matches(person: "José"))
        #expect(!person.matches(person: ""))
        #expect(MeetingRecord.Person(label: "ＡＮＡ", isNamed: true, source: "", seconds: 1).matches(person: "ana"), "full-width letters")
        #expect(!MeetingRecord.Person(label: " ", isNamed: true, source: "", seconds: 1).matches(person: ""),
                "an empty filter names nobody, even a blank label")
        #expect(MeetingListing(try! record(), hasSummary: false).includes(person: "ana"))
        #expect(!MeetingListing(try! record(), hasSummary: false).includes(person: "Marc"))
    }

    // MARK: - A fake satisfies it

    /// A synchronous, in-memory library: what the window and the MCP server's tests stand on.
    private struct FakeLibrary: MeetingLibraryReading {
        let records: [MeetingRecord]

        func status() -> LibraryStatus {
            LibraryStatus(state: .current, meetings: records.count, onDisk: records.count,
                          newestMeetingAt: records.compactMap(\.startedAt).max(), checkedAt: nil, unreadRecordings: 0,
                          searchAvailable: false)
        }
        func list(_ request: MeetingListRequest) -> MeetingListPage {
            let rows = records.map { MeetingListing($0, hasSummary: false) }
                .filter { request.dates.contains($0.startedAt) && (request.person.map($0.includes(person:)) ?? true) }
                .sorted { $0.key > $1.key }
            return MeetingListPage(meetings: Array(rows.dropFirst(request.offset).prefix(request.limit)), total: rows.count)
        }
        func search(_ request: MeetingSearchRequest) throws -> [MeetingSearchResult] { throw MeetingLibraryError.searchUnavailable }
        func meeting(_ key: MeetingKey) -> MeetingLookup<MeetingDetail> {
            MeetingKey.resolve(key, among: records.map(\.key)).map { found in
                MeetingDetail(records.first { $0.key == found }!, hasSummary: false, sourceModifiedAt: nil, indexedAt: nil)
            }
        }
        func lines(_ request: MeetingLinesRequest) -> MeetingLookup<MeetingLinesPage> {
            MeetingKey.resolve(request.key, among: records.map(\.key)).map { found in
                let record = records.first { $0.key == found }!
                let lines = record.lines.filter { $0.ordinal >= request.fromLine }
                let page = Array(lines.prefix(request.maxLines))
                return MeetingLinesPage(key: found, totalLines: record.lines.count, lines: page,
                                        nextFromLine: lines.count > page.count ? page.last.map { $0.ordinal + 1 } : nil,
                                        hiddenLines: record.hiddenLineCount, sourceModifiedAt: nil)
            }
        }
        func summary(of key: MeetingKey) -> MeetingLookup<MeetingSummaryText> {
            MeetingKey.resolve(key, among: records.map(\.key)).map {
                MeetingSummaryText(key: $0, hasSummary: false, modifiedAt: nil, markdown: nil)
            }
        }
        func people(limit: Int) -> [PersonListing] { [] }
    }

    @Test func aSynchronousFakeServesTheContract() async throws {
        let library: any MeetingLibraryReading = FakeLibrary(records: [try record(), try record("110000-later.json")])
        #expect(try await library.status().meetings == 2)
        let page = try await library.list(MeetingListRequest(limit: 1))
        #expect(page.total == 2 && page.meetings.map(\.title) == ["later"])
        let renamed = try #require(MeetingKey(rawValue: "2026-01-05/100000"))
        let detail = try await library.meeting(renamed)
        #expect(detail.value?.listing.title == "weekly")
        if case .found(_, let from) = detail { #expect(from == renamed) } else { Issue.record("expected the renamed meeting") }
        let lines = try await library.lines(MeetingLinesRequest(key: renamed, fromLine: 0, maxLines: 1))
        #expect(lines.value?.lines.map(\.ordinal) == [0])
        #expect(lines.value?.nextFromLine == 1)
        await #expect(throws: MeetingLibraryError.searchUnavailable) { try await library.search(MeetingSearchRequest(query: "x")) }
    }
}
