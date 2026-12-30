import AVFoundation
import CryptoKit
import Foundation
import os

// Speaker memory (#68, docs/specs/speaker-memory.md §4.3): a voice print computed from a finished
// transcript and its audio.
//
// Privacy (spec §4.7, AGENTS.md "Voice prints"): a print made here lives in the `CandidatePrint` it
// is returned in and nowhere else. Nothing in this file writes a file or logs a vector, a label, a
// name or a score; the one log line carries counts. No network code.

/// Reads one located span of a recording's audio as 16 kHz mono samples of ONE channel.
public protocol SpeakerSpanAudioReading: Sendable {
    func samples(at location: SpeakerSampleLocation) throws -> [Float]
}

/// The real reader: seeks to the span, reads it at the file's own rate, takes the channel the row is
/// on (the archive is L = mic, R = system; a mono file is its one channel) and resamples to 16 kHz.
///
/// Never a mix-down of the two channels: a print of the mic row would hold the other side's voice.
/// Only the span is read, so a row costs about a minute of audio whatever the recording's length.
public struct SpeakerSpanAudio: SpeakerSpanAudioReading {
    public static let sampleRate: Double = 16_000

    public enum ReadError: Error, Equatable {
        case invalidSpan
        case nothingToRead
    }

    /// The mean of the file's channels in place of one of them: for a chunk's own WAV, which holds one
    /// stream whatever its channel count, read as the diarizer read it. Never for an archive.
    public let mixdown: Bool

    public init(mixdown: Bool = false) {
        self.mixdown = mixdown
    }

    public func samples(at location: SpeakerSampleLocation) throws -> [Float] {
        guard location.start.isFinite, location.end.isFinite, location.start >= 0, location.end > location.start else {
            throw ReadError.invalidSpan
        }
        let file = try AVAudioFile(forReading: location.url)
        let format = file.processingFormat
        let rate = format.sampleRate
        guard rate > 0, format.channelCount > 0 else { throw ReadError.nothingToRead }

        // Clamped as Doubles first: `Int64(_:)` traps outside its range.
        let length = Double(file.length)
        let first = AVAudioFramePosition(min((location.start * rate).rounded(), length))
        let last = AVAudioFramePosition(min((location.end * rate).rounded(), length))
        guard last > first else { throw ReadError.nothingToRead }
        let wanted = Int(last - first)
        // L = mic (local), R = system (remote): the archive's convention (`AudioArchiver`).
        let channel = (format.channelCount >= 2 && !location.isLocal) ? 1 : 0
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(min(wanted, 1 << 16))) else {
            throw AudioDecode.DecodeError.bufferAllocationFailed
        }
        file.framePosition = first
        var native: [Float] = []
        native.reserveCapacity(wanted)
        // One `read` may return fewer frames than asked (measured: 31,104 of 32,000 from a WAV), so
        // read until the span is whole or the file gives nothing more.
        while native.count < wanted {
            do {
                try file.read(into: buffer, frameCount: AVAudioFrameCount(min(wanted - native.count, Int(buffer.frameCapacity))))
            } catch where !native.isEmpty {
                break   // a compressed file's padded tail, past real audio (as `Mono16kReader`)
            }
            let read = Int(buffer.frameLength)
            guard read > 0, let channels = buffer.floatChannelData else { break }
            if mixdown, format.channelCount > 1 {
                let count = Int(format.channelCount)
                for frame in 0..<read {
                    var sum: Float = 0
                    for c in 0..<count { sum += channels[c][frame] }
                    native.append(sum / Float(count))
                }
            } else {
                native.append(contentsOf: UnsafeBufferPointer(start: channels[channel], count: read))
            }
        }
        guard !native.isEmpty else { throw ReadError.nothingToRead }
        guard rate != Self.sampleRate else { return native }
        return try AudioDecode.resample(native, from: rate, to: Self.sampleRate)
    }
}

