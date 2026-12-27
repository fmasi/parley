import Foundation

/// A finished meeting as a person sees it (#152): the library's read model, built from a recording's transcript JSON by
/// the rules that already decide what the summary shows (#269). Read-only and slim on purpose: writers stay on
/// dictionaries, since a typed round trip would drop the keys it does not know (#160 later moves the other readers here).
///
/// - Visible lines only: a flagged line (noise, echo, a repeat, a line with no usable time —
///   `TranscriptAssembler.isFlagged`) is kept in the record but is not what anybody said; it is counted, never shown.
/// - Each line under the speaker the summarizer gives it (`MeetingSummarizer.promptSpeaker`, called, not copied): an
///   echo voice's leftover lines under the channel's unattributed label.
/// - People only: no `Unknown` (`TranscriptMerger.isUnknown`), so no echo voice either.
///
/// `MeetingRecordTests` holds this and `MeetingSummarizer.parseTranscriptForTesting` to the same lines, speakers,
/// participants and duration over a fixture matrix. Pure: `make` touches no file — the audio check is injected.
public struct MeetingRecord: Equatable, Sendable {

    /// The version of every rule `make` applies — what is visible, under which speaker, who is a person, the duration, the
    /// start, the language, the quality line, the audio and the disclosure, including the rules it calls
    /// (`MeetingSummarizer.promptSpeaker`, `CaptureQualityNotice`, `RecordingAudioAvailability`). Bump it whenever any of
    /// them changes what a record holds: the index re-reads every meeting it read under an older version, so a row never
    /// keeps a rule that no longer holds. `MeetingRecordTests` snapshots every derived field over its fixture matrix under
    /// this number and fails when they change without a bump.
    /// 2: the screenshots and marked moments (#209), placed on their lines.
    public static let rulesVersion = 2

    /// One visible line.
    public struct Line: Equatable, Sendable {
        /// Its index in the transcript JSON's `segments` array, hidden lines included: the line's number for a citation,
        /// stable while the transcript is not rewritten.
        public let ordinal: Int
        public let start: Double
        public let end: Double
        /// The speaker shown (`MeetingSummarizer.promptSpeaker`).
        public let speaker: String
        /// `"local"`, `"remote"`, or `""` for a single-stream transcript.
        public let source: String
        public let text: String

        public init(ordinal: Int, start: Double, end: Double, speaker: String, source: String, text: String) {
            self.ordinal = ordinal
            self.start = start
            self.end = end
            self.speaker = speaker
            self.source = source
            self.text = text
        }
    }

    /// Somebody who spoke in the meeting, by the label on their visible lines.
    public struct Person: Equatable, Sendable {
        public let label: String
        /// A name somebody gave (`SpeakerNameCarryOver.isPipelineLabel` says it is not the pipeline's "Remote Speaker 2").
        public let isNamed: Bool
        /// The one channel their lines are on; `""` when they are on both (a name given on each side) or the transcript
        /// is single-stream.
        public let source: String
        /// The seconds their visible lines cover, summed.
        public let seconds: Double

        public init(label: String, isNamed: Bool, source: String, seconds: Double) {
            self.label = label
            self.isNamed = isNamed
            self.source = source
            self.seconds = seconds
        }

        /// Whether `person` names them: their label and `person` fold (`fold`) to the same, non-empty text — never a part
        /// of it. The person filter of the library's list and search.
        public func matches(person: String) -> Bool {
            let wanted = Self.fold(person)
            return !wanted.isEmpty && Self.fold(label) == wanted
        }

        /// A name as the person filter compares it, and as the index stores it beside each label: lower case, no accents,
        /// half-width; every run of white space (no-break and thin spaces included) one space, none at the ends; and the
        /// letters that carry no combining accent to drop spelled as a plain keyboard would (ø o, ł l, đ ð d, þ th, æ ae,
        /// œ oe, ß ss). The index stores it: changing it means rebuilding the stored folds.
        public static func fold(_ name: String) -> String {
            let folded = name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            var plain = ""
            for scalar in folded.unicodeScalars {
                plain += plainLetters[scalar] ?? String(scalar)
            }
            return plain.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        }

        /// Letters `folding` keeps (a stroke or a ligature is not a combining accent), after case folding.
        private static let plainLetters: [Unicode.Scalar: String] = [
            "ø": "o", "ł": "l", "đ": "d", "ð": "d", "þ": "th", "æ": "ae", "œ": "oe", "ß": "ss", "ħ": "h", "ı": "i",
        ]
    }

    /// Why a JSON document gives no record.
    public enum ReadError: Error, Equatable, Sendable {
        /// The file is not a recording's transcript: not `<yyyy-MM-dd>/<HHMMSS[-name]>.json` (`MeetingKey`).
        case notARecording
        /// The document holds no `segments` list of objects — the summarizer refuses it too.
        case notATranscript
    }

