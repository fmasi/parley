import Foundation

/// How the Meetings window and the MCP server read the library (#152). The index (`LibraryDatabase`) implements it; the
/// window and the server are built and tested against a fake. Read-only: nothing here changes a transcript, a summary
/// or the index.
///
/// Every line number is a `MeetingRecord.Line.ordinal` (the line's index in the transcript JSON), so a citation reads
/// the same in the window, in a search hit and in a transcript page.
///
/// The requirements are `async` so no caller waits in place, but `async` alone moves nothing off a thread: a synchronous
/// witness runs on its caller's executor. An implementation that blocks (SQLite, a file) must hop off the cooperative
/// pool itself — onto its own serial queue (the index's `eu.fmasi.parley.library-db`), resuming the caller when done —
/// so neither the main actor nor the pool's few threads ever wait on the database. A fake that only reads memory may
/// answer in place.
public protocol MeetingLibraryReading: Sendable {
    /// The index's state: what the MCP server's `index` envelope and the window's footer say.
    func status() async throws -> LibraryStatus
    /// Meetings newest first, filtered and paged.
    func list(_ request: MeetingListRequest) async throws -> MeetingListPage
    /// Meetings matching `request.query` (the `LibrarySearchQuery` grammar), each with its best lines.
    /// Throws `MeetingLibraryError.searchUnavailable` when the system SQLite has no full-text search.
    func search(_ request: MeetingSearchRequest) async throws -> [MeetingSearchResult]
    /// One meeting's header, by `MeetingKey.resolve`'s rule (a renamed meeting is found by its day and start time).
    func meeting(_ key: MeetingKey) async throws -> MeetingLookup<MeetingDetail>
    /// A page of one meeting's visible lines.
    func lines(_ request: MeetingLinesRequest) async throws -> MeetingLookup<MeetingLinesPage>
    /// One meeting's summary. A meeting with no summary is found, with `hasSummary == false`.
    func summary(of key: MeetingKey) async throws -> MeetingLookup<MeetingSummaryText>
    /// The people across meetings, most recent first, at most `limit`.
    func people(limit: Int) async throws -> [PersonListing]
    /// The recordings the index could not read, each with its file and why (the window's "Show…", the count's detail).
    func failures() async throws -> [LibraryFailure]
}

/// A file's stamp: its size and its modification time to the nanosecond, read by path (`stat`, never through a cached
/// `URL`: gotcha 106). The index compares it to decide whether a transcript or summary changed since it was read; the
/// window and the MCP server report it with what they show, so a citation names the version it quotes.
public struct SourceStamp: Hashable, Sendable {
    public let size: Int64
    /// `st_mtimespec`, in nanoseconds since 1970.
    public let modifiedNanoseconds: Int64

    public init(size: Int64, modifiedNanoseconds: Int64) {
        self.size = size
        self.modifiedNanoseconds = modifiedNanoseconds
    }

    /// As a `Date` (to Double's precision: about a microsecond today). Compare stamps, never dates.
    public var modifiedAt: Date {
        let (seconds, nanoseconds) = modifiedNanoseconds.quotientAndRemainder(dividingBy: 1_000_000_000)
        return Date(timeIntervalSince1970: Double(seconds) + Double(nanoseconds) / 1e9)
    }

    /// The stamp of the regular file at `path`; nil when there is none (missing, a folder, unreadable). Blocks on the
    /// file system: off the main thread, through the caller's bounded folder read.
    public static func read(path: String) -> SourceStamp? {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return SourceStamp(size: Int64(info.st_size),
                           modifiedNanoseconds: Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec))
    }
}

/// A recording the index could not read: which, and why. Listed in the window and counted in `unreadRecordings`; kept
/// out of search, visibly.
public struct LibraryFailure: Equatable, Sendable {
    public enum Reason: String, CaseIterable, Equatable, Sendable {
        /// The file could not be read (permissions, a read error, a read that did not answer in time).
        case unreadable
        /// Its bytes are not JSON.
        case notJSON = "not_json"
        /// JSON, but not a transcript (`MeetingRecord.ReadError.notATranscript`).
        case notATranscript = "not_a_transcript"
        /// Read up to the index's line limit; the lines after it are not searchable.
        case partlyRead = "partly_read"
    }

    public let key: MeetingKey
    public let reason: Reason
    /// The file's stamp when it failed: a new stamp is read again.
    public let source: SourceStamp?
    public let seenAt: Date?

