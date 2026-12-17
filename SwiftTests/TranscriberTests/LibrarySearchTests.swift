import Foundation
import Testing
@testable import TranscriberCore

/// Searching the library index (#152): which meetings match, in what order, and where in each. The index holds visible
/// lines only, so a flagged line can never be found. Synthetic meetings in a temporary database.
@Suite struct LibrarySearchTests {

    private typealias F = LibraryFixture

    private static func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    private let review = "2026-03-02/100000-budget review", weekly = "2026-03-05/090000-weekly"
    private let unnamed = "2026-03-09/140000", kickoff = "2026-03-10/110000-rollout", tokyo = "2026-03-11/100000-東京"

    /// Five meetings; the caller removes the folder.
    private func library() throws -> (database: LibraryDatabase, folder: URL) {
        let folder = try F.temporaryFolder("library-search")
        let database = try F.database(in: folder)
        try database.replace(try F.entry(review, [
            F.line("Ana", "we approved the rollout for March", at: 0),
            F.line("Marc", "the vendor contract is signed", at: 3, source: "local"),
            F.line("Ana", "secret flagged words", at: 6, filtered: true),
            F.line("Marc", "next the hiring plan", at: 9, source: "local"),
        ], recordedAt: Self.date("2026-03-02T10:00:00Z"), summary: "## Decisions\nThe rollout was approved and the vendor is chosen."),
                             indexedAt: F.indexedAt)
        try database.replace(try F.entry(weekly, [
            F.line("José Álvarez", "the budget is tight this quarter", at: 0),
            F.line("Remote Speaker 2", "the rollout slips to April", at: 3),
            F.line("Local Speaker 1", "we need a café near the office", at: 6, source: "local"),
        ], recordedAt: Self.date("2026-03-05T09:00:00Z")), indexedAt: F.indexedAt)
        try database.replace(try F.entry(unnamed, [
            F.line("Ana", "nothing about money here", at: 0),
            F.line("Ana", "rollout rollout rollout", at: 3),
            F.line("Ana", "the rollout plan", at: 6),
            F.line("Ana", "rollout again", at: 9),
        ], recordedAt: Self.date("2026-03-09T14:00:00Z"), summary: "Budget was not discussed."), indexedAt: F.indexedAt)
        try database.replace(try F.entry(kickoff, [F.line("Søren", "kickoff", at: 0)], recordedAt: Self.date("2026-03-10T11:00:00Z")),
                             indexedAt: F.indexedAt)
        try database.replace(try F.entry(tokyo, [
            F.line("Yuki", "今日は予算の話をします", at: 0),
            F.line("Yuki", "ประชุมงบประมาณวันนี้", at: 3),
        ], recordedAt: Self.date("2026-03-11T10:00:00Z")), indexedAt: F.indexedAt)
        return (database, folder)
    }

    private func found(_ database: LibraryDatabase, _ query: String, person: String? = nil, dates: MeetingDateRange = MeetingDateRange(),
                       sort: MeetingSearchRequest.Sort = .relevance, prefixLastWord: Bool = false) throws -> [String] {
        try database.search(MeetingSearchRequest(query: query, person: person, dates: dates, limit: 25, sort: sort,
                                                 prefixLastWord: prefixLastWord)).results.map(\.meeting.key.rawValue)
    }

    private func result(_ database: LibraryDatabase, _ query: String, in key: String, hits: Int = 3) throws -> MeetingSearchResult {
        let page = try database.search(MeetingSearchRequest(query: query, limit: 25, hitsPerMeeting: hits))
        return try #require(page.results.first { $0.meeting.key.rawValue == key })
    }

    private func marked(_ hit: MeetingLineHit) -> [String] {
        let characters = Array(hit.line.text)
        return hit.highlights.map { String(characters[$0]) }
    }

    // MARK: - Which meetings

    /// Every word must match somewhere in the meeting — not in one line.
    @Test func wordsInDifferentLinesFindTheMeeting() throws {
        let (database, folder) = try library()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(try found(database, "approved signed") == [review])
        #expect(try found(database, "budget signed") == [review], "one word in the name, one in a line")
        #expect(try found(database, "approved tight").isEmpty, "the words are in two meetings")
        #expect(try found(database, "approved zebra").isEmpty)
    }

    @Test func aPhraseMatchesItsWordsInOrder() throws {
        let (database, folder) = try library()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(try found(database, "\"vendor contract\"") == [review])
        #expect(try found(database, "\"contract vendor\"").isEmpty)
    }

    @Test func orMatchesEitherWord() throws {
        let (database, folder) = try library()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(Set(try found(database, "hiring OR café")) == [review, weekly])
        #expect(try found(database, "hiring OR café signed") == [review])
    }

    /// No stemming: a word finds itself; a star, or the word being typed in the window, finds what starts with it.
    @Test func aPrefixNeedsAStar() throws {
        let (database, folder) = try library()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(try found(database, "appro*") == [review])
        #expect(try found(database, "appro").isEmpty)
        #expect(try found(database, "the appro", prefixLastWord: true) == [review])
        #expect(try found(database, "sø*") == [kickoff], "Søren, a person")
        #expect(try found(database, "sl* OR si*") == [weekly, review], "a line each (slips, signed), newest first")
        #expect(try found(database, "s*").isEmpty, "one letter is a word, and no line holds the word s")
    }

