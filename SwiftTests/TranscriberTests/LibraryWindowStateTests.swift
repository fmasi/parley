import Foundation
import Testing
@testable import TranscriberCore

/// What the Meetings window shows for each state of the index (#152, spec §3 and §5): the list, the banners and the
/// footer, decided in Core from the index's status, whether Parley is idle, and what the recordings folder answered.
/// Never a silent wrong answer: an unreachable folder is never "No meetings", a paused index says it is paused.
@Suite struct LibraryWindowStateTests {
    private typealias S = LibraryWindowState
    private typealias T = LibraryWindowText
    private let gb = Locale(identifier: "en_GB")

    private func status(_ state: LibraryStatus.State = .current, meetings: Int = 0, onDisk: Int? = 0, unread: Int = 0,
                        checkedAt: Date? = Date(timeIntervalSince1970: 1_797_430_920), search: Bool = true) -> LibraryStatus {
        LibraryStatus(state: state, meetings: meetings, onDisk: onDisk, newestMeetingAt: nil, checkedAt: checkedAt,
                      unreadRecordings: unread, searchAvailable: search)
    }

    private func row(_ raw: String, title: String = "weekly") throws -> MeetingListing {
        MeetingListing(key: try #require(MeetingKey(rawValue: raw)), title: title, startedAt: nil, durationSeconds: 60,
                       people: [], hasSummary: false, lineCount: 3)
    }

    private func content(status: LibraryStatus?, error: MeetingLibraryError? = nil, pause: LibraryPause? = nil,
                         probe: LibraryRootProbe? = nil, rows: [MeetingListing] = [], query: String = "",
                         search: LibrarySearchPhase = .idle, failures: Int = 0) -> LibraryListContent {
        S.listContent(status: status, error: error, pause: pause, probe: probe, rows: rows, query: query, search: search,
                      failures: failures, locale: gb)
    }

    // MARK: - The list

    @Test func anEmptyCurrentLibraryIsNoMeetingsYet() {
        #expect(content(status: status()) == .empty)
    }

    @Test func nothingLoadedYetIsLoadingNeverEmpty() {
        #expect(content(status: nil) == .loading)
        #expect(content(status: status(meetings: 3, onDisk: 3)) == .loading, "rows not read yet are not an empty library")
    }

    @Test func anUnreachableFolderIsNeverNoMeetings() {
        #expect(content(status: status(.folderUnreachable)) == .unreachable)
        #expect(content(status: status(), probe: .missing) == .unreachable)
        #expect(content(status: status(), probe: .notAnswering) == .unreachable)
        #expect(content(status: status(.folderUnreachable), pause: .recording) == .unreachable)
    }

