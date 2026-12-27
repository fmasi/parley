import AVFoundation
import Foundation
import os

/// Re-runs diarization on ONE channel of an existing recording at a user-stated speaker count,
/// and rewrites the transcript with the result (#67).
///
/// Why this exists at all: the diarizer's speaker count is a guess, and it is wrong in both
/// directions. On 2026-08-26 it invented a second remote speaker out of 28s of fragments; on
/// 2026-09-02 it collapsed two people sharing a speakerphone into one. `DiarizationCleanup` fixes
/// the first automatically. Nothing automatic fixes the second — only the person who was there
/// knows how many people were talking — so this is the manual override, offered *after* the
/// recording when the user can see the speaker list is wrong.
public enum TranscriptRediarizer {

    /// Replace one source's segments with a freshly labeled set, keeping the other source as-is.
    ///
    /// Not a 1:1 relabel: word-level boundary splitting (#120) can turn one ASR segment into two
    /// when a speaker change lands mid-segment — measured 73 → 84 segments on a speakerphone call
    /// with two people on one mic — so the target source is replaced wholesale rather than patched
    /// in place.
    public static func mergeRelabeled(
        into segments: [[String: Any]],
        source: String,
        relabeled: [LabeledSegment]
    ) -> [[String: Any]] {
        // Flagged segments (`filtered` / `echo` / `duplicate`, or no usable time) on this channel are
        // kept as they are given: they are not relabeled here, and replacing the channel wholesale
        // must not drop them (P10/P11, R2b item 5). `rediarize` sets their label first (#296).
        var kept = segments.filter { ($0["source"] as? String) != source || TranscriptAssembler.isFlagged($0) }
        kept.append(contentsOf: relabeled.map { seg in
            var dict: [String: Any] = [
                "start": seg.start,
                "end": seg.end,
                "speaker": seg.speaker,
                "source": seg.source,
                "text": seg.text,
            ]
            if let confidence = seg.confidence { dict["confidence"] = confidence }
            if let language = seg.language { dict["language"] = language }
            // Same rule as TranscriptAssembler: a flag is written when set, never silently dropped.
            if seg.filtered { dict["filtered"] = true }
            if seg.echo { dict["echo"] = true }
            if seg.duplicate { dict["duplicate"] = true }
            return dict
        })
        // Timed segments in time order; a segment with no usable time is never placed at 0 — it
        // follows them, in its original order.
        let timed = kept.filter(TranscriptAssembler.hasUsableTime)
            .sorted { ($0["start"] as? Double ?? 0) < ($1["start"] as? Double ?? 0) }
        return timed + kept.filter { !TranscriptAssembler.hasUsableTime($0) }
    }

    /// Metadata key holding the names a re-detect cleared, so a mistaken one is recoverable.
    static let previousNamesKey = "speaker_names_previous"

    private static func labelPrefix(for source: String) -> String {
        source == "local" ? "Local " : "Remote "
    }

    /// The `speaker_names` entries belonging to one channel.
    ///
    /// Speaker labels are channel-prefixed, so the prefix is the whole of the ownership test. The
    /// dialog uses this to decide whether re-detecting has anything to destroy, and therefore
    /// whether to ask first.
    public static func channelNames(in metadata: [String: Any], source: String) -> [String: String] {
        let names = metadata["speaker_names"] as? [String: String] ?? [:]
        let prefix = labelPrefix(for: source)
        return names.filter { $0.key.hasPrefix(prefix) }
    }

    /// The names stored for one channel in a transcript on disk.
    ///
    /// Only used to decide whether a re-detect has anything to destroy, and therefore whether to
    /// ask first — an unreadable file yields no names, because the re-diarize that follows will
    /// fail on its own read and report it properly.
    public static func channelNames(inTranscriptAt url: URL, source: String) -> [String: String] {
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let metadata = json["metadata"] as? [String: Any]
        else { return [:] }
        return channelNames(in: metadata, source: source)
    }

    /// The keys of `speaker_names` that belong to one channel: its labels', and the names they were
    /// given that a later rename keyed in turn (`Sam → Tom` after `Remote Speaker 1 → Sam`, #270).
    /// A name reached from the other channel's labels as well is shared (a rename applies to every
    /// line carrying the name, on both channels) and is not counted as this channel's.
    static func channelRenameKeys(in names: [String: String], source: String) -> Set<String> {
        func reached(from prefix: String) -> Set<String> {
            var keys = Set(names.keys.filter { $0.hasPrefix(prefix) })
            var stack = Array(keys)
            while let key = stack.popLast() {
                if let next = names[key], names[next] != nil, keys.insert(next).inserted { stack.append(next) }
            }
            return keys
        }
        let other = source == "local" ? "remote" : "local"
        let theirs = reached(from: labelPrefix(for: other))
        let prefix = labelPrefix(for: source)
        return reached(from: prefix).filter { $0.hasPrefix(prefix) || !theirs.contains($0) }
    }

    /// Clear the re-diarized channel's speaker names, stashing them under `speaker_names_previous`.
    ///
    /// Names are NOT carried across a re-detect BY KEY, and this is deliberate (#202). Speaker
    /// numbering is positional: "Remote Speaker 1" after a fresh clustering is whichever cluster that
    /// run happened to emit first, which can easily be a different person. Keeping a name because its
    /// key survived therefore re-points it at a voice nobody chose it for — silent mislabelling of
    /// a record this product asks people to rely on. A name attached to the wrong voice is not
    /// recoverable at all, because nothing about it looks wrong.
    ///
    /// What does carry a name is the speech itself (#359): `Outcome.labelOverlap` says which new
    /// speaker took which old label's lines, and the rename dialog puts a name back in a new
    /// speaker's field only where most of the speech on both sides matches
    /// (`SpeakerNameCarryOver`), for the person to see and save. The transcript keeps none of them
    /// until then.
    ///
    /// The cleared map is stashed rather than discarded so a mistaken re-detect leaves a trail, and
    /// it MERGES into any existing stash — overwriting would throw away the other channel's history
    /// (the #162 mistake, in a new place). Where the same key appears twice the newer name wins: the
    /// stash is a recovery aid, and the most recent answer is the one worth recovering.
    ///
    /// The other channel is untouched, and a channel with no names is left exactly as it was — no
    /// empty stash key appears in a file people read.
    public static func clearingChannelNames(in metadata: [String: Any], source: String) -> [String: Any] {
        let names = metadata["speaker_names"] as? [String: String] ?? [:]
        let goes = channelRenameKeys(in: names, source: source)
        guard !goes.isEmpty else { return metadata }
        let cleared = names.filter { goes.contains($0.key) }

        var metadata = metadata
        let kept = names.filter { !goes.contains($0.key) }
        if kept.isEmpty {
            metadata["speaker_names"] = nil
        } else {
            metadata["speaker_names"] = kept
        }

        var previous = metadata[previousNamesKey] as? [String: String] ?? [:]
        previous.merge(cleared) { _, newer in newer }
        metadata[previousNamesKey] = previous
        return metadata
    }

    /// Metadata key, `true` once the keys of `echo_clusters[].matched_remote` are known to be the
    /// remote channel's labels as its lines carry them (#270): stamped when a remote re-detect
    /// remaps them (`remappingMatchedRemote`) and when a mic re-detect writes the record again.
    public static let matchedRemoteCurrentKey = "echo_matched_remote_current"

    /// Whether the keys of `matched_remote` can be resolved at all (#270). A remote channel
    /// re-detected by a build that did not remap them (before #270: `rediarized_channels` holds
    /// "remote", or an older build's `speaker_count_remote`, and no `echo_matched_remote_current`)
    /// holds the labels of a clustering that no longer exists: "Remote Speaker 1" there is
    /// whoever that run numbered first, which may be somebody else now. Such keys are unknown.
    public static func matchedRemoteIsCurrent(in metadata: [String: Any]) -> Bool {
        if metadata[matchedRemoteCurrentKey] as? Bool == true { return true }
        guard let rediarized = TranscriptRenamer.rediarizedChannels(in: metadata) else { return false }
        return !rediarized.contains("remote")
    }

    /// Follows the remote speakers a re-detect of the REMOTE channel renumbered, in `echo_clusters`
    /// (#270).
    ///
    /// `matched_remote` is keyed by the remote labels the echo check saw. A re-detect writes the
    /// channel's labels again — "Remote Speaker 1" can be somebody else now — so a key left as it was
    /// makes the speaker card name a remote speaker who is not the one it matched. Each key goes to
    /// the label that now carries that speaker's speech, by the same rule a name is kept
    /// (`SpeakerNameCarryOver`, `Overlap`): more than half of the old label's speech went to one new
    /// label, and no other new label took a quarter or more of it. Any other key is DROPPED, never
    /// guessed: a stale or wrong label is a silent wrong answer, a missing one reads "the other
    /// side". Keys that land on one new label add up.
    ///
    /// The key is the label the check saw, and a rename may have given that speaker a name since,
    /// which is what the lines carried: `TranscriptRenamer.currentLabel`, with the labels that had
    /// speech before as the lines' labels. A key whose name the renames cannot settle (a name reused
    /// for someone else) is dropped. So is every key of a record `matchedRemoteIsCurrent` says is
    /// stale. Call it BEFORE the channel's names are cleared; it stamps
    /// `echo_matched_remote_current`.
    ///
    /// Entries are taken one at a time: one that is not an object, or has no `matched_remote`, is
    /// left as it was; a key whose seconds are not a finite number is dropped. A record without
    /// `echo_clusters`, or with none in it, is returned as it was.
    ///
    /// - Parameter overlap: the speech each label of the remote channel had before shares with the
    ///   label it has now (`Outcome.labelOverlap`).
    public static func remappingMatchedRemote(
        in metadata: [String: Any], overlap: SpeakerNameCarryOver.Overlap
    ) -> [String: Any] {
        guard let entries = metadata["echo_clusters"] as? [Any], !entries.isEmpty else { return metadata }
        let names = metadata["speaker_names"] as? [String: String] ?? [:]
        let current = matchedRemoteIsCurrent(in: metadata)
        let hadSpeech = Set(overlap.oldSpeech.filter { $0.value > 0 }.keys)

        /// Where that speaker went, or nil when there is no clear answer.
        func home(of key: String) -> String? {
            guard current, let label = TranscriptRenamer.currentLabel(of: key, names: names, present: hadSpeech),
                  let total = overlap.oldSpeech[label], total > 0, let perNew = overlap.seconds[label],
                  let best = perNew.max(by: { ($0.value, $1.key) < ($1.value, $0.key) }),
                  best.value > SpeakerNameCarryOver.most * total,
                  !perNew.contains(where: { $0.key != best.key && $0.value >= SpeakerNameCarryOver.offerShare * total })
            else { return nil }
            return best.key
        }

        var dropped = 0
        let remapped: [Any] = entries.map { element in
            guard var entry = element as? [String: Any], let matched = entry["matched_remote"] as? [String: Any]
            else { return element }
            var moved: [String: Double] = [:]
            for (key, value) in matched {
                guard let seconds = (value as? NSNumber)?.doubleValue, seconds.isFinite, let label = home(of: key)
                else { dropped += 1; continue }
                moved[label, default: 0] += seconds
            }
            entry["matched_remote"] = moved.mapValues { ($0 * 1000).rounded() / 1000 }
            return entry
        }
        if dropped > 0 {
            Logger.transcription.info("Re-diarize: \(dropped, privacy: .public) remote label(s) in the echo record had no clear successor and were dropped")
        }
        var out = metadata
        out["echo_clusters"] = remapped
        out[matchedRemoteCurrentKey] = true
        return out
    }

    // MARK: - Orchestration

    /// `metadata.speakers_found_<track>` (#407): the people a re-detect found on a channel, beside
    /// `speaker_count_<track>`, the people stated. Not `speaker_count_found_…`: every reader of
    /// `speaker_count_` takes what follows the prefix for a channel.
    public static func speakersFoundKey(_ source: String) -> String { "speakers_found_\(source)" }

    public struct Outcome: Sendable {
        /// The people found on the channel: its labels that are neither "Unknown" nor an echo cluster.
        public let speakerCount: Int
        /// The people the user stated for the channel (#407). Fewer found is said under the row
        /// (`EchoNotice.redetectShortfall`), never left to look like the answer. nil when not known.
        public var statedCount: Int?
        /// The unflagged lines this re-detect gave a label to.
        public let segmentsRelabeled: Int
        /// The raw clusters on this channel the echo check judged to be the other side's voice
        /// through the speakers, and kept out of the merge (#243). 0 when the check did not run
        /// (the remote channel).
        public let echoClusters: Int
        /// The lines on this channel that check flagged `echo`, those that already carried the flag
        /// and were confirmed included. 0 when the check did not run.
        public let echoFlagged: Int
        /// The speech each label the channel had before shares with each label it has now (#359):
        /// what lets the rename dialog keep the names already typed where the voice clearly matches
        /// (`SpeakerNameCarryOver`). Only lines that are somebody's vote, and an echo cluster is not
        /// among the new labels.
        public var labelOverlap: SpeakerNameCarryOver.Overlap = .none
        /// Speaker memory (#68): how many fresh voice prints the re-detected channel gave; nil when
        /// speaker memory was not asked for, or off.
        public var printsMade: Int?
        /// The mic channel of an echo-cancelled recording (#342): the audio files whose echo cancellation failed this
        /// time, so their raw mic was diarized. Recorded in the transcript (`echo_cancel_failed`, and
        /// `mic_echo_cancel.redetect`) and said in the dialog; no voice print is made from such a decode. 0 otherwise.
        public var echoCancelFallbacks = 0

