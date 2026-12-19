import Foundation
import Observation

/// Plays a meeting's audio for the Meetings window: the app's `LibraryPlayer` (AVQueuePlayer); tests use a fake.
@MainActor public protocol LibraryAudioPlaying: AnyObject {
    /// Plays `items` in order, from each one's offset, replacing whatever was playing.
    func play(_ items: [LibraryPlayback.Item])
    func stop()
}

/// What the detail pane shows.
public enum LibraryDetailState: Equatable {
    case none
    case loading(MeetingKey)
    case loaded(MeetingDetailPresentation, MeetingDetailContent)
    /// Why the selected meeting is not shown (the folder does not answer, the file is gone, …).
    case message(MeetingKey, String)
}

/// The Meetings window's state (#152, spec §4.5): the list and the search from the index, the selected meeting from
/// disk, playback, and what the window says about the index and the folder. Every decision is here or in
/// `LibraryWindowState`, tested against fakes; the views only draw it.
///
/// - The main actor never waits on the index or the folder: every read is an `await` on a reader that runs on its own
///   queue (`LibraryReader`, `MeetingDetailReader`), bounded where it touches the folder.
/// - While Parley records or transcribes (`setActivity`), the index does not update: the window still shows the last
///   index and says it is paused; playback stops and stays off.
/// - Read-only, but for one click: the model asks the index to look at a folder again (`Sources.reconcile`) and writes
///   nothing itself; Summarize / Regenerate (`summarize`) asks `Sources.summarize`, the automatic summary's path.
@MainActor @Observable public final class LibraryModel {
    /// Rows read from the index at a time.
    nonisolated public static let pageSize = 100
    /// Meetings a search lists; a full page says there may be more.
    nonisolated public static let searchLimit = 50
    nonisolated public static let hitsPerMeeting = 3
    /// The pause in typing before a search runs.
    nonisolated public static let searchDelay: Duration = .milliseconds(150)
    /// While the index is being built and the window is open, how often it reads the index's progress again. Only then:
    /// no timer runs while the window is closed, Parley records, or the index is current.
    nonisolated public static let buildingRefresh: Duration = .seconds(1)

    /// What the model reads and asks, injected.
    public struct Sources {
        public let library: any LibraryWindowReading
        public let details: any MeetingDetailReading
        public let player: any LibraryAudioPlaying
        /// Asks the index to look at a folder again (`LibraryIndexCoordinator.request`): it runs once Parley is idle.
        public let reconcile: @MainActor (LibraryReconcile.Scope) -> Void
        /// Returns once no index pass is running (`LibraryIndexCoordinator.settled`).
        public let settled: @Sendable () async -> Void
        /// Whether an index pass is running now (`LibraryIndexCoordinator.isRunning`): the build's progress is read again
        /// only while one is, so a pass that ended — finished, failed or paused — stops the poll.
        public let isIndexing: @Sendable () -> Bool
        /// Every index pass that ends, whoever asked for it (`LibraryIndexCoordinator.passesEnded`): a recording finished,
        /// a rename, FSEvents, a mount. Followed while the window is open.
        public let passesEnded: @Sendable () -> AsyncStream<Void>
        public let sleep: @Sendable (Duration) async throws -> Void
        /// The configuration a Summarize is decided on (`MeetingSummaryAction.availability`); nil: none can run.
        public let summaryConfig: @MainActor () -> Config?
        /// Writes a summary of the transcript by the automatic summary's path, keeping the one it replaces
        /// (`MeetingSummarizer.summarizeIfConfigured(…keepingPreviousSummary: true)`), off the main actor.
        public let summarize: @Sendable (URL) async -> SummaryOutcome
        /// Whether the transcript's recording is still in flight (`RecordingCoordinator.isSessionInFlight`: its
        /// auto-summary, a rename, its finish).
        public let isSessionInFlight: @MainActor (URL) -> Bool

