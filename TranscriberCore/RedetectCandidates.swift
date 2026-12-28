import Foundation
import os

/// A voice a re-detect could not tell apart for sure, offered to the person who was there (#407 follow-up).
///
/// Re-detect at a stated count regroups the channel at exactly that count and keeps a new voice only when
/// it holds 20 s of turns and is no more like any other voice than a cosine of 0.4 (`SpeakerCountRescue`).
/// On AMI that limit kept 40 overstated counts from inventing a person. On a real call it also folded back
/// two real people, at 0.91 and 0.52 to the voice they were split from: no single limit separates the two.
/// So the limit stays automatic, and a voice it refused for likeness ALONE (enough speech, no echo rule
/// against it: `SpeakerCountRescue.Verdict.candidates`) is kept here as a candidate. The rename dialog
/// offers it under the channel's row with samples to hear, and the user keeps it as a separate speaker or
/// leaves it merged. Nothing is adopted without that answer.
///
/// **On record** (`metadata.redetect_candidates_<track>`, written in the re-detect's own write): per
/// candidate, its number on the channel, the lines that would move (each by its `start` and `end`, the
/// way the channel's lines are told apart — a line's index moves when a re-detect rewrites the channel),
/// their seconds, the label they were in when the re-detect wrote them, and the likeness that refused it
/// (a cosine, rounded). Numbers and line times only: never a voice vector (AGENTS.md, voice prints). A
/// later re-detect of the channel replaces the list; an answer (`keep` / `decline`) takes its candidate
/// out; a channel with none has no key.
///
/// **Keep** moves those lines to a new label of the channel ("Remote Speaker 4"), the next number no line
/// or rename holds, under `TranscriptWrites`, as a re-detect relabels: the other labels keep their lines
/// and their names (only the moved lines change hands, so no name is re-pointed, #202); the remote
/// speakers the echo record quotes follow their speech (`TranscriptRediarizer.remappingMatchedRemote`,
/// #270); the channel's voice prints, filed under labels whose lines changed, are marked stale
/// (`speaker_recognition.stale_tracks`, #68) until a re-detect or the back-fill makes them again; and
/// `speakers_found_<track>` counts one more. A line that is no longer there as it was, is flagged, is
/// nobody's or sits in an echo voice refuses the keep (`.stale`) and the candidate is dropped: the
/// transcript changed since the re-detect, and lines are never moved on a guess.
public struct RedetectCandidate: Equatable, Sendable {
    /// One line, as the channel's lines are told apart.
    public struct Span: Equatable, Sendable {
        public let start: Double
        public let end: Double
        public init(start: Double, end: Double) { self.start = start; self.end = end }
    }

    /// Its number on the channel, from 1 in the order the re-detect refused them.
    public let id: Int
    /// The lines that would move, in time order.
    public let lines: [Span]
    /// Their seconds.
    public let seconds: Double
    /// The label most of those seconds were in when the re-detect wrote the channel.
    public let foldsInto: String
    /// The cosine that refused it, against the voice it was folded into.
    public let likeness: Double

    public init(id: Int, lines: [Span], seconds: Double, foldsInto: String, likeness: Double) {
        self.id = id
        self.lines = lines
        self.seconds = seconds
        self.foldsInto = foldsInto
        self.likeness = likeness
    }
}

public enum RedetectCandidates {

    /// `metadata.redetect_candidates_<track>`. Not `speaker_count_…` / `speakers_found_…`: readers of
    /// those take what follows the prefix for a channel.
    public static func key(_ track: String) -> String { "redetect_candidates_\(track)" }

    /// Two line times this close are the same line (JSON round trip).
    static let timeTolerance = 0.001

    // MARK: - On record

