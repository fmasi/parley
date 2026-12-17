import Foundation
import os

// Speaker memory at pipeline time (#68): a recording's voice prints are made while its chunks are
// processed, from the audio the diarizer just read — the system WAV and, with `mic_echo_cancel` on,
// the echo-cancelled copy of the mic (the raw mic WAV otherwise) — and never again from the archive.
//
// Privacy (spec §4.7): what is here lives in process memory only. Nothing in this file is Codable,
// nothing here is written to `session.json`, a transcript, a `.diag` file or a log; a crash loses the
// prints of the chunks already processed (no print, never a wrong one). At finalize the pooled prints
// go to the encrypted store, unnamed, until the user names their rows.

extension SpeakerPrintExtractor {

    /// One embedded span of a chunk: its seconds and its direction (L2-normalised).
    public struct EmbeddedSpan: Equatable, Sendable {
        public let seconds: Double
        public let unit: [Float]

        public init(seconds: Double, unit: [Float]) {
            self.seconds = seconds
            self.unit = unit
        }
    }

    /// The spans of one chunk's speaker rows, under the chunk's own labels ("Remote Speaker 2" here
    /// may be the recording's "Remote Speaker 1": finalize's speaker mapping says which).
    public struct ChunkPrints: Equatable, Sendable {
        public let model: VoiceprintModelIdentity
        public let rows: [SpeakerRow: [EmbeddedSpan]]

        public init(model: VoiceprintModelIdentity, rows: [SpeakerRow: [EmbeddedSpan]]) {
            self.model = model
            self.rows = rows
        }
    }

    /// Recipe 1 on one processed chunk: its lines as they stand after the echo check, each row's spans
    /// read from the file its stream was diarized from and embedded in one call. At most
    /// `maximumSeconds` per row, the longest lines first — all the recording's pool can take from one chunk.
    ///
    /// - Parameters:
    ///   - segments: the chunk's lines, chunk-relative times, labels as the chunk carries them.
    ///   - echoLabels: the mic clusters the echo check judged to be the other side's voice.
    ///   - diarizedTracks: the streams a diarizer labelled; a stream it did not has no speaker rows.
    ///   - audio: per track, the file that stream's diarizer read.
    /// - Returns: nil when no row gave a span, or the model cannot say what it is.
    static func embedChunk(
        segments: [LabeledSegment], echoLabels: Set<String>, diarizedTracks: Set<String>, audio: [String: URL],
        embedder: any SpeakerEmbedding, reader: any SpeakerSpanAudioReading = SpeakerSpanAudio(mixdown: true)
    ) async -> ChunkPrints? {
        let lines: [Line] = segments.compactMap { segment in
            guard !segment.speaker.isEmpty else { return nil }
            // A single-stream chunk's lines carry no source: the one file, the remote side.
            let track = segment.source.isEmpty ? SpeakerRow.remoteTrack : segment.source
            // A line with no usable time is a line of no length: never taken, and over nobody.
            let timed = segment.start.isFinite && segment.end.isFinite && segment.start >= 0 && segment.end > segment.start
            return Line(row: SpeakerRow(track: track, label: segment.speaker), start: timed ? segment.start : 0,
                        end: timed ? segment.end : 0, flagged: segment.isFlagged)
        }
        let plan = plan(lines: lines, tracks: diarizedTracks, budget: maximumSeconds, minimum: 0,
                        isEchoVoice: { $0.isLocal && echoLabels.contains($0.label) })
        // Nothing to embed: the model is not asked what it is.
        guard !plan.spans.isEmpty, let model = await model(of: embedder) else { return nil }

        var rows: [SpeakerRow: [EmbeddedSpan]] = [:]
        for row in plan.rows {
            guard let spans = plan.spans[row], let file = audio[row.track] else { continue }
            var samples: [Float] = []
            var placed: [Range<TimeInterval>] = []
            for span in spans {
                let location = SpeakerSampleLocation(url: file, start: span.start, end: span.end, isLocal: row.isLocal)
                guard let read = try? reader.samples(at: location), !read.isEmpty else { continue }
                let from = Double(samples.count) / SpeakerSpanAudio.sampleRate
                samples.append(contentsOf: read)
                placed.append(from..<(Double(samples.count) / SpeakerSpanAudio.sampleRate))
            }
            guard !placed.isEmpty, let vectors = try? await embedder.embed(audio: samples, spans: placed) else { continue }
            // One usable vector of the model's length per span — as many as were asked — or the row
            // gives nothing here: a row is never printed from part of an answer.
            let units = vectors.compactMap { $0.count == model.dimension ? VoiceprintMath.normalised($0) : nil }
            guard units.count == placed.count else { continue }
            rows[row] = zip(placed, units).map { EmbeddedSpan(seconds: $0.upperBound - $0.lowerBound, unit: $1) }
        }
        return rows.isEmpty ? nil : ChunkPrints(model: model, rows: rows)
    }
}