        public init(library: any LibraryWindowReading, details: any MeetingDetailReading, player: any LibraryAudioPlaying,
                    reconcile: @escaping @MainActor (LibraryReconcile.Scope) -> Void, settled: @escaping @Sendable () async -> Void,
                    isIndexing: @escaping @Sendable () -> Bool, passesEnded: @escaping @Sendable () -> AsyncStream<Void>,
                    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                    summaryConfig: @escaping @MainActor () -> Config? = { nil },
                    summarize: @escaping @Sendable (URL) async -> SummaryOutcome = { _ in .skipped },
                    isSessionInFlight: @escaping @MainActor (URL) -> Bool = { _ in false }) {
            self.library = library
            self.details = details
            self.player = player
            self.reconcile = reconcile
            self.settled = settled
            self.isIndexing = isIndexing
            self.passesEnded = passesEnded
            self.sleep = sleep
            self.summaryConfig = summaryConfig
            self.summarize = summarize
            self.isSessionInFlight = isSessionInFlight
        }
    }

    @ObservationIgnored private let sources: Sources
    @ObservationIgnored private let locale: Locale
    @ObservationIgnored private let timeZone: TimeZone

    public private(set) var root: URL?
    public private(set) var status: LibraryStatus?
    public private(set) var statusError: MeetingLibraryError?
    public private(set) var pause: LibraryPause?
    /// When the recording in progress started (the "Recording now" row); nil when Parley is not recording.
    public private(set) var recordingSince: Date?
    public private(set) var probe: LibraryRootProbe?
    public private(set) var rows: [MeetingListing] = []
    /// Meetings in the index (the list's total, before paging).
    public private(set) var total = 0
    public private(set) var query = ""
    public private(set) var search: LibrarySearchPhase = .idle
    public private(set) var failures: [LibraryFailure] = []
    public private(set) var skippedFiles: [LibrarySkippedFile] = []
    public private(set) var selection: LibrarySelection?
    public private(set) var detail: LibraryDetailState = .none
    public private(set) var isPlaying = false
    public private(set) var playbackMessage: String?
    /// The Summarize or Regenerate running or last failed: one at a time.
    public private(set) var summaryRun: MeetingSummaryRun?

    @ObservationIgnored private var isOpen = false
    @ObservationIgnored private var loadingMore = false
    @ObservationIgnored private var searchGeneration = 0
    @ObservationIgnored private var detailGeneration = 0
    /// Waits for the index pass the window asked for, then reads the index again.
    @ObservationIgnored var followTask: Task<Void, Never>?
    /// The debounced search being typed.
    @ObservationIgnored var pendingSearch: Task<Void, Never>?
    /// The next read of the index's progress during a build.
    @ObservationIgnored var buildingTask: Task<Void, Never>?
    /// Reads the index again after every pass that ends, while the window is open.
    @ObservationIgnored var passesTask: Task<Void, Never>?

    public init(sources: Sources, locale: Locale = .current, timeZone: TimeZone = .current) {
        self.sources = sources
        self.locale = locale
        self.timeZone = timeZone
    }

    // MARK: - What the window shows

    public var listContent: LibraryListContent {
        LibraryWindowState.listContent(status: status, error: statusError, pause: pause, probe: probe, rows: rows, query: query,
                                       search: search, failures: failures.count, skipped: skippedFiles.count, indexing: sources.isIndexing(),
                                       locale: locale)
    }

    public var banners: [LibraryBanner] {
        LibraryWindowState.banners(status: status, pause: pause, probe: probe, rootPath: root.map { abbreviatedDisplayPath($0.path) } ?? "",
                                   failures: failures.count, skipped: skippedFiles.count)
    }

    public var footer: String { LibraryWindowState.footer(status: status, error: statusError, pause: pause, skipped: skippedFiles.count) }

    public var problems: [LibraryProblem] { LibraryWindowState.problems(failures: failures, skipped: skippedFiles) }

    /// Whether Play is offered for a meeting with this audio and timeline (an old two-file recording is not playable).
    public func playDecision(audio: RecordingAudioAvailability, timeline: LibraryPlaybackTimeline) -> LibraryPlayback.Decision {
        LibraryPlayback.decision(isIdle: pause == nil, audio: audio, timeline: timeline)
    }

    public func rowDate(_ listing: MeetingListing) -> String { LibraryWindowText.rowDate(listing.startedAt, locale: locale, timeZone: timeZone) }
    public func lastReadBody(_ lastRead: Date?) -> String {
        LibraryWindowText.folderNotAnsweringBody(lastRead: lastRead, locale: locale, timeZone: timeZone)
    }

