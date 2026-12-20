import Foundation

/// Why the library index is not updating: Parley is recording or transcribing (the index gate is closed). The window
/// still opens and shows the last index; it says it is paused.
public enum LibraryPause: Equatable, Sendable {
    case recording, transcribing

    public init?(_ phase: AppState.Phase) {
        self.init(phase, startInFlight: false)
    }

    /// A start in flight is a recording already (#152 review): the phase stays `.idle` until the helper has answered,
    /// and nothing may play or index into the capture that is starting. The index gate is open only when this is nil.
    public init?(_ phase: AppState.Phase, startInFlight: Bool) {
        switch phase {
        case .idle:
            guard startInFlight else { return nil }
            self = .recording
        case .recording: self = .recording
        case .transcribing: self = .transcribing
        }
    }

    /// "records" / "transcribes", for "Updating paused while Parley …".
    var verb: String { self == .recording ? "records" : "transcribes" }
}

/// What a bounded look at the recordings folder found: there (it lists), missing, or there and not listing / not
/// answering in time. "Missing" only when the folder is not there at all: a folder that will not list is never
/// "can't be found".
public enum LibraryRootProbe: Equatable, Sendable {
    case present, missing, notAnswering
}

/// Where a search is.
public enum LibrarySearchPhase: Equatable, Sendable {
    case idle
    case running
    case done([MeetingSearchResult])
    case failed(MeetingLibraryError)
}

/// A month of the list: its rows newest first, under "December 2026".
public struct LibraryMonthSection: Equatable, Sendable, Identifiable {
    /// `yyyy-MM`.
    public let id: String
    public let title: String
    public let rows: [MeetingListing]

    public init(id: String, title: String, rows: [MeetingListing]) {
        self.id = id
        self.title = title
        self.rows = rows
    }
}

/// What the list pane shows.
public enum LibraryListContent: Equatable, Sendable {
    /// Nothing read from the index yet.
    case loading
    /// The library is known to hold no meeting: "No meetings yet."
    case empty
    /// The index is being built and nothing is listed yet.
    case firstBuild(read: Int, of: Int?)
    /// Nothing listed, and the index cannot update while Parley records or transcribes.
    case paused(LibraryPause)
    /// Nothing listed, and the recordings folder is not reachable: never "No meetings".
    case unreachable
    /// Every recording on disk failed to read.
    case noneReadable(Int)
    /// Idle, no pass running, and recordings on disk the index has not read (a pass that failed or was cut off).
    case notReadYet(Int)
    case failed(String)
    case meetings([LibraryMonthSection])
    case searching
    /// `more`: the page is full, so there may be more matches than shown.
    case results([MeetingSearchResult], more: Bool)
    case noResults(String)
    case searchUnavailable
    case searchTookTooLong
}

/// A notice above the list.
public enum LibraryBanner: Equatable, Sendable {
    case folderNotAnswering(lastRead: Date?)
    case folderMissing(path: String)
    case firstBuild(read: Int, of: Int?)
    case unreadable(Int)
    case skipped(Int)
    case searchUnavailable
    /// The Mac is hot: the full check of the folder waits (at most 10 minutes); changes made outside Parley may be missing.
    case fullCheckDeferred(since: Date)
}

/// The meeting selected, and — from a search hit — the line to scroll to and the words to mark in it.
public struct LibrarySelection: Equatable, Sendable {
    public let key: MeetingKey
    /// A `MeetingRecord.Line.ordinal`.
    public let line: Int?
    /// Character offsets in that line's text (`MeetingLineHit.highlights`).
    public let highlights: [Range<Int>]

    public init(key: MeetingKey, line: Int? = nil, highlights: [Range<Int>] = []) {
        self.key = key
        self.line = line
        self.highlights = highlights
    }
}

/// A recording the window lists under "Show…": a failure the index recorded, or a file it skipped.
public struct LibraryProblem: Equatable, Sendable, Identifiable {
    /// `<day>/<file name>` under the recordings folder.
    public let relativePath: String
    public let reason: String
    public var id: String { relativePath }

    public init(relativePath: String, reason: String) {
        self.relativePath = relativePath
        self.reason = reason
    }
}