        /// This outcome once the user kept one voice it refused as a separate speaker (`RedetectCandidates`):
        /// one more person found, so the shortfall under the row says what the transcript now holds.
        public func keepingOneMoreVoice() -> Outcome {
            var out = Outcome(speakerCount: speakerCount + 1, segmentsRelabeled: segmentsRelabeled, echoClusters: echoClusters,
                              echoFlagged: echoFlagged, labelOverlap: labelOverlap)
            // A Keep says who was there: never more people found than stated (`RedetectCandidates.keeping`).
            out.statedCount = statedCount.map { max($0, speakerCount + 1) }
            out.printsMade = printsMade
            out.echoCancelFallbacks = echoCancelFallbacks
            return out
        }
    }

    /// What a re-detect does for speaker memory (#68): the channel's old prints are dropped from the
    /// store and fresh ones made from the audio the re-detect itself decoded (the re-cancelled mic on
    /// a recording made with echo cancellation), never from a second read of the archive.
    public struct SpeakerPrints: Sendable {
        public let embedder: any SpeakerEmbedding
        public let store: VoiceprintStore

        public init(embedder: any SpeakerEmbedding, store: VoiceprintStore) {
            self.embedder = embedder
            self.store = store
        }

        /// nil unless `speaker_memory` is on: off, the store is not opened and nothing is embedded.
        public static func ifOn(_ config: Config, embedder: any SpeakerEmbedding, store: VoiceprintStore? = nil) -> SpeakerPrints? {
            guard config.speakerMemory == .on else { return nil }
            return SpeakerPrints(embedder: embedder, store: store ?? .atDefaultLocation(for: config))
        }
    }

    /// A coarse phase report for a running `rediarize`, so a caller can show more than a bare
    /// spinner on a call that can take minutes (#203). `fraction`, when present, is 0...1 within
    /// the CURRENT phase — chunk-splitting is trivially countable (N of M chunks), and the
    /// diarizer backend also reports its own chunk progress during `detectingSpeakers`.
    public struct Progress: Sendable, Equatable {
        public enum Phase: Sendable, Equatable {
            /// Decoding the channel's audio to mono samples (the old "splitting + concatenating").
            case decodingAudio
            /// Running the diarizer over the decoded samples.
            case detectingSpeakers
            /// Clustering a speaker analysis the dialog already holds at the new count (#341): no
            /// decode, no model pass over the audio, and no fraction — it takes seconds.
            case regroupingSpeakers
        }
        public let phase: Phase
        public let fraction: Double?

        public init(phase: Phase, fraction: Double? = nil) {
            self.phase = phase
            self.fraction = fraction
        }
    }

    public enum RediarizeError: LocalizedError {
        case unreadableTranscript
        case noAudioForChannel(String)
        case invalidSpeakerCount(Int)
        case producedNoLabels(String)
        /// A chunk listed in `audio_paths` is not on disk: its 1-based position and the chunk count.
        /// By position, never file name — file names name the meeting and this text reaches the UI.
        case chunkMissing(chunk: Int, of: Int)
        /// A chunk that contributes silence to this channel has no known length (not recorded, and
        /// its file cannot be read): 1-based position and the chunk count.
        case chunkDurationUnknown(chunk: Int, of: Int)
        /// The recording has capture gaps and the chunks' wall-clock offsets were not recorded, so
        /// its timeline cannot be rebuilt without shifting every chunk after a gap.
        case timelineUnknown
        /// The chunks' recorded wall-clock offsets are not ones this recording could have (non-finite,
        /// negative, or beyond its audio plus its gaps) — the timing WAS recorded, but looks
        /// inconsistent.
        case chunkTimingImplausible
        /// The disk the working files go on (the temporary folder's) has less free space than one audio file's
        /// decode needs at once (`scratchBytesNeeded`): refused before it is written, never a full disk part-way.
        case notEnoughScratchSpace(neededBytes: Int, freeBytes: Int)

        public var errorDescription: String? {
            switch self {
            case .chunkMissing(let chunk, let total):
                return "Chunk \(chunk) of \(total) is missing — re-detect cannot rebuild the timeline without it."
            case .chunkDurationUnknown(let chunk, let total):
                return "The length of chunk \(chunk) of \(total) is unknown — re-detect cannot rebuild the timeline without it."
            case .chunkTimingImplausible:
                return "The recording's chunk timing looks corrupted, so re-detect can't place the audio safely."
            case .notEnoughScratchSpace(let needed, let free):
                return "Re-detect needs about \(Self.size(needed)) of free disk space for its working files, and only "
                    + "\(Self.size(free)) is free. Free up some space and try again."
            case .timelineUnknown:
                return "This recording has capture gaps and its chunk timing was not recorded — re-detect cannot rebuild the timeline."
            case .unreadableTranscript: return "Could not read the transcript."
            case .noAudioForChannel(let c): return "No \(c) audio is available for this recording."
            case .invalidSpeakerCount(let n): return "\(n) is not a valid number of speakers."
            case .producedNoLabels(let c): return "Re-detection found no speech on the \(c) channel; the transcript is unchanged."
            }
        }

        /// "2.3 GB", "640 MB": decimal units, as Finder shows free space.
        static func size(_ bytes: Int) -> String {
            bytes >= 1_000_000_000
                ? String(format: "%.1f GB", Double(bytes) / 1e9)
                : "\(max(0, bytes) / 1_000_000) MB"
        }
    }

    /// Re-diarize one channel at `speakerCount` and rewrite the transcript in place.
    ///
    /// **Relabels only — it does not re-run ASR.** The words stay exactly as recorded; only speaker
    /// attribution changes. Re-transcribing would produce marginally better turn boundaries (word
    /// timings let #120 split a segment where a speaker change lands mid-sentence), but silently
    /// rewriting what was *said* to fix who said it is the wrong trade for a record people rely on.
    ///
    /// **On the mic channel the echo check runs before the count is enforced (#243).** With the far
    /// side on loudspeakers its voice comes back through the mic and the diarizer finds it as a
    /// cluster of its own. "One speaker on this side" then merged that cluster into the user: on a
    /// real call about 2,400 of the other participant's words took the user's name. So
    /// `EchoDeduplicator` judges the RAW clusters first, and a cluster it calls echo is kept out of
    /// the merge: its matched lines are flagged `echo`, the rest stay under its own label, and it is
    /// not counted as a person. It never refuses — the count is enforced on everything else — and
    /// re-detecting a transcript that was merged that way takes the echo voice back out.
    ///
    /// **The stated count is people (#265).** On the mic channel the diarizer is first asked for one
    /// voice more than the people stated: a diarizer asked for the people alone blended the echo voice
    /// into one of them, and left nothing for the check to keep apart. When that wider pass holds an
    /// echo voice it is the one used — the echo voice kept apart, the stated count enforced on the
    /// rest. When it holds none, the channel is diarized again at the stated count and the re-detect
    /// is exactly what it was before: a clean channel pays a second diarizer pass, never a different
    /// result.
    ///
    /// The echo check reads `echo_temporal_threshold` / `echo_text_threshold` as the live pipeline does:
    /// the caller passes the configured values (`echoTemporalThreshold`, `echoTextThreshold`, and
    /// `echoLocalLeadMarginSeconds` for who is late, #252; nil is `EchoDeduplicator`'s default).
    ///
    /// **A mic channel that was echo-cancelled is cancelled again (#342).** The pipeline diarized a
    /// cleaned copy of the mic; diarizing the raw one here would find the echo voice again and move
    /// the speakers. When `metadata.mic_echo_cancel` says chunks were cancelled, each archive's mic
    /// side goes through `echoCanceller` with its system side as the reference. The archive is
    /// AAC, not the WAVs the pipeline read, so the result is close to, not identical with, the first pass.
    ///
    /// **A dialog's second Re-detect of a channel clusters again; it does not diarize again (#341).**
    /// With `speakerAnalysis` and a diarizer that can split its work (`SpeakerAnalysisReusing`), the
    /// channel's segmentation and speaker embeddings are made once and kept there; a Re-detect of the
    /// same channel of the same audio at another count — and #265's pass with room for one more voice
    /// — only clusters them. The clusters are those a full pass gives (the AMI golden test). Only a
    /// chunked recording's channel is kept: a two-file transcript is streamed from disk by the
    /// diarizer itself, and keeping it would put its whole audio in memory.
    public static func rediarize(
        transcript url: URL,
        source: String,
        speakerCount: Int,
        diarizer: any DiarizationProvider,
        speakerAnalysis: SpeakerAnalysisCache? = nil,
        scratchDirectory: URL = FileManager.default.temporaryDirectory,
        freeScratchBytes: @escaping @Sendable (URL) -> Int? = { DiskSpaceCheck.freeBytes(at: $0) },
        echoCanceller: (any MicEchoCancelling)? = LocalVQEMicEchoCanceller.bundled(),
        echoTemporalThreshold: Double? = nil,
        echoTextThreshold: Double? = nil,
        echoLocalLeadMarginSeconds: Double? = nil,
        speakerPrints: SpeakerPrints? = nil,
        throttle: ProcessingThrottle = .shared,
        onProgress: (@Sendable (Progress) -> Void)? = nil
    ) async throws -> Outcome {
        try await rediarize(transcript: url, source: source, speakerCount: speakerCount, diarizer: diarizer,
                            speakerAnalysis: speakerAnalysis, speakerPrints: speakerPrints,
                            scratchDirectory: scratchDirectory, freeScratchBytes: freeScratchBytes, echoCanceller: echoCanceller,
                            echoTemporalThreshold: echoTemporalThreshold, echoTextThreshold: echoTextThreshold,
                            echoLocalLeadMarginSeconds: echoLocalLeadMarginSeconds, throttle: throttle,
                            onProgress: onProgress, rawLabeling: label)
    }

    /// Whether the transcript's mic channel was read from an echo-cancelled copy (#342).
    static func micWasEchoCancelled(_ metadata: [String: Any]) -> Bool {
        ((metadata["mic_echo_cancel"] as? [String: Any])?["chunks"] as? Int ?? 0) > 0
    }