/// Makes a voice print of each speaker row of a transcript, from the row's own lines (recipe 1).
///
/// Per row of a diarized transcript, skipping echo voices and the unattributed labels before any
/// audio is read:
/// 1. **Lines**: unflagged, at least `minimumLineSeconds`, trimmed `edgeTrimSeconds` at each end; on
///    the mic channel only lines whose trimmed span overlaps no unflagged remote line (the far end is
///    silent, so the mic holds this side only). Ranked as `SpeakerSampleSelector.rank` ranks a
///    sample (not talked over first, longest first), taken until `maximumSeconds`. A span is at most
///    `maximumSpanSeconds` (a longer line is cut into equal pieces), so a row with enough speech to
///    be learned always has several vectors to compare. Under 10 s in all: `tooLittleSpeech`.
/// 2. **Audio**: each span placed with `SpeakerSampleLocator.locate` (chunked archives, a merged file,
///    a two-file transcript) and read as 16 kHz mono of its own channel; a span that cannot be placed
///    or read is left out.
/// 3. **Print**: one vector per span (`SpeakerEmbedding.embed`), each L2-normalised, their mean
///    weighted by seconds, L2-normalised. `consistency` is the mean cosine of the span vectors to the
///    print: low when the row holds two voices. One span cannot show it: 0, never learned.
///
/// It embeds the spans it chose; it never diarizes. A candidate is returned and nothing is kept:
/// what the caller does not store is gone (spec §3, "Storage").
public enum SpeakerPrintExtractor {

    /// Bumped when span choice or pooling changes: prints of another recipe are never compared.
    public static let recipeVersion = 1

    /// A line shorter than this is left out.
    public static let minimumLineSeconds = 2.0
    /// Cut from each end of a line: a boundary is where the neighbouring voice is.
    public static let edgeTrimSeconds = 0.15
    /// Speech a print is pooled from, at most.
    public static let maximumSeconds = 60.0
    /// The longest span embedded as one vector (the embedding model's window).
    public static let maximumSpanSeconds = 10.0

    public enum SkipReason: String, Equatable, Sendable {
        /// The echo check judged the label to be the other side's voice (`echo_clusters`).
        case echoVoice = "echo_voice"
        /// "Local Unknown" / "Remote Unknown": lines nobody could be tied to.
        case unattributed
        /// Under `SpeakerMemoryPolicy.minimumSecondsToSuggest` of usable speech.
        case tooLittleSpeech = "too_little_speech"
        /// The row's audio is not on disk (storage limit, a moved file) or could not be read.
        case audioUnavailable = "audio_unavailable"
        /// The embedder threw, or returned something that is not one usable vector per span.
        case embeddingFailed = "embedding_failed"
        /// A mic row whose name is also on a row of the other side: what is on the mic under that name is
        /// the far end heard through the speakers, or the mic owner's own speech filed with it.
        case nameOnBothSides = "name_on_both_sides"
    }

    /// A span of the transcript's timeline (absolute seconds).
    public struct Span: Equatable, Sendable {
        public let start: TimeInterval
        public let end: TimeInterval
        public var seconds: TimeInterval { end - start }

        public init(start: TimeInterval, end: TimeInterval) {
            self.start = start
            self.end = end
        }
    }

    /// Which spans of which rows to embed, and the rows left out with the reason. Pure.
    public struct Plan: Equatable, Sendable {
        /// `metadata.diarization == true`. A transcript that is not diarized has no speaker rows.
        public let isDiarized: Bool
        /// Every row of the asked tracks, in the order its first line appears.
        public let rows: [SpeakerRow]
        public let spans: [SpeakerRow: [Span]]
        public let skipped: [SpeakerRow: SkipReason]
    }

    public enum Status: String, Equatable, Sendable {
        /// `speaker_memory` is off: nothing was read, nothing was embedded.
        case off
        /// The transcript could not be read or is not a transcript.
        case unreadable
        case notDiarized = "not_diarized"
        /// The embedder could not say which model it is (its files are missing): nothing was read.
        case embedderUnavailable = "embedder_unavailable"
        /// The caller said stop between two rows (`shouldContinue`): what was made so far is not returned.
        case interrupted
        case extracted
    }

    public struct Extraction: Equatable, Sendable {
        public let status: Status
        /// One per row that got a print, in the plan's row order.
        public let candidates: [CandidatePrint]
        public let skipped: [SpeakerRow: SkipReason]

        public init(status: Status, candidates: [CandidatePrint] = [], skipped: [SpeakerRow: SkipReason] = [:]) {
            self.status = status
            self.candidates = candidates
            self.skipped = skipped
        }
    }

    // MARK: - The plan