    /// The candidates recorded for a channel; an entry that is not one is skipped.
    public static func read(_ metadata: [String: Any], track: String) -> [RedetectCandidate] {
        (metadata[key(track)] as? [Any] ?? []).compactMap { element in
            guard let entry = element as? [String: Any],
                  let id = (entry["id"] as? NSNumber)?.intValue,
                  let raw = entry["lines"] as? [Any], let into = entry["folds_into"] as? String
            else { return nil }
            let lines = raw.compactMap { line -> RedetectCandidate.Span? in
                guard let pair = line as? [Any], pair.count == 2,
                      let start = (pair[0] as? NSNumber)?.doubleValue, let end = (pair[1] as? NSNumber)?.doubleValue,
                      start.isFinite, end.isFinite, end >= start else { return nil }
                return .init(start: start, end: end)
            }
            guard !lines.isEmpty, lines.count == raw.count else { return nil }
            return RedetectCandidate(id: id, lines: lines, seconds: (entry["seconds"] as? NSNumber)?.doubleValue ?? 0,
                                     foldsInto: into, likeness: (entry["likeness"] as? NSNumber)?.doubleValue ?? 0)
        }
    }

    /// Sets a channel's candidates; none removes the key.
    public static func write(_ candidates: [RedetectCandidate], track: String, into metadata: inout [String: Any]) {
        guard !candidates.isEmpty else { metadata[key(track)] = nil; return }
        metadata[key(track)] = candidates.map { c -> [String: Any] in
            ["id": c.id, "lines": c.lines.map { [$0.start, $0.end] }, "seconds": rounded(c.seconds),
             "folds_into": c.foldsInto, "likeness": rounded(c.likeness)]
        }
    }

    private static func rounded(_ value: Double) -> Double { (value * 1000).rounded() / 1000 }

    // MARK: - What may be offered

    /// Why a group of lines is not offered.
    enum Refused: String, Error, Equatable {
        /// No line, or a line not on the channel as given.
        case noLines
        /// A line is flagged, nobody's, or sits in an echo voice.
        case notAPersonsLine
        /// The lines are every line of a label they touch (with `alsoTaken`): keeping them apart would rename
        /// that speaker away, not find another.
        case wholeVoice
    }

    /// The candidate a refused voice's lines make on the channel as the re-detect wrote it, or why none.
    ///
    /// - Parameters:
    ///   - lines: the lines the voice would take, by their start and end.
    ///   - segments: the transcript's segments as written.
    ///   - echoLabels: the channel's echo voices, by the labels their lines carry.
    ///   - alsoTaken: lines earlier candidates of the same re-detect would take: together they must leave
    ///     every label a line, or the user could empty one by keeping both.
    static func make(id: Int, lines: [RedetectCandidate.Span], likeness: Float, in segments: [[String: Any]],
                     track: String, echoLabels: Set<String>, alsoTaken: Set<Int> = []) -> Result<RedetectCandidate, Refused> {
        guard let found = locate(lines, in: segments, track: track) else { return .failure(.noLines) }
        let notAPerson: Set<String> = [SpeakerAssignment.unattributedLabel(source: track), SpeakerAssignment.unknownSpeaker]
        var perLabel: [String: Double] = [:]
        for i in found {
            guard !TranscriptAssembler.isFlagged(segments[i]), let label = segments[i]["speaker"] as? String,
                  !notAPerson.contains(label), !echoLabels.contains(label) else { return .failure(.notAPersonsLine) }
            perLabel[label, default: 0] += seconds(of: segments[i])
        }
        guard let into = perLabel.max(by: { ($0.value, $1.key) < ($1.value, $0.key) })?.key else { return .failure(.noLines) }
        // Every label the lines touch keeps an unflagged line: without one, keeping them apart erases a speaker.
        guard emptied(by: Set(found).union(alsoTaken), labels: Set(perLabel.keys), in: segments, track: track) == nil
        else { return .failure(.wholeVoice) }
        let spans = found.sorted { seconds(start: segments[$0]) < seconds(start: segments[$1]) }
            .map { RedetectCandidate.Span(start: segments[$0]["start"] as? Double ?? 0, end: segments[$0]["end"] as? Double ?? 0) }
        return .success(RedetectCandidate(id: id, lines: spans, seconds: perLabel.values.reduce(0, +), foldsInto: into,
                                          likeness: Double(likeness)))
    }

