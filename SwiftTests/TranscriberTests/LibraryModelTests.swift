import Foundation
import Testing
@testable import TranscriberCore

/// The Meetings window's model (#152, spec §4.5), driven against a fake library, a fake detail reader and a fake player:
/// what it asks the index and when, paging, the search debounce, the selection and its detail, the gate (paused while
/// Parley records), playback that stops the moment a recording starts.
@MainActor @Suite struct LibraryModelTests {
    private typealias F = LibraryFixture
    private static let root = URL(fileURLWithPath: "/lib", isDirectory: true)

    // MARK: - Harness

    @MainActor private final class Harness {
        let library = FakeWindowLibrary()
        let details = FakeDetails()
        let player = FakePlayer()
        let sleeper: ManualSleeper?
        var reconciles: [LibraryReconcile.Scope] = []
        let settles = Counter()
        let indexing = IndexingFlag()
        let passes = PassFeed()
        /// Summarize (owner feedback, 0.13.0-beta.1): the config the window reads, and the summaries it asked for.
        var config: Config?
        let summaries = SummaryCalls()
        var inFlight: Set<URL> = []
        lazy var model: LibraryModel = LibraryModel(sources: LibraryModel.Sources(
            library: library, details: details, player: player,
            reconcile: { [unowned self] scope in reconciles.append(scope) },
            settled: { [settles] in settles.increment() },
            isIndexing: { [indexing] in indexing.value },
            passesEnded: { [passes] in passes.stream() },
            sleep: { [sleeper] duration in
                if let sleeper { try await sleeper.sleep(duration) }
            },
            summaryConfig: { [unowned self] in config },
            summaries: MeetingSummaryRunner(inUse: TranscriptsInUse(), summarize: { [summaries] transcript, _, _ in await summaries.run(transcript) }),
            isSessionInFlight: { [unowned self] transcript in inFlight.contains(transcript) }), locale: Locale(identifier: "en_GB"), timeZone: TimeZone(identifier: "UTC")!)

        init(manualSleep: Bool = false) {
            sleeper = manualSleep ? ManualSleeper() : nil
        }
    }

    private nonisolated static func listing(_ raw: String, title: String = "weekly") -> MeetingListing {
        MeetingListing(key: MeetingKey(rawValue: raw)!, title: title, startedAt: nil, durationSeconds: 60, people: [],
                       hasSummary: false, lineCount: 2)
    }

    private nonisolated static func meetings(_ count: Int) -> [MeetingListing] {
        (0..<count).map { listing(String(format: "2026-12-16/%06d", 235959 - $0)) }
    }

    private nonisolated static func status(_ state: LibraryStatus.State = .current, meetings: Int) -> LibraryStatus {
        LibraryStatus(state: state, meetings: meetings, onDisk: meetings, newestMeetingAt: nil, checkedAt: nil,
                      unreadRecordings: 0, searchAvailable: true)
    }

    // MARK: - Opening and paging

    @Test func openingAsksForAFullReconcileAndShowsTheLastIndexAtOnce() async {
        let h = Harness()
        h.library.meetings = Self.meetings(3)
        h.library.currentStatus = Self.status(meetings: 3)
        await h.model.open(root: Self.root)
        #expect(h.reconciles == [.all])
        #expect(h.model.rows.count == 3)
        #expect(h.model.footer == "3 meetings · up to date")
        await h.model.followTask?.value
        #expect(h.settles.value == 1, "it waits for the pass, then reads the index again")
        #expect(h.library.statusCalls >= 2)
        #expect(h.details.probes == [Self.root], "the folder is asked whether it is there, off the main thread")
    }

    @Test func rowsComeAPageAtATime() async {
        let h = Harness()
        h.library.meetings = Self.meetings(250)
        h.library.currentStatus = Self.status(meetings: 250)
        await h.model.open(root: Self.root)
        #expect(h.model.rows.count == LibraryModel.pageSize)
        await h.model.loadMore()
        #expect(h.model.rows.count == 200)
        await h.model.loadMore()
        #expect(h.model.rows.count == 250)
        let calls = h.library.listRequests.count
        await h.model.loadMore()
        #expect(h.library.listRequests.count == calls, "nothing more to load")
        #expect(h.model.rows.map(\.key) == Self.meetings(250).map(\.key), "in order, none twice")
    }

    @Test func aRefreshKeepsWhatWasPagedIn() async {
        let h = Harness()
        h.library.meetings = Self.meetings(250)
        h.library.currentStatus = Self.status(meetings: 250)
        await h.model.open(root: Self.root)
        await h.model.loadMore()
        await h.model.refresh()
        #expect(h.model.rows.count == 200)
    }

    // MARK: - Passes the window did not ask for (#152 PR 5 review)

    /// The index is kept current by triggers the window never sees (a recording finished, a rename, FSEvents, a mount).
    /// While it is open, every pass that ends is shown: the rows, the footer, and the folder asked again when it last did
    /// not answer. Closed, it reads nothing.
    @Test func everyPassThatEndsIsShownWhileTheWindowIsOpen() async {
        let h = Harness()
        h.library.meetings = Self.meetings(1)
        h.library.currentStatus = Self.status(meetings: 1)
        h.details.probeAnswer = .missing
        await h.model.open(root: Self.root)
        await h.model.followTask?.value
        #expect(h.model.banners == [.folderMissing(path: "/lib")])
        #expect(h.passes.listeners == 1)
        await h.model.open(root: Self.root)
        await h.model.followTask?.value
        #expect(h.passes.listeners == 1, "opened again: one listener")

        // The drive is back (a mount), and another meeting was recorded: a pass the window did not ask for.
        h.details.probeAnswer = .present
        h.library.meetings = Self.meetings(2)
        h.library.currentStatus = Self.status(meetings: 2)
        h.passes.announce()
        await eventually { h.model.rows.count == 2 && h.model.banners.isEmpty }
        #expect(h.model.rows.count == 2)
        #expect(h.model.footer == "2 meetings · up to date")
        #expect(h.model.banners.isEmpty, "the folder is asked again")

        h.model.close()
        await eventually { h.passes.listeners == 0 }
        #expect(h.passes.listeners == 0)
        let reads = h.library.statusCalls
        h.passes.announce()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(h.library.statusCalls == reads, "a closed window reads nothing")
    }