    // MARK: - Opening

    /// The window opened over the recordings folder `root`: the last index is shown at once, a full reconcile is asked
    /// for (it runs once Parley is idle), and the index is read again when it is done.
    public func open(root: URL) async {
        isOpen = true
        if let previous = self.root, previous != root {
            // Another recordings folder is another library: what was selected in the old one is not in it.
            selection = nil
            detail = .none
            stopPlayback()
        }
        self.root = root
        followPasses()
        sources.reconcile(.all)
        probe = await sources.details.probe(root: root)
        await refresh()
        follow()
    }

    /// [Try Again]: the folder and the index, asked again.
    public func tryAgain() async {
        guard let root else { return }
        sources.reconcile(.all)
        probe = await sources.details.probe(root: root)
        await refresh()
        follow()
    }

    /// The window was closed: nothing follows the index any more, playback stops.
    public func close() {
        isOpen = false
        followTask?.cancel()
        pendingSearch?.cancel()
        buildingTask?.cancel()
        passesTask?.cancel()
        followTask = nil
        pendingSearch = nil
        buildingTask = nil
        passesTask = nil
        stopPlayback()
    }

    /// The window came back to the front (a rename dialog may have changed the selected meeting): its folder is queued,
    /// and the list and the meeting are read again.
    public func windowBecameKey() async {
        if let key = selection?.key { sources.reconcile(.days([key.day])) }
        await refresh()
        await loadDetail()
        follow()
    }

    /// The index is kept current by triggers the window never sees (#152 PR 5 review): every pass that ends is shown while
    /// it is open. Once per opening.
    private func followPasses() {
        guard passesTask == nil else { return }
        let passes = sources.passesEnded()
        passesTask = Task { [weak self] in
            for await _ in passes {
                guard let self else { return }
                await self.passEnded()
            }
        }
    }

    /// A pass ended: the rows, the footer and the banners as the index is now. The folder is asked again when it last was
    /// not there or did not answer — a drive plugged back in clears its banner without a click. Nothing for a closed
    /// window (an end already delivered when it closed).
    private func passEnded() async {
        guard isOpen, let root else { return }
        if probe != .present { probe = await sources.details.probe(root: root) }
        await refresh()
    }

    private func follow() {
        followTask?.cancel()
        let settled = sources.settled
        followTask = Task { [weak self] in
            await settled()
            guard !Task.isCancelled else { return }
            await self?.refresh()
        }
    }

    // MARK: - Reading the index