    public init(key: MeetingKey, reason: Reason, source: SourceStamp?, seenAt: Date?) {
        self.key = key
        self.reason = reason
        self.source = source
        self.seenAt = seenAt
    }

    /// `<day>/<sessionId>.json`, under the recordings folder.
    public var relativePath: String { "\(key.day)/\(key.sessionId).json" }

    /// The transcript under the recordings folder `root`.
    public func transcript(in root: URL) -> URL { key.transcript(in: root) }
}

/// What stops the library answering at all (§5 of the spec). Not found is not here: it is a `MeetingLookup`.
public enum MeetingLibraryError: Error, Equatable, Sendable {
    /// There is no index yet (Parley has not run since it was installed, or the file was removed).
    case indexMissing
    /// The index cannot be opened or read (corrupt, unreadable). Parley rebuilds it; the MCP server never does.
    case indexUnreadable
    /// The index was written by a newer Parley than this binary (the app was updated under a running MCP server).
    case indexNewerThanThisBuild
    /// The system SQLite has no FTS5: listing works, searching does not.
    case searchUnavailable
    /// The search ran past its bound and was cut off: no answer, never part of one. A narrower query is the way on.
    case searchTookTooLong
}

/// The index's state.
public struct LibraryStatus: Equatable, Sendable {
    public enum State: String, Equatable, Sendable {
        /// Every recording on disk was read at the last check.
        case current
        /// A pass is reading the folder; what was read so far is listed and searchable.
        case building
        /// The recordings folder could not be listed at the last check. Rows are kept, never removed on a failed listing.
        case folderUnreachable = "folder_unreachable"
    }

    public let state: State
    /// Meetings in the index.
    public let meetings: Int
    /// Recordings the last check found on disk; nil before any check.
    public let onDisk: Int?
    public let newestMeetingAt: Date?
    /// When the folder was last checked; nil before any check.
    public let checkedAt: Date?
    /// Recordings on disk that are not searchable: not read yet, unreadable (listed as failures), or a `.json` in a day
    /// folder not named like a recording (skipped, `LibraryReconcile.skipped`).
    public let unreadRecordings: Int
    /// Whether `search` can run (FTS5 probed at open).
    public let searchAvailable: Bool
    /// Since when the full check of the folder has waited for the Mac to cool (a hot Mac, `ProcessingPolicy`); nil when
    /// none waits. While it waits, recordings changed outside Parley (added, moved, edited) may be missing: an answer
    /// from the index is not the whole folder's.
    public let fullCheckDeferredSince: Date?

    public init(state: State, meetings: Int, onDisk: Int?, newestMeetingAt: Date?, checkedAt: Date?,
                unreadRecordings: Int, searchAvailable: Bool, fullCheckDeferredSince: Date? = nil) {
        self.fullCheckDeferredSince = fullCheckDeferredSince
        self.state = state
        self.meetings = meetings
        self.onDisk = onDisk
        self.newestMeetingAt = newestMeetingAt
        self.checkedAt = checkedAt
        self.unreadRecordings = unreadRecordings
        self.searchAvailable = searchAvailable
    }
}

/// A range of meeting start times: `after` inclusive, `before` exclusive. A meeting with no known start
/// (`MeetingRecord.startedAt == nil`) is outside every bounded range, inside the unbounded one.
public struct MeetingDateRange: Equatable, Sendable {
    public let after: Date?
    public let before: Date?

    public init(after: Date? = nil, before: Date? = nil) {
        self.after = after
        self.before = before
    }

    public var isUnbounded: Bool { after == nil && before == nil }

    public func contains(_ date: Date?) -> Bool {
        guard !isUnbounded else { return true }
        guard let date else { return false }
        if let after, date < after { return false }
        if let before, date >= before { return false }
        return true
    }
}

/// A meeting as a list row: what the window's list and `list_meetings` show.
public struct MeetingListing: Equatable, Sendable {
    public let key: MeetingKey
    /// The name, or "Unnamed recording".
    public let title: String
    public let startedAt: Date?
    public let durationSeconds: Double
    public let people: [MeetingRecord.Person]
    public let hasSummary: Bool
    /// Visible lines.
    public let lineCount: Int
    /// The screenshots the user took and the moments they marked (#209), so an agent sees from a list that there are some.
    public var screenshotCount = 0
    public var markCount = 0