    /// A pass that ends as the window closes: nothing is read for a closed window.
    @Test func aPassThatEndsAsTheWindowClosesReadsNothing() async {
        let h = Harness()
        h.library.currentStatus = Self.status(meetings: 1)
        await h.model.open(root: Self.root)
        await h.model.followTask?.value
        let reads = h.library.statusCalls, probes = h.details.probes.count
        h.passes.announce()
        h.model.close()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(h.library.statusCalls == reads)
        #expect(h.details.probes.count == probes)
    }

    // MARK: - Search

    @Test func typingIsDebouncedAndOnlyTheLastQueryRuns() async {
        let h = Harness(manualSleep: true)
        h.library.meetings = Self.meetings(3)
        h.library.currentStatus = Self.status(meetings: 3)
        await h.model.open(root: Self.root)
        await h.model.followTask?.value
        h.model.setQuery("b")
        h.model.setQuery("bu")
        h.model.setQuery("bud")
        await eventually { h.sleeper!.pending == 3 }
        #expect(h.sleeper!.durations.allSatisfy { $0 == LibraryModel.searchDelay })
        #expect(h.library.searchRequests.isEmpty, "nothing runs before the pause in typing")
        h.sleeper!.releaseAll()
        await h.model.pendingSearch?.value
        #expect(h.library.searchRequests.map(\.query) == ["bud"])
        #expect(h.library.searchRequests.first?.prefixLastWord == true, "the word being typed is a prefix")
        #expect(h.library.searchRequests.first?.limit == LibraryModel.searchLimit)
    }

    @Test func aResultThatArrivesForAnOlderQueryIsDropped() async {
        let h = Harness()
        h.library.currentStatus = Self.status(meetings: 1)
        let slow = AsyncGate()
        h.library.onSearch = { request in if request.query == "old" { await slow.wait() } }
        h.library.searchResults = { request in
            [MeetingSearchResult(meeting: Self.listing("2026-12-16/140000-\(request.query)"), matchedIn: [.title], hits: [], summaryExcerpt: nil)]
        }
        await h.model.open(root: Self.root)
        await h.model.followTask?.value
        h.model.setQuery("old")
        await eventually { h.library.searchRequests.count == 1 }
        let older = h.model.pendingSearch
        h.model.setQuery("new")
        await h.model.pendingSearch?.value
        await slow.open()
        await older?.value
        guard case .done(let results) = h.model.search else {
            Issue.record("expected results")
            return
        }
        #expect(results.map(\.meeting.key.sessionId) == ["140000-new"])
    }

    @Test func clearingTheQueryIsTheListAgainWithoutASearch() async {
        let h = Harness()
        h.library.meetings = Self.meetings(2)
        h.library.currentStatus = Self.status(meetings: 2)
        await h.model.open(root: Self.root)
        h.model.setQuery("budget")
        await h.model.pendingSearch?.value
        h.model.setQuery("   ")
        await h.model.pendingSearch?.value
        #expect(h.library.searchRequests.count == 1)
        #expect(h.model.search == .idle)
        guard case .meetings = h.model.listContent else {
            Issue.record("the list again")
            return
        }
    }

    @Test func aSearchThatTakesTooLongIsSaidNotEmpty() async {
        let h = Harness()
        h.library.currentStatus = Self.status(meetings: 2)
        h.library.searchError = .searchTookTooLong
        await h.model.open(root: Self.root)
        h.model.setQuery("a")
        await h.model.pendingSearch?.value
        #expect(h.model.listContent == .searchTookTooLong)
    }

    // MARK: - Selection and the detail

    @Test func selectingAMeetingReadsItFromDiskAndComparesWithTheIndex() async throws {
        let h = Harness()
        let key = try F.key("2026-12-16/140000-weekly")
        let record = try F.record(key.rawValue, [F.line("Ana", "hello", at: 0)])
        h.library.meetings = [MeetingListing(record, hasSummary: false)]
        h.library.currentStatus = Self.status(meetings: 1)
        h.library.details[key] = MeetingDetail(record, hasSummary: false, source: SourceStamp(size: 1, modifiedNanoseconds: 1), indexedAt: nil)
        h.details.loads[key] = .loaded(MeetingDetailContent(record: record, source: SourceStamp(size: 9, modifiedNanoseconds: 9), summary: nil,
                                                            summarySource: nil, timeline: LibraryPlaybackTimeline(metadata: nil)))
        await h.model.open(root: Self.root)
        h.reconciles = []
        await h.model.select(key)
        guard case .loaded(let shown, _) = h.model.detail else {
            Issue.record("expected the detail")
            return
        }
        #expect(shown.title == "weekly")
        #expect(shown.changedSinceRead, "the file on disk is not the one the index read")
        #expect(h.reconciles == [.days(["2026-12-16"])], "that folder is queued")
        #expect(h.details.loadedKeys == [key])
    }