/// A recording's chunk prints while it is processed, and their pooling per speaker at finalize.
/// Owned by the recording's `ChunkProcessor`; filled from its chunk tasks, read once at finalize.
public final class SpeakerChunkPrints: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Int: SpeakerPrintExtractor.ChunkPrints] = [:]
    /// Which recording these are of: `key(sessionId:in:)`. Finalize keeps prints only under the
    /// recording they were made from (a runner still holding another recording's processor).
    public let session: String

    public init(session: String = "") {
        self.session = session
    }

    public static func key(sessionId: String, in outputDirectory: URL) -> String {
        outputDirectory.appendingPathComponent(sessionId).path
    }

    /// Chunks that gave at least one span.
    public var chunkCount: Int { lock.withLock { chunks.count } }

    /// A chunk processed again replaces what it gave before.
    public func add(_ prints: SpeakerPrintExtractor.ChunkPrints, chunk index: Int) {
        lock.withLock { chunks[index] = prints }
    }

    /// One print per speaker of the recording, pooled over its chunks as recipe 1 pools a transcript's
    /// lines: the longest spans first until `maximumSeconds`, each by its seconds; under
    /// `minimumSecondsToSuggest` in all, none.
    ///
    /// - Parameters:
    ///   - mapping: finalize's speaker mapping, chunk index → chunk label → the transcript's label. A
    ///     label it does not hold keeps its own name, as the merger's lines do.
    ///   - only: the recording's chunk indexes; a chunk that is not among them gives nothing.
    public func candidates(mapping: [Int: [String: String]], only: Set<Int>? = nil) -> [CandidatePrint] {
        let chunks = lock.withLock { self.chunks }.filter { only?.contains($0.key) ?? true }
        // One model per print: the latest chunk's (a model changes only between recordings, so this
        // is every chunk's; were it not, vectors of two models are never pooled).
        guard let model = chunks.max(by: { $0.key < $1.key })?.value.model else { return [] }

        var spans: [SpeakerRow: [SpeakerPrintExtractor.EmbeddedSpan]] = [:]
        for (index, chunk) in chunks.sorted(by: { $0.key < $1.key }) where chunk.model == model {
            for (row, embedded) in chunk.rows.sorted(by: { ($0.key.track, $0.key.label) < ($1.key.track, $1.key.label) }) {
                let label = mapping[index]?[row.label] ?? row.label
                spans[SpeakerRow(track: row.track, label: label), default: []] += embedded.filter {
                    $0.seconds.isFinite && $0.seconds > 0 && $0.unit.count == model.dimension
                }
            }
        }

        var candidates: [CandidatePrint] = []
        for (row, embedded) in spans.sorted(by: { ($0.key.track, $0.key.label) < ($1.key.track, $1.key.label) }) {
            var units: [[Float]] = []
            var weights: [Double] = []
            var total = 0.0
            // Stable: among spans of one length, the earlier chunk's first.
            for (_, span) in embedded.enumerated().sorted(by: { ($1.element.seconds, $0.offset) < ($0.element.seconds, $1.offset) }) {
                let room = SpeakerPrintExtractor.maximumSeconds - total
                guard room > 1e-9 else { break }
                let weight = min(span.seconds, room)
                units.append(span.unit)
                weights.append(weight)
                total += weight
            }
            // 1e-9: ten seconds made of trimmed lines is ten seconds, whatever the sum rounds to.
            guard total + 1e-9 >= SpeakerMemoryPolicy.minimumSecondsToSuggest,
                  let pooled = SpeakerPrintExtractor.pool(units, weights: weights, dimension: model.dimension)
            else { continue }
            candidates.append(CandidatePrint(row: row, vector: pooled.print, seconds: total, consistency: pooled.consistency, model: model))
        }
        return candidates
    }
}

extension VoiceprintStore {
    /// At launch, whatever `speaker_memory` says: the unnamed prints past their days leave the file.
    /// An unnamed voice must not outlive its days because the user turned the feature off or stopped
    /// recording. Deletion only; with no store file nothing is opened (no Keychain read). Bounded,
    /// and off the main actor at its call site.
    @discardableResult
    public static func dropExpiredAtLaunch(config: Config, store: VoiceprintStore? = nil) async -> Bool {
        let store = store ?? .atDefaultLocation(for: config)
        return await onTheWayOut("dropping unnamed prints past their days") { try await store.dropExpiredPending() }
    }

    /// A change to the store made on the way out of a pipeline step (finalize, a re-detect): bounded,
    /// and never the step's failure — what could not be kept is a log line in counts, and no print.
    /// - Returns: whether the change was made.
    @discardableResult
    static func onTheWayOut(
        _ what: String, seconds: Double = 10, _ change: @escaping @Sendable () async throws -> Void
    ) async -> Bool {
        do {
            try await withCancellingDeadline(seconds: seconds, label: "voice prints: \(what)") { try await change() }
            return true
        } catch {
            Logger.files.error("Voice prints: \(what, privacy: .public) did not complete — nothing kept from this step")
            return false
        }
    }
}