    /// `rediarize`, with the echo check's labelling step as a parameter — only so a test can make it
    /// lose a segment and see the check stand down.
    static func rediarize(
        transcript url: URL,
        source: String,
        speakerCount: Int,
        diarizer: any DiarizationProvider,
        speakerAnalysis: SpeakerAnalysisCache? = nil,
        speakerPrints: SpeakerPrints? = nil,
        scratchDirectory: URL = FileManager.default.temporaryDirectory,
        freeScratchBytes: @escaping @Sendable (URL) -> Int? = { DiskSpaceCheck.freeBytes(at: $0) },
        echoCanceller: (any MicEchoCancelling)? = nil,
        echoTemporalThreshold: Double? = nil,
        echoTextThreshold: Double? = nil,
        echoLocalLeadMarginSeconds: Double? = nil,
        throttle: ProcessingThrottle = .shared,
        onProgress: (@Sendable (Progress) -> Void)? = nil,
        rawLabeling: Labeling
    ) async throws -> Outcome {
        // Refuse before touching anything. A non-positive count is not merely ignored downstream:
        // `FluidAudioDiarizer` correctly treats <= 0 as "unforced", but we still pass
        // `speakerCountIsUserStated: true` below, which DISABLES minority absorption — leaving
        // unforced diarization with the automatic cleanup switched off, which is neither of the two
        // behaviours anyone asked for.
        guard speakerCount > 0 else { throw RediarizeError.invalidSpeakerCount(speakerCount) }

        // Read and parse SEPARATELY, and let the read throw: flattening permission-denied,
        // quota-exceeded and deleted-mid-run into one message of our own left a failure report
        // with no way to name its own cause.
        let data = try Data(contentsOf: url)
        let parsed = try JSONSerialization.jsonObject(with: data)
        guard var json = parsed as? [String: Any],
              let rawSegments = json["segments"] as? [[String: Any]]
        else { throw RediarizeError.unreadableTranscript }

        var metadata = json["metadata"] as? [String: Any] ?? [:]
        let audioPaths = (metadata["audio_paths"] as? [String] ?? []).map { URL(fileURLWithPath: $0) }
        let layout = SpeakerSampleLocator.classify(audioPaths: audioPaths)
        // One entry per `audio_paths` element: `chunk_durations` stamped at archive time (#204;
        // 0 = unreadable then), `chunk_offsets` the wall-clock seconds from the meeting start the
        // transcript placed each at (finalize).
        let chunkDurations = metadata["chunk_durations"] as? [Double] ?? []
        let chunkOffsets = metadata["chunk_offsets"] as? [Double]
        let hasCaptureGaps = !((metadata["capture"] as? [String: Any])?["gaps"] as? [Any] ?? []).isEmpty
        // Recorded periods with no capture: part of the timeline the offsets may legitimately span
        // (validated and capped in `timelineBound`).
        let gapSeconds = ((metadata["capture"] as? [String: Any])?["gaps"] as? [[String: Any]] ?? [])
            .compactMap { $0["seconds"] as? Double }

        // Decode ONCE, at the target format (16 kHz mono Float), and hand that buffer to the
        // diarizer (#204) — the old path decoded the channel's audio up to four separate times
        // (split, concatenate, diarizer's own decode, VAD's own decode).
        //
        // `.legacyDualStream` is a single file with nothing to concatenate, so there is no
        // decode-reuse to be had there: our own `AudioDecode` pass would just add a full extra
        // in-memory copy of the channel at 16 kHz on top of what the diarizer already holds
        // internally. Handing it the path instead lets it decode the file with FluidAudio's own
        // decoder, matching the pre-#204 memory profile for this case — and, as a side effect, keeps
        // the `AudioDecode` reimplementation (see its doc comment) out of the picture entirely for
        // two-file recordings.
        let wasCancelled = source == "local" && micWasEchoCancelled(metadata)
        if wasCancelled && echoCanceller == nil {
            Logger.transcription.error("Re-detect: this transcript's mic was echo-cancelled, but this build has no canceller — diarizing the raw mic")
        }
        // The analysis this dialog already made of this channel, when it can be kept at all (#341): a
        // chunked recording, and a diarizer that splits its work. Looked up before any decode — a hit
        // needs none — and a miss releases the one held for another channel or recording first.
        let reuse: (cache: SpeakerAnalysisCache, provider: any SpeakerAnalysisReusing, key: SpeakerAnalysisCache.Key)?
        if let speakerAnalysis, let provider = diarizer as? any SpeakerAnalysisReusing,
           case .chunkedArchives(let chunks) = layout {
            let key = SpeakerAnalysisCache.Key(
                source: source, provider: provider.preparationIdentity,
                files: chunks.map(SpeakerAnalysisCache.Key.File.current),
                echoCanceller: (wasCancelled ? echoCanceller : nil).map { String(reflecting: type(of: $0)) },
                chunkDurations: chunkDurations, chunkOffsets: chunkOffsets, gapSeconds: gapSeconds,
                hasCaptureGaps: hasCaptureGaps)
            reuse = (speakerAnalysis, provider, key)
        } else {
            reuse = nil
        }
        var analysis: PreparedSpeakerAnalysis?
        if let reuse { analysis = await reuse.cache.lookup(reuse.key) }
        let decoded: DecodedChannelAudio?
        // Chunks whose echo cancellation failed this time and fell back to the raw mic (#341 review):
        // the analysis of such a decode is not the one a working canceller gives, so it is used for
        // this re-detect and not kept — a transient failure must not stick for the dialog's lifetime.
        // Nor silent: the transcript, the outcome and the dialog say so, and no voice print is made from it.
        var echoCancel = EchoCancelTally()
        if let analysis {
            // The files first, as a decode would (#29): the key saw them, but say what a re-detect says.
            try audioPrecheck(layout: layout, source: source, fileExists: { FileManager.default.fileExists(atPath: $0) })
            Logger.transcription.info(
                "Re-detect: reusing the dialog's speaker analysis of \(source, privacy: .public) (\(analysis.embeddingCount, privacy: .public) embeddings) — clustering only")
            onProgress?(Progress(phase: .regroupingSpeakers))
            decoded = nil
        } else {
            onProgress?(Progress(phase: .decodingAudio))
            let decodeSignpost = PerformanceSignposts.begin(PerformanceSignposts.Stage.redetectDecode, count: chunkDurations.count)
            defer { PerformanceSignposts.end(PerformanceSignposts.Stage.redetectDecode, decodeSignpost) }
            decoded = try await decodeChannelAudio(
                layout: layout, source: source, chunkDurations: chunkDurations, chunkOffsets: chunkOffsets,
                hasCaptureGaps: hasCaptureGaps, gapSeconds: gapSeconds, scratchDirectory: scratchDirectory,
                freeScratchBytes: freeScratchBytes,
                echoCanceller: wasCancelled ? echoCanceller : nil, echoCancel: &echoCancel, throttle: throttle,
                onProgress: onProgress)
        }

        // The user's answer is authoritative: force the count AND skip minority absorption, which
        // exists to second-guess a count nobody supplied.
        // Decoding the channel can be the slowest phase on a multi-chunk recording; without a
        // check here a cancel during that work goes unnoticed until a full diarize has also run.
        try Task.checkCancellation()
        if analysis == nil { onProgress?(Progress(phase: .detectingSpeakers)) }
        /// One diarizer pass at `count`, its own progress reported as the part `share` of the phase.
        func diarize(_ count: Int, share: ClosedRange<Double>) async throws -> DiarizationResult {
            if let reuse {
                // The analysis is made once, by the first pass that needs it — the wider pass's
                // failure handling below then covers it as it covers a full pass — and kept.
                if analysis == nil {
                    // A chunked channel always decodes to samples; a miss always decodes.
                    guard case .samples(let samples)? = decoded else { throw RediarizeError.noAudioForChannel(source) }
                    let prepareSignpost = PerformanceSignposts.begin(PerformanceSignposts.Stage.redetectPrepare)
                    defer { PerformanceSignposts.end(PerformanceSignposts.Stage.redetectPrepare, prepareSignpost) }
                    let prepared = try await reuse.provider.prepare(
                        audio: samples, speakerCountHint: count,
                        progress: { processed, total in
                            guard total > 0 else { return }
                            onProgress?(Progress(phase: .detectingSpeakers, fraction: Double(processed) / Double(total)))
                        })
                    // Kept only for a re-detect still wanted: never on FluidAudio's own cancellation order.
                    try Task.checkCancellation()
                    if echoCancel.fellBack == 0 {
                        await reuse.cache.store(prepared, for: reuse.key)
                    } else {
                        Logger.transcription.info(
                            "Re-detect: speaker analysis not kept — echo cancellation fell back to the raw mic on \(echoCancel.fellBack, privacy: .public) chunk(s)")
                    }
                    analysis = prepared
                }
                onProgress?(Progress(phase: .regroupingSpeakers))
                return try await PerformanceSignposts.interval(PerformanceSignposts.Stage.redetectCluster, count: count) {
                    try await reuse.provider.cluster(analysis!, numSpeakers: count)
                }
            }
            // Without an analysis to reuse there is always a decode.
            guard let decoded else { throw RediarizeError.noAudioForChannel(source) }
            let diarizeSignpost = PerformanceSignposts.begin(PerformanceSignposts.Stage.redetectDiarize, count: count)
            defer { PerformanceSignposts.end(PerformanceSignposts.Stage.redetectDiarize, diarizeSignpost) }
            switch decoded {
            case .samples(let samples):
                return try await diarizer.diarize(
                    audio: samples, numSpeakers: count,
                    progress: { processed, total in
                        guard total > 0 else { return }
                        let fraction = Double(processed) / Double(total)
                        onProgress?(Progress(phase: .detectingSpeakers,
                                             fraction: share.lowerBound + fraction * (share.upperBound - share.lowerBound)))
                    })
            case .path(let audioURL):
                // No pre-decoded buffer to share here (see the comment above) — each backend decodes
                // its own copy, same as before #204 for this layout. No per-chunk progress fraction is
                // available on this route either, but the coarser phase indicator still applies.
                return try await diarizer.diarize(audioPath: audioURL, numSpeakers: count)
            }
        }
        // The diarizer's "forced" count is a target, not a ceiling — asking for 1 on an 82-minute
        // call still returned 2 (#201). Enforce it here, where the clusters and their embeddings
        // are both in hand, rather than hoping the clusterer honours the request.
        //
        // But first, on the mic channel, find the clusters that are not a person on this side at
        // all (#243): the echo check runs on the RAW clusters, and those it judges echo are kept out
        // of the merge. Enforcing first would fold the other side's voice into the stated speaker.
        //
        // And the stated count is PEOPLE (#265). With the far side on loudspeakers the mic holds one
        // voice more than that, and a diarizer asked for the people alone blends the echo voice into
        // one of them: nothing is left for the check to keep apart, and the lines it cannot flag one
        // by one go to that person. So the mic channel is diarized with room for one more voice
        // first. When the check finds an echo voice there, that pass is the one used: the echo
        // cluster is kept apart and the stated count enforced on the rest. When it finds none, the
        // channel is diarized again at the stated count and the re-detect is the one it always was —
        // the wider pass's extra cluster is then a fragment of somebody, and merging it by
        // resemblance is not what the clusterer itself does at the stated count.
        let candidates = relabelCandidates(in: rawSegments, source: source)
        var raw: DiarizationResult
        var echo: EchoCheck?
        let thresholds = (temporal: echoTemporalThreshold, text: echoTextThreshold, lead: echoLocalLeadMarginSeconds)
        // The chunks' far-end lift (#365, #374): every echo check here judges by the same per-line
        // rules as the pipeline, the wider pass and the stated count's alike.
        let coupling = EchoDeduplicator.AcousticCoupling(transcriptMetadata: metadata)
        // Who is late is judged per chunk, as the pipeline judged it (#252 review).
        let chunkStarts = Self.chunkStarts(metadata: metadata, layout: layout)
        if source == "local" {
            // The wider pass is a try: if it fails (not a cancel), the stated count's pass — what
            // re-detect always ran — still can.
            let wider: DiarizationResult?
            do {
                wider = try await diarize(speakerCount + 1, share: 0...0.5)
            } catch let cancelled as CancellationError {
                throw cancelled
            } catch {
                try Task.checkCancellation()
                Logger.transcription.error(
                    "Re-diarize: the pass with room for \(speakerCount + 1, privacy: .public) voices failed (\(error, privacy: .private)) — diarizing at the stated \(speakerCount, privacy: .public)")
                wider = nil
            }
            if let wider,
               let found = echoCheck(on: candidates, raw: wider, transcript: rawSegments, labeling: rawLabeling,
                                     thresholds: thresholds, coupling: coupling, chunkStarts: chunkStarts),
               !found.clusterIDs.isEmpty {
                // An echo VOICE: a cluster of the diarizer's own. Unattributed speech judged echo as
                // a group is no voice this pass separated.
                Logger.transcription.info(
                    "Re-diarize: with room for \(speakerCount + 1, privacy: .public) voices the mic channel holds \(found.clusterIDs.count, privacy: .public) echo voice(s) — kept apart, the stated \(speakerCount, privacy: .public) enforced on the rest")
                raw = wider
                echo = found
                // No second pass: the phase is done. (Clustering a kept analysis has no fraction.)
                if reuse == nil { onProgress?(Progress(phase: .detectingSpeakers, fraction: 1)) }
            } else {
                if wider != nil {
                    Logger.transcription.info(
                        "Re-diarize: no echo voice with room for \(speakerCount + 1, privacy: .public) voices — diarizing again at the stated \(speakerCount, privacy: .public)")
                }
                try Task.checkCancellation()
                raw = try await diarize(speakerCount, share: 0.5...1)
                echo = echoCheck(on: candidates, raw: raw, transcript: rawSegments, labeling: rawLabeling,
                                     thresholds: thresholds, coupling: coupling, chunkStarts: chunkStarts)
            }
        } else {
            raw = try await diarize(speakerCount, share: 0...1)
            echo = nil
        }
        // The stated count reaches the clusterer as a ceiling (#407): two voices where four were stated
        // meets "at most four", and a quiet voice, or one that shared a microphone, stays folded into
        // another. With the analysis in hand, regroup it at exactly the stated count — clustering only,
        // no model pass over the audio — and keep what holds as people (`SpeakerCountRescue`). Only with
        // that analysis: without it the regrouping would be a whole second pass, and the shortfall is
        // said instead (`speakers_found_<track>`, `Outcome.statedCount`).
        let clusteringPeople = SpeakerCountRescue.people(in: raw, keeping: echo?.clusterIDs ?? [])
        // The regrouping and its verdict, when one ran: the voices it refused for likeness alone are
        // offered to the user once the channel is written (`RedetectCandidates`).
        var regrouping: (result: DiarizationResult, verdict: SpeakerCountRescue.Verdict)?
        if clusteringPeople < speakerCount, let reuse, let analysis,
           let regrouper = reuse.provider as? any ExactCountClustering {
            // The echo voices the clustering kept apart are nobody: room for them on top of the people.
            let voices = speakerCount + (echo?.clusterIDs.count ?? 0)
            do {
                try Task.checkCancellation()
                onProgress?(Progress(phase: .regroupingSpeakers))
                let regrouped = try await regrouper.cluster(analysis, exactly: voices)
                try Task.checkCancellation()
                // The echo judged on the regrouping's own clusters, then again on what holds of them;
                // the people counted from that second judgement (`SpeakerCountRescue.judge`).
                func check(_ result: DiarizationResult) -> EchoCheck? {
                    source == "local"
                        ? echoCheck(on: candidates, raw: result, transcript: rawSegments, labeling: rawLabeling,
                                    thresholds: thresholds, coupling: coupling, chunkStarts: chunkStarts)
                        : nil
                }
                let clusteringEcho = Self.judgement(echo)
                let verdict = SpeakerCountRescue.judge(regrouped, clusteringPeople: clusteringPeople,
                                                       clusteringEcho: clusteringEcho) { Self.judgement(check($0)) }
                regrouping = (regrouped, verdict)
                if verdict.adopted {
                    Logger.transcription.info(
                        "Re-diarize: \(clusteringPeople, privacy: .public) of the stated \(speakerCount, privacy: .public) people found — regrouped at exactly \(voices, privacy: .public) voices, \(verdict.people, privacy: .public) hold as people (\(verdict.held.mergedBack, privacy: .public) merged back)")
                    raw = verdict.held.result
                    echo = check(verdict.held.result)
                } else {
                    Logger.transcription.info(
                        "Re-diarize: \(clusteringPeople, privacy: .public) of the stated \(speakerCount, privacy: .public) people found — regrouping at exactly \(voices, privacy: .public) voices gave \(verdict.people, privacy: .public) that hold, its echo voices \(Int(verdict.echo.coverage), privacy: .public) s of matched speech against \(Int(clusteringEcho.coverage), privacy: .public) s, handed \(Int(verdict.handedToEcho), privacy: .public) s of a person's lines and \(verdict.personsFolded, privacy: .public) person(s) folded in; the clustering's answer stands")
                }
            } catch is CancellationError {
                // The re-detect's cancel, never a failed try.
                throw CancellationError()
            } catch {
                // A try: the clustering's answer stands, and the shortfall is said.
                Logger.transcription.error(
                    "Re-diarize: regrouping at exactly \(voices, privacy: .public) voices failed (\(error, privacy: .private)) — the clustering's \(clusteringPeople, privacy: .public) stand")
            }
        }
        // With the check, every candidate is labeled — a line already flagged `echo` needs its
        // cluster's new label too. Without it, only the unflagged lines, as before the check existed.
        func relabel() -> (pool: [Candidate], labeled: [LabeledSegment]) {
            let pool = echo == nil ? candidates.filter { !$0.wasEcho } : candidates
            let diarization = SpeakerCountEnforcer.enforce(raw, to: speakerCount, keeping: echo?.clusterIDs ?? [])
            return (pool, label(pool.map(\.segment), against: diarization).labeled)
        }
        var (pool, labeled) = relabel()
        if echo != nil, labeled.count != pool.count {
            // The check's verdicts are put on the lines by position. Not reachable while its own
            // labelling was one-to-one (this is the same function over the same segments); if it
            // ever is, the flags must not land on the wrong lines.
            Logger.transcription.error(
                "Re-diarize: \(labeled.count, privacy: .public) labels for \(pool.count, privacy: .public) segments — relabelling without the echo check")
            echo = nil
            (pool, labeled) = relabel()
        }
        try Task.checkCancellation()

        // `mergeRelabeled` replaces the channel WHOLESALE, so an empty relabeling would delete every
        // segment this channel had. That is never the right outcome for a transcript that demonstrably
        // contained speech a moment ago: it means diarization or VAD returned nothing, and losing the
        // words is far worse than leaving the speaker labels as they were.
        guard !labeled.isEmpty || pool.isEmpty else {
            Logger.transcription.error(
                "Re-diarize produced no labels for \(source, privacy: .public) from \(pool.count, privacy: .public) segments — refusing to write")
            throw RediarizeError.producedNoLabels(source)
        }
        // Before the source prefix goes on, while labels are still raw: a stated count of 1 means
        // every word on this channel belongs to that one person, including the ones the assigner
        // could not tie to a diarization turn — but never to an echo cluster, and not at all when
        // the unattributed speech was itself judged echo.
        let echoClusterLabels = echo.map { echo in Set(pool.indices.filter(echo.isInEchoCluster).map { labeled[$0].speaker }) } ?? []
        // With an echo voice kept apart, a line no turn covers that repeats the other side at that
        // moment is not the one person's either (#265 review): under 3 words the per-line rule leaves
        // it unflagged ("Right." through the speakers), so the fold would have handed it to the user.
        // It stays unattributed. Without an echo voice the fold is what it always was.
        let sparedFromFold: Set<Int> = echo.map { echo in
            // Only the matches that can be an echo copy: one the per-line rules hold back as the user's own
            // (#365: no coupling, or not shaped like a copy) folds like any unattributed line.
            echo.clusterIDs.isEmpty ? [] : Set(pool.indices.filter {
                echo.result.matchedLocal.contains($0) && !echo.result.heldBack.contains($0)
            })
        } ?? []
        labeled = SpeakerCountEnforcer.foldUnattributed(labeled, statedCount: speakerCount, keeping: echoClusterLabels,
                                                        sparing: sparedFromFold)
        for i in labeled.indices { labeled[i].source = source }
        SpeakerAssignment.tagWithSourcePrefix(&labeled)

        let unattributed = SpeakerAssignment.unattributedLabel(source: source)
        var segments = rawSegments
        // One rule for every line on this channel that is already flagged (`filtered`, `echo`,
        // `duplicate`, no usable time), on either channel and whether or not the echo check runs
        // (#296): it takes the channel's unattributed label, which nothing counts as a person or a
        // voice. Its old label comes from an earlier clustering (and perhaps a rename); speaker
        // numbers are positional, so after this re-detect that label can be somebody else's. The
        // flag itself stays. The only exception is below: an echo line the check puts in an echo
        // cluster carries that cluster's label, which this pass has just given it.
        for i in segments.indices where segments[i]["source"] as? String == source && TranscriptAssembler.isFlagged(segments[i]) {
            segments[i]["speaker"] = unattributed
        }
        // Raw cluster label → the label its lines carry in the rewritten transcript.
        var finalLabels: [String: String] = [:]
        if let echo {
            // What the check found, line by line (#243):
            // - a line of an echo cluster carries that cluster's own label; its matched lines are
            //   flagged, the rest are not — nothing of it is given to the stated speaker;
            // - elsewhere, a flagged line (a match of 3+ words) is not given to the stated speaker,
            //   and does not keep the label it had either (#277): it is the other side's words, and
            //   after a repair the old label is the user's. It takes the channel's unattributed
            //   label, like every other flagged line on the channel (#296). A line that already
            //   carried the flag keeps it, and is labelled by the same rule.
            // The flag is one-way: a later re-detect whose clustering no longer judges that line
            // echo does not clear it, so the line stays hidden. A re-detect cannot un-mark echo.
            var relabeled: [LabeledSegment] = []
            for (i, candidate) in pool.enumerated() {
                finalLabels[echo.rawLabels[i]] = labeled[i].speaker
                if candidate.wasEcho {
                    segments[candidate.index]["speaker"] = echo.isInEchoCluster(i) ? labeled[i].speaker : unattributed
                    continue
                }
                var line = labeled[i]
                if echo.result.segments[i].echo {
                    line.echo = true
                    if !echo.isInEchoCluster(i) { line.speaker = unattributed }
                }
                relabeled.append(line)
            }
            labeled = relabeled
        }
        segments = mergeRelabeled(into: segments, source: source, relabeled: labeled)
        json["segments"] = segments
        // Before and after, the same lines (#359): an echo cluster is not a person on this side, so
        // no name can go to it.
        let echoClusters = Set((echo?.echoLabels ?? []).compactMap { finalLabels[$0] })
        let overlap = SpeakerNameCarryOver.Overlap(
            old: SpeakerNameCarryOver.votingLines(in: rawSegments, source: source),
            new: SpeakerNameCarryOver.votingLines(in: segments, source: source, excluding: echoClusters))
        // The voices the regrouping refused for likeness alone, each as the lines it would take on the
        // channel just written: offered to the user, never adopted (`RedetectCandidates`). Replaces what an
        // earlier re-detect of the channel offered.
        let offered = regrouping.map { regrouping in
            Self.candidates(of: regrouping, pool: candidates.filter { !$0.wasEcho }.map(\.segment), labeling: rawLabeling,
                            in: segments, source: source, echoLabels: echoClusters)
        } ?? []
        RedetectCandidates.write(offered, track: source, into: &metadata)
        // The remote speakers the echo record quotes were renumbered (#270). Read the names it
        // resolves through before they are cleared below.
        if source == "remote" { metadata = remappingMatchedRemote(in: metadata, overlap: overlap) }
        // The channel's names go from the transcript — see `clearingChannelNames`. The dialog warns
        // before reaching here, and puts back in its fields the names the speech carries (#359).
        metadata = clearingChannelNames(in: metadata, source: source)
        // Persist both: the people stated (`speaker_count_<track>`) and the people found
        // (`speakers_found_<track>`, #407). They diverge — on 2026-09-02 a request for 2 could yield 1,
        // on a 62-minute call a request for 4 yielded 2 — and a transcript holding only one of them
        // misreports the other: the request alone reads as the result, the result alone hides that
        // more were asked for. The stepper's pre-fill reads the count found (`EchoNotice.Findings`).
        // Until #407 `speaker_count_<track>` held the count found; a transcript without
        // `speakers_found_<track>` is read that way. The count found counts PEOPLE. "Unknown" is an absence of attribution, not a person: counting it told
        // the stepper there were 2 speakers on a channel holding one speaker plus some
        // unattributable backchannels. An echo cluster is the other side's voice, not a person on
        // this one (#243). A label that only flagged lines carry is not counted either.
        // `SpeakerAssignment.unattributedLabel(source:)` is the one definition of that label:
        // `tagWithSourcePrefix` writes it and the rename dialog's stepper leaves it out (#360).
        let visible = labeled.filter { !$0.isFlagged }
        let found = Set(visible.map(\.speaker)).subtracting([unattributed]).subtracting(echoClusters).count
        metadata["speaker_count_\(source)"] = speakerCount
        metadata[speakersFoundKey(source)] = found
        // Which channels a re-detect has rewritten: their labels are no longer the pipeline's.
        var rediarized = metadata[rediarizedChannelsKey] as? [String] ?? []
        if !rediarized.contains(source) { rediarized.append(source) }
        metadata[rediarizedChannelsKey] = rediarized
        // The stated count undid any minority absorption on this channel: its `clusters_absorbed`
        // issue no longer describes the transcript (and would keep the rename dialog's hint alive).
        // Not content-affecting, so the processing counts do not change. The same goes for what an
        // earlier pass said about echo on this track, once the check has run again.
        var stale: Set<String> = [ChunkIssue.Code.clustersAbsorbed.rawValue]
        if let echo {
            stale.formUnion([ChunkIssue.Code.echoFlagged.rawValue, ChunkIssue.Code.echoCluster.rawValue])
            // One entry per raw cluster, under the label its lines now carry, and no `chunk`: the
            // check ran over the whole channel. Clusters the count merged share a label.
            let verdicts = (metadata["echo_clusters"] as? [[String: Any]] ?? []).filter { $0["track"] as? String != source }
            metadata["echo_clusters"] = verdicts + echo.result.clusters.map {
                $0.metadataDictionary(track: source, chunk: nil) { finalLabels[$0] ?? $0 }
            }
            // Its `matched_remote` keys are the remote labels the lines carry now (#270), except on a
            // record that also holds entries of the remote track the check did not write again.
            if verdicts.isEmpty { metadata[matchedRemoteCurrentKey] = true }
            TranscriptAssembler.stampEchoFlagged(segments.filter { $0["echo"] as? Bool == true }.count, in: &metadata)
        }
        if let issues = metadata["processing_issues"] as? [[String: Any]] {
            metadata["processing_issues"] = issues.filter {
                !(stale.contains($0["code"] as? String ?? "") && $0["track"] as? String == source)
            } + (echo?.result.issues ?? []).map { $0.metadataDictionary(chunk: nil) }
        }
        // The echo cancellation this re-detect ran again (#342) is recorded beside the pipeline's own, so a fallback
        // to the raw mic is never silent. Only after a decode: a kept analysis came from one with no fallback.
        if echoCancel.attempted > 0 { metadata = Self.recordingRedetectEchoCancel(echoCancel, in: metadata) }
        json["metadata"] = metadata

        // Speaker memory (#68): this channel's rows are new, so its prints are too — made now, from the
        // audio this re-detect decoded (the re-cancelled mic where the recording was echo-cancelled),
        // under the labels just written, with every line rule of recipe 1 and the echo verdicts above.
        // One embedding call per row, no diarization pass. The transcript gets the recording's reference
        // when it has none and there is a print to file under it: never a vector, never a name.
        var freshPrints: [CandidatePrint] = []
        let recordedRef = SpeakerRecognitionRecord.reference(in: metadata)
        var newRef: UUID?
        if let speakerPrints {
            let extraction: SpeakerPrintExtractor.Extraction?
            if echoCancel.fellBack > 0 {
                // Part of this mic was diarized raw, the other side's voice in it: no voice of this side is learned from it.
                Logger.transcription.info(
                    "Re-detect: no voice prints made — echo cancellation fell back to the raw mic on \(echoCancel.fellBack, privacy: .public) audio file(s)")
                extraction = nil
            } else if case .samples(let samples)? = decoded {
                extraction = await SpeakerPrintExtractor.extract(json: json, track: source, mode: .on, embedder: speakerPrints.embedder, timeline: samples)
            } else if let samples = analysis?.samples {
                extraction = await SpeakerPrintExtractor.extract(json: json, track: source, mode: .on, embedder: speakerPrints.embedder, timeline: samples)
            } else if case .path? = decoded {
                // A two-file recording: its channel is its own file, never echo-cancelled.
                extraction = await SpeakerPrintExtractor.extract(json: json, tracks: [source], mode: .on, embedder: speakerPrints.embedder)
            } else {
                extraction = nil
            }
            freshPrints = extraction?.candidates ?? []
            if recordedRef == nil, !freshPrints.isEmpty { newRef = UUID() }
        }

        // Last check before the only irreversible step. Cancelling after diarization has run just
        // wastes the work; cancelling after this leaves a transcript the user asked us not to write.
        try Task.checkCancellation()

        // The channel's old prints, when the recording has any (it has a reference): their labels are
        // about to mean other rows, so they go from the store BEFORE the transcript says so — a failed
        // write after this loses prints, never files a voice under another row's name. When they
        // cannot be dropped — speaker memory is off (the store is not opened), or the store did not
        // answer in its bound — the transcript marks the channel stale instead, and nothing reads that
        // channel's prints (`SpeakerRecognitionRecord.usablePrints`) until a later re-detect or the
        // back-fill drops them. A drop that succeeds clears an earlier mark. (A cancel that arrives while
        // the store is asked is past the last check above: the drop is abandoned, the mark written.)
        var oldPrintsDropped = recordedRef == nil
        if let recordedRef {
            if let store = speakerPrints?.store {
                oldPrintsDropped = await VoiceprintStore.onTheWayOut("dropping a re-detected channel's prints") {
                    try await store.replacePrints(of: recordedRef, track: source, with: [])
                }
            }
        }

        // The reference the fresh prints may be filed under once the transcript is written (nil: none).
        var filesUnder: UUID?
        try TranscriptWrites.exclusive(url) {
            // The file was read before diarization, which can take minutes: a storage-limit pass may
            // have marked it since (#224). Keep the mark on disk now, not the one read then.
            let onDisk = (try? Data(contentsOf: url))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["metadata"] as? [String: Any]
            metadata[TranscriptAudioMark.key] = onDisk?[TranscriptAudioMark.key]
            // And a summary, or an agent's read, may have been stamped since (#152): the disclosure the file holds now
            // is kept — a stamp once written is never removed.
            TranscriptDisclosure.carry(onDisk: onDisk, into: &metadata)
            // The same for `speaker_recognition`: the back-fill may have stamped it, given it a reference
            // or cleared a mark since. The record on disk now, with this re-detect's own changes
            // (`SpeakerRecognitionRecord.merged`); the one read then only when the file cannot be read now.
            let recordNow = (onDisk ?? metadata)[SpeakerMemoryBackfill.recordKey] as? [String: Any]
            let merged = SpeakerRecognitionRecord.merged(
                onDisk: recordNow, readRef: recordedRef, track: source, oldPrintsDropped: oldPrintsDropped, newRef: newRef)
            metadata[SpeakerMemoryBackfill.recordKey] = merged.record
            filesUnder = merged.filesUnder
            json["metadata"] = metadata
            let out = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
            // Keep the transcript as the pipeline wrote it (P5): written once, before the FIRST
            // re-detect, and never overwritten — after two re-detects the original labels would
            // otherwise be gone. If it cannot be written, the transcript is not overwritten either.
            let backup = backupURL(for: url)
            if !FileManager.default.fileExists(atPath: backup.path) {
                try DurableFile.replace(backup, with: data)   // round 4 item 6
            }
            try DurableFile.replace(url, with: out)
        }
        var outcome = Outcome(speakerCount: found, segmentsRelabeled: visible.count,
                              echoClusters: echo?.echoLabels.count ?? 0, echoFlagged: echo?.result.flaggedCount ?? 0,
                              labelOverlap: overlap)
        outcome.statedCount = speakerCount
        outcome.echoCancelFallbacks = echoCancel.fellBack
        if let speakerPrints {
            outcome.printsMade = freshPrints.count
            // The transcript is written: the fresh prints are filed under its labels, unless the old
            // ones are still there (the channel is marked stale: nothing fresh beside them). Bounded,
            // never this re-detect's failure.
            if let filesUnder, !freshPrints.isEmpty {
                let (store, fresh) = (speakerPrints.store, freshPrints)
                await VoiceprintStore.onTheWayOut("keeping a re-detected channel's prints") {
                    try await store.replacePrints(of: filesUnder, track: source, with: fresh)
                }
            }
        }
        Logger.transcription.info(
            "Re-diarized \(source, privacy: .public) at \(speakerCount, privacy: .public) speakers: \(found, privacy: .public) label(s) across \(outcome.segmentsRelabeled, privacy: .public) segments, \(outcome.echoClusters, privacy: .public) echo cluster(s), \(outcome.echoFlagged, privacy: .public) segment(s) flagged as echo, echo cancellation fell back on \(outcome.echoCancelFallbacks, privacy: .public) of \(echoCancel.attempted, privacy: .public) audio file(s)")
        return outcome
    }