    @Test func aChangedRecordingIsReadAgainOnceTheIndexCaughtUp() async throws {
        let h = Harness()
        let key = try F.key("2026-12-16/140000-weekly")
        let record = try F.record(key.rawValue, [F.line("Ana", "hello", at: 0)])
        let onDisk = SourceStamp(size: 9, modifiedNanoseconds: 9)
        h.library.meetings = [MeetingListing(record, hasSummary: false)]
        h.library.currentStatus = Self.status(meetings: 1)
        h.library.details[key] = MeetingDetail(record, hasSummary: false, source: SourceStamp(size: 1, modifiedNanoseconds: 1), indexedAt: nil)
        h.details.loads[key] = .loaded(MeetingDetailContent(record: record, source: onDisk, summary: nil, summarySource: nil,
                                                            timeline: LibraryPlaybackTimeline(metadata: nil)))
        await h.model.open(root: Self.root)
        await h.model.followTask?.value
        await h.model.select(key)
        // The pass the window asked for reads the file: the index now holds what is on disk.
        h.library.details[key] = MeetingDetail(record, hasSummary: false, source: onDisk, indexedAt: nil)
        await h.model.followTask?.value
        guard case .loaded(let shown, _) = h.model.detail else {
            Issue.record("expected the detail")
            return
        }
        #expect(!shown.changedSinceRead, "the notice goes once the index caught up")
        #expect(h.details.loadedKeys == [key, key], "read again once, never in a loop")
    }

    @Test func theDetailSaysWhenTheFolderDoesNotAnswerOrTheFileIsGone() async throws {
        let h = Harness()
        let key = try F.key("2026-12-16/140000-weekly")
        h.library.currentStatus = Self.status(meetings: 1)
        await h.model.open(root: Self.root)
        h.details.loads[key] = .notAnswering
        await h.model.select(key)
        #expect(h.model.detail == .message(key, LibraryWindowText.detailNotAnswering))
        h.details.loads[key] = .gone
        await h.model.select(key)
        #expect(h.model.detail == .message(key, LibraryWindowText.detailGone))
    }

    @Test func onlyTheLastSelectionIsShown() async throws {
        let h = Harness()
        let first = try F.key("2026-12-16/140000-first"), second = try F.key("2026-12-16/150000-second")
        h.library.currentStatus = Self.status(meetings: 2)
        let slow = AsyncGate()
        h.details.onLoad = { key in if key == first { await slow.wait() } }
        h.details.loads[first] = .gone
        h.details.loads[second] = .notAnswering
        await h.model.open(root: Self.root)
        let older = Task { await h.model.select(first) }
        await eventually { h.details.loadedKeys.contains(first) }
        await h.model.select(second)
        await slow.open()
        await older.value
        #expect(h.model.detail == .message(second, LibraryWindowText.detailNotAnswering))
    }

    @Test func aSearchHitSelectsItsLine() async throws {
        let h = Harness()
        let key = try F.key("2026-12-16/140000-weekly")
        h.library.currentStatus = Self.status(meetings: 1)
        h.details.loads[key] = .gone
        await h.model.open(root: Self.root)
        await h.model.select(key, line: 7, highlights: [0..<3])
        #expect(h.model.selection == LibrarySelection(key: key, line: 7, highlights: [0..<3]))
    }

    @Test func theSelectionFollowsARenameOnRefresh() async throws {
        let h = Harness()
        let old = try F.key("2026-12-16/140000-weekly"), renamed = try F.key("2026-12-16/140000-planning")
        h.library.meetings = [Self.listing(old.rawValue)]
        h.library.currentStatus = Self.status(meetings: 1)
        h.details.loads[old] = .gone
        h.details.loads[renamed] = .gone
        await h.model.open(root: Self.root)
        await h.model.select(old)
        h.library.meetings = [Self.listing(renamed.rawValue, title: "planning")]
        await h.model.refresh()
        #expect(h.model.selection?.key == renamed)
    }

    @Test func comingBackToTheWindowRereadsTheSelectedMeeting() async throws {
        let h = Harness()
        let key = try F.key("2026-12-16/140000-weekly")
        h.library.meetings = [Self.listing(key.rawValue)]
        h.library.currentStatus = Self.status(meetings: 1)
        h.details.loads[key] = .gone
        await h.model.open(root: Self.root)
        await h.model.select(key)
        h.reconciles = []
        await h.model.windowBecameKey()
        #expect(h.reconciles == [.days(["2026-12-16"])], "a rename dialog may have changed it")
        #expect(h.details.loadedKeys == [key, key])
    }

    // MARK: - The gate and the folder

    @Test func whileRecordingTheWindowShowsTheLastIndexAndSaysItIsPaused() async {
        let h = Harness()
        h.library.meetings = Self.meetings(2)
        h.library.currentStatus = LibraryStatus(state: .current, meetings: 2, onDisk: 5, newestMeetingAt: nil, checkedAt: nil,
                                                unreadRecordings: 3, searchAvailable: true)
        h.model.setActivity(.recording(since: Date(timeIntervalSince1970: 0)))
        await h.model.open(root: Self.root)
        #expect(h.model.rows.count == 2, "the last index is still listed")
        #expect(h.model.footer == "Updating paused while Parley records · 3 recordings to read")
        #expect(h.model.recordingSince == Date(timeIntervalSince1970: 0))
        h.model.setActivity(.transcribing(progress: "1/2"))
        #expect(h.model.footer == "Updating paused while Parley transcribes · 3 recordings to read")
        #expect(h.model.recordingSince == nil)
        h.model.setActivity(.idle)
        #expect(h.model.pause == nil)
    }