/// A transcript's consecutive lines by one speaker on one side.
public struct MeetingTurn: Equatable, Sendable, Identifiable {
    /// The first line's ordinal.
    public let id: Int
    public let speaker: String
    public let source: String
    public let start: Double
    public let lines: [MeetingRecord.Line]
}

/// The Meetings window's decisions (#152, spec §3 and §5), pure: what the list, the banners and the footer show for the
/// index's status, whether Parley is idle, what the recordings folder answered, and the search. The view only draws them.
public enum LibraryWindowState {

    // MARK: - The list

    public static func listContent(status: LibraryStatus?, error: MeetingLibraryError?, pause: LibraryPause?,
                                   probe: LibraryRootProbe?, rows: [MeetingListing], query: String, search: LibrarySearchPhase,
                                   failures: Int, skipped: Int = 0, indexing: Bool = true, locale: Locale = .current) -> LibraryListContent {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty { return searchContent(status: status, query: query, search: search) }
        if !rows.isEmpty { return .meetings(sections(rows, locale: locale)) }
        switch error {
        case .indexNewerThanThisBuild?:
            return .failed(LibraryWindowText.indexNewer)
        case .indexMissing?, .indexUnreadable?:
            // The app builds a missing index and rebuilds one it cannot read — once Parley is idle.
            return pause.map(LibraryListContent.paused) ?? .firstBuild(read: 0, of: nil)
        case .searchUnavailable?, .searchTookTooLong?, nil:
            break
        }
        guard let status else { return .loading }
        // The index holds meetings and none is listed yet: still loading, never an empty library.
        guard status.meetings == 0 else { return .loading }
        // Skipped files are counted as not searchable (`LibraryStatus.unreadRecordings`), never as recordings a pass will
        // read: the banner names them.
        let unread = max(0, status.unreadRecordings - skipped)
        if status.state == .folderUnreachable || probe == .missing || probe == .notAnswering { return .unreachable }
        let neverListed = status.onDisk == nil
        if let pause {
            return neverListed || unread > failures ? .paused(pause) : (failures > 0 ? .noneReadable(failures) : .empty)
        }
        if neverListed || status.state == .building { return .firstBuild(read: status.meetings, of: status.onDisk) }
        if unread > failures {
            // Recordings on disk the index has not read: "reading" only while a pass runs, else said plainly (Try Again).
            return indexing ? .firstBuild(read: status.meetings, of: status.onDisk) : .notReadYet(unread)
        }
        if failures > 0 { return .noneReadable(failures) }
        return .empty
    }

    private static func searchContent(status: LibraryStatus?, query: String, search: LibrarySearchPhase) -> LibraryListContent {
        if status?.searchAvailable == false { return .searchUnavailable }
        switch search {
        case .idle, .running:
            return .searching
        case .failed(.searchUnavailable):
            return .searchUnavailable
        case .failed(.searchTookTooLong):
            return .searchTookTooLong
        case .failed(.indexNewerThanThisBuild):
            return .failed(LibraryWindowText.indexNewer)
        case .failed(.indexMissing), .failed(.indexUnreadable):
            return .firstBuild(read: 0, of: nil)
        case .done(let results) where results.isEmpty:
            let building = status?.state == .building
            return .noResults(LibraryWindowText.noResults(query: query, read: building ? status?.meetings : nil,
                                                          of: building ? status?.onDisk : nil))
        case .done(let results):
            return .results(results, more: results.count >= LibraryModel.searchLimit)
        }
    }

    /// The rows by month of their day folder (the recording's local day), in the order given (newest first).
    public static func sections(_ rows: [MeetingListing], locale: Locale = .current) -> [LibraryMonthSection] {
        var sections: [LibraryMonthSection] = []
        var current: (id: String, rows: [MeetingListing])?
        for row in rows {
            let month = String(row.key.day.prefix(7))
            if current?.id == month {
                current?.rows.append(row)
            } else {
                if let done = current {
                    sections.append(LibraryMonthSection(id: done.id, title: LibraryWindowText.monthTitle(day: done.id, locale: locale), rows: done.rows))
                }
                current = (month, [row])
            }
        }
        if let done = current {
            sections.append(LibraryMonthSection(id: done.id, title: LibraryWindowText.monthTitle(day: done.id, locale: locale), rows: done.rows))
        }
        return sections
    }