    /// The first label (by name) of `labels` that has no unflagged line on the channel outside `taken`.
    static func emptied(by taken: Set<Int>, labels: Set<String>, in segments: [[String: Any]], track: String) -> String? {
        var left = Set<String>()
        for i in segments.indices where !taken.contains(i) && segments[i]["source"] as? String == track
            && !TranscriptAssembler.isFlagged(segments[i]) {
            if let label = segments[i]["speaker"] as? String, labels.contains(label) { left.insert(label) }
        }
        return labels.subtracting(left).sorted().first
    }

    /// The people labels of a channel: labels of its unflagged lines, not nobody's and not an echo voice.
    static func peopleLabels(in segments: [[String: Any]], track: String, echoLabels: Set<String>) -> Set<String> {
        let notAPerson: Set<String> = [SpeakerAssignment.unattributedLabel(source: track), SpeakerAssignment.unknownSpeaker]
        return Set(segments.compactMap { seg -> String? in
            guard seg["source"] as? String == track, !TranscriptAssembler.isFlagged(seg),
                  let label = seg["speaker"] as? String, !notAPerson.contains(label), !echoLabels.contains(label) else { return nil }
            return label
        })
    }

    /// Each span's one line on the channel; nil when a span matches no line or more than one, or two
    /// spans match the same line.
    static func locate(_ spans: [RedetectCandidate.Span], in segments: [[String: Any]], track: String) -> [Int]? {
        guard !spans.isEmpty else { return nil }
        var found: [Int] = []
        for span in spans {
            let hits = segments.indices.filter { i in
                guard segments[i]["source"] as? String == track,
                      let start = segments[i]["start"] as? Double, let end = segments[i]["end"] as? Double else { return false }
                return abs(start - span.start) <= timeTolerance && abs(end - span.end) <= timeTolerance
            }
            guard hits.count == 1, !found.contains(hits[0]) else { return nil }
            found.append(hits[0])
        }
        return found
    }

    private static func seconds(of segment: [String: Any]) -> Double {
        max(0, (segment["end"] as? Double ?? 0) - (segment["start"] as? Double ?? 0))
    }

    private static func seconds(start segment: [String: Any]) -> Double { segment["start"] as? Double ?? 0 }

    // MARK: - The answer

    /// What a Keep did.
    public enum KeepResult: Equatable, Sendable {
        /// The lines are under this new label.
        case kept(label: String)
        /// The transcript changed since the re-detect: nothing moved, the candidate is gone.
        case stale
        /// Keeping it would leave this label (a speaker's row: its name after a Save) no line, as another
        /// voice kept from the same label took the rest: nothing moved, the candidate is gone.
        case wouldEmpty(label: String)
        /// No such candidate on record (answered already, or a re-detect since).
        case gone
    }

    /// The next label of the channel no line, rename or echo record holds: "Remote Speaker 4".
    static func newLabel(track: String, json: [String: Any]) -> String {
        let prefix = (track == "local" ? "Local" : "Remote") + " Speaker "
        let metadata = json["metadata"] as? [String: Any] ?? [:]
        var taken: [String] = (json["segments"] as? [[String: Any]] ?? []).compactMap { $0["speaker"] as? String }
        for key in ["speaker_names", TranscriptRediarizer.previousNamesKey] {
            let names = metadata[key] as? [String: String] ?? [:]
            taken += Array(names.keys) + Array(names.values)
        }
        taken += (metadata["echo_clusters"] as? [[String: Any]] ?? []).compactMap { $0["label"] as? String }
        let highest = taken.compactMap { label -> Int? in
            guard label.hasPrefix(prefix) else { return nil }
            return Int(label.dropFirst(prefix.count))
        }.max() ?? 0
        return prefix + String(highest + 1)
    }