    @Test func tryAgainAsksTheFolderAndTheIndexAgain() async {
        let h = Harness()
        h.library.currentStatus = LibraryStatus(state: .folderUnreachable, meetings: 0, onDisk: nil, newestMeetingAt: nil,
                                                checkedAt: nil, unreadRecordings: 0, searchAvailable: true)
        h.details.probeAnswer = .notAnswering
        await h.model.open(root: Self.root)
        #expect(h.model.listContent == .unreachable)
        #expect(h.model.banners == [.folderNotAnswering(lastRead: nil)])
        h.details.probeAnswer = .present
        h.library.currentStatus = Self.status(meetings: 0)
        await h.model.tryAgain()
        await h.model.followTask?.value
        #expect(h.reconciles == [.all, .all])
        #expect(h.details.probes.count == 2)
        #expect(h.model.listContent == .empty)
    }

    @Test func failuresAndSkippedFilesAreListedNotHidden() async throws {
        let h = Harness()
        h.library.currentStatus = Self.status(meetings: 1)
        h.library.failureList = [LibraryFailure(key: try F.key("2026-12-16/100000"), reason: .notJSON, source: nil, seenAt: nil)]
        h.library.skippedList = [LibrarySkippedFile(day: "2026-12-16", name: "Weekly sync.json")]
        await h.model.open(root: Self.root)
        #expect(h.model.banners == [.unreadable(1), .skipped(1)])
        #expect(h.model.problems == [
            LibraryProblem(relativePath: "2026-12-16/100000.json", reason: LibraryWindowText.failureReason(.notJSON)),
            LibraryProblem(relativePath: "2026-12-16/Weekly sync.json", reason: LibraryWindowText.skippedReason),
        ])
    }

    @Test func aFirstBuildIsFollowedUntilItIsDone() async {
        let h = Harness(manualSleep: true)
        h.indexing.value = true
        h.library.currentStatus = LibraryStatus(state: .building, meetings: 10, onDisk: 30, newestMeetingAt: nil, checkedAt: nil,
                                                unreadRecordings: 20, searchAvailable: true)
        await h.model.open(root: Self.root)
        await eventually { h.sleeper!.pending == 1 }
        #expect(h.sleeper!.durations == [LibraryModel.buildingRefresh])
        let before = h.library.statusCalls
        h.library.currentStatus = Self.status(meetings: 30)
        h.sleeper!.releaseAll()
        await eventually { h.library.statusCalls > before }
        await h.model.buildingTask?.value
        #expect(h.sleeper!.pending == 0, "current: no further refresh")
        h.model.close()
    }

    @Test func nothingIsFollowedWhilePaused() async {
        let h = Harness(manualSleep: true)
        h.indexing.value = true
        h.library.currentStatus = LibraryStatus(state: .building, meetings: 10, onDisk: 30, newestMeetingAt: nil, checkedAt: nil,
                                                unreadRecordings: 20, searchAvailable: true)
        h.model.setActivity(.recording(since: Date()))
        await h.model.open(root: Self.root)
        #expect(h.model.buildingTask == nil, "no pass can run while recording: nothing to follow")
    }

    // MARK: - Playback

    @Test func playingFromALinePlaysThePlannedAudio() async throws {
        let h = Harness()
        await h.model.open(root: Self.root)   // playback is the open window's
        let item = LibraryPlayback.Item(url: URL(fileURLWithPath: "/lib/a.m4a"), from: 12)
        h.details.plan = .items([item])
        await h.model.play(from: 12, timeline: LibraryPlaybackTimeline(metadata: nil), audio: .available)
        #expect(h.player.played == [[item]])
        #expect(h.model.playbackMessage == nil)
        h.details.plan = .nothingHere
        await h.model.play(from: 12, timeline: LibraryPlaybackTimeline(metadata: nil), audio: .available)
        #expect(h.model.playbackMessage == LibraryWindowText.noAudioHere)
        h.details.plan = .notAnswering
        await h.model.play(from: 12, timeline: LibraryPlaybackTimeline(metadata: nil), audio: .available)
        #expect(h.model.playbackMessage == LibraryWindowText.audioNotAnswering)
        #expect(h.player.played.count == 1)
    }

    @Test func aRecordingThatStartsStopsPlaybackAndNothingPlaysWhileItRuns() async {
        let h = Harness()
        await h.model.open(root: Self.root)   // playback is the open window's
        h.details.plan = .items([LibraryPlayback.Item(url: URL(fileURLWithPath: "/lib/a.m4a"), from: 0)])
        await h.model.play(from: 0, timeline: LibraryPlaybackTimeline(metadata: nil), audio: .available)
        #expect(h.player.stops == 0)
        h.model.setActivity(.recording(since: Date()))
        #expect(h.player.stops == 1, "the moment a recording starts")
        await h.model.play(from: 0, timeline: LibraryPlaybackTimeline(metadata: nil), audio: .available)
        #expect(h.player.played.count == 1, "refused while recording")
        #expect(h.model.playbackMessage == LibraryWindowText.playOffWhileRecording)
        #expect(h.details.plans == 1, "not even planned")
    }

    @Test func aRecordingThatStartsWhileThePlanIsMadeIsNotPlayedOver() async {
        let h = Harness()
        await h.model.open(root: Self.root)   // playback is the open window's
        let planning = AsyncGate()
        h.details.onPlan = { await planning.wait() }
        h.details.plan = .items([LibraryPlayback.Item(url: URL(fileURLWithPath: "/lib/a.m4a"), from: 0)])
        let play = Task { await h.model.play(from: 0, timeline: LibraryPlaybackTimeline(metadata: nil), audio: .available) }
        await eventually { h.details.plans == 1 }
        h.model.setActivity(.recording(since: Date()))
        await planning.open()
        await play.value
        #expect(h.player.played.isEmpty, "the tap would record it")
        #expect(h.model.playbackMessage == LibraryWindowText.playOffWhileRecording)
    }

    @Test func aWindowClosedWhileThePlanIsMadePlaysNothing() async {
        let h = Harness()
        await h.model.open(root: Self.root)
        let planning = AsyncGate()
        h.details.onPlan = { await planning.wait() }
        h.details.plan = .items([LibraryPlayback.Item(url: URL(fileURLWithPath: "/lib/a.m4a"), from: 0)])
        let play = Task { await h.model.play(from: 0, timeline: LibraryPlaybackTimeline(metadata: nil), audio: .available) }
        await eventually { h.details.plans == 1 }
        h.model.close()
        await planning.open()
        await play.value
        #expect(h.player.played.isEmpty, "nothing plays for a window that is gone: it could outlive it into a recording")
        #expect(!h.model.isPlaying)
    }

    @Test func aClosedWindowFollowsNoBuild() async {
        let h = Harness(manualSleep: true)
        h.indexing.value = true
        h.library.currentStatus = LibraryStatus(state: .building, meetings: 10, onDisk: 30, newestMeetingAt: nil, checkedAt: nil,
                                                unreadRecordings: 20, searchAvailable: true)
        await h.model.open(root: Self.root)
        #expect(h.model.buildingTask != nil)
        h.model.close()
        await h.model.refresh()
        #expect(h.model.buildingTask == nil, "nothing runs for a window that is not open")
        h.sleeper!.releaseAll()
    }

    @Test func aCurrentIndexIsNotFollowed() async {
        let h = Harness(manualSleep: true)
        h.indexing.value = true
        h.library.currentStatus = Self.status(meetings: 3)
        await h.model.open(root: Self.root)
        await h.model.followTask?.value
        #expect(h.model.buildingTask == nil, "no timer once the index is current")
        #expect(h.sleeper!.pending == 0)
        h.model.close()
        h.sleeper!.releaseAll()
    }

    @Test func theReturnToIdleAsksForAFullReconcileOnlyWhileOpen() async {
        let h = Harness()
        h.library.currentStatus = Self.status(meetings: 0)
        await h.model.open(root: Self.root)
        h.model.setActivity(.recording(since: Date()))
        h.model.setActivity(.idle)
        #expect(h.reconciles == [.all, .all])
        h.model.close()
        h.model.setActivity(.recording(since: Date()))
        h.model.setActivity(.idle)
        #expect(h.reconciles == [.all, .all], "a closed window asks for nothing")
    }

    @Test func closingDropsATypedSearch() async {
        let h = Harness(manualSleep: true)
        h.library.currentStatus = Self.status(meetings: 0)
        await h.model.open(root: Self.root)
        await h.model.followTask?.value
        h.model.setQuery("budget")
        await eventually { h.sleeper!.pending == 1 }
        let pending = h.model.pendingSearch
        h.model.close()
        h.sleeper!.releaseAll()
        await pending?.value
        #expect(h.library.searchRequests.isEmpty, "a closed window runs no search")
    }

    // MARK: - #152 review

    @Test func aStartThatIsOnlyInFlightStopsPlaybackAndRefusesPlay() async {
        let h = Harness()
        await h.model.open(root: Self.root)   // playback is the open window's
        h.details.plan = .items([LibraryPlayback.Item(url: URL(fileURLWithPath: "/lib/a.m4a"), from: 0)])
        await h.model.play(from: 0, timeline: LibraryPlaybackTimeline(metadata: nil), audio: .available)
        h.model.captureWillStart()
        #expect(h.player.stops == 1, "before the helper is asked to capture")
        #expect(h.model.pause == .recording)
        #expect(h.model.playDecision(audio: .available, timeline: LibraryPlaybackTimeline(metadata: nil))
                == .disabled(LibraryWindowText.playOffWhileRecording))
        h.model.setActivity(.idle, startInFlight: true)
        #expect(h.model.pause == .recording, "still idle by phase, still starting")
        h.model.setActivity(.idle, startInFlight: false)
        #expect(h.model.pause == nil, "a start that failed gives playback back")
    }

    @Test func aNewQueryAfterNoResultsSaysSearchingNotNoMatch() async {
        let h = Harness(manualSleep: true)
        h.library.currentStatus = Self.status(meetings: 3)
        h.library.meetings = Self.meetings(3)
        await h.model.open(root: Self.root)
        await h.model.followTask?.value
        h.model.setQuery("zz")
        await eventually { h.sleeper!.pending == 1 }
        let first = h.model.pendingSearch
        h.sleeper!.releaseAll()
        await first?.value
        #expect(h.model.listContent == .noResults(LibraryWindowText.noResults(query: "zz", read: nil, of: nil)))
        h.model.setQuery("budget")
        #expect(h.model.listContent == .searching, "its search has not run yet")
        h.model.close()
        h.sleeper!.releaseAll()
    }

    @Test func aMissingIndexIsFollowedWhileItIsBuilt() async {
        let h = Harness(manualSleep: true)
        h.library.currentStatus = nil   // no index file yet: status() throws indexMissing
        h.indexing.value = true
        await h.model.open(root: Self.root)
        await eventually { h.sleeper!.pending == 1 }
        #expect(h.model.buildingTask != nil, "the first pass is creating the index")
        h.model.close()
        h.sleeper!.releaseAll()
    }

    @Test func aPassThatEndedStopsTheProgressPoll() async {
        let h = Harness(manualSleep: true)
        h.library.currentStatus = LibraryStatus(state: .building, meetings: 10, onDisk: 30, newestMeetingAt: nil, checkedAt: nil,
                                                unreadRecordings: 20, searchAvailable: true)
        h.indexing.value = false   // the pass failed: the index still says building, nothing is running
        await h.model.open(root: Self.root)
        await h.model.followTask?.value
        #expect(h.model.buildingTask == nil)
        #expect(h.sleeper!.pending == 0, "no 1 Hz poll for a pass that is not running")
        h.model.close()
    }

    @Test func comingBackToTheWindowKeepsTheMeetingOnScreenWhileItIsReadAgain() async throws {
        let h = Harness()
        let key = try F.key("2026-12-16/140000-weekly")
        let record = try F.record(key.rawValue, [F.line("Ana", "hello", at: 0)])
        let stamp = SourceStamp(size: 1, modifiedNanoseconds: 1)
        h.library.meetings = [MeetingListing(record, hasSummary: false)]
        h.library.currentStatus = Self.status(meetings: 1)
        h.library.details[key] = MeetingDetail(record, hasSummary: false, source: stamp, indexedAt: nil)
        h.details.loads[key] = .loaded(MeetingDetailContent(record: record, source: stamp, summary: nil, summarySource: nil,
                                                            timeline: LibraryPlaybackTimeline(metadata: nil)))
        await h.model.open(root: Self.root)
        await h.model.select(key)
        let reading = AsyncGate()
        h.details.onLoad = { _ in await reading.wait() }
        let back = Task { await h.model.windowBecameKey() }
        await eventually { h.details.loadedKeys.count == 2 }
        guard case .loaded = h.model.detail else {
            Issue.record("the meeting on screen went blank while it was read again: \(h.model.detail)")
            await reading.open()
            await back.value
            return
        }
        await reading.open()
        await back.value
    }

    @Test func aPlaybackThatFailsIsSaid() async {
        let h = Harness()
        await h.model.open(root: Self.root)   // playback is the open window's
        h.details.plan = .items([LibraryPlayback.Item(url: URL(fileURLWithPath: "/lib/a.m4a"), from: 0)])
        await h.model.play(from: 0, timeline: LibraryPlaybackTimeline(metadata: nil), audio: .available)
        #expect(h.model.isPlaying)
        h.model.playbackFailed()
        #expect(!h.model.isPlaying)
        #expect(h.model.playbackMessage == LibraryWindowText.playbackFailed)
    }

    @Test func anotherRecordingsFolderClearsTheSelection() async throws {
        let h = Harness()
        let key = try F.key("2026-12-16/140000-weekly")
        h.library.currentStatus = Self.status(meetings: 0)
        await h.model.open(root: Self.root)
        await h.model.select(key)
        #expect(h.model.selection?.key == key)
        await h.model.open(root: Self.root)
        #expect(h.model.selection?.key == key, "the same folder keeps it")
        let elsewhere = URL(fileURLWithPath: "/Volumes/Other/Recordings", isDirectory: true)
        await h.model.open(root: elsewhere)
        #expect(h.model.root == elsewhere)
        #expect(h.model.selection == nil)
        #expect(h.model.detail == .none)
    }

    // MARK: - Summarize / Regenerate (owner feedback, 0.13.0-beta.1)

    private static func localConfig() -> Config {
        var config = Config.default
        config.summary = SummaryConfig(enabled: true, endpoint: "http://localhost:1234", model: "m")
        return config
    }

    /// A meeting on screen with no summary, the window open over `root`.
    private func showing(_ h: Harness, _ raw: String = "2026-12-16/140000-weekly") async throws -> MeetingKey {
        let key = try F.key(raw)
        let record = try F.record(key.rawValue, [F.line("Ana", "hello", at: 0)])
        h.library.meetings = [MeetingListing(record, hasSummary: false)]
        h.library.currentStatus = Self.status(meetings: 1)
        h.details.loads[key] = .loaded(MeetingDetailContent(record: record, source: SourceStamp(size: 1, modifiedNanoseconds: 1), summary: nil,
                                                            summarySource: nil, timeline: LibraryPlaybackTimeline(metadata: nil)))
        h.library.details[key] = MeetingDetail(record, hasSummary: false, source: SourceStamp(size: 1, modifiedNanoseconds: 1), indexedAt: nil)
        await h.model.open(root: Self.root)
        await h.model.followTask?.value
        await h.model.select(key)
        return key
    }

    @Test func summarizeRunsOnTheTranscriptThenTheIndexAndThePaneReadItAgain() async throws {
        let h = Harness()
        h.config = Self.localConfig()
        let key = try await showing(h)
        h.reconciles = []
        let reads = h.details.loadedKeys.count
        await h.model.summarize(key)
        #expect(h.summaries.transcripts == [key.transcript(in: Self.root)])
        #expect(h.model.summaryRun == nil, "done: nothing running, nothing failed")
        #expect(h.reconciles.contains(.days(["2026-12-16"])), "the index reads the new summary")
        #expect(h.details.loadedKeys.count > reads, "the pane shows it")
    }

    @Test func oneSummaryAtATimeAndTheRunningOneSaysSo() async throws {
        let h = Harness()
        h.config = Self.localConfig()
        let key = try await showing(h)
        let other = try F.key("2026-12-16/150000-planning")
        let gate = AsyncGate()
        h.summaries.gate = gate
        let first = Task { await h.model.summarize(key) }
        await eventually { h.summaries.transcripts.count == 1 }
        #expect(h.model.summaryRun == MeetingSummaryRun(key: key, state: .running))
        #expect(h.model.summaryOffer(for: key, hasSummary: false).isRunning)
        #expect(h.model.summaryOffer(for: other, hasSummary: false).note == LibraryWindowText.summaryAnotherRunning)
        await h.model.summarize(other)
        await h.model.summarize(key)
        #expect(h.summaries.transcripts.count == 1, "refused while one runs")
        await gate.open()
        await first.value
        #expect(h.model.summaryRun == nil)
    }

    @Test func aFailureIsShownWithTheProvidersReason() async throws {
        let h = Harness()
        h.config = Self.localConfig()
        let key = try await showing(h)
        h.summaries.outcome = .failed("Couldn't reach the summary endpoint — is your model server running?")
        await h.model.summarize(key)
        #expect(h.model.summaryRun == MeetingSummaryRun(key: key, state: .failed("Couldn't reach the summary endpoint — is your model server running?")))
        #expect(h.model.summaryOffer(for: key, hasSummary: false).failure
            == LibraryWindowText.summaryFailed("Couldn't reach the summary endpoint — is your model server running?"))
        h.summaries.outcome = .cancelled
        await h.model.summarize(key)
        #expect(h.model.summaryRun == nil, "a cancel is no failure")
    }

    @Test func aRouteThatChangedBeforeTheRunIsSaidNotSkippedSilently() async throws {
        let h = Harness()
        h.config = Self.localConfig()
        let key = try await showing(h)
        h.summaries.outcome = .skipped
        await h.model.summarize(key)
        #expect(h.model.summaryRun?.key == key)
        guard case .failed(let why)? = h.model.summaryRun?.state else {
            Issue.record("expected the reason")
            return
        }
        #expect(!why.isEmpty)
    }

    @Test func nothingIsSentWhileParleyIsBusyWithoutARouteOrWhileTheRecordingIsInFlight() async throws {
        let h = Harness()
        let key = try await showing(h)
        await h.model.summarize(key)
        #expect(h.summaries.transcripts.isEmpty, "no route")
        #expect(h.model.summaryOffer(for: key, hasSummary: false).note == LibraryWindowText.summaryNotSetUp)

        h.config = Self.localConfig()
        h.model.setActivity(.recording(since: Date()))
        #expect(h.model.summaryOffer(for: key, hasSummary: false).note == LibraryWindowText.summaryOffWhileBusy)
        await h.model.summarize(key)
        h.model.setActivity(.transcribing(progress: ""))
        await h.model.summarize(key)
        h.model.setActivity(.idle, startInFlight: true)
        await h.model.summarize(key)
        #expect(h.summaries.transcripts.isEmpty, "only while idle, like Play")

        h.model.setActivity(.idle)
        h.inFlight = [key.transcript(in: Self.root)]
        #expect(h.model.summaryOffer(for: key, hasSummary: false).note == LibraryWindowText.summaryInFlight)
        await h.model.summarize(key)
        #expect(h.summaries.transcripts.isEmpty, "its auto-summary or a rename still holds it")
    }

    @Test func closingStopsPlaybackAndFollowing() async {
        let h = Harness()
        h.library.currentStatus = Self.status(meetings: 0)
        await h.model.open(root: Self.root)
        h.model.close()
        #expect(h.player.stops == 1)
    }
}