    // MARK: - Banners and footer

    public static func banners(status: LibraryStatus?, pause: LibraryPause?, probe: LibraryRootProbe?, rootPath: String,
                               failures: Int, skipped: Int) -> [LibraryBanner] {
        var banners: [LibraryBanner] = []
        if probe == .missing {
            banners.append(.folderMissing(path: rootPath))
        } else if probe == .notAnswering || status?.state == .folderUnreachable {
            // A folder that lists and that the index judged is not the library (an empty mount point left behind) is
            // still said: the probe answering does not overrule the index.
            banners.append(.folderNotAnswering(lastRead: status?.checkedAt))
        } else if let status, status.state == .building, pause == nil, status.meetings > 0 {
            banners.append(.firstBuild(read: status.meetings, of: status.onDisk))
        }
        if failures > 0 { banners.append(.unreadable(failures)) }
        if skipped > 0 { banners.append(.skipped(skipped)) }
        if status?.searchAvailable == false { banners.append(.searchUnavailable) }
        // Not over a folder that is not reachable: that banner says more.
        if let status, let since = status.fullCheckDeferredSince, status.state != .folderUnreachable, probe != .missing,
           probe != .notAnswering {
            banners.append(.fullCheckDeferred(since: since))
        }
        return banners
    }

    /// `skipped`: files the index skipped, counted in `unreadRecordings` — not searchable, but never "to read".
    public static func footer(status: LibraryStatus?, error: MeetingLibraryError?, pause: LibraryPause?, skipped: Int = 0) -> String {
        if error == .indexNewerThanThisBuild { return LibraryWindowText.indexNewer }
        let toRead = max(0, (status?.unreadRecordings ?? 0) - skipped)
        if let pause { return LibraryWindowText.pausedFooter(pause, unread: toRead) }
        guard let status else { return error == nil ? "" : LibraryWindowText.firstBuildTitle(read: 0, of: nil) }
        switch status.state {
        case .folderUnreachable:
            return LibraryWindowText.unreachableFooter(meetings: status.meetings)
        case .building:
            return LibraryWindowText.buildingFooter(meetings: status.meetings, unread: toRead)
        case .current:
            return status.unreadRecordings > 0
                ? LibraryWindowText.notSearchableFooter(meetings: status.meetings, unread: status.unreadRecordings)
                : LibraryWindowText.upToDateFooter(meetings: status.meetings)
        }
    }

    // MARK: - Selection and turns

    /// The selection after the list was read again: the same meeting; else the one it was renamed to
    /// (`MeetingKey.resolve`); else as it was — it is on a later page, or gone, and the detail read from disk says which.
    public static func follow(_ selected: MeetingKey?, among keys: [MeetingKey]) -> MeetingKey? {
        guard let selected else { return nil }
        if case .found(let key, _) = MeetingKey.resolve(selected, among: keys) { return key }
        return selected
    }

    /// Consecutive lines by one speaker on one side, as one turn.
    public static func turns(_ lines: [MeetingRecord.Line]) -> [MeetingTurn] {
        var turns: [MeetingTurn] = []
        var pending: [MeetingRecord.Line] = []
        func flush() {
            guard let first = pending.first else { return }
            turns.append(MeetingTurn(id: first.ordinal, speaker: first.speaker, source: first.source, start: first.start, lines: pending))
            pending = []
        }
        for line in lines {
            if let first = pending.first, first.speaker != line.speaker || first.source != line.source { flush() }
            pending.append(line)
        }
        flush()
        return turns
    }

    /// The failures and skipped files, as the "Show…" list names them.
    public static func problems(failures: [LibraryFailure], skipped: [LibrarySkippedFile]) -> [LibraryProblem] {
        failures.map { LibraryProblem(relativePath: $0.relativePath, reason: LibraryWindowText.failureReason($0.reason)) }
            + skipped.map { LibraryProblem(relativePath: $0.relativePath, reason: LibraryWindowText.skippedReason) }
    }
}