    /// `json` with candidate `id` of `track` kept as a separate speaker, or taken out when it can no
    /// longer be (`.stale`, `.wouldEmpty`). Pure: see the type's documentation for what a keep changes.
    /// `lines` are the lines the offer showed: ids restart at each re-detect, so a candidate on record
    /// with other lines is another candidate (`.gone`).
    public static func keeping(_ id: Int, lines offered: [RedetectCandidate.Span], track: String,
                               in json: [String: Any]) -> (json: [String: Any], result: KeepResult) {
        var json = json
        var metadata = json["metadata"] as? [String: Any] ?? [:]
        var candidates = read(metadata, track: track)
        guard let candidate = candidates.first(where: { $0.id == id && $0.lines == offered }) else { return (json, .gone) }
        candidates.removeAll { $0.id == id }
        write(candidates, track: track, into: &metadata)
        var segments = json["segments"] as? [[String: Any]] ?? []
        let findings = EchoNotice.Findings(json: json)
        let echoLabels = Set(segments.compactMap { $0["speaker"] as? String }
            .filter { findings.voice(forRow: $0)?.track == track })
        let made = make(id: id, lines: candidate.lines, likeness: Float(candidate.likeness), in: segments,
                        track: track, echoLabels: echoLabels)
        guard case .success = made, let lines = locate(candidate.lines, in: segments, track: track) else {
            json["metadata"] = metadata
            if case .failure(.wholeVoice) = made, let found = locate(candidate.lines, in: segments, track: track),
               let label = emptied(by: Set(found), labels: Set(found.compactMap { segments[$0]["speaker"] as? String }),
                                   in: segments, track: track) {
                return (json, .wouldEmpty(label: label))
            }
            return (json, .stale)
        }
        let peopleBefore = peopleLabels(in: segments, track: track, echoLabels: echoLabels).count
        let label = newLabel(track: track, json: json)
        let before = SpeakerNameCarryOver.votingLines(in: segments, source: track, excluding: echoLabels)
        for i in lines { segments[i]["speaker"] = label }
        json["segments"] = segments
        // The remote speakers the echo record quotes follow their speech, by the rule a re-detect uses (#270).
        if track == "remote" {
            let overlap = SpeakerNameCarryOver.Overlap(
                old: before, new: SpeakerNameCarryOver.votingLines(in: segments, source: track, excluding: echoLabels))
            metadata = TranscriptRediarizer.remappingMatchedRemote(in: metadata, overlap: overlap)
        }
        // The people found change by the people labels the move made (one: every label it touched keeps a
        // line). Counted as a difference, not recounted: two rows saved under one name are one label but
        // were found as two.
        let foundKey = TranscriptRediarizer.speakersFoundKey(track)
        let added = peopleLabels(in: segments, track: track, echoLabels: echoLabels).count - peopleBefore
        if let found = (metadata[foundKey] as? NSNumber)?.intValue {
            let now = found + added
            metadata[foundKey] = now
            // A Keep says who was there: the people stated are never fewer than the people kept.
            let statedKey = "speaker_count_\(track)"
            if let stated = (metadata[statedKey] as? NSNumber)?.intValue, now > stated { metadata[statedKey] = now }
        }
        // The channel's prints were made under labels whose lines just changed (#68): stale until made again.
        if SpeakerRecognitionRecord.reference(in: metadata) != nil {
            SpeakerRecognitionRecord.setStale(true, track: track, in: &metadata)
        }
        json["metadata"] = metadata
        return (json, .kept(label: label))
    }

    /// `json` with candidate `id` of `track` (the one with these lines) left merged: taken off the record,
    /// nothing else touched.
    public static func declining(_ id: Int, lines: [RedetectCandidate.Span], track: String, in json: [String: Any]) -> [String: Any] {
        var json = json
        var metadata = json["metadata"] as? [String: Any] ?? [:]
        write(read(metadata, track: track).filter { !($0.id == id && $0.lines == lines) }, track: track, into: &metadata)
        json["metadata"] = metadata
        return json
    }

    /// Keep a candidate as a separate speaker in the transcript on disk, under its write lock.
    /// Synchronous file I/O: call it off the main actor.
    public static func keep(_ id: Int, lines: [RedetectCandidate.Span], track: String, transcript url: URL) throws -> KeepResult {
        try TranscriptWrites.exclusive(url) {
            let json = try readJSON(url)
            let (out, result) = keeping(id, lines: lines, track: track, in: json)
            if result != .gone { try writeJSON(out, to: url) }
            let word: String
            switch result {
            case .kept: word = "kept"
            case .stale: word = "stale, dropped"
            case .wouldEmpty: word = "would empty a speaker, dropped"
            case .gone: word = "not on record"
            }
            Logger.transcription.info("Re-detect candidate on \(track, privacy: .public): \(word, privacy: .public)")
            return result
        }
    }