// MARK: - Fakes

/// The index as the window reads it, in memory.
final class FakeWindowLibrary: LibraryWindowReading, @unchecked Sendable {
    private let lock = NSLock()
    private var _meetings: [MeetingListing] = []
    private var _status: LibraryStatus?
    private var _statusCalls = 0
    private var _listRequests: [MeetingListRequest] = []
    private var _searchRequests: [MeetingSearchRequest] = []
    private var _details: [MeetingKey: MeetingDetail] = [:]
    private var _failures: [LibraryFailure] = []
    private var _skipped: [LibrarySkippedFile] = []
    private var _searchError: MeetingLibraryError?
    var onSearch: (@Sendable (MeetingSearchRequest) async -> Void)?
    var searchResults: (@Sendable (MeetingSearchRequest) -> [MeetingSearchResult])?

    var meetings: [MeetingListing] { get { lock.withLock { _meetings } } set { lock.withLock { _meetings = newValue } } }
    var currentStatus: LibraryStatus? { get { lock.withLock { _status } } set { lock.withLock { _status = newValue } } }
    var details: [MeetingKey: MeetingDetail] { get { lock.withLock { _details } } set { lock.withLock { _details = newValue } } }
    var failureList: [LibraryFailure] { get { lock.withLock { _failures } } set { lock.withLock { _failures = newValue } } }
    var skippedList: [LibrarySkippedFile] { get { lock.withLock { _skipped } } set { lock.withLock { _skipped = newValue } } }
    var searchError: MeetingLibraryError? { get { lock.withLock { _searchError } } set { lock.withLock { _searchError = newValue } } }
    var statusCalls: Int { lock.withLock { _statusCalls } }
    var listRequests: [MeetingListRequest] { lock.withLock { _listRequests } }
    var searchRequests: [MeetingSearchRequest] { lock.withLock { _searchRequests } }