    public let key: MeetingKey
    /// The name part of the session id; `""` for a recording started without one.
    public let name: String
    /// `metadata.recorded_at`, else the day folder and the timestamp in the file name, read as a wall-clock time in
    /// `make`'s `calendar` time zone (production passes `.current`). The day folder and the timestamp are the recording
    /// Mac's local time when it started (`RecordingCoordinator.startNaming`), and record no zone: an older transcript read
    /// in another time zone is dated off by the difference. nil when neither is a real date — never the file's date or
    /// "now".
    public let startedAt: Date?
    /// The latest finite `end` of any line, flagged or not: the meeting lasted until its last recorded moment.
    public let durationSeconds: Double
    /// `metadata.language`; nil when absent or empty.
    public let language: String?
    /// The visible lines, under the summarizer's speaker. Not what TXT/SRT show: they hide the same flagged lines but
    /// print each visible line under its own label, so an echo voice's leftover lines read "Local Speaker 2" (or the name
    /// it was given) there and the channel's unattributed label ("Local Unknown") here.
    public let lines: [Line]
    /// The lines kept in the record but not shown.
    public let hiddenLineCount: Int
    /// In order of first visible line.
    public let people: [Person]
    /// `CaptureQualityNotice.qualityLine`: what the completion notice says about the record; nil when it is clean.
    public let qualityLine: String?
    public let audio: RecordingAudioAvailability
    /// `metadata.disclosure` as stored, every key kept, as JSON with sorted keys; nil when absent or not an object.
    public let disclosure: String?
    /// `metadata.screenshots.items`, each on the visible line it falls on (`ScreenshotPlacement`), in time order (#209).
    public var screenshots: [MeetingScreenshot] = []
    /// `metadata.marks`, each on its line.
    public var marks: [MeetingMark] = []
    /// `metadata.screenshots.refused`: the presses that took no image, each at its line (the Meetings window says why).
    /// Not in the index.
    public var screenshotRefusals: [MeetingScreenshotRefusal] = []

    /// The name, or "Unnamed recording" (the recording picker's words).
    public var title: String { name.isEmpty ? Self.unnamedTitle : name }
    public static let unnamedTitle = "Unnamed recording"