    /// A search has a bound: past it the caller is told so — never a partial answer that looks whole.
    @Test func aSearchPastItsBoundSaysSo() throws {
        let (database, folder) = try library()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(throws: MeetingLibraryError.searchTookTooLong) {
            try database.search(MeetingSearchRequest(query: "rollout", limit: 25), deadlineSeconds: -1)
        }
        #expect(try found(database, "rollout").count == 4, "the next search is not affected")
    }

    @Test func caseAndAccentsDoNotMatter() throws {
        let (database, folder) = try library()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(try found(database, "cafe") == [weekly])
        #expect(try found(database, "CAFÉ") == [weekly])
        #expect(try found(database, "alvarez") == [weekly])
        #expect(try result(database, "ÁLVAREZ", in: weekly).matchedIn == [.people])
        #expect(marked(try #require(try result(database, "cafe", in: weekly).hits.first)) == ["café"])
    }

    /// FTS5 syntax, quotes and punctuation in a query are data: never an error, never an operator.
    @Test(arguments: ["\"", "\"\"", "rollout\"", "NEAR(budget tight)", "title:rollout", "rollout NOT april", "rollout AND april",
                      "*", "^rollout", "-rollout", "(rollout", "rollout)", "{title}: rollout", "rollout + budget", "a\u{0}b", "'; DROP TABLE meetings; --",
                      "%", "_", "\\", "OR", "OR OR", "rollout OR", "😀", "ro*llout", String(repeating: "rollout ", count: 200)])
    func hostileInputIsOnlyText(_ query: String) throws {
        let (database, folder) = try library()
        defer { try? FileManager.default.removeItem(at: folder) }
        let page = try database.search(MeetingSearchRequest(query: query, limit: 25))
        #expect(page.total == page.results.count)
        #expect(try database.query("SELECT count(*) FROM meetings") { $0.int(0) } == [5])
    }

    @Test func operatorsOtherThanOrAreWords() throws {
        let (database, folder) = try library()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(try found(database, "rollout NOT april").isEmpty, "NOT is a word nobody said beside those two")
        #expect(try found(database, "title:rollout").isEmpty, "not a column filter: the phrase \"title rollout\"")
        #expect(try found(database, "rollout\"") == [kickoff, review, unnamed, weekly], "a stray quote changes nothing")
        #expect(try found(database, "-rollout") == [kickoff, review, unnamed, weekly])
    }

    @Test func anEmptyQueryFindsNothing() throws {
        let (database, folder) = try library()
        defer { try? FileManager.default.removeItem(at: folder) }
        for query in ["", "   ", "***", "\"\"", ": -"] {
            let page = try database.search(MeetingSearchRequest(query: query))
            #expect(page.results.isEmpty && page.total == 0, "\(query)")
        }
    }

    /// The index holds what a person sees: a flagged line (noise, echo, a repeat) is never found.
    @Test func aFlaggedLineIsNeverFound() throws {
        let (database, folder) = try library()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(try found(database, "secret").isEmpty)
        #expect(try found(database, "flagged").isEmpty)
        #expect(try found(database, "words").isEmpty)
    }

    /// A pipeline label ("Remote Speaker 2") is not somebody's name: it is not searched as a person.
    @Test func aPipelineLabelIsNotAPersonToSearchFor() throws {
        let (database, folder) = try library()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(try found(database, "speaker").isEmpty)
        #expect(try found(database, "ana") == [unnamed, review], "a given name is")
    }

    // MARK: - Order, filters, paging

    /// 8 for the name, 4 for a person, 3 for the summary, up to 3 for the lines; ties newest first.
    @Test func theNameOutranksPeopleTheSummaryAndTheLines() throws {
        let (database, folder) = try library()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(try found(database, "rollout") == [kickoff, review, unnamed, weekly],
                "name; summary and one line; three lines; one line")
        #expect(try found(database, "budget") == [review, unnamed, weekly], "name; summary; a line")
        #expect(try found(database, "hiring OR april") == [weekly, review], "one line each: the newer meeting first")
        #expect(try found(database, "rollout", sort: .date) == [kickoff, unnamed, weekly, review])
    }

    @Test func thePersonAndDateFiltersNarrowTheResults() throws {
        let (database, folder) = try library()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(try found(database, "rollout", person: "ana") == [review, unnamed])
        #expect(try found(database, "rollout", person: "  JOSE   ALVAREZ ") == [weekly])
        #expect(try found(database, "rollout", person: "José").isEmpty, "a whole name, never a part of one")
        #expect(try found(database, "rollout", person: " ").isEmpty, "an empty name names nobody")
        #expect(try found(database, "rollout", person: "soren") == [kickoff])
        let range = MeetingDateRange(after: Self.date("2026-03-05T09:00:00Z"), before: Self.date("2026-03-10T11:00:00Z"))
        #expect(try found(database, "rollout", dates: range) == [unnamed, weekly], "after is inclusive, before is not")
        #expect(try found(database, "rollout", person: "ana", dates: range) == [unnamed])
    }