    /// One line of a transcript, or of a chunk before it is one: whose it is, when, and whether it is
    /// hidden (`filtered`, `echo`, `duplicate`, no usable time).
    struct Line {
        let row: SpeakerRow
        let start: TimeInterval
        let end: TimeInterval
        let flagged: Bool
    }

    /// A transcript's lines. A line with no `source` is a single-stream transcript's: the one file, read
    /// as the remote side (as `SpeakerSampleLocator` does). A source that is neither channel is nobody's.
    static func lines(of json: [String: Any]) -> [Line] {
        var lines: [Line] = []
        for case let segment as [String: Any] in json["segments"] as? [Any] ?? [] {
            guard let speaker = segment["speaker"] as? String, !speaker.isEmpty else { continue }
            let source = segment["source"] as? String ?? SpeakerRow.remoteTrack
            guard source == SpeakerRow.localTrack || source == SpeakerRow.remoteTrack else { continue }
            let flagged = TranscriptAssembler.isFlagged(segment)
            // A flagged line may have no time; it still names its row.
            let start = segment["start"] as? Double ?? 0, end = segment["end"] as? Double ?? 0
            if !flagged { guard start.isFinite, end.isFinite, start >= 0, end > start else { continue } }
            lines.append(Line(row: SpeakerRow(track: source, label: speaker), start: start, end: end, flagged: flagged))
        }
        return lines
    }