    public init(key: MeetingKey, title: String, startedAt: Date?, durationSeconds: Double, people: [MeetingRecord.Person],
                hasSummary: Bool, lineCount: Int) {
        self.key = key
        self.title = title
        self.startedAt = startedAt
        self.durationSeconds = durationSeconds
        self.people = people
        self.hasSummary = hasSummary
        self.lineCount = lineCount
    }

    /// The row of `record`; whether a summary sits beside the transcript is not in the transcript, so it is passed.
    public init(_ record: MeetingRecord, hasSummary: Bool) {
        self.init(key: record.key, title: record.title, startedAt: record.startedAt, durationSeconds: record.durationSeconds,
                  people: record.people, hasSummary: hasSummary, lineCount: record.lines.count)
        screenshotCount = record.screenshots.count
        markCount = record.marks.count
    }

    /// Whether one of its people is `person` (`MeetingRecord.Person.matches(person:)`).
    public func includes(person: String) -> Bool { people.contains { $0.matches(person: person) } }
}

/// A meeting's header: its row and what the detail view and `get_meeting` add.
public struct MeetingDetail: Equatable, Sendable {
    public let listing: MeetingListing
    public let language: String?
    public let hiddenLines: Int
    /// `MeetingRecord.qualityLine`.
    public let quality: String?
    /// Stored and reported as `RecordingAudioAvailability.storageForm`.
    public let audio: RecordingAudioAvailability
    /// `MeetingRecord.disclosure`.
    public let disclosure: String?
    /// The transcript file's stamp when it was read; nil when unknown.
    public let source: SourceStamp?
    /// When the index read it; nil for a record read straight from disk.
    public let indexedAt: Date?
    /// The meeting's screenshots and marked moments (#209), each on its line.
    public var screenshots: [MeetingScreenshot] = []
    public var marks: [MeetingMark] = []

    public init(listing: MeetingListing, language: String?, hiddenLines: Int, quality: String?, audio: RecordingAudioAvailability,
                disclosure: String?, source: SourceStamp?, indexedAt: Date?) {
        self.listing = listing
        self.language = language
        self.hiddenLines = hiddenLines
        self.quality = quality
        self.audio = audio
        self.disclosure = disclosure
        self.source = source
        self.indexedAt = indexedAt
    }

    public init(_ record: MeetingRecord, hasSummary: Bool, source: SourceStamp?, indexedAt: Date?) {
        self.init(listing: MeetingListing(record, hasSummary: hasSummary), language: record.language,
                  hiddenLines: record.hiddenLineCount, quality: record.qualityLine, audio: record.audio,
                  disclosure: record.disclosure, source: source, indexedAt: indexedAt)
        screenshots = record.screenshots
        marks = record.marks
    }
}

public struct MeetingListRequest: Equatable, Sendable {
    public var limit: Int
    public var offset: Int
    public var dates: MeetingDateRange
    /// Only meetings one of whose people this names (`MeetingListing.includes(person:)`).
    public var person: String?

    public init(limit: Int = 20, offset: Int = 0, dates: MeetingDateRange = MeetingDateRange(), person: String? = nil) {
        self.limit = limit
        self.offset = offset
        self.dates = dates
        self.person = person
    }
}

public struct MeetingListPage: Equatable, Sendable {
    public let meetings: [MeetingListing]
    /// Meetings matching the request's filters, before paging.
    public let total: Int

    public init(meetings: [MeetingListing], total: Int) {
        self.meetings = meetings
        self.total = total
    }
}

/// Where a search unit matched a meeting.
public enum MeetingMatchField: String, CaseIterable, Equatable, Hashable, Sendable {
    case title, people, summary, transcript
}

public struct MeetingSearchRequest: Equatable, Sendable {
    public enum Sort: String, Equatable, Sendable { case relevance, date }

    /// The search text, in `LibrarySearchQuery`'s grammar. Treated as data: FTS syntax in it is inert.
    public var query: String
    public var person: String?
    public var dates: MeetingDateRange
    public var limit: Int
    public var hitsPerMeeting: Int
    public var sort: Sort
    /// The window's search-as-you-type: the last word is a prefix. The MCP server never sets it.
    public var prefixLastWord: Bool