    @Test func theFirstBuildIsReadingNotEmpty() {
        #expect(content(status: status(.building, meetings: 0, onDisk: 214, unread: 214)) == .firstBuild(read: 0, of: 214))
        #expect(content(status: status(.current, onDisk: nil, checkedAt: nil)) == .firstBuild(read: 0, of: nil),
                "never listed: not known to be empty")
        #expect(content(status: nil, error: .indexMissing) == .firstBuild(read: 0, of: nil), "the app builds a missing index")
        #expect(content(status: nil, error: .indexUnreadable) == .firstBuild(read: 0, of: nil), "and rebuilds one it cannot read")
    }

    @Test func aPausedIndexSaysSoInsteadOfEmpty() {
        #expect(content(status: status(.building, meetings: 0, onDisk: 5, unread: 5), pause: .recording) == .paused(.recording))
        #expect(content(status: nil, error: .indexMissing, pause: .transcribing) == .paused(.transcribing))
        #expect(content(status: status(onDisk: nil, checkedAt: nil), pause: .recording) == .paused(.recording))
        #expect(content(status: status(), pause: .recording) == .empty, "a library known to be empty is empty, paused or not")
    }

    @Test func recordingsThatAllFailedAreNotAnEmptyLibrary() {
        #expect(content(status: status(onDisk: 2, unread: 2), failures: 2) == .noneReadable(2))
    }

    @Test func anIndexFromANewerParleySaysSo() {
        #expect(content(status: nil, error: .indexNewerThanThisBuild) == .failed(T.indexNewer))
    }

    @Test func rowsAreGroupedByMonthNewestFirst() throws {
        let rows = [try row("2026-12-16/140000-weekly"), try row("2026-12-01/090000"), try row("2026-11-30/170000-retro")]
        guard case .meetings(let sections) = content(status: status(meetings: 3, onDisk: 3), rows: rows) else {
            Issue.record("expected meetings")
            return
        }
        #expect(sections.map(\.title) == ["December 2026", "November 2026"])
        #expect(sections.map(\.id) == ["2026-12", "2026-11"])
        #expect(sections.map { $0.rows.map(\.key.rawValue) } == [["2026-12-16/140000-weekly", "2026-12-01/090000"], ["2026-11-30/170000-retro"]])
    }

    @Test func rowsShowEvenWhileTheFolderIsUnreachable() throws {
        let rows = [try row("2026-12-16/140000-weekly")]
        guard case .meetings = content(status: status(.folderUnreachable, meetings: 1), rows: rows) else {
            Issue.record("the rows the index kept are shown")
            return
        }
    }

    // MARK: - Search

    @Test func aQueryShowsResultsOrSaysWhatItSearched() throws {
        let hit = MeetingSearchResult(meeting: try row("2026-12-16/140000-weekly"), matchedIn: [.transcript], hits: [], summaryExcerpt: nil)
        #expect(content(status: status(meetings: 1, onDisk: 1), query: "budget", search: .running) == .searching)
        #expect(content(status: status(meetings: 1, onDisk: 1), query: "budget", search: .done([hit])) == .results([hit], more: false))
        #expect(content(status: status(meetings: 1, onDisk: 1), query: "budget", search: .done([]))
                == .noResults(T.noResults(query: "budget", read: nil, of: nil)))
        #expect(content(status: status(.building, meetings: 120, onDisk: 214, unread: 94), query: "budget", search: .done([]))
                == .noResults(T.noResults(query: "budget", read: 120, of: 214)))
        #expect(content(status: status(meetings: 1, onDisk: 1), query: "  ", search: .idle) == .loading,
                "a blank query is the list, not a search")
    }

    @Test func aFullPageOfResultsSaysThereIsMore() throws {
        let hits = try (0..<LibraryModel.searchLimit).map { index in
            MeetingSearchResult(meeting: try row(String(format: "2026-12-16/%06d", index)), matchedIn: [.title], hits: [], summaryExcerpt: nil)
        }
        #expect(content(status: status(meetings: 60, onDisk: 60), query: "a", search: .done(hits)) == .results(hits, more: true))
    }

    @Test func searchUnavailableAndTooLongAreSaid() {
        #expect(content(status: status(search: false), query: "budget", search: .idle) == .searchUnavailable)
        #expect(content(status: status(), query: "budget", search: .failed(.searchUnavailable)) == .searchUnavailable)
        #expect(content(status: status(), query: "budget", search: .failed(.searchTookTooLong)) == .searchTookTooLong)
    }

    // MARK: - Banners

    private func banners(_ status: LibraryStatus?, pause: LibraryPause? = nil, probe: LibraryRootProbe? = nil,
                         failures: Int = 0, skipped: Int = 0) -> [LibraryBanner] {
        S.banners(status: status, pause: pause, probe: probe, rootPath: "/Users/someone/Documents/Recordings",
                  failures: failures, skipped: skipped)
    }

    @Test func anUnreachableFolderGetsItsBannerWithTheLastRead() {
        let checked = Date(timeIntervalSince1970: 1_797_430_920)
        #expect(banners(status(.folderUnreachable, meetings: 4, checkedAt: checked)) == [.folderNotAnswering(lastRead: checked)])
        #expect(banners(status(meetings: 4, checkedAt: checked), probe: .notAnswering) == [.folderNotAnswering(lastRead: checked)])
        #expect(banners(status(.folderUnreachable, meetings: 4), probe: .missing)
                == [.folderMissing(path: "/Users/someone/Documents/Recordings")])
        #expect(banners(status(.folderUnreachable, meetings: 4), probe: .present).count == 1,
                "the folder lists, but the index judged it is not the library (an empty mount point): still said")
        #expect(banners(status(meetings: 4), probe: .present).isEmpty)
    }

    @Test func theFirstBuildBannerShowsOverRows() {
        #expect(banners(status(.building, meetings: 120, onDisk: 214, unread: 94)) == [.firstBuild(read: 120, of: 214)])
        #expect(banners(status(.building, meetings: 0, onDisk: 214, unread: 214)).isEmpty, "the list itself says it")
        #expect(banners(status(.building, meetings: 120, onDisk: 214, unread: 94), pause: .recording).isEmpty,
                "paused, not reading: the footer says it")
    }

    @Test func failuresSkippedAndNoSearchAreEachSaid() {
        #expect(banners(status(meetings: 3, onDisk: 5, unread: 2), failures: 2, skipped: 1) == [.unreadable(2), .skipped(1)])
        #expect(banners(status(meetings: 3, onDisk: 3, search: false)) == [.searchUnavailable])
    }

    // MARK: - Footer

    @Test func theFooterSaysTheIndexState() {
        #expect(S.footer(status: status(meetings: 214, onDisk: 214), error: nil, pause: nil) == "214 meetings · up to date")
        #expect(S.footer(status: status(meetings: 10, onDisk: 12, unread: 2), error: nil, pause: nil) == "10 meetings · 2 not searchable")
        #expect(S.footer(status: status(.building, meetings: 120, onDisk: 214, unread: 94), error: nil, pause: nil)
                == "120 meetings · reading 94 more")
        #expect(S.footer(status: status(.folderUnreachable, meetings: 214), error: nil, pause: nil)
                == "214 meetings · recordings folder not reachable")
        #expect(S.footer(status: status(meetings: 211, onDisk: 214, unread: 3), error: nil, pause: .recording)
                == "Updating paused while Parley records · 3 recordings to read")
        #expect(S.footer(status: nil, error: .indexMissing, pause: .recording) == "Updating paused while Parley records")
        #expect(S.footer(status: nil, error: .indexNewerThanThisBuild, pause: nil) == T.indexNewer)
        #expect(S.footer(status: nil, error: nil, pause: nil) == "")
    }

    // MARK: - Selection and the transcript's turns

    @Test func aSelectionFollowsARenamedMeeting() throws {
        let old = try #require(MeetingKey(rawValue: "2026-12-16/140000-weekly"))
        let renamed = try #require(MeetingKey(rawValue: "2026-12-16/140000-planning"))
        let other = try #require(MeetingKey(rawValue: "2026-12-16/090000"))
        #expect(S.follow(old, among: [other, renamed]) == renamed)
        #expect(S.follow(old, among: [old, other]) == old)
        #expect(S.follow(old, among: [other]) == old, "not on this page, or gone: the detail says which")
        #expect(S.follow(nil, among: [other]) == nil)
    }

    @Test func linesAreGroupedIntoTurns() {
        let lines = [
            MeetingRecord.Line(ordinal: 0, start: 0, end: 2, speaker: "Ana", source: "remote", text: "hello"),
            MeetingRecord.Line(ordinal: 2, start: 2, end: 4, speaker: "Ana", source: "remote", text: "again"),
            MeetingRecord.Line(ordinal: 3, start: 4, end: 6, speaker: "Ana", source: "local", text: "same name, other side"),
            MeetingRecord.Line(ordinal: 4, start: 6, end: 8, speaker: "Marc", source: "local", text: "hi"),
        ]
        let turns = S.turns(lines)
        #expect(turns.map(\.speaker) == ["Ana", "Ana", "Marc"])
        #expect(turns.map(\.id) == [0, 3, 4], "a turn is named by its first line")
        #expect(turns.map { $0.lines.map(\.ordinal) } == [[0, 2], [3], [4]])
        #expect(S.turns([]).isEmpty)
    }

    @Test func aStartInFlightPausesLikeARecording() {
        #expect(LibraryPause(.idle, startInFlight: true) == .recording, "the phase is still idle while the start runs")
        #expect(LibraryPause(.idle, startInFlight: false) == nil)
        #expect(LibraryPause(.transcribing(progress: ""), startInFlight: false) == .transcribing)
    }

    @Test func unreadRecordingsWhileIdleAreNeverNoMeetingsYet() {
        let status = LibraryStatus(state: .current, meetings: 0, onDisk: 3, newestMeetingAt: nil, checkedAt: nil,
                                   unreadRecordings: 3, searchAvailable: true)
        #expect(LibraryWindowState.listContent(status: status, error: nil, pause: nil, probe: .present, rows: [], query: "",
                                               search: .idle, failures: 0) == .firstBuild(read: 0, of: 3))
        #expect(LibraryWindowState.listContent(status: status, error: nil, pause: nil, probe: .present, rows: [], query: "",
                                               search: .idle, failures: 3) == .noneReadable(3))
    }

    @Test func unreadRecordingsWithNoPassRunningSayTheyAreNotReadNotReading() {
        let status = LibraryStatus(state: .current, meetings: 0, onDisk: 3, newestMeetingAt: nil, checkedAt: nil,
                                   unreadRecordings: 3, searchAvailable: true)
        #expect(LibraryWindowState.listContent(status: status, error: nil, pause: nil, probe: .present, rows: [], query: "",
                                               search: .idle, failures: 0, indexing: false) == .notReadYet(3),
                "never 'Reading … 0 of 3' when nothing is reading")
        #expect(LibraryWindowState.listContent(status: status, error: nil, pause: nil, probe: .present, rows: [], query: "",
                                               search: .idle, failures: 0, indexing: true) == .firstBuild(read: 0, of: 3))
        #expect(LibraryWindowText.notReadYet(3) == "3 recordings haven’t been read yet.")
        #expect(LibraryWindowText.notReadYet(1) == "1 recording hasn’t been read yet.")
    }
}