    func status() async throws -> LibraryStatus {
        try lock.withLock {
            _statusCalls += 1
            guard let _status else { throw MeetingLibraryError.indexMissing }
            return _status
        }
    }

    func list(_ request: MeetingListRequest) async throws -> MeetingListPage {
        lock.withLock {
            _listRequests.append(request)
            let page = Array(_meetings.dropFirst(request.offset).prefix(request.limit))
            return MeetingListPage(meetings: page, total: _meetings.count)
        }
    }

    func search(_ request: MeetingSearchRequest) async throws -> [MeetingSearchResult] {
        lock.withLock { _searchRequests.append(request) }
        await onSearch?(request)
        if let error = searchError { throw error }
        return searchResults?(request) ?? []
    }

    func meeting(_ key: MeetingKey) async throws -> MeetingLookup<MeetingDetail> {
        lock.withLock { _details[key].map { .found($0, renamedFrom: nil) } ?? .notFound(key) }
    }

    func lines(_ request: MeetingLinesRequest) async throws -> MeetingLookup<MeetingLinesPage> { .notFound(request.key) }
    func summary(of key: MeetingKey) async throws -> MeetingLookup<MeetingSummaryText> { .notFound(key) }
    func people(limit: Int) async throws -> [PersonListing] { [] }
    func failures() async throws -> [LibraryFailure] { failureList }
    func skipped() async throws -> [LibrarySkippedFile] { skippedList }
}