    // MARK: - Echo cancellation run again (#342)

    /// What a decode's echo cancellation did, audio file by audio file.
    struct EchoCancelTally: Equatable {
        /// The audio files the canceller ran on.
        var attempted = 0
        /// Those whose cancellation failed: their raw mic was diarized.
        var fellBack = 0
        /// Why the first of them failed (`ChunkProcessor.echoCancelFailureDetail`: an error's case, never a name or path).
        var firstFailure: String?
    }

    /// Key inside `metadata.mic_echo_cancel`: what the latest re-detect of the mic channel did when it cancelled the echo
    /// again — `files` (the audio files it ran on) and `files_failed` (those whose raw mic it diarized instead).
    static let redetectEchoCancelKey = "redetect"
    /// The `stage` of a processing issue a re-detect wrote, which tells it from the pipeline's issues of the same code.
    static let redetectIssueStage = "redetect"

    /// `metadata` with this re-detect's echo cancellation recorded: `mic_echo_cancel.redetect`, and an `echo_cancel_failed`
    /// issue (track `local`, no chunk: the unit is an audio file, not a pipeline chunk) when any file fell back. An earlier
    /// re-detect's issue is replaced, never added to: it said what that decode did. The pipeline's own figures stay. The
    /// issue goes only into a transcript that tracks issues (`processing_issues` present, if empty): one without the key
    /// (the CLI's `run()`) must not start reading as tracked, and `mic_echo_cancel.redetect` records the fallback there.
    static func recordingRedetectEchoCancel(_ tally: EchoCancelTally, in metadata: [String: Any]) -> [String: Any] {
        var out = metadata
        var record = out["mic_echo_cancel"] as? [String: Any] ?? [:]
        record[redetectEchoCancelKey] = ["files": tally.attempted, "files_failed": tally.fellBack]
        out["mic_echo_cancel"] = record
        let earlier = out["processing_issues"] as? [[String: Any]]
        var issues = (earlier ?? []).filter {
            !($0["code"] as? String == ChunkIssue.Code.echoCancelFailed.rawValue && $0["stage"] as? String == redetectIssueStage)
        }
        if tally.fellBack > 0 {
            var issue = ChunkIssue(
                code: .echoCancelFailed, track: "local", count: tally.fellBack,
                detail: "re-detect diarized the raw mic of \(tally.fellBack) of \(tally.attempted) audio file(s): \(tally.firstFailure ?? "no reason given")"
            ).metadataDictionary(chunk: nil)
            issue["stage"] = redetectIssueStage
            issues.append(issue)
        }
        if earlier != nil { out["processing_issues"] = issues }
        return out
    }

