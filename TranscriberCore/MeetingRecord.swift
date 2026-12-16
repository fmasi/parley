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

    /// The version of the rules above — what is visible, under which speaker, and who is a person. Bump it whenever they
    /// change: the index re-reads every meeting it read under an older version. `MeetingRecordTests` snapshots the rules
    /// under this number and fails when they change without a bump.
    public static let rulesVersion = 1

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

        /// Whether `person` names them: their label, whatever the case, accents or surrounding spaces — never a part of
        /// it. The person filter of the library's list and search.
        public func matches(person: String) -> Bool {
            let wanted = Self.folded(person)
            return !wanted.isEmpty && Self.folded(label) == wanted
        }

        static func folded(_ name: String) -> String {
            name.trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        }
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
    /// `metadata.recorded_at`, else the day folder and the timestamp in the file name, in the calendar's time zone (the
    /// recording's own); nil when neither is a real date — never the file's date or "now".
    public let startedAt: Date?
    /// The latest finite `end` of any line, flagged or not: the meeting lasted until its last recorded moment.
    public let durationSeconds: Double
    /// `metadata.language`; nil when absent or empty.
    public let language: String?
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

    /// The name, or "Unnamed recording" (the recording picker's words).
    public var title: String { name.isEmpty ? Self.unnamedTitle : name }
    public static let unnamedTitle = "Unnamed recording"

    /// The record of the transcript at `transcript`, parsed as `json`. No file access: `fileExists` answers for the
    /// audio files the transcript lists (`RecordingAudioAvailability.of(metadata:fileExists:)`), `calendar` dates a
    /// transcript with no `recorded_at`.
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
        return MeetingRecord(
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