/// The disk as the detail pane reads it, in memory.
final class FakeDetails: MeetingDetailReading, @unchecked Sendable {
    private let lock = NSLock()
    private var _loads: [MeetingKey: MeetingDetailLoad] = [:]
    private var _loaded: [MeetingKey] = []
    private var _probes: [URL] = []
    private var _probe: LibraryRootProbe = .present
    private var _plan: LibraryPlaybackPlan = .nothingHere
    private var _plans = 0
    var onLoad: (@Sendable (MeetingKey) async -> Void)?
    var onPlan: (@Sendable () async -> Void)?

    var loads: [MeetingKey: MeetingDetailLoad] { get { lock.withLock { _loads } } set { lock.withLock { _loads = newValue } } }
    var probeAnswer: LibraryRootProbe { get { lock.withLock { _probe } } set { lock.withLock { _probe = newValue } } }
    var plan: LibraryPlaybackPlan { get { lock.withLock { _plan } } set { lock.withLock { _plan = newValue } } }
    var loadedKeys: [MeetingKey] { lock.withLock { _loaded } }
    var probes: [URL] { lock.withLock { _probes } }
    var plans: Int { lock.withLock { _plans } }

    func load(_ key: MeetingKey, in root: URL) async -> MeetingDetailLoad {
        lock.withLock { _loaded.append(key) }
        await onLoad?(key)
        return loads[key] ?? .gone
    }