    public init(query: String, person: String? = nil, dates: MeetingDateRange = MeetingDateRange(), limit: Int = 10,
                hitsPerMeeting: Int = 3, sort: Sort = .relevance, prefixLastWord: Bool = false) {
        self.query = query
        self.person = person
        self.dates = dates
        self.limit = limit
        self.hitsPerMeeting = hitsPerMeeting
        self.sort = sort
        self.prefixLastWord = prefixLastWord
    }
}

/// A visible line a search found, with the visible lines either side of it.
public struct MeetingLineHit: Equatable, Sendable {
    public let line: MeetingRecord.Line
    public let before: MeetingRecord.Line?
    public let after: MeetingRecord.Line?
    /// The matched words in `line.text`, as Character offsets, for the window's bold.
    public let highlights: [Range<Int>]

    public init(line: MeetingRecord.Line, before: MeetingRecord.Line?, after: MeetingRecord.Line?, highlights: [Range<Int>]) {
        self.line = line
        self.before = before
        self.after = after
        self.highlights = highlights
    }
}

public struct MeetingSearchResult: Equatable, Sendable {
    public let meeting: MeetingListing
    public let matchedIn: Set<MeetingMatchField>
    /// At most the request's `hitsPerMeeting`.
    public let hits: [MeetingLineHit]
    /// A few words of the summary around a match there; nil when the summary did not match.
    public let summaryExcerpt: String?

    public init(meeting: MeetingListing, matchedIn: Set<MeetingMatchField>, hits: [MeetingLineHit], summaryExcerpt: String?) {
        self.meeting = meeting
        self.matchedIn = matchedIn
        self.hits = hits
        self.summaryExcerpt = summaryExcerpt
    }
}

public struct MeetingLinesRequest: Equatable, Sendable {
    public var key: MeetingKey
    /// The first ordinal to return (lines from it on).
    public var fromLine: Int
    public var maxLines: Int
    /// Only lines overlapping this span of the meeting, when given.
    public var startSeconds: Double?
    public var endSeconds: Double?

    public init(key: MeetingKey, fromLine: Int = 0, maxLines: Int = 300, startSeconds: Double? = nil, endSeconds: Double? = nil) {
        self.key = key
        self.fromLine = fromLine
        self.maxLines = maxLines
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }
}

public struct MeetingLinesPage: Equatable, Sendable {
    /// The meeting's key now (it may differ from the one asked for: `MeetingLookup.found`'s `renamedFrom`).
    public let key: MeetingKey
    /// The meeting's visible lines, all of them.
    public let totalLines: Int
    public let lines: [MeetingRecord.Line]
    /// The `fromLine` of the next page; nil on the last one.
    public let nextFromLine: Int?
    public let hiddenLines: Int
    /// The transcript's stamp the lines were read from: their ordinals hold for that version.
    public let source: SourceStamp?
    /// The meeting's screenshots and marked moments (#209), all of them whatever the page, for the marker lines
    /// `get_transcript` prints where they fall.
    public var screenshots: [MeetingScreenshot] = []
    public var marks: [MeetingMark] = []

    public init(key: MeetingKey, totalLines: Int, lines: [MeetingRecord.Line], nextFromLine: Int?, hiddenLines: Int,
                source: SourceStamp?) {
        self.key = key
        self.totalLines = totalLines
        self.lines = lines
        self.nextFromLine = nextFromLine
        self.hiddenLines = hiddenLines
        self.source = source
    }
}

public struct MeetingSummaryText: Equatable, Sendable {
    public let key: MeetingKey
    public let hasSummary: Bool
    /// The summary file's stamp; nil when there is none.
    public let source: SourceStamp?
    /// The summary's Markdown; nil when there is none.
    public let markdown: String?

    public init(key: MeetingKey, hasSummary: Bool, source: SourceStamp?, markdown: String?) {
        self.key = key
        self.hasSummary = hasSummary
        self.source = source
        self.markdown = markdown
    }
}

/// A person across meetings. Names are per meeting until speaker memory ships: one person can appear under two spellings.
public struct PersonListing: Equatable, Sendable {
    public let name: String
    /// A name somebody gave, not a pipeline label (`MeetingRecord.Person.isNamed`).
    public let named: Bool
    public let meetings: Int
    public let lastMeetingAt: Date?

    public init(name: String, named: Bool, meetings: Int, lastMeetingAt: Date?) {
        self.name = name
        self.named = named
        self.meetings = meetings
        self.lastMeetingAt = lastMeetingAt
    }
}