    /// The scratch disk one audio file's decode holds at once, in bytes, with `DiskSpaceCheck.headroomBytes` on top: the
    /// side it splits (16-bit at the archive's rate); with echo cancellation the far end's split too, and the canceller's
    /// 16 kHz float copies — at most both splits and two copies (the end of its first pass; it deletes what it is done
    /// with as it goes, and re-detect the far end's split then), or one split and three copies after.
    static func scratchBytesNeeded(seconds: Double, archiveRate: Double = 48_000, cancelling: Bool) -> Int {
        let split = max(0, seconds) * archiveRate * 2
        let copy = max(0, seconds) * AudioDecode.targetSampleRate * 4
        let peak = cancelling ? max(2 * split + 2 * copy, split + 3 * copy) : split
        return Int(peak.rounded(.up)) + DiskSpaceCheck.headroomBytes
    }

    /// The echo of `mic` cancelled into `output` off the cooperative pool. A cancel of the calling task reaches the
    /// canceller between its blocks (`CancellationError`); the far end's split goes as soon as the canceller is done
    /// reading it.
    private static func cancelEcho(_ canceller: any MicEchoCancelling, mic: URL, reference: URL, output: URL,
                                   throttle: ProcessingThrottle) async throws {
        let stop = MicEchoCancelStop()
        _ = try await withTaskCancellationHandler {
            try await ChunkProcessor.offThePool(qos: throttle.plan(for: .redetect).qos) {
                try canceller.cancelEcho(micURL: mic, systemURL: reference, outputURL: output, stop: stop,
                                         inputsRead: { try? FileManager.default.removeItem(at: reference) })
            }
        } onCancel: {
            stop.stop()
        }
    }

    // MARK: - Labelling and the echo check (#243)

    /// Metadata key: the channels (`"local"` / `"remote"`) a re-detect has rewritten, each once, in
    /// the order they were first re-detected. Absent on a transcript that never was.
    public static let rediarizedChannelsKey = "rediarized_channels"

    /// One of the channel's segments a re-detect labels.
    private struct Candidate {
        /// Its position in the transcript's `segments`.
        let index: Int
        let segment: TranscriptSegment
        /// Already flagged `echo`, and nothing else. Such a line is not relabelled as a line — it
        /// stays flagged — but it is evidence for the echo check: the pipeline flags an echo
        /// cluster's matched lines, and judged on the unmatched residue alone that cluster would
        /// look like a person.
        let wasEcho: Bool
    }

    /// The channel's segments with a time and a text that are unflagged, or flagged only as echo.
    /// A `filtered` or `duplicate` segment is neither labelled by a cluster nor evidence: it takes
    /// the unattributed label (#296).
    private static func relabelCandidates(in segments: [[String: Any]], source: String) -> [Candidate] {
        segments.enumerated().compactMap { index, dict in
            guard dict["source"] as? String == source,
                  let start = dict["start"] as? Double,
                  let end = dict["end"] as? Double,
                  let text = dict["text"] as? String else { return nil }
            let flagged = TranscriptAssembler.isFlagged(dict)
            let echoOnly = TranscriptAssembler.hasUsableTime(dict)
                && dict["filtered"] as? Bool != true && dict["duplicate"] as? Bool != true
            guard !flagged || echoOnly else { return nil }
            return Candidate(
                index: index,
                segment: TranscriptSegment(
                    start: start, end: end, text: text,
                    language: dict["language"] as? String,
                    confidence: (dict["confidence"] as? Double).map(Float.init)),
                wasEcho: flagged)
        }
    }

    /// Segments labelled against a diarization result, with its speaker database keyed like the labels.
    typealias Labeling = (_ segments: [TranscriptSegment], _ diarization: DiarizationResult)
        -> (labeled: [LabeledSegment], speakerDatabase: [String: [Float]])