    @Test func resultsArePagedAndTheTotalCountsThemAll() throws {
        let (database, folder) = try library()
        defer { try? FileManager.default.removeItem(at: folder) }
        let request = MeetingSearchRequest(query: "rollout", limit: 3)
        let first = try database.search(request)
        #expect(first.results.map(\.meeting.key.rawValue) == [kickoff, review, unnamed])
        #expect(first.total == 4)
        let second = try database.search(request, offset: 3)
        #expect(second.results.map(\.meeting.key.rawValue) == [weekly])
        #expect(second.total == 4)
        let past = try database.search(request, offset: 4)
        #expect(past.results.isEmpty && past.total == 4)
        let none = try database.search(MeetingSearchRequest(query: "rollout", limit: 0))
        #expect(none.results.isEmpty && none.total == 4)
        #expect(try database.search(MeetingSearchRequest(query: "rollout", person: "ana", limit: 1)).total == 2, "the filters count too")
    }

    // MARK: - Where in the meeting

    @Test func aResultSaysWhereItMatched() throws {
        let (database, folder) = try library()
        defer { try? FileManager.default.removeItem(at: folder) }
        let inReview = try result(database, "rollout", in: review)
        #expect(inReview.matchedIn == [.summary, .transcript])
        #expect(inReview.summaryExcerpt?.contains("rollout") == true)
        #expect(inReview.meeting.title == "budget review" && inReview.meeting.hasSummary && inReview.meeting.lineCount == 3)
        #expect(inReview.meeting.people.map(\.label) == ["Ana", "Marc"])
        let inKickoff = try result(database, "rollout", in: kickoff)
        #expect(inKickoff.matchedIn == [.title] && inKickoff.hits.isEmpty && inKickoff.summaryExcerpt == nil)
        #expect(try result(database, "rollout", in: weekly).summaryExcerpt == nil, "no summary, no excerpt")
        #expect(try result(database, "budget", in: unnamed).matchedIn == [.summary])
    }

    /// A hit carries the visible line before and after it: a hidden line between them is skipped, not shown.
    @Test func aHitCarriesItsVisibleNeighbours() throws {
        let (database, folder) = try library()
        defer { try? FileManager.default.removeItem(at: folder) }
        let hit = try #require(try result(database, "vendor", in: review).hits.first)
        #expect(hit.line == MeetingRecord.Line(ordinal: 1, start: 3, end: 5, speaker: "Marc", source: "local", text: "the vendor contract is signed"))
        #expect(hit.before?.ordinal == 0 && hit.before?.text == "we approved the rollout for March")
        #expect(hit.after?.ordinal == 3, "line 2 is hidden")
        #expect(marked(hit) == ["vendor"])
        #expect(hit.highlights == [4..<10])

        let first = try #require(try result(database, "approved", in: review).hits.first)
        #expect(first.line.ordinal == 0 && first.before == nil && first.after?.ordinal == 1)
        let last = try #require(try result(database, "hiring", in: review).hits.first)
        #expect(last.line.ordinal == 3 && last.before?.ordinal == 1 && last.after == nil)
        #expect(marked(try #require(try result(database, "\"vendor contract\"", in: review).hits.first)) == ["vendor contract"])
    }

    /// The lines matching the most words first, then in the meeting's order; never more than asked for.
    @Test func theBestLinesComeFirst() throws {
        let (database, folder) = try library()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(try result(database, "rollout", in: unnamed, hits: 2).hits.map(\.line.ordinal) == [1, 2])
        #expect(try result(database, "rollout plan", in: unnamed).hits.map(\.line.ordinal) == [2, 1, 3], "line 2 holds both words")
        #expect(try result(database, "rollout plan", in: unnamed, hits: 0).hits.isEmpty)
        #expect(try result(database, "rollout", in: unnamed, hits: 10).hits.count == 3)
        #expect(marked(try #require(try result(database, "rollout", in: unnamed).hits.first)) == ["rollout", "rollout", "rollout"])
    }

    // MARK: - Scripts written without spaces

    @Test func chineseJapaneseAndThaiAreMatchedBySubstring() throws {
        let (database, folder) = try library()
        defer { try? FileManager.default.removeItem(at: folder) }
        let japanese = try result(database, "予算", in: tokyo)
        #expect(japanese.matchedIn == [.transcript])
        #expect(japanese.hits.map(\.line.ordinal) == [0])
        #expect(marked(try #require(japanese.hits.first)) == ["予算"])
        #expect(try #require(japanese.hits.first).after?.ordinal == 1)
        #expect(try result(database, "งบประมาณ", in: tokyo).hits.map(\.line.ordinal) == [1])
        #expect(try result(database, "東京", in: tokyo).matchedIn == [.title])
        #expect(try found(database, "予算 話") == [tokyo], "two substrings, both in the meeting")
        #expect(try found(database, "予算 budget").isEmpty)
        #expect(try found(database, "予算 OR hiring") == [tokyo, review])
        #expect(try found(database, "会議").isEmpty)
    }
}
