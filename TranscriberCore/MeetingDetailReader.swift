import Foundation

/// A meeting as the detail pane shows it (#152): the record read from the transcript on disk — never the index's copy —
/// with its summary, the stamps they were read at, and where its audio is.
public struct MeetingDetailContent: Equatable, Sendable {
    public let record: MeetingRecord
    /// The transcript's stamp: compared with the index's to say the recording changed since the index read it.
    public let source: SourceStamp
    public let summary: String?
    public let summarySource: SourceStamp?
    public let timeline: LibraryPlaybackTimeline

    public init(record: MeetingRecord, source: SourceStamp, summary: String?, summarySource: SourceStamp?,
                timeline: LibraryPlaybackTimeline) {
        self.record = record
        self.source = source
        self.summary = summary
        self.summarySource = summarySource
        self.timeline = timeline
    }
}

/// What reading one meeting from disk gave.
public enum MeetingDetailLoad: Equatable, Sendable {
    case loaded(MeetingDetailContent)
    /// No transcript at its path any more.
    case gone
    /// The folder did not answer within the bound.
    case notAnswering
    case unreadable(LibraryFailure.Reason)
    /// It changed under every read: being rewritten right now.
    case changing
}

/// The Meetings window's reads of the recordings folder: one meeting, whether the folder is there, and what a line's time
/// can play. A seam: the window's model is tested against a fake.
public protocol MeetingDetailReading: Sendable {
    func load(_ key: MeetingKey, in root: URL) async -> MeetingDetailLoad
    func probe(root: URL) async -> LibraryRootProbe
    func playbackPlan(from start: TimeInterval, timeline: LibraryPlaybackTimeline) async -> LibraryPlaybackPlan
}

/// The window's reads of the recordings folder (#152, spec §4.3), each bounded and off the main thread, on a folder reader
/// of the WINDOW'S own (`eu.fmasi.parley.library-window-reads`): never the index's, whose pass over a slow share would
/// otherwise make the detail wait behind it, and never the coordinator's. Read-only: nothing here writes, moves or
/// deletes a file.
public struct MeetingDetailReader: MeetingDetailReading {
    /// How long one read (a transcript and its summary, a look at the folder, the audio's lengths) may take.
    public static let deadlineSeconds: Double = 10
    /// Reads of a transcript that changed under the read, before it is called "being changed".
    static let attempts = 2

    let folder: any LibraryFolder
    let reads: FolderReads
    let seconds: Double
    let calendar: Calendar
    /// The chunks' lengths (`LibraryPlayback.durations`): opens the audio files. Tests replace it.
    let durations: @Sendable (LibraryPlaybackTimeline) -> [TimeInterval?]

    /// The recordings folder on disk.
    public init() {
        self.init(folder: DiskLibraryFolder())
    }

    init(folder: any LibraryFolder, reads: FolderReads = FolderReads(label: "eu.fmasi.parley.library-window-reads"),
         seconds: Double = MeetingDetailReader.deadlineSeconds, calendar: Calendar = .current,
         durations: @escaping @Sendable (LibraryPlaybackTimeline) -> [TimeInterval?] = { LibraryPlayback.durations(of: $0) }) {
        self.folder = folder
        self.reads = reads
        self.seconds = seconds
        self.calendar = calendar
        self.durations = durations
    }

    public func load(_ key: MeetingKey, in root: URL) async -> MeetingDetailLoad {
        reads.noteRecordingRoot(root.path)
        let folder = folder, calendar = calendar
        let transcript = key.transcript(in: root)
        let outcome = await reads.outcome("library window: transcript", folder: transcript.deletingLastPathComponent().path,
                                          key: "library window: transcript \(transcript.path)", seconds: seconds) {
            var result = MeetingDetailLoad.changing
            for _ in 0..<Self.attempts {
                guard let read = Self.read(key, in: root, folder: folder, calendar: calendar) else { continue }
                result = read
                break
            }
            return result
        }
        switch outcome {
        case .answered(let load): return load
        case .timedOut: return .notAnswering
        }
    }

    public func probe(root: URL) async -> LibraryRootProbe {
        reads.noteRecordingRoot(root.path)
        let folder = folder
        let outcome = await reads.outcome("library window: recordings folder", folder: root.path,
                                          key: "library window: root \(root.path)", seconds: seconds) { () -> LibraryRootProbe in
            if folder.names(in: root) != nil { return .present }
            // There and not listing (a permission, a share half gone) is never "can't be found".
            return folder.fileExists(root.path) ? .notAnswering : .missing
        }
        switch outcome {
        case .answered(let probe): return probe
        case .timedOut: return .notAnswering
        }
    }

    public func playbackPlan(from start: TimeInterval, timeline: LibraryPlaybackTimeline) async -> LibraryPlaybackPlan {
        guard let first = timeline.audioPaths.first else { return .nothingHere }
        let folder = folder, durations = durations
        let outcome = await reads.outcome("library window: audio", folder: (first as NSString).deletingLastPathComponent,
                                          seconds: seconds) { () -> [LibraryPlayback.Item]? in
            LibraryPlayback.plan(from: start, timeline: timeline, durations: durations(timeline), fileExists: folder.fileExists)
        }
        switch outcome {
        case .answered(let items?): return .items(items)
        case .answered(nil): return .nothingHere
        case .timedOut: return .notAnswering
        }
    }