    /// How a re-detect labels segments: against the given clusters as they are.
    static func label(_ segments: [TranscriptSegment], against diarization: DiarizationResult)
        -> (labeled: [LabeledSegment], speakerDatabase: [String: [Float]]) {
        // No second VAD pass (P5). These segments already passed the speech/quality gate when the
        // recording was transcribed; gating them again against a fresh speech map dropped text that
        // had survived once, and a relabel must never lose words. A full-coverage map (every moment
        // is speech) filters nothing but keeps the "low diarizer quality → Unknown" step, which a
        // nil map would switch off along with the gate.
        let horizon = (segments.map(\.end).max() ?? 0) + 1
        let result = StreamLabeling.withDiarization(
            segments: segments,
            diarizationResult: diarization,
            speechMap: [SpeechRegion(start: 0, end: horizon, probability: 1)],
            // Gate off, quality on: with a threshold of 0 the map never filters anything — a
            // zero-length segment included — while low diarizer quality still reads "Unknown".
            vadSpeechThreshold: 0,
            // nil, not the config value: `speakerCountIsUserStated: true` disables absorption
            // outright, so passing a share would imply a knob that has no effect on this path.
            // The user's answer is authoritative: absorption exists to second-guess a count nobody
            // supplied.
            minSpeakerShare: nil,
            // Nothing is absorbed here, so there is nothing for an echo check before absorption to
            // spare: re-detect runs its own on the raw clusters (`echoCheck`).
            echoReference: nil,
            speakerCountIsUserStated: true)
        return (result.labeled, result.speakerDatabase)
    }

    /// What the echo check found on the diarizer's raw clusters.
    private struct EchoCheck {
        /// `EchoDeduplicator`'s result over the candidates, in their order, followed by the other
        /// channel's segments.
        let result: EchoDeduplicator.DeduplicationResult
        /// Per candidate, the raw cluster it falls in, as the check labelled it ("Local Speaker 2").
        let rawLabels: [String]
        /// The raw clusters judged echo, by that label. "Local Unknown" can be one: the speech no
        /// turn covers is judged as a group, like any cluster.
        let echoLabels: Set<String>
        /// The same clusters by the diarizer's own IDs — what the count enforcement keeps.
        let clusterIDs: Set<String>
        /// What the check says, as `SpeakerCountRescue` reads it: the echo clusters, the seconds of matched
        /// mic speech they hold (every echo-verdict cluster's `matchedSeconds`), and each candidate — its
        /// seconds, matched or not, the diarizer's cluster it falls in — in the candidates' order.
        let judgement: SpeakerCountRescue.EchoJudgement

        func isInEchoCluster(_ candidate: Int) -> Bool { echoLabels.contains(rawLabels[candidate]) }
    }

    /// The candidates a regrouping's refused voices make on the channel as written (#407 follow-up).
    ///
    /// Each refused voice is kept apart in the regrouping (`SpeakerCountRescue.restoring`) and the channel's
    /// unflagged lines labelled against that: the lines that land in the voice are the lines it would take.
    /// What `RedetectCandidates.make` refuses is not offered: a line flagged, nobody's or in an echo voice,
    /// or every line of the label it sits in. nil labels (labelling not one line in, one out) offer nothing.
    private static func candidates(
        of regrouping: (result: DiarizationResult, verdict: SpeakerCountRescue.Verdict), pool: [TranscriptSegment],
        labeling: Labeling, in segments: [[String: Any]], source: String, echoLabels: Set<String>
    ) -> [RedetectCandidate] {
        var offered: [RedetectCandidate] = []
        // The lines the candidates already offered would take: two kept together must not empty a speaker.
        var taken = Set<Int>()
        for refusal in regrouping.verdict.candidates {
            let apart = SpeakerCountRescue.restoring(refusal, in: regrouping.verdict.held, from: regrouping.result)
            let labeled = labeling(pool, apart).labeled
            guard labeled.count == pool.count,
                  let label = SpeakerAssignment.buildSpeakerMap(from: apart.segments)[refusal.voice] else { continue }
            let lines = pool.indices.filter { labeled[$0].speaker == label }
                .map { RedetectCandidate.Span(start: pool[$0].start, end: pool[$0].end) }
            switch RedetectCandidates.make(id: offered.count + 1, lines: lines, likeness: refusal.cosine, in: segments,
                                           track: source, echoLabels: echoLabels, alsoTaken: taken) {
            case .success(let candidate):
                offered.append(candidate)
                taken.formUnion(RedetectCandidates.locate(candidate.lines, in: segments, track: source) ?? [])
            case .failure(let why):
                Logger.transcription.info("Re-diarize: a voice refused for likeness is not offered (\(why.rawValue, privacy: .public))")
            }
        }
        if !offered.isEmpty {
            Logger.transcription.info("Re-diarize: \(offered.count, privacy: .public) voice(s) refused for likeness offered to keep apart")
        }
        return offered
    }

    /// What an echo check says, as `SpeakerCountRescue` reads it. No check: none.
    private static func judgement(_ check: EchoCheck?) -> SpeakerCountRescue.EchoJudgement {
        check?.judgement ?? .none
    }

    /// Run `EchoDeduplicator` on the mic channel as the diarizer's RAW clusters split it, against
    /// the other channel's unflagged segments.
    ///
    /// Only for the mic channel: the deduplicator judges local clusters against remote speech —
    /// "is this the other side's voice through the speakers?" — and has no answer to the reverse.
    ///
    /// nil when the labelling is not one segment in, one out. At re-detect there are no word
    /// timings, so nothing is split and it always is; if that ever stops holding the verdicts could
    /// not be put back on the right lines, so the check stands down and the re-detect goes on
    /// without it — a relabel must never lose or misplace words.
    private static func echoCheck(
        on candidates: [Candidate], raw: DiarizationResult, transcript: [[String: Any]], labeling: Labeling,
        thresholds: (temporal: Double?, text: Double?, lead: Double?), coupling: EchoDeduplicator.AcousticCoupling,
        chunkStarts: [Double]
    ) -> EchoCheck? {
        var (local, speakerDatabase) = labeling(candidates.map(\.segment), raw)
        guard local.count == candidates.count else {
            Logger.transcription.error(
                "Re-diarize: the echo check is skipped — labelling the raw clusters returned \(local.count, privacy: .public) segments for \(candidates.count, privacy: .public)")
            return nil
        }
        for i in local.indices { local[i].source = "local" }
        SpeakerAssignment.tagWithSourcePrefix(&local)
        let remote = transcript.compactMap { dict -> LabeledSegment? in
            guard dict["source"] as? String == "remote", !TranscriptAssembler.isFlagged(dict),
                  let start = dict["start"] as? Double,
                  let end = dict["end"] as? Double,
                  let text = dict["text"] as? String else { return nil }
            return LabeledSegment(
                start: start, end: end,
                speaker: dict["speaker"] as? String ?? SpeakerAssignment.unattributedLabel(source: "remote"),
                text: text, source: "remote")
        }
        // The raw clusters' embeddings are passed as evidence. The transcript holds none for the
        // other channel, so no voice similarity is recorded; it decides nothing either way.
        // The chunks' far-end lift (#365, #374) and who is late (#252): the same per-line rules as the pipeline.
        let result = EchoDeduplicator.deduplicate(
            segments: local + remote, localSpeakerDatabase: speakerDatabase, remoteSpeakerDatabase: [:],
            temporalThreshold: thresholds.temporal, textThreshold: thresholds.text,
            localLeadMarginSeconds: thresholds.lead, coupling: coupling, chunkStarts: chunkStarts)
        let echoLabels = Set(result.clusters.filter(\.isEcho).map(\.label))
        let speakerMap = SpeakerAssignment.buildSpeakerMap(from: raw.segments)
        let clusterIDs = Set(speakerMap.filter { echoLabels.contains(labelPrefix(for: "local") + $0.value) }.keys)
        // Each candidate by the diarizer's own cluster, so `SpeakerCountRescue` can follow a line from one
        // diarization to another; the unattributed label is no cluster.
        let clusterOfLabel = Dictionary(speakerMap.map { (labelPrefix(for: "local") + $0.value, $0.key) },
                                        uniquingKeysWith: { first, _ in first })
        let lines = candidates.indices.map { i in
            SpeakerCountRescue.EchoJudgement.Line(
                seconds: max(0, candidates[i].segment.end - candidates[i].segment.start),
                matched: result.matchedLocal.contains(i), cluster: clusterOfLabel[local[i].speaker])
        }
        let judgement = SpeakerCountRescue.EchoJudgement(
            of: raw, clusterIDs: clusterIDs,
            coverage: result.clusters.filter(\.isEcho).reduce(0) { $0 + $1.matchedSeconds }, lines: lines)
        return EchoCheck(result: result, rawLabels: local.map(\.speaker), echoLabels: echoLabels, clusterIDs: clusterIDs,
                         judgement: judgement)
    }

    /// Where each chunk after the first started on the transcript's timeline, for who is late (#252 review):
    /// the chunks' places in `metadata.acoustic_coupling.per_chunk` (every measured chunk, #374), else — the
    /// chunk archives not merged into one — `chunk_offsets`. None for a single file or a transcript that keeps
    /// neither: the whole recording is then judged as one, as before. Values that are not finite and
    /// increasing are dropped, so a damaged list only merges chunks, never splits one.
    static func chunkStarts(metadata: [String: Any], layout: AudioLayout) -> [Double] {
        let measured = ((metadata[EchoDeduplicator.AcousticCoupling.metadataKey] as? [String: Any])?["per_chunk"] as? [[String: Any]])?
            .compactMap { ($0["start"] as? NSNumber)?.doubleValue }
        var starts: [Double] = []
        if let measured, measured.count > 1 {
            starts = measured.sorted()
        } else if case .chunkedArchives(let chunks) = layout, chunks.count > 1,
                  let offsets = metadata["chunk_offsets"] as? [Double], offsets.count == chunks.count {
            starts = offsets
        }
        var previous = -Double.infinity
        let increasing = starts.filter { start in
            guard start.isFinite, start > previous else { return false }
            previous = start
            return true
        }
        return Array(increasing.dropFirst())
    }

    /// The longest a single chunk can plausibly be, and the most recorded-gap time the bound will
    /// ever allow — a cap that still honours a real multi-day gap, but keeps a corrupt value from
    /// turning into gigabytes of padding.
    static let maxChunkSeconds: Double = 86_400
    static let maxGapTotalSeconds: Double = 7 * 86_400

    /// The latest wall-clock offset this recording's timeline can reach: every chunk's length, plus
    /// its recorded gaps, plus one chunk of slack.
    ///
    /// - A chunk whose file cannot be read counts with its cached length (when that is a real one),
    ///   else as one chunk — an unreadable file must not shrink the bound.
    /// - The recorded gaps count in full (a real overnight gap can exceed a day) but their TOTAL is
    ///   capped at the recording's wall-clock span (latest offset + that chunk's length), and at
    ///   `maxGapTotalSeconds` — a pile of corrupt gaps cannot widen the bound without limit.
    static func timelineBound(fileLengths: [TimeInterval?], cachedDurations: [Double], gapSeconds: [Double], offsets: [Double]?) -> Double {
        func real(_ value: Double?) -> Double? {
            guard let value, value.isFinite, value > 0, value <= maxChunkSeconds else { return nil }
            return value
        }
        let cached = cachedDurations.count == fileLengths.count ? cachedDurations : []
        let known = fileLengths.indices.map { real(fileLengths[$0]) ?? real(cached.indices.contains($0) ? cached[$0] : nil) }
        let oneChunk = known.compactMap { $0 }.max() ?? 0
        let lengths = known.map { $0 ?? oneChunk }
        let gapTotal = gapSeconds.filter { $0.isFinite && $0 >= 0 }.reduce(0, +)
        var gapCap = maxGapTotalSeconds
        if let offsets, offsets.count == lengths.count, !offsets.isEmpty, offsets.allSatisfy(\.isFinite) {
            gapCap = min(gapCap, zip(offsets, lengths).map { $0 + $1 }.max() ?? gapCap)
        }
        return lengths.reduce(0, +) + min(gapTotal, max(0, gapCap)) + oneChunk
    }

    /// `<transcript>.json.bak` next to the transcript: the transcript before its first re-detect.
    /// Deliberately not `.json`, so a folder scan never reads it as a second meeting (#152).
    static func backupURL(for transcript: URL) -> URL {
        transcript.appendingPathExtension("bak")
    }

    /// What a chunk file can contribute to one channel's audio.
    enum ChannelRole: Equatable {
        /// A stereo archive: split it and take the wanted side.
        case needsSplit
        /// A mono fallback WAV that already IS the wanted channel.
        case useDirectly
        /// A mono fallback WAV holding the other channel — it contributes nothing here.
        case skip
    }

    /// Decide a chunk's role for the requested channel.
    ///
    /// The three-way distinction matters because a WAV fallback holds exactly ONE channel and the
    /// filename says which (#183). Treating "not a stereo archive" as "system audio" skipped mic
    /// WAVs for local requests; treating "not system-only" as "stereo" sent a mono mic WAV to
    /// `splitChannels`. Both are wrong for a mic-only recording — which is precisely the kind the
    /// speaker-count control exists to fix.
    static func channelRole(of chunk: URL, wantsLocal: Bool) -> ChannelRole {
        if SpeakerSampleLocator.isLocalOnly(chunk) { return wantsLocal ? .useDirectly : .skip }
        if SpeakerSampleLocator.isSystemOnly(chunk) { return wantsLocal ? .skip : .useDirectly }
        return .needsSplit
    }