    /// Reads the index's state, its failures and the rows paged in so far, and runs the search again if there is one.
    public func refresh() async {
        guard root != nil else { return }
        do {
            status = try await sources.library.status()
            statusError = nil
        } catch {
            status = nil
            statusError = error as? MeetingLibraryError ?? .indexUnreadable
        }
        failures = (try? await sources.library.failures()) ?? []
        skippedFiles = (try? await sources.library.skipped()) ?? []
        if let page = try? await sources.library.list(MeetingListRequest(limit: max(Self.pageSize, rows.count), offset: 0)) {
            rows = page.meetings
            total = page.total
        } else {
            rows = []
            total = 0
        }
        if let selected = selection, let followed = LibraryWindowState.follow(selected.key, among: rows.map(\.key)),
           followed != selected.key {
            selection = LibrarySelection(key: followed)
            await loadDetail()
        }
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            searchGeneration += 1
            await runSearch(searchGeneration)
        }
        scheduleBuildingRefresh()
    }

    /// The next page of rows, when there is one.
    public func loadMore() async {
        guard !loadingMore, rows.count < total else { return }
        loadingMore = true
        defer { loadingMore = false }
        guard let page = try? await sources.library.list(MeetingListRequest(limit: Self.pageSize, offset: rows.count)) else { return }
        let known = Set(rows.map(\.key))
        rows += page.meetings.filter { !known.contains($0.key) }
        total = page.total
    }

    /// During a build — the index says building, or its file is not there (or not readable) yet while the first pass
    /// makes it — while the window is open, Parley idle and a pass is actually running: the index's progress, read again in
    /// a moment. A pass that ended (finished, failed, paused) stops it; `follow` reads the end.
    private func scheduleBuildingRefresh() {
        let building = status?.state == .building || statusError == .indexMissing || statusError == .indexUnreadable
        guard isOpen, pause == nil, building, buildingTask == nil, sources.isIndexing() else { return }
        let sleep = sources.sleep
        buildingTask = Task { [weak self] in
            do { try await sleep(Self.buildingRefresh) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.buildingTask = nil
            await self.refresh()
        }
    }

    // MARK: - Search

    /// The search field changed: the search runs after a pause in typing, the word being typed read as a prefix. Results
    /// that come back for an older query are dropped.
    public func setQuery(_ text: String) {
        query = text
        pendingSearch?.cancel()
        searchGeneration += 1
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            pendingSearch = nil
            search = .idle
            return
        }
        // Results already on screen stay while the next search runs; "no match" for the last query never stands for this one.
        if case .done(let results) = search, !results.isEmpty {} else { search = .running }
        let generation = searchGeneration, sleep = sources.sleep
        pendingSearch = Task { [weak self] in
            do { try await sleep(Self.searchDelay) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.runSearch(generation)
        }
    }

    private func runSearch(_ generation: Int) async {
        let request = MeetingSearchRequest(query: query, limit: Self.searchLimit, hitsPerMeeting: Self.hitsPerMeeting,
                                           prefixLastWord: true)
        let phase: LibrarySearchPhase
        do {
            phase = .done(try await sources.library.search(request))
        } catch {
            phase = .failed(error as? MeetingLibraryError ?? .indexUnreadable)
        }
        guard generation == searchGeneration else { return }
        search = phase
    }

    // MARK: - Selection and the detail

    /// Shows `key`, read from disk. From a search hit: `line` is scrolled to and `highlights` marked in it.
    public func select(_ key: MeetingKey, line: Int? = nil, highlights: [Range<Int>] = []) async {
        selection = LibrarySelection(key: key, line: line, highlights: highlights)
        await loadDetail()
    }

    /// The selected meeting, read from disk (bounded, off the main thread) and compared with what the index holds: a
    /// file the index has not read yet is said, its folder queued, and the meeting read again — once — when that pass is
    /// done, so the notice goes once the index caught up. Only the latest selection is shown.
    private func loadDetail(followChange: Bool = true) async {
        guard let root, let key = selection?.key else {
            detail = .none
            return
        }
        detailGeneration += 1
        let generation = detailGeneration
        // The same meeting read again (the window back to the front, the index caught up) stays on screen meanwhile.
        if case .loaded(let shown, _) = detail, shown.key == key {} else { detail = .loading(key) }
        let loaded = await sources.details.load(key, in: root)
        let indexed = try? await sources.library.meeting(key)
        guard generation == detailGeneration else { return }
        switch loaded {
        case .loaded(let content):
            let shown = MeetingDetailPresentation.make(content, indexed: indexed, locale: locale, timeZone: timeZone)
            detail = .loaded(shown, content)
            if shown.changedSinceRead, followChange {
                sources.reconcile(.days([key.day]))
                followTask?.cancel()
                let settled = sources.settled
                followTask = Task { [weak self] in
                    await settled()
                    guard !Task.isCancelled, let self else { return }
                    await self.refresh()
                    guard self.selection?.key == key else { return }
                    await self.loadDetail(followChange: false)
                }
            }
        case .gone:
            detail = .message(key, LibraryWindowText.detailGone)
        case .notAnswering:
            detail = .message(key, LibraryWindowText.detailNotAnswering)
        case .unreadable(let reason):
            detail = .message(key, LibraryWindowText.detailUnreadable(reason))
        case .changing:
            detail = .message(key, LibraryWindowText.detailChanging)
        }
    }

    // MARK: - Summarize / Regenerate (owner feedback, 0.13.0-beta.1)

    /// What the Summarize / Regenerate button offers for `key` now (`MeetingSummaryAction.offer`).
    public func summaryOffer(for key: MeetingKey, hasSummary: Bool) -> MeetingSummaryAction.Offer {
        let inFlight = root.map { sources.isSessionInFlight(key.transcript(in: $0)) } ?? false
        return MeetingSummaryAction.offer(for: key, hasSummary: hasSummary,
                                          availability: MeetingSummaryAction.availability(config: sources.summaryConfig()),
                                          pause: pause, run: summaryRun, inFlight: inFlight)
    }

    /// Summarizes `key`'s transcript (the button; Regenerate once confirmed): decided again at the click, refused with
    /// nothing sent when the offer is off. One at a time; "Summarizing…" while it runs; a failure is kept with the
    /// provider's reason. Done or not, the index is asked to read the day again (the summary, the disclosure stamp) and
    /// the meeting on screen is read again.
    public func summarize(_ key: MeetingKey) async {
        guard let root else { return }
        let hasSummary: Bool
        if case .loaded(let shown, _) = detail, shown.key == key { hasSummary = shown.summary != nil } else { hasSummary = false }
        guard summaryOffer(for: key, hasSummary: hasSummary).isEnabled else { return }
        summaryRun = MeetingSummaryRun(key: key, state: .running)
        let outcome = await sources.summarize(key.transcript(in: root))
        switch outcome {
        case .succeeded, .cancelled:
            summaryRun = nil
        case .failed(let why):
            summaryRun = MeetingSummaryRun(key: key, state: .failed(why))
        case .skipped:
            // The route changed between the click and the run: said, never a silent no-op.
            let why: String
            if case .unavailable(let reason) = MeetingSummaryAction.availability(config: sources.summaryConfig()) {
                why = reason
            } else {
                why = LibraryWindowText.summaryNotSetUp
            }
            summaryRun = MeetingSummaryRun(key: key, state: .failed(why))
        }
        sources.reconcile(.days([key.day]))
        if isOpen { follow() }
        if selection?.key == key { await loadDetail() }
    }

    // MARK: - Parley's activity and playback

    /// A capture is about to start (`RecordingCoordinator.onCaptureWillStart`), before the phase says so: playback stops
    /// now and stays off, as for a recording.
    public func captureWillStart() {
        setActivity(.idle, startInFlight: true)
    }

    /// Parley's phase, and whether a start is in flight: not idle, the index is paused (said in the footer) and playback
    /// stops and stays off.
    public func setActivity(_ phase: AppState.Phase, startInFlight: Bool = false) {
        let next = LibraryPause(phase, startInFlight: startInFlight)
        if case .recording(let since) = phase { recordingSince = since } else { recordingSince = nil }
        let resumed = pause != nil && next == nil
        pause = next
        if next != nil {
            stopPlayback()
            buildingTask?.cancel()
            buildingTask = nil
        } else if resumed, isOpen {
            // The return to idle reconciles everything (the coordinator does); the window reads the index once it has.
            sources.reconcile(.all)
            follow()
        }
    }

    /// Plays the meeting from `start` seconds: refused while Parley is not idle, and checked again once the plan is made
    /// (a recording may have started meanwhile).
    public func play(from start: TimeInterval, timeline: LibraryPlaybackTimeline, audio: RecordingAudioAvailability) async {
        playbackMessage = nil
        if case .disabled(let why) = playDecision(audio: audio, timeline: timeline) {
            playbackMessage = why
            return
        }
        let plan = await sources.details.playbackPlan(from: start, timeline: timeline)
        // The window closed meanwhile: nothing plays for it (a player nobody can stop could run into the next recording).
        guard isOpen else { return }
        guard pause == nil else {
            playbackMessage = LibraryWindowText.playOffWhileRecording
            return
        }
        switch plan {
        case .items(let items):
            sources.player.play(items)
            isPlaying = true
        case .nothingHere:
            playbackMessage = LibraryWindowText.noAudioHere
        case .notAnswering:
            playbackMessage = LibraryWindowText.audioNotAnswering
        }
    }

    public func stopPlayback() {
        sources.player.stop()
        isPlaying = false
    }

    /// The player reached the end of what it was given.
    public func playbackEnded() {
        isPlaying = false
    }

    /// The player could not play a file (damaged, or gone between the plan and the play): stopped, and said.
    public func playbackFailed() {
        sources.player.stop()
        isPlaying = false
        playbackMessage = LibraryWindowText.playbackFailed
    }
}