    /// The record of the transcript at `transcript`, parsed as `json`. No file access: `fileExists` answers for the
    /// audio files the transcript lists (`RecordingAudioAvailability.of(metadata:fileExists:)`), `calendar` dates a
    /// transcript with no `recorded_at` (`startedAt`). Its lines are the summary's, not TXT/SRT's: an echo voice's
    /// leftover lines are under the channel's unattributed label (`lines`).
    public static func make(json: [String: Any], transcript: URL, fileExists: (String) -> Bool,
                            calendar: Calendar = .current) throws -> MeetingRecord {
        guard let key = MeetingKey(transcript: transcript) else { throw ReadError.notARecording }
        guard let segments = json["segments"] as? [[String: Any]] else { throw ReadError.notATranscript }
        let metadata = json["metadata"] as? [String: Any]

        let echo = EchoNotice.Findings(json: json)
        var lines: [Line] = []
        for (ordinal, segment) in segments.enumerated() where !TranscriptAssembler.isFlagged(segment) {
            let source = segment["source"] as? String ?? ""
            // Not flagged, so `start` and `end` are finite Doubles (`TranscriptAssembler.hasUsableTime`): the fallback is
            // unreachable, as in the summarizer.
            lines.append(Line(ordinal: ordinal, start: segment["start"] as? Double ?? .nan, end: segment["end"] as? Double ?? .nan,
                              speaker: MeetingSummarizer.promptSpeaker(segment["speaker"] as? String ?? "", source: source, echo: echo),
                              source: source, text: segment["text"] as? String ?? ""))
        }

        let language = (metadata?["language"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        // Placed over the visible lines only: a hidden line is never a shot's line (#209, spec §6.4).
        let placementLines = lines.map { ScreenshotPlacement.Line(ordinal: $0.ordinal, start: $0.start, end: $0.end, hidden: false) }
        let shotRecord = ScreenshotMetadata.read(metadata)
        var record = MeetingRecord(
            key: key, name: key.name,
            startedAt: startDate(metadata: metadata, key: key, calendar: calendar),
            durationSeconds: segments.compactMap { $0["end"] as? Double }.filter(\.isFinite).max() ?? 0,
            language: language,
            lines: lines,
            hiddenLineCount: segments.count - lines.count,
            people: people(in: lines),
            qualityLine: CaptureQualityNotice.qualityLine(json: json),
            audio: RecordingAudioAvailability.of(metadata: metadata, fileExists: fileExists),
            disclosure: disclosure(metadata?["disclosure"])
        )
        record.screenshots = shotRecord.items.map { item in
            MeetingScreenshot(number: item.number, file: item.file, offsetSeconds: item.offsetSeconds,
                              line: item.offsetSeconds.flatMap { ScreenshotPlacement.line(at: $0, in: placementLines) },
                              app: item.app, pixelWidth: item.pixelWidth, pixelHeight: item.pixelHeight, bytes: item.bytes,
                              sha256: item.sha256, timeSource: item.timeSource)
        }
        record.marks = shotRecord.marks.map { mark in
            MeetingMark(number: mark.number, offsetSeconds: mark.offsetSeconds,
                        line: mark.offsetSeconds.flatMap { ScreenshotPlacement.line(at: $0, in: placementLines) })
        }
        record.screenshotRefusals = shotRecord.refused.map { refused in
            MeetingScreenshotRefusal(offsetSeconds: refused.offsetSeconds, reason: refused.reason, count: refused.count,
                                     line: refused.offsetSeconds.flatMap { ScreenshotPlacement.line(at: $0, in: placementLines) })
        }
        return record
    }

    /// The people among `lines`' speakers, in order of first line: no empty label, no `Unknown` (the summarizer's
    /// participants, #269).
    private static func people(in lines: [Line]) -> [Person] {
        var order: [String] = []
        var seconds: [String: Double] = [:]
        var sources: [String: Set<String>] = [:]
        for line in lines where !line.speaker.isEmpty && !TranscriptMerger.isUnknown(line.speaker) {
            if seconds[line.speaker] == nil { order.append(line.speaker) }
            seconds[line.speaker, default: 0] += max(0, line.end - line.start)
            sources[line.speaker, default: []].insert(line.source)
        }
        return order.map { label in
            let heardOn = sources[label] ?? []
            return Person(label: label, isNamed: !SpeakerNameCarryOver.isPipelineLabel(label),
                          source: heardOn.count == 1 ? heardOn.first ?? "" : "", seconds: seconds[label] ?? 0)
        }
    }

    private static func startDate(metadata: [String: Any]?, key: MeetingKey, calendar: Calendar) -> Date? {
        if let raw = metadata?["recorded_at"] as? String, let date = MeetingSummarizer.parseISODate(raw) { return date }
        return PastRecording.startDate(day: key.day, time: key.time, calendar: calendar)
    }

    private static func disclosure(_ raw: Any?) -> String? {
        guard let block = raw as? [String: Any], JSONSerialization.isValidJSONObject(block),
              let data = try? JSONSerialization.data(withJSONObject: block, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// One screenshot as the library holds it (#209): never the image, never text read from it.
public struct MeetingScreenshot: Equatable, Sendable {
    public let number: Int
    /// The file's name in the meeting's day folder (`<session id>.shot-<NNN>.heic`).
    public let file: String
    /// Seconds from the meeting's start; nil when unplaced.
    public let offsetSeconds: Double?
    /// The visible line it falls on (the ordinal `get_transcript` prints as `#42`); nil before the first line.
    public let line: Int?
    /// The captured app's bundle id; nil for a whole display.
    public let app: String?
    public let pixelWidth: Int?
    public let pixelHeight: Int?
    public let bytes: Int?
    public let sha256: String?
    /// `clock`, `file_date` (approximate) or `unplaced`.
    public let timeSource: String

    public init(number: Int, file: String, offsetSeconds: Double?, line: Int?, app: String?, pixelWidth: Int?,
                pixelHeight: Int?, bytes: Int?, sha256: String?, timeSource: String) {
        self.number = number
        self.file = file
        self.offsetSeconds = offsetSeconds
        self.line = line
        self.app = app
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.bytes = bytes
        self.sha256 = sha256
        self.timeSource = timeSource
    }

    /// "Zoom" for `us.zoom.xos`, "other app" for an app no meeting family has, "whole display" for none. Only the
    /// classification table's names ever leave (an agent reads it unfenced): the stored bundle id is text from the window
    /// list, never shown as it is.
    public var appDisplayName: String {
        guard let app else { return "whole display" }
        return MeetingApps.classify(bundleID: app)?.displayName ?? Self.otherApp
    }

    public static let otherApp = "other app"
}

/// One marked moment (§3.7): a time, nothing else.
public struct MeetingMark: Equatable, Sendable {
    public let number: Int
    public let offsetSeconds: Double?
    public let line: Int?

    public init(number: Int, offsetSeconds: Double?, line: Int?) {
        self.number = number
        self.offsetSeconds = offsetSeconds
        self.line = line
    }
}

/// A press that took no image (#209), on its line: "Screenshot not taken: Screen Recording was off".
public struct MeetingScreenshotRefusal: Equatable, Sendable {
    public let offsetSeconds: Double?
    public let reason: ScreenshotRefusalReason
    public let line: Int?
    public let count: Int

    public init(offsetSeconds: Double?, reason: ScreenshotRefusalReason, count: Int = 1, line: Int?) {
        self.offsetSeconds = offsetSeconds
        self.reason = reason
        self.count = max(1, count)
        self.line = line
    }

    public var text: String {
        count > 1 ? "\(count) screenshots not taken: \(reason.recordPhrase)" : "Screenshot not taken: \(reason.recordPhrase)"
    }
}