    /// Whether the files a re-detect of `source` reads are all there — throwing what the re-detect would say — before
    /// anything is decoded. The ONE rule for it: `decodeChannelAudio` runs it first, and the rename dialog offers Re-detect
    /// only where it passes (`RecordingAudioAvailability`, #29). Pure: `fileExists` is the only look at the disk.
    static func audioPrecheck(layout: AudioLayout, source: String,
                              fileExists: (String) -> Bool) throws {
        let wantsLocal = source == "local"
        switch layout {
        case .unavailable:
            throw RediarizeError.noAudioForChannel(source)
        case .legacyDualStream(let remote, let local):
            guard let url = wantsLocal ? local : remote, fileExists(url.path) else { throw RediarizeError.noAudioForChannel(source) }
        case .chunkedArchives(let chunks):
            // No silent filtering: a missing chunk's audio would vanish from the middle of the
            // timeline and every later chunk would slide earlier by its length. When NONE is left
            // (the storage quota evicted the recording's audio), the recording simply has no audio.
            let missing = chunks.indices.filter { !fileExists(chunks[$0].path) }
            if missing.count == chunks.count { throw RediarizeError.noAudioForChannel(source) }
            if let first = missing.first { throw RediarizeError.chunkMissing(chunk: first + 1, of: chunks.count) }
            // A channel no chunk carries (the remote side of a mic-only recording) has no audio at
            // all — say so before padding anything.
            guard chunks.contains(where: { channelRole(of: $0, wantsLocal: wantsLocal) != .skip }) else {
                throw RediarizeError.noAudioForChannel(source)
            }
        }
    }

    /// The samples a channel decodes to, from each chunk's length in seconds: the end of the last
    /// contributing chunk on the recorded timeline (`offsets`), or the lengths laid end to end. One
    /// second of slack per chunk covers a decoder's rounding, so the buffer never has to grow (a grow
    /// doubles it). nil when a contributing chunk's length is unknown.
    static func expectedSampleCount(lengths: [Double?], offsets: [Double]?, contributes: [Bool]) -> Int? {
        let rate = AudioDecode.targetSampleRate
        var end = 0.0
        for i in lengths.indices where i < contributes.count && contributes[i] {
            guard let length = lengths[i], length.isFinite, length >= 0 else { return nil }
            if let offsets {
                guard i < offsets.count else { return nil }
                end = max(end, offsets[i] + length)
            } else {
                end += length
            }
        }
        guard end.isFinite else { return nil }
        return Int((end * rate).rounded(.up)) + Int(rate) * lengths.count
    }

    /// What `decodeChannelAudio` hands back: either pre-decoded samples for the diarizer, or a
    /// path for it to decode itself.
    ///
    /// Never returned from a `public` API — `private` keeps it out of the module's internal
    /// namespace and signals that intent to future readers.
    private enum DecodedChannelAudio {
        case samples([Float])
        case path(URL)
    }

    /// A skipped chunk's length: the cached `chunk_durations` entry when it is usable (> 0 — 0 is the
    /// "unreadable at archive time" sentinel), else read from the file itself. Refused only when
    /// neither can say.
    private static func skippedChunkDuration(index: Int, of total: Int, cached: [Double], fileLength: TimeInterval?) throws -> Double {
        if index < cached.count, cached[index].isFinite, cached[index] > 0 { return cached[index] }
        if let fileLength, fileLength > 0 { return fileLength }
        throw RediarizeError.chunkDurationUnknown(chunk: index + 1, of: total)
    }

    /// Decode the requested channel to mono Float samples at the diarizer target rate
    /// (16 kHz), concatenating chunks in THAT domain when needed — about 3x smaller than the
    /// 48kHz stereo Int16 source, and it lets the caller skip the old file-based concatenation step
    /// entirely (#204). Each chunk is streamed into the one channel-length buffer a block at a time,
    /// so the channel is the only thing held whole, however long the archive (a merged recording is
    /// one archive). A stereo chunk is split down to just the wanted side first
    /// (`AudioSourceResolver.splitChannel`), so neither the decode nor the write ever touches the
    /// unwanted side.
    ///
    /// `.legacyDualStream` is a single file, so there's nothing to concatenate and therefore no
    /// decode-reuse benefit to justify pre-decoding it into an extra in-memory copy — that case
    /// hands back the path instead and lets the diarizer stream it itself, same as before #204.
    ///
    /// Every listed chunk must exist, and a chunk that holds only the OTHER channel (`.skip`)
    /// contributes silence of its `chunkDurations` length — dropping either shifted every later
    /// chunk's timeline, so the new labels landed on the wrong words (P5). Both are refused rather
    /// than guessed.
    private static func decodeChannelAudio(
        layout: AudioLayout,
        source: String,
        chunkDurations: [Double],
        chunkOffsets: [Double]?,
        hasCaptureGaps: Bool,
        gapSeconds: [Double],
        scratchDirectory: URL,
        freeScratchBytes: @Sendable (URL) -> Int?,
        echoCanceller: (any MicEchoCancelling)? = nil,
        echoCancel: inout EchoCancelTally,
        throttle: ProcessingThrottle,
        onProgress: (@Sendable (Progress) -> Void)?
    ) async throws -> DecodedChannelAudio {
        let wantsLocal = source == "local"
        // The files first, before any decode: the same check the rename dialog offers Re-detect by (#29).
        try audioPrecheck(layout: layout, source: source, fileExists: { FileManager.default.fileExists(atPath: $0) })

        switch layout {
        case .unavailable:
            throw RediarizeError.noAudioForChannel(source)

        case .legacyDualStream(let remote, let local):
            guard let url = wantsLocal ? local : remote else { throw RediarizeError.noAudioForChannel(source) }
            if wantsLocal, echoCanceller != nil {
                // Two WAVs (a CLI `--echo-cancel` transcript): not re-cancelled here.
                Logger.transcription.error("Re-detect: a two-file transcript's mic was echo-cancelled; diarizing the raw mic")
            }
            return .path(url)

        case .chunkedArchives(let chunks):
            // Every offset must be one this recording could have: finite, ≥ 0, and within its AUDIO —
            // the chunk files' real lengths, plus its recorded gaps, plus one chunk of slack. Not the
            // words: a recording can run long after the last one (nobody pressed Stop). A corrupted
            // value would otherwise trap (`Int(1e300)`) or allocate gigabytes of silence.
            let fileLengths = SpeakerSampleLocator.durations(of: chunks)
            let bound = timelineBound(
                fileLengths: fileLengths, cachedDurations: chunkDurations, gapSeconds: gapSeconds,
                offsets: chunkOffsets.flatMap { $0.count == chunks.count ? $0 : nil })
            func plausible(_ value: Double) -> Bool { value.isFinite && value >= 0 && value <= bound }
            // Each chunk goes at the wall-clock offset the transcript used for it, so labels land on
            // the right words across a relaunch or sleep gap — in OFFSET order, not list order (a
            // chunk re-indexed after a collision can be listed out of time order), so the offsets
            // never decrease. Without recorded offsets the chunks are laid end to end — correct only
            // when nothing is missing between them.
            let offsets = chunkOffsets.flatMap { $0.count == chunks.count ? $0 : nil }
            if let offsets, !offsets.allSatisfy(plausible) { throw RediarizeError.chunkTimingImplausible }
            if offsets == nil, hasCaptureGaps, chunks.count > 1 { throw RediarizeError.timelineUnknown }
            let order = offsets.map { o in chunks.indices.sorted { (o[$0], $0) < (o[$1], $1) } } ?? Array(chunks.indices)
            // Cached lengths are trusted only when they line up one-to-one with the chunks.
            let cachedDurations = chunkDurations.count == chunks.count ? chunkDurations : []
            var combined: [Float] = []
            // Sized once from the chunks' known lengths (#341): the buffer can outlive the re-detect as
            // the dialog's kept analysis, so capacity it never fills would be held as long as the dialog.
            let expected = expectedSampleCount(
                lengths: chunks.indices.map { fileLengths[$0] ?? (cachedDurations.indices.contains($0) && cachedDurations[$0] > 0 && plausible(cachedDurations[$0]) ? cachedDurations[$0] : nil) },
                offsets: offsets,
                contributes: chunks.map { offsets == nil || channelRole(of: $0, wantsLocal: wantsLocal) != .skip })
            if let expected { combined.reserveCapacity(expected) }
            for (position, index) in order.enumerated() {
                let chunk = chunks[index]
                // Per-iteration: decoding one chunk is itself slow, so a cancel during chunk 2 of
                // 10 should not wait for the remaining eight.
                try Task.checkCancellation()
                let role = channelRole(of: chunk, wantsLocal: wantsLocal)
                // Reported AFTER this chunk is done (index + 1), not before: reporting before
                // meant the bar topped out at (N-1)/N and never reached 1.0 before the phase
                // switched to .detectingSpeakers — visibly "snapping" past the last chunk.
                //
                // Not reported for a `.skip` chunk: padding it with silence is not decode work.
                defer {
                    if role != .skip {
                        onProgress?(Progress(phase: .decodingAudio, fraction: Double(position + 1) / Double(chunks.count)))
                    }
                }
                if let offsets {
                    let target = Int((offsets[index] * AudioDecode.targetSampleRate).rounded())
                    if combined.count < target {
                        combined.append(contentsOf: repeatElement(0, count: target - combined.count))
                    }
                }
                let wasEmpty = combined.isEmpty
                // Each chunk is streamed straight into `combined`, a block at a time (`AudioDecode.appendMono16kHzFloat`):
                // never a whole file at its own rate beside it. A merged 2-hour archive is ONE chunk here.
                switch role {
                case .skip:
                    // This chunk holds only the other channel. With offsets the next chunk's offset
                    // re-aligns the timeline; without, it contributes silence of its own length.
                    if offsets != nil { continue }
                    // A cached length beyond the audio is corrupt: the file's own length wins.
                    let duration = try skippedChunkDuration(index: index, of: chunks.count,
                                                            cached: cachedDurations.map { plausible($0) ? $0 : 0 },
                                                            fileLength: fileLengths[index])
                    combined.append(contentsOf: repeatElement(0, count: Int(duration * AudioDecode.targetSampleRate)))
                case .useDirectly:
                    try AudioDecode.appendMono16kHzFloat(contentsOf: chunk, to: &combined)
                case .needsSplit:
                    let cancelling = wantsLocal && echoCanceller != nil
                    // Before anything is written: a disk that fills part-way would fail the split, or worse, the
                    // canceller, whose failure falls back to the raw mic. Unknown free space or length never refuses.
                    if let seconds = fileLengths[index] ?? (cachedDurations.indices.contains(index) && plausible(cachedDurations[index]) ? cachedDurations[index] : nil),
                       let free = freeScratchBytes(scratchDirectory) {
                        let needed = scratchBytesNeeded(seconds: seconds, cancelling: cancelling)
                        if free < needed { throw RediarizeError.notEnoughScratchSpace(neededBytes: needed, freeBytes: free) }
                    }
                    let channel: AudioSourceResolver.Channel = wantsLocal ? .local : .remote
                    // A cancel stops the split at its next buffer (`splitChannel`), the canceller at its next block, the
                    // append at its next block: a re-detect a recording's start cancels never runs a 2-hour file out.
                    let split = try await AudioSourceResolver.splitChannel(
                        stereoAac: chunk, outputDirectory: scratchDirectory, channel: channel,
                        workName: TemporaryAudioSweep.scratchStem())
                    defer { try? FileManager.default.removeItem(at: split) }
                    if wantsLocal, let echoCanceller {
                        // The archive's other side is the far-end reference, as the WAV was in the pipeline. The
                        // file canceller streams both a 4 s block at a time into a scratch WAV (#342), which is then
                        // streamed in here: the same samples the canceller gives on the decoded channels, without
                        // holding the mic, the reference and the cleaned mic whole.
                        let reference = try await AudioSourceResolver.splitChannel(
                            stereoAac: chunk, outputDirectory: scratchDirectory, channel: .remote,
                            workName: TemporaryAudioSweep.scratchStem())
                        defer { try? FileManager.default.removeItem(at: reference) }
                        // Named as the pipeline names a chunk's cleaned mic (`ChunkProcessor`), so whatever sweeps one finds both.
                        let cleaned = scratchDirectory.appendingPathComponent("parley-mic-aec-\(UUID().uuidString).wav")
                        defer { try? FileManager.default.removeItem(at: cleaned) }
                        echoCancel.attempted += 1
                        do {
                            try await cancelEcho(echoCanceller, mic: split, reference: reference, output: cleaned, throttle: throttle)
                            try? FileManager.default.removeItem(at: reference)
                            // All or nothing: a cleaned mic that cannot be read in full appends nothing.
                            try AudioDecode.appendMono16kHzFloat(contentsOf: cleaned, to: &combined)
                        } catch let cancelled as CancellationError {
                            // A cancel is the re-detect's end, never a fallback.
                            throw cancelled
                        } catch {
                            try Task.checkCancellation()
                            // As in the pipeline: a canceller that cannot run leaves the raw mic, never a failed re-detect —
                            // but recorded, counted in the outcome and said in the dialog (`EchoCancelTally`).
                            let detail = ChunkProcessor.echoCancelFailureDetail(error)
                            Logger.transcription.error("Re-detect: mic echo cancellation failed for chunk \(position + 1, privacy: .public), diarizing its raw mic: \(detail, privacy: .private)")
                            echoCancel.fellBack += 1
                            if echoCancel.firstFailure == nil { echoCancel.firstFailure = detail }
                            try? FileManager.default.removeItem(at: reference)
                            try? FileManager.default.removeItem(at: cleaned)
                            try AudioDecode.appendMono16kHzFloat(contentsOf: split, to: &combined)
                        }
                    } else {
                        try AudioDecode.appendMono16kHzFloat(contentsOf: split, to: &combined)
                    }
                }
                // `combined` accumulates every chunk in the recording — on a 90-minute call at
                // 16kHz that's tens of millions of floats, and Swift's array growth doubles on
                // each reallocation, so the final grow briefly touches ~2x the steady-state size.
                // The first chunk's own length is the best estimate available here (chunk
                // durations can be absent for chunks that are decoded, not padded), so use it to
                // size the rest in one shot rather than free-growing through log2(chunkCount)
                // reallocations. Chunks differ in length (the last is usually short), so this is an
                // estimate — over- or under-shooting only costs capacity or one extra grow. Only when
                // a chunk's length is unknown: otherwise `expected` sized it exactly.
                if wasEmpty, expected == nil, !combined.isEmpty {
                    combined.reserveCapacity(combined.count * chunks.count)
                }
            }
            guard !combined.isEmpty else { throw RediarizeError.noAudioForChannel(source) }
            return .samples(combined)
        }
    }
}