    func probe(root: URL) async -> LibraryRootProbe {
        lock.withLock {
            _probes.append(root)
            return _probe
        }
    }

    func playbackPlan(from start: TimeInterval, timeline: LibraryPlaybackTimeline) async -> LibraryPlaybackPlan {
        lock.withLock { _plans += 1 }
        await onPlan?()
        return plan
    }
}

@MainActor final class FakePlayer: LibraryAudioPlaying {
    private(set) var played: [[LibraryPlayback.Item]] = []
    private(set) var stops = 0
    func play(_ items: [LibraryPlayback.Item]) { played.append(items) }
    func stop() { stops += 1 }
}

/// Whether an index pass is running, as the test says.
final class IndexingFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false
    var value: Bool { get { lock.withLock { _value } } set { lock.withLock { _value = newValue } } }
}

/// A sleep that returns only when the test says so: what the debounce and the building refresh wait on.
final class ManualSleeper: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var asked: [Duration] = []
    var pending: Int { lock.withLock { waiters.count } }
    var durations: [Duration] { lock.withLock { asked } }

    func sleep(_ duration: Duration) async throws {
        await withCheckedContinuation { continuation in
            lock.withLock {
                asked.append(duration)
                waiters.append(continuation)
            }
        }
        try Task.checkCancellation()
    }

    func releaseAll() {
        let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { waiters = [] }
            return waiters
        }
        all.forEach { $0.resume() }
    }
}

/// A one-shot gate an async seam waits on.
actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

/// The summaries the window asked for, each answered with `outcome`; the first after `gate`, when set (one-shot: a call
/// that should have been refused returns at once and is counted, never hangs the suite).
final class SummaryCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var _transcripts: [URL] = []
    private var _outcome: SummaryOutcome = .succeeded
    private var _gate: AsyncGate?
    var transcripts: [URL] { lock.withLock { _transcripts } }
    var outcome: SummaryOutcome { get { lock.withLock { _outcome } } set { lock.withLock { _outcome = newValue } } }
    var gate: AsyncGate? { get { lock.withLock { _gate } } set { lock.withLock { _gate = newValue } } }

    func run(_ transcript: URL) async -> SummaryOutcome {
        let gate = lock.withLock { () -> AsyncGate? in
            _transcripts.append(transcript)
            defer { _gate = nil }
            return _gate
        }
        await gate?.wait()
        return outcome
    }
}

/// The coordinator's "a pass ended" announcements, sent when the test says so.
final class PassFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<Void>.Continuation] = [:]
    var listeners: Int { lock.withLock { continuations.count } }

    func stream() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        lock.withLock { continuations[id] = continuation }
        continuation.onTermination = { [weak self] _ in self?.lock.withLock { _ = self?.continuations.removeValue(forKey: id) } }
        return stream
    }

    func announce() {
        lock.withLock { Array(continuations.values) }.forEach { $0.yield() }
    }
}

/// Yields until `condition` holds (bounded): for work the model starts on the main actor.
@MainActor func eventually(_ condition: () -> Bool) async {
    for _ in 0..<2_000 where !condition() {
        await Task.yield()
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
}