    /// - Parameter tracks: the channels to plan (`"local"`, `"remote"`); nil is both.
    /// - Parameter budget: seconds of speech per row, at most `maximumSeconds` (the calibration asks
    ///   for less, to measure shorter probes).
    public static func plan(
        json: [String: Any], tracks: Set<String>? = nil, budget: TimeInterval = maximumSeconds
    ) -> Plan {
        let metadata = json["metadata"] as? [String: Any] ?? [:]
        guard metadata["diarization"] as? Bool == true else {
            return Plan(isDiarized: false, rows: [], spans: [:], skipped: [:])
        }
        let findings = EchoNotice.Findings(json: json)
        let names = (metadata["speaker_names"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
        let lines = lines(of: json)
        let present = Dictionary(grouping: lines, by: \.row.track).mapValues { Set($0.map(\.row.label)) }
        return plan(
            lines: lines, tracks: tracks, budget: budget, minimum: SpeakerMemoryPolicy.minimumSecondsToSuggest,
            isEchoVoice: { row in findings.voice(forRow: row.label).map { $0.track == row.track } ?? false },
            isUnattributed: { row in isUnattributed(label: row.label, track: row.track, names: names, present: present[row.track]) })
    }

    /// Whether a row holds the lines nobody could be tied to: its label is "Remote Unknown" / "Local
    /// Unknown" / "Unknown", or a name one of those was renamed to (`speaker_names`, walked backwards:
    /// "Remote Unknown" named Bob is still nobody's lines). Any such origin is enough: a row that mixes
    /// them with a real speaker's lines is never a clean print.
    ///
    /// - Parameter present: the labels the channel's lines carry now. With it, an old entry whose
    ///   unattributed lines are now called something else (`TranscriptRenamer.currentLabel`) does not
    ///   block `label`; when that cannot be told (nil), it does — a print left out, never a wrong one.
    public static func isUnattributed(label: String, track: String, names: [String: String], present: Set<String>? = nil) -> Bool {
        let unattributed: Set<String> = [SpeakerAssignment.unattributedLabel(source: track), SpeakerAssignment.unknownSpeaker]
        if unattributed.contains(label) { return true }
        var into: [String: [String]] = [:]
        for (from, to) in names where from != to { into[to, default: []].append(from) }
        var origins: Set<String> = []
        var seen: Set<String> = [label], stack = [label]
        while let current = stack.popLast() {
            for source in into[current] ?? [] where seen.insert(source).inserted {
                if unattributed.contains(source) { origins.insert(source) }
                stack.append(source)
            }
        }
        guard !origins.isEmpty else { return false }
        guard let present else { return true }
        return origins.contains { origin in
            TranscriptRenamer.currentLabel(of: origin, names: names, present: present).map { $0 == label } ?? true
        }
    }

    /// The same from lines, whoever made them: a transcript's, or one chunk's on its way to being one.
    /// - Parameter minimum: the speech a row needs to be planned at all. A chunk asks for none: ten
    ///   seconds are asked of the recording, when its chunks are pooled.
    static func plan(
        lines: [Line], tracks: Set<String>?, budget: TimeInterval, minimum: TimeInterval,
        isEchoVoice: (SpeakerRow) -> Bool, isUnattributed: (SpeakerRow) -> Bool = { _ in false }
    ) -> Plan {
        let budget = budget.isNaN ? 0 : min(max(budget, 0), maximumSeconds)

        var rows: [SpeakerRow] = []
        var seen: Set<SpeakerRow> = []
        for line in lines where (tracks?.contains(line.row.track) ?? true) && seen.insert(line.row).inserted {
            rows.append(line.row)
        }

        let unflagged = lines.filter { !$0.flagged }
        // The other side's speech, by start: what a mic line must not overlap.
        let remoteSpeech = unflagged.filter(\.row.isRemote).sorted { $0.start < $1.start }
        func overlapsRemoteSpeech(_ span: Span) -> Bool {
            for remote in remoteSpeech {
                if remote.start >= span.end { break }
                if remote.end > span.start { return true }
            }
            return false
        }
        // The names the other side's rows carry, whatever their lines are worth and whichever channels
        // were asked for: a mic row of one of those names gives no print (`nameOnBothSides`).
        let remoteNames = Set(lines.lazy.filter(\.row.isRemote).map(\.row.label)
            .filter { !SpeakerNameCarryOver.isPipelineLabel($0) }.map(VoiceprintStore.nameKey))

        var spans: [SpeakerRow: [Span]] = [:]
        var skipped: [SpeakerRow: SkipReason] = [:]
        for row in rows {
            if row.label == SpeakerAssignment.unattributedLabel(source: row.track)
                || row.label == SpeakerAssignment.unknownSpeaker || isUnattributed(row) {
                skipped[row] = .unattributed
                continue
            }
            if isEchoVoice(row) {
                skipped[row] = .echoVoice
                continue
            }
            if row.isLocal, remoteNames.contains(VoiceprintStore.nameKey(row.label)) {
                skipped[row] = .nameOnBothSides
                continue
            }
            // Judged among the channel's own lines: another speaker on the same channel is what talks
            // over a line (the other channel is another file, or the other half of the archive). A
            // line talked over holds two voices and is never taken, even when the clean ones run out:
            // a short print, or none, not a contaminated one.
            let channel = unflagged.filter { $0.row.track == row.track }.map {
                SpeakerSampleSelector.Candidate(speaker: $0.row.label, start: $0.start, end: $0.end, source: $0.row.track, text: "")
            }
            var taken: [Span] = []
            var total: TimeInterval = 0
            for candidate in SpeakerSampleSelector.partition(speaker: row.label, allSegments: channel).clean {
                guard candidate.duration >= minimumLineSeconds else { continue }
                var span = Span(start: candidate.start + edgeTrimSeconds, end: candidate.end - edgeTrimSeconds)
                if row.isLocal, overlapsRemoteSpeech(span) { continue }
                let room = budget - total
                // What is left of the budget is less than the shortest line gives: full.
                guard room >= minimumLineSeconds - 2 * edgeTrimSeconds - 1e-9 else { break }
                if span.seconds > room { span = Span(start: span.start, end: span.start + room) }
                taken.append(contentsOf: pieces(of: span))
                total += span.seconds
            }
            // 1e-9: ten seconds made of trimmed lines is ten seconds, whatever the sum rounds to.
            if !taken.isEmpty, total + 1e-9 >= minimum {
                spans[row] = taken
            } else {
                skipped[row] = .tooLittleSpeech
            }
        }
        return Plan(isDiarized: true, rows: rows, spans: spans, skipped: skipped)
    }

    /// `span` as equal pieces of at most `maximumSpanSeconds`.
    private static func pieces(of span: Span) -> [Span] {
        let count = max(1, Int((span.seconds / maximumSpanSeconds - 1e-9).rounded(.up)))
        guard count > 1 else { return [span] }
        let length = span.seconds / Double(count)
        return (0..<count).map { i in
            Span(start: span.start + Double(i) * length,
                 end: i == count - 1 ? span.end : span.start + Double(i + 1) * length)
        }
    }

    // MARK: - Extraction

    /// The prints of a transcript on disk. Reads the transcript and the spans it chose; writes nothing.
    /// Blocking file reads: call it off the main actor, bounded by the caller (spec §4.4).
    ///
    /// - Parameter mode: `speaker_memory`. Off: nothing is opened, read or embedded.
    public static func extract(
        transcriptAt url: URL, tracks: Set<String>? = nil, mode: SpeakerMemoryMode,
        embedder: any SpeakerEmbedding, audio: any SpeakerSpanAudioReading = SpeakerSpanAudio()
    ) async -> Extraction {
        guard mode == .on else { return Extraction(status: .off) }
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["segments"] is [Any]
        else { return Extraction(status: .unreadable) }
        return await extract(json: json, tracks: tracks, mode: mode, embedder: embedder, audio: audio)
    }

    /// The same from a transcript already read and parsed (the dialog parses it once).
    public static func extract(
        json: [String: Any], tracks: Set<String>? = nil, mode: SpeakerMemoryMode,
        embedder: any SpeakerEmbedding, audio: any SpeakerSpanAudioReading = SpeakerSpanAudio(),
        budget: TimeInterval = maximumSeconds
    ) async -> Extraction {
        await extract(json: json, tracks: tracks, mode: mode, embedder: embedder, from: .files(audio), budget: budget)
    }

    /// The prints of the given rows only (the back-fill's named rows): no other row is read or embedded.
    /// - Parameter shouldContinue: asked before each row; false ends it there (`interrupted`).
    static func extract(
        json: [String: Any], mode: SpeakerMemoryMode, embedder: any SpeakerEmbedding,
        audio: any SpeakerSpanAudioReading, rows: Set<SpeakerRow>, shouldContinue: (@Sendable () -> Bool)? = nil
    ) async -> Extraction {
        await extract(json: json, tracks: nil, mode: mode, embedder: embedder, from: .files(audio), budget: maximumSeconds,
                      only: rows, shouldContinue: shouldContinue)
    }

    /// The prints of ONE channel from that channel's audio already in memory: 16 kHz mono on the
    /// transcript's own timeline, as a re-detect decodes it (the re-cancelled mic where the recording
    /// was echo-cancelled). No file is read.
    static func extract(
        json: [String: Any], track: String, mode: SpeakerMemoryMode, embedder: any SpeakerEmbedding, timeline: [Float]
    ) async -> Extraction {
        await extract(json: json, tracks: [track], mode: mode, embedder: embedder, from: .timeline(timeline), budget: maximumSeconds)
    }

    /// Where a planned span's audio comes from.
    private enum SpanSource {
        /// The recording's files, each span placed by `SpeakerSampleLocator`.
        case files(any SpeakerSpanAudioReading)
        /// One channel's samples at 16 kHz on the transcript's timeline.
        case timeline([Float])
    }

    private static func extract(
        json: [String: Any], tracks: Set<String>?, mode: SpeakerMemoryMode,
        embedder: any SpeakerEmbedding, from source: SpanSource, budget: TimeInterval, only: Set<SpeakerRow>? = nil,
        shouldContinue: (@Sendable () -> Bool)? = nil
    ) async -> Extraction {
        guard mode == .on else { return Extraction(status: .off) }
        let started = ContinuousClock.now
        let whole = plan(json: json, tracks: tracks, budget: budget)
        guard whole.isDiarized else { return Extraction(status: .notDiarized) }
        // Planned over every line (who talks over whom, which names are on both sides); only the
        // asked rows go further.
        let plan = only.map { rows in
            Plan(isDiarized: true, rows: whole.rows.filter(rows.contains), spans: whole.spans.filter { rows.contains($0.key) },
                 skipped: whole.skipped.filter { rows.contains($0.key) })
        } ?? whole
        var skipped = plan.skipped
        // Nothing to embed: the model is not asked what it is (it would hash its files for nothing).
        guard !plan.spans.isEmpty else { return Extraction(status: .extracted, skipped: skipped) }

        guard let model = await model(of: embedder) else {
            Logger.transcription.error("Speaker prints: the embedding model is not available — nothing extracted")
            return Extraction(status: .embedderUnavailable, skipped: skipped)
        }

        // The recording's audio layout, as the rename dialog's samples resolve it (#132).
        let metadata = json["metadata"] as? [String: Any] ?? [:]
        let paths = (metadata["audio_paths"] as? [String] ?? []).map { URL(fileURLWithPath: $0) }
        let layout = SpeakerSampleLocator.classify(audioPaths: paths)
        let durations = SpeakerSampleLocator.durations(for: layout, cached: metadata["chunk_durations"] as? [Double])
        let offsets = metadata["chunk_offsets"] as? [Double]

        var candidates: [CandidatePrint] = []
        for row in plan.rows {
            guard let spans = plan.spans[row] else { continue }
            if let shouldContinue, !shouldContinue() { return Extraction(status: .interrupted, skipped: skipped) }
            // The spans' audio laid end to end: about a minute, never the recording.
            var samples: [Float] = []
            var placed: [Range<TimeInterval>] = []
            for span in spans {
                let read: [Float]
                switch source {
                case .files(let audio):
                    guard let location = SpeakerSampleLocator.locate(
                        source: row.track, start: span.start, end: span.end, layout: layout,
                        chunkDurations: durations, chunkOffsets: offsets, maxSampleDuration: maximumSpanSeconds),
                        let found = try? audio.samples(at: location)
                    else { continue }
                    read = found
                case .timeline(let channel):
                    // Clamped as Doubles first: `Int(_:)` traps outside its range.
                    let length = Double(channel.count)
                    let first = Int(min((span.start * SpeakerSpanAudio.sampleRate).rounded(), length))
                    let last = Int(min((span.end * SpeakerSpanAudio.sampleRate).rounded(), length))
                    guard last > first else { continue }
                    read = Array(channel[first..<last])
                }
                guard !read.isEmpty else { continue }
                let from = Double(samples.count) / SpeakerSpanAudio.sampleRate
                samples.append(contentsOf: read)
                placed.append(from..<(Double(samples.count) / SpeakerSpanAudio.sampleRate))
            }
            let seconds = Double(samples.count) / SpeakerSpanAudio.sampleRate
            guard !placed.isEmpty else {
                skipped[row] = .audioUnavailable
                continue
            }
            // One sample short of ten seconds after resampling is still ten seconds of speech.
            guard seconds + 0.01 >= SpeakerMemoryPolicy.minimumSecondsToSuggest else {
                skipped[row] = .tooLittleSpeech
                continue
            }
            guard let vectors = try? await embedder.embed(audio: samples, spans: placed),
                  let pooled = pool(vectors, weights: placed.map { $0.upperBound - $0.lowerBound }, dimension: model.dimension)
            else {
                skipped[row] = .embeddingFailed
                continue
            }
            candidates.append(CandidatePrint(
                row: row, vector: pooled.print, seconds: seconds, consistency: pooled.consistency, model: model))
        }

        let elapsed = ContinuousClock.now - started
        let milliseconds = Int(elapsed.components.seconds) * 1000 + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
        Logger.transcription.info(
            "Speaker prints: \(candidates.count, privacy: .public) of \(plan.rows.count, privacy: .public) rows, \(skipped.count, privacy: .public) skipped, in \(milliseconds, privacy: .public) ms")
        return Extraction(status: .extracted, candidates: candidates, skipped: skipped)
    }

    /// What `embedder` is, with this file's recipe whatever the embedder states. nil when it cannot say
    /// (its files are missing).
    static func model(of embedder: any SpeakerEmbedding) async -> VoiceprintModelIdentity? {
        guard let stated = try? await embedder.embeddingIdentity() else { return nil }
        return VoiceprintModelIdentity(
            provider: stated.provider, revision: stated.revision, digest: stated.digest,
            dimension: stated.dimension, recipe: recipeVersion)
    }

    /// The print of a row's span vectors, and how consistent they are. nil unless there is exactly one
    /// usable vector of the model's length per span: a row is never printed from part of an answer.
    static func pool(_ vectors: [[Float]], weights: [Double], dimension: Int) -> (print: [Float], consistency: Double)? {
        // No vectors at all: the sum has no direction, so `normalised` below refuses it.
        guard vectors.count == weights.count, dimension > 0 else { return nil }
        var units: [[Float]] = []
        for vector in vectors {
            // Each vector counts by its direction only, whatever length the embedder gives it (FluidAudio's
            // are within 0.001 of unit length today, gotcha 113; the seam does not promise it).
            guard vector.count == dimension, let unit = VoiceprintMath.normalised(vector) else { return nil }
            units.append(unit)
        }
        var sum = [Float](repeating: 0, count: dimension)
        for (unit, weight) in zip(units, weights) {
            guard weight.isFinite, weight > 0 else { return nil }
            for i in 0..<dimension { sum[i] += Float(weight) * unit[i] }
        }
        guard let print = VoiceprintMath.normalised(sum) else { return nil }
        // One vector is always its own print: that says nothing about the row being one voice.
        guard units.count > 1 else { return (print, 0) }
        let cosines = units.compactMap { VoiceprintMath.cosine($0, print) }
        guard cosines.count == units.count else { return nil }
        return (print, cosines.reduce(0, +) / Double(cosines.count))
    }
}

/// Lets a diarization pass and an embedding share one diarizer's models (#68).
///
/// FluidAudio's `embedSpans` must not run while `process` or `prepare` runs on the same manager, and
/// an actor does not give that: `FluidAudioDiarizer` re-enters at every `await`. An embedding waits
/// for the passes in flight and runs alone; a pass waits only for an embedding — one in flight, or one
/// waiting its turn, so passes that keep arriving (a recording's chunks) never leave an embedding
/// waiting for good. Passes never wait for each other otherwise, so a chunk's two streams are
/// diarized side by side as before; with speaker memory on, the chunk's embeddings come after both
/// (`ChunkProcessor`, step 3c) and hold the next pass for under a second.
actor SpeakerModelGate {
    enum Use: Sendable {
        /// A diarization pass (`process`, `prepare`, `cluster`).
        case pass
        /// An embedding: alone on the models.
        case embedding
    }

    private var passes = 0
    private var embedding = false
    /// Embeddings waiting their turn: a pass that arrives now goes after them.
    private var embeddingsWaiting = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// Returns once `use` may run. Every `begin` is followed by one `end`.
    func begin(_ use: Use) async {
        switch use {
        case .pass:
            while embedding || embeddingsWaiting > 0 { await wait() }
            passes += 1
        case .embedding:
            embeddingsWaiting += 1
            while embedding || passes > 0 { await wait() }
            embeddingsWaiting -= 1
            embedding = true
        }
    }

    func end(_ use: Use) {
        switch use {
        case .pass: passes -= 1
        case .embedding: embedding = false
        }
        // Everyone looks again: each re-checks its own condition.
        let waking = waiters
        waiters = []
        waking.forEach { $0.resume() }
    }

    nonisolated func pass<T>(_ body: () async throws -> T) async rethrows -> T {
        try await run(.pass, body)
    }

    nonisolated func embedding<T>(_ body: () async throws -> T) async rethrows -> T {
        try await run(.embedding, body)
    }

    /// `body` between a `begin` and its `end`, whether it returns or throws.
    private nonisolated func run<T>(_ use: Use, _ body: () async throws -> T) async rethrows -> T {
        await begin(use)
        do {
            let value = try await body()
            await end(use)
            return value
        } catch {
            await end(use)
            throw error
        }
    }

    private func wait() async {
        await withCheckedContinuation { waiters.append($0) }
    }
}

/// The SHA-256 that names an embedding model's files (`VoiceprintModelIdentity.digest`): over every
/// file of the model folders, by folder name, relative path and content. A changed, added, removed
/// or moved file is another model. A hidden file is not part of it: a `.DS_Store` Finder leaves in
/// the folder must not make every saved print inert. Local only.
enum SpeakerEmbeddingModelDigest {

    enum DigestError: Error {
        case noModelFiles
    }

    static func digest(ofModelFoldersAt folders: [URL]) throws -> String {
        guard !folders.isEmpty else { throw DigestError.noModelFiles }
        var hasher = SHA256()
        for folder in folders {
            let entries = try ModelManifestService.hashAllFiles(under: folder).filter { entry in
                !entry.relativePath.split(separator: "/").contains { $0.hasPrefix(".") }
            }
            guard !entries.isEmpty else { throw DigestError.noModelFiles }
            for entry in entries.sorted(by: { $0.relativePath < $1.relativePath }) {
                hasher.update(data: Data("\(folder.lastPathComponent)/\(entry.relativePath)\n\(entry.sha256)\n".utf8))
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