/// Decodes audio to mono Float32 samples at 16 kHz — the format the diarizer and VAD both want.
///
/// Deliberately NOT a call to FluidAudio's own `AudioConverter`, which does exactly this: that
/// class's bare name collides with `TranscriberCore.AudioConverter` (an unrelated 48kHz/Int16
/// capture-pipeline type in this same module, which always wins unqualified lookup), and the
/// FluidAudio package separately ships a top-level `public struct FluidAudio`, so even the
/// module-qualified spelling `FluidAudio.AudioConverter` resolves to a (nonexistent) member of
/// THAT struct rather than the class. Neither collision has a source-level workaround, so this
/// mirrors FluidAudio's own implementation instead (read at the file's native format in
/// chunks, mix to mono Float32 if needed, then `AVAudioConverter` to 16 kHz) — the same
/// system `AVAudioConverter` API, called with the same target format, so the result matches what
/// FluidAudio's own converter would have produced for the same file.
///
/// Streamed: the file is read a block at a time through `Mono16kReader`, whose one `AVAudioConverter` keeps its
/// resampling state across blocks, so the samples are the ones a single pass over the whole file gives — bit for
/// bit (`AudioDecodeStreamingTests` pins it against the whole-file decode this type used to run, over WAV at 16,
/// 24, 44.1 and 48 kHz, stereo, a split archive channel and the AMI fixture; an AAC file read directly only to within
/// its decoder's own run-to-run noise, gotcha 120 — re-detect never reads one: an archive is split to a WAV first).
/// Nothing the size of the file at
/// its own rate is held: that decode read a whole file at 48 kHz, then copied it into one buffer to resample it, and
/// a chunked recording is merged into ONE archive (`merge_chunked_audio`), so re-detect on a 2-hour call held
/// 1.38 GB + 1.38 GB + the 0.46 GB result (3.7 GB peak measured).
enum AudioDecode {
    static let targetSampleRate: Double = 16000

    enum DecodeError: Error {
        case bufferAllocationFailed
        case formatCreationFailed
        case converterCreationFailed
        case conversionFailed(Error?)
        /// A file of known length (PCM) read short of it: 16 kHz samples read and stated.
        case shortRead(read: Int, expected: Int)
    }

    /// A one-shot latch for an `AVAudioConverterInputBlock`'s "have I already handed out the
    /// buffer" check.
    ///
    /// Not a bare `var` captured by the closure: `AVAudioConverterInputBlock` is
    /// `@escaping @Sendable`, and Swift 6's strict-concurrency checking flags a mutable capture
    /// of a non-Sendable local inside a `@Sendable` closure as a potential data race — even though
    /// the converter calls this block synchronously on the calling thread, so there's no actual
    /// race. This project isn't built under strict concurrency today, so it isn't a current build
    /// error, but a reference type marked `@unchecked Sendable` (its true safety comes from
    /// AVAudioConverter's documented synchronous, single-threaded callback contract, not from
    /// anything the compiler can verify) sidesteps the check now rather than leaving it as a
    /// surprise refactor whenever that mode is turned on.
    private final class InputProvidedOnce: @unchecked Sendable {
        var provided = false
    }

    /// Samples read per block: about 4 s at 16 kHz.
    static let blockFrames = 1 << 16

    /// Appends the file as 16 kHz mono to `samples`, a block at a time, straight into the caller's buffer (re-detect's
    /// channel, sized for the whole recording). All or nothing: a read that fails part-way, a PCM file that reads short
    /// of its stated length, or a cancel of the calling task leaves `samples` as it was. Returns the count appended.
    @discardableResult
    static func appendMono16kHzFloat(contentsOf url: URL, to samples: inout [Float]) throws -> Int {
        try append(from: Mono16kReader(url: url), to: &samples)
    }

    /// What `appendMono16kHzFloat` appends, from a reader already open: the file's stated length held to.
    @discardableResult
    static func append(from reader: Mono16kReader, to samples: inout [Float]) throws -> Int {
        try append(blocks: { try reader.read(maxFrames: blockFrames) }, to: &samples,
                   expected: reader.expectedFrames, lengthIsEstimate: reader.lengthIsEstimate)
    }

    /// Appends each block `next` returns until an empty one, the calling task's cancellation looked at before each.
    /// All or nothing: when `next` throws, the task is cancelled (`CancellationError`) or — the length known
    /// (`lengthIsEstimate` false) — fewer than `expected` samples came, less a resampler's rounding
    /// (`LocalVQEMicEchoCanceller.lengthToleranceFrames`), what this call appended is removed (the buffer keeps its
    /// capacity) and it throws: a chunk half-appended, or short, would shift every later chunk on re-detect's timeline.
    @discardableResult
    static func append(blocks next: () throws -> [Float], to samples: inout [Float],
                       expected: Int? = nil, lengthIsEstimate: Bool = true) throws -> Int {
        let start = samples.count
        do {
            while true {
                try Task.checkCancellation()
                let block = try next()
                if block.isEmpty { break }
                samples.append(contentsOf: block)
            }
            let read = samples.count - start
            if let expected, !lengthIsEstimate, read < expected - LocalVQEMicEchoCanceller.lengthToleranceFrames {
                throw DecodeError.shortRead(read: read, expected: expected)
            }
        } catch {
            samples.removeSubrange(start...)
            throw error
        }
        return samples.count - start
    }

    /// Extract mono Float32 samples from a buffer, mixing channels down if the source isn't
    /// already mono (our chunk files always are, by construction — this is a defensive fallback).
    static func monoFloat32(from buffer: AVAudioPCMBuffer) throws -> [Float] {
        let format = buffer.format
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return [] }

        if format.channelCount == 1, format.commonFormat == .pcmFormatFloat32, !format.isInterleaved {
            guard let channelData = buffer.floatChannelData else { return [] }
            return Array(UnsafeBufferPointer(start: channelData[0], count: frameCount))
        }

        guard let monoFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false
        ) else { throw DecodeError.formatCreationFailed }
        guard let converter = AVAudioConverter(from: format, to: monoFormat) else {
            throw DecodeError.converterCreationFailed
        }

        let gate = InputProvidedOnce()
        let inputBlock: AVAudioConverterInputBlock = { _, status in
            if gate.provided {
                status.pointee = .endOfStream
                return nil
            }
            gate.provided = true
            status.pointee = .haveData
            return buffer
        }

        // Same reasoning as `resample`'s loop below: a single `convert()` call isn't guaranteed
        // to flush every frame even though the sample rate is unchanged here (no resampling
        // filter latency expected for a same-rate channel mixdown, but nothing in the API
        // contract promises that), so this drains the same way rather than trusting one call.
        var monoSamples: [Float] = []
        monoSamples.reserveCapacity(frameCount)
        while true {
            guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameCapacity) else {
                throw DecodeError.bufferAllocationFailed
            }
            var error: NSError?
            let status = converter.convert(to: outputBuffer, error: &error, withInputFrom: inputBlock)
            guard status != .error else { throw DecodeError.conversionFailed(error) }
            if outputBuffer.frameLength > 0, let channelData = outputBuffer.floatChannelData {
                monoSamples.append(contentsOf: UnsafeBufferPointer(start: channelData[0], count: Int(outputBuffer.frameLength)))
            }
            if status == .endOfStream { break }
            if status == .inputRanDry, outputBuffer.frameLength == 0 { break }
        }
        return monoSamples
    }

    /// Not private: `SpeakerSpanAudio` resamples the one span it read (#68).
    static func resample(_ samples: [Float], from inputRate: Double, to outputRate: Double) throws -> [Float] {
        guard !samples.isEmpty else { return [] }

        guard let inputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: inputRate, channels: 1, interleaved: false
        ) else { throw DecodeError.formatCreationFailed }
        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples.count)) else {
            throw DecodeError.bufferAllocationFailed
        }
        inputBuffer.frameLength = AVAudioFrameCount(samples.count)
        guard let channelData = inputBuffer.floatChannelData else {
            throw DecodeError.bufferAllocationFailed
        }
        samples.withUnsafeBufferPointer { src in
            channelData[0].update(from: src.baseAddress!, count: samples.count)
        }

        guard let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: outputRate, channels: 1, interleaved: false
        ) else { throw DecodeError.formatCreationFailed }
        guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw DecodeError.converterCreationFailed
        }
        // Generous headroom over the exact ratio, so a single `convert()` call below has room to
        // hold the whole result without needing a second call JUST because the buffer filled up.
        let estimatedFrames = Double(samples.count) * outputRate / inputRate
        let capacity = AVAudioFrameCount(estimatedFrames.rounded(.up)) + 4096

        let gate = InputProvidedOnce()
        let inputBlock: AVAudioConverterInputBlock = { _, status in
            if gate.provided {
                status.pointee = .endOfStream
                return nil
            }
            gate.provided = true
            status.pointee = .haveData
            return inputBuffer
        }

        // A single `convert()` call is NOT guaranteed to flush every frame even with headroom to
        // spare: a resampling filter with nonzero internal latency (typical for a non-integer
        // ratio SRC, e.g. a 44.1kHz source) can return `.inputRanDry` after the input block
        // signals `.endOfStream`, while still holding a few trailing frames it hasn't emitted yet
        // — those only come out on a FOLLOW-UP call. Looping until the converter itself reports
        // `.endOfStream` (fully drained) means those trailing frames are never silently dropped.
        // The 48kHz→16kHz integer-ratio case this app actually exercises likely drains in one
        // pass, but nothing here guarantees that, and a silently-shortened decode is exactly the
        // kind of divergence from FluidAudio's own converter this whole type exists to avoid.
        var outputSamples: [Float] = []
        outputSamples.reserveCapacity(Int(capacity))
        // Only the FIRST call needs a buffer sized for the whole result — every call after that
        // is draining a resampling filter's internal latency, typically a few hundred frames at
        // most, so allocating another `capacity`-sized buffer (which can be tens of MB for a long
        // chunk) on each pass would just be discarded unread. A small fixed drain size keeps that
        // allocation cheap without changing the loop's correctness.
        let drainCapacity: AVAudioFrameCount = 4096
        var isFirstPass = true
        while true {
            let bufferCapacity = isFirstPass ? capacity : drainCapacity
            isFirstPass = false
            guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: bufferCapacity) else {
                throw DecodeError.bufferAllocationFailed
            }
            var error: NSError?
            let status = converter.convert(to: outputBuffer, error: &error, withInputFrom: inputBlock)
            guard status != .error else { throw DecodeError.conversionFailed(error) }
            if outputBuffer.frameLength > 0, let channelData = outputBuffer.floatChannelData {
                outputSamples.append(contentsOf: UnsafeBufferPointer(start: channelData[0], count: Int(outputBuffer.frameLength)))
            }
            if status == .endOfStream { break }
            // `.inputRanDry` with nothing new produced means there was nothing left to flush
            // either — without this the loop would spin forever on a converter that never
            // reports `.endOfStream` once its own input block has signalled end-of-input.
            if status == .inputRanDry, outputBuffer.frameLength == 0 { break }
        }
        return outputSamples
    }
}