    /// Leave a candidate merged in the transcript on disk, under its write lock. Synchronous file I/O.
    public static func decline(_ id: Int, lines: [RedetectCandidate.Span], track: String, transcript url: URL) throws {
        try TranscriptWrites.exclusive(url) {
            let json = try readJSON(url)
            guard read(json["metadata"] as? [String: Any] ?? [:], track: track)
                .contains(where: { $0.id == id && $0.lines == lines }) else { return }
            try writeJSON(declining(id, lines: lines, track: track, in: json), to: url)
        }
    }

    private static func readJSON(_ url: URL) throws -> [String: Any] {
        guard let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
            throw TranscriptRediarizer.RediarizeError.unreadableTranscript
        }
        return json
    }

    private static func writeJSON(_ json: [String: Any], to url: URL) throws {
        try DurableFile.replace(url, with: JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]))
    }

    // MARK: - What the dialog shows

    /// A candidate as the rename dialog offers it.
    public struct Offer: Identifiable, Sendable {
        public let track: String
        public let candidate: RedetectCandidate
        /// The label most of its lines carry now (a name, after a Save).
        public let mostlyIn: String
        /// Samples to hear it by, best first.
        public let samples: [SpeakerSample]
        public var id: String { "\(track)-\(candidate.id)" }
    }

    /// The candidates of both channels that can still be offered, from a parsed transcript: a candidate
    /// whose lines are not all there is left out (a Keep would refuse it).
    public static func offers(json: [String: Any], maxSamples: Int = 3) -> [String: [Offer]] {
        let metadata = json["metadata"] as? [String: Any] ?? [:]
        let segments = json["segments"] as? [[String: Any]] ?? []
        var found: [(track: String, candidate: RedetectCandidate, mostlyIn: String, lines: Set<Int>)] = []
        for track in ["local", "remote"] {
            for candidate in read(metadata, track: track) {
                guard let lines = locate(candidate.lines, in: segments, track: track) else { continue }
                var perLabel: [String: Double] = [:]
                for i in lines { if let label = segments[i]["speaker"] as? String { perLabel[label, default: 0] += seconds(of: segments[i]) } }
                guard let mostly = perLabel.max(by: { ($0.value, $1.key) < ($1.value, $0.key) })?.key else { continue }
                found.append((track, candidate, mostly, Set(lines)))
            }
        }
        // The transcript's audio layout is worked out once for every candidate, not once each.
        let samples = TranscriptRenamer.samples(ofGroups: found.map(\.lines), json: json, maxSamples: maxSamples)
        var out: [String: [Offer]] = [:]
        for (entry, samples) in zip(found, samples) {
            out[entry.track, default: []].append(Offer(track: entry.track, candidate: entry.candidate,
                                                       mostlyIn: entry.mostlyIn, samples: samples))
        }
        return out
    }

    /// The offer's title: "Possible extra voice — 59 s, mostly in Ana".
    public static func title(seconds: Double, mostlyIn name: String) -> String {
        "Possible extra voice — \(Int(seconds.rounded())) s, mostly in \(name)"
    }

    /// The line under it: a look-alike, never a fact.
    public static func explanation(mostlyIn name: String) -> String {
        "This looks like someone other than \(name), but the two voices sound too alike for Parley to be sure. "
            + "Listen, then keep it as a separate speaker or leave it merged."
    }

    public static let keepTitle = "Keep as a separate speaker"
    public static let declineTitle = "Leave merged"

    /// Said when a Keep found the transcript changed since the re-detect.
    /// A Keep refused because another voice kept from the same speaker took the rest of their lines.
    public static func wouldEmptyNotice(name: String) -> String {
        "Keeping that voice apart would leave no lines for \(name), so it was not split. Re-detect the channel to look again."
    }

    public static let staleNotice = "This transcript changed since the re-detect, so that voice was not split. Re-detect the channel to look again."
}