    /// Stat, read, parse, read the summary, stat again; nil when a stamp moved in between (read again). Every transcript
    /// write is an atomic replace, so the bytes read are a whole file; no lock is taken (`TranscriptWrites` is never the
    /// window's: a Save must never wait behind a read).
    static func read(_ key: MeetingKey, in root: URL, folder: any LibraryFolder, calendar: Calendar) -> MeetingDetailLoad? {
        let transcript = key.transcript(in: root), summaryFile = key.summary(in: root)
        guard let stamp = folder.stamp(of: transcript) else { return .gone }
        guard stamp.size <= LibraryFolderReads.maximumTranscriptBytes else { return .unreadable(.unreadable) }
        let summaryStamp = folder.stamp(of: summaryFile)
        let data = folder.contents(of: transcript)
        let summary = summaryStamp.flatMap { stamp in
            stamp.size > LibraryFolderReads.maximumTranscriptBytes ? nil : folder.contents(of: summaryFile).map { String(decoding: $0, as: UTF8.self) }
        }
        let result: MeetingDetailLoad
        if let data {
            if let parsed = try? JSONSerialization.jsonObject(with: data) {
                if let json = parsed as? [String: Any],
                   let record = try? MeetingRecord.make(json: json, transcript: transcript, fileExists: folder.fileExists, calendar: calendar) {
                    result = .loaded(MeetingDetailContent(record: record, source: stamp, summary: summary,
                                                          summarySource: summary == nil ? nil : summaryStamp,
                                                          timeline: LibraryPlaybackTimeline(metadata: json["metadata"] as? [String: Any])))
                } else {
                    result = .unreadable(.notATranscript)
                }
            } else {
                result = .unreadable(.notJSON)
            }
        } else {
            result = .unreadable(.unreadable)
        }
        guard folder.stamp(of: transcript) == stamp, folder.stamp(of: summaryFile) == summaryStamp else { return nil }
        return result
    }
}

/// The detail pane's tabs.
public enum MeetingDetailTab: String, Equatable, Sendable, CaseIterable {
    case summary, transcript
}

/// What the detail pane shows of a meeting read from disk (#152, spec §3): its header, the summary first when there is
/// one (people read summaries), the transcript as speaker turns, what is hidden, and whether the index is behind.
public struct MeetingDetailPresentation: Equatable, Sendable {
    public let key: MeetingKey
    public let title: String
    public let date: String
    public let duration: String
    /// Everyone who spoke, in order of first line.
    public let people: String
    /// `CaptureQualityNotice`'s line when the record has a problem.
    public let quality: String?
    /// `RecordingAudioAvailability.notice` when audio is not all there.
    public let audioNotice: String?
    public let summary: String?
    public let summaryPlaceholder: String
    public let initialTab: MeetingDetailTab
    public let turns: [MeetingTurn]
    public let hiddenLines: String?
    /// "Read by an agent: …" when the transcript's disclosure says an agent read it (`LibraryWindowText.readByAgent`).
    public let agentRead: String?
    /// The file on disk is not the one the index read: the window says so and queues its folder.
    public let changedSinceRead: Bool
    /// Screenshots, marks and refused presses by the line they sit on (#209); those with no line are listed after the
    /// transcript (`unplacedScreenshots`).
    public var screenshotsByLine: [Int: [MeetingScreenshot]] = [:]
    public var marksByLine: [Int: [MeetingMark]] = [:]
    public var refusalsByLine: [Int: [MeetingScreenshotRefusal]] = [:]
    public var unplacedScreenshots: [MeetingScreenshot] = []

    /// `indexed`: what the index holds for the meeting; nil when not known.
    public static func make(_ content: MeetingDetailContent, indexed: MeetingLookup<MeetingDetail>?,
                            locale: Locale = .current, timeZone: TimeZone = .current) -> MeetingDetailPresentation {
        let record = content.record
        let changed: Bool
        switch indexed {
        case .found(let detail, _)?:
            changed = detail.source != content.source || detail.listing.hasSummary != (content.summary != nil)
        case .notFound?:
            changed = true
        case .ambiguous?, nil:
            changed = false
        }
        return MeetingDetailPresentation(
            key: record.key, title: LibraryWindowText.shownTitle(record.title),
            date: LibraryWindowText.detailDate(record.startedAt, locale: locale, timeZone: timeZone),
            duration: LibraryWindowText.duration(record.durationSeconds),
            people: record.people.map(\.label).joined(separator: ", "),
            quality: record.qualityLine, audioNotice: record.audio.notice,
            summary: content.summary, summaryPlaceholder: LibraryWindowText.noSummary,
            initialTab: content.summary == nil ? .transcript : .summary,
            turns: LibraryWindowState.turns(record.lines),
            hiddenLines: LibraryWindowText.hiddenLines(record.hiddenLineCount),
            agentRead: LibraryWindowText.readByAgent(disclosure: record.disclosure, locale: locale, timeZone: timeZone),
            changedSinceRead: changed)
            .placingScreenshots(of: record)
    }

    func placingScreenshots(of record: MeetingRecord) -> MeetingDetailPresentation {
        var copy = self
        for shot in record.screenshots {
            if let line = shot.line { copy.screenshotsByLine[line, default: []].append(shot) } else { copy.unplacedScreenshots.append(shot) }
        }
        for mark in record.marks { if let line = mark.line { copy.marksByLine[line, default: []].append(mark) } }
        for refusal in record.screenshotRefusals { if let line = refusal.line { copy.refusalsByLine[line, default: []].append(refusal) } }
        return copy
    }
}
