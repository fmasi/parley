import Foundation
import os

/// Whether the one-off back-fill may work right now. The same signal the library index is gated by
/// (#152, `LibraryIndexGating`): open only while Parley neither records nor transcribes. It starts
/// closed in the app; the back-fill only reads it.
public protocol SpeakerBackfillGating: Sendable {
    var mayRun: Bool { get }
}

/// Speaker memory's one-off back-fill (#68): the people the user already named in the recordings on
/// disk get their voice prints, from those recordings' archives.
///
/// Off unless the user starts it. It reads the transcripts and their archives, applies recipe 1
/// (spec §4.3) with every echo exclusion, and saves each named row's print to its person, as a Save
/// in the rename dialog would. It never runs while Parley records or transcribes (the gate is asked
/// before every recording); it stops at once on cancellation; and it is resumable: a recording it has
/// done carries `speaker_recognition.backfill` in its transcript and is passed over the next time.
///
/// Privacy (spec §4.7): prints go to the encrypted store only. The transcript gets a random reference
/// and a stamp — no vector, no person. Logs carry counts.
/// What a transcript says about its voice prints (`metadata.speaker_recognition`): a random reference,
/// the back-fill's stamp, and the channels whose prints in the store are no longer its rows'.
/// Never a vector, never a name.
public enum SpeakerRecognitionRecord {
    public static let staleTracksKey = "stale_tracks"

    public static func reference(in metadata: [String: Any]) -> UUID? {
        ((metadata[SpeakerMemoryBackfill.recordKey] as? [String: Any])?[SpeakerMemoryBackfill.refKey] as? String).flatMap(UUID.init(uuidString:))
    }

    /// The channels re-detected while their prints could not be dropped from the store (speaker memory
    /// off, or the store did not answer): what the store holds for them is under labels that now mean
    /// other rows. Nothing may be read, shown or saved from them.
    public static func staleTracks(in metadata: [String: Any]) -> Set<String> {
        let record = metadata[SpeakerMemoryBackfill.recordKey] as? [String: Any]
        return Set((record?[staleTracksKey] as? [Any] ?? []).compactMap { $0 as? String })
    }

    /// Marks `track` stale, or clears its mark; the rest of the record is as it was, an empty list is
    /// not left behind, and a transcript with no record gets none from a clear.
    static func setStale(_ stale: Bool, track: String, in metadata: inout [String: Any]) {
        guard var record = metadata[SpeakerMemoryBackfill.recordKey] as? [String: Any] else { return }
        var tracks = staleTracks(in: metadata)
        if stale { tracks.insert(track) } else { tracks.remove(track) }
        record[staleTracksKey] = tracks.isEmpty ? nil : tracks.sorted()
        metadata[SpeakerMemoryBackfill.recordKey] = record
    }

    /// Clears the marks of `tracks` in a `speaker_recognition` record (the back-fill, after it dropped
    /// their prints): a mark made since for another channel stays.
    static func clearStale(_ tracks: Set<String>, in record: inout [String: Any]) {
        let left = Set((record[staleTracksKey] as? [Any] ?? []).compactMap { $0 as? String }).subtracting(tracks)
        record[staleTracksKey] = left.isEmpty ? nil : left.sorted()
    }

    /// What a re-detect of `track` writes as the transcript's record: the record ON DISK NOW with this
    /// re-detect's own changes, never the record it read before diarizing (minutes ago: a back-fill's
    /// stamp or reference, or a mark it cleared, may have landed since).
    /// - Parameters:
    ///   - onDisk: the record in the transcript now; nil when it has none.
    ///   - readRef: the reference the re-detect read before it diarized.
    ///   - oldPrintsDropped: whether the channel's prints under `readRef` are gone from the store.
    ///   - newRef: a reference to give a transcript that has none (the re-detect has fresh prints).
    /// - Returns: the record to write, and the reference the fresh prints may be filed under (nil: none).
    static func merged(
        onDisk: [String: Any]?, readRef: UUID?, track: String, oldPrintsDropped: Bool, newRef: UUID?
    ) -> (record: [String: Any]?, filesUnder: UUID?) {
        let result = mergedKeepingEntries(onDisk: onDisk, readRef: readRef, track: track, oldPrintsDropped: oldPrintsDropped, newRef: newRef)
        // What a Save recorded of the channel's rows quotes labels the re-detect just gave to other
        // voices: it goes. The other channel's entries stay.
        guard var record = result.record, let speakers = record[SpeakerMemoryBackfill.speakersKey] as? [[String: Any]] else { return result }
        let kept = speakers.filter { $0["track"] as? String != track }
        if kept.isEmpty {
            record[SpeakerMemoryBackfill.speakersKey] = nil
            record[SpeakerMemoryBackfill.ranAtKey] = nil
            record[SpeakerMemoryBackfill.thresholdsKey] = nil
        } else {
            record[SpeakerMemoryBackfill.speakersKey] = kept
        }
        return (record, result.filesUnder)
    }

    private static func mergedKeepingEntries(
        onDisk: [String: Any]?, readRef: UUID?, track: String, oldPrintsDropped: Bool, newRef: UUID?
    ) -> (record: [String: Any]?, filesUnder: UUID?) {
        let diskRef = (onDisk?[SpeakerMemoryBackfill.refKey] as? String).flatMap(UUID.init(uuidString:))
        var holder: [String: Any] = onDisk.map { [SpeakerMemoryBackfill.recordKey: $0] } ?? [:]
        func record() -> [String: Any]? { holder[SpeakerMemoryBackfill.recordKey] as? [String: Any] }

        guard diskRef == readRef else {
            // The reference appeared or changed while the channel was diarized: whatever is filed
            // under it for this channel has the old labels and was not dropped. The disk's record
            // stays, the channel is marked, nothing fresh is filed.
            if diskRef != nil { setStale(true, track: track, in: &holder) }
            return (record(), nil)
        }
        guard let diskRef else {
            // No reference then, none now: the new one, when there is a print to file under it.
            guard let newRef else { return (onDisk, nil) }
            var fresh = onDisk ?? [:]
            fresh[SpeakerMemoryBackfill.refKey] = newRef.uuidString
            return (fresh, newRef)
        }
        setStale(!oldPrintsDropped, track: track, in: &holder)
        return (record(), oldPrintsDropped ? diskRef : nil)
    }

    /// The recording's prints a reader may use: every print of a stale channel left out. The one way
    /// the rename dialog reads a recording's prints.
    public static func usablePrints(of metadata: [String: Any], in store: VoiceprintStore) async throws -> RecordingPrints {
        guard let ref = reference(in: metadata) else { return RecordingPrints() }
        let all = try await store.prints(of: ref), stale = staleTracks(in: metadata)
        return RecordingPrints(unnamed: all.unnamed.filter { !stale.contains($0.row.track) },
                               named: all.named.filter { !stale.contains($0.print.row.track) })
    }
}

public enum SpeakerMemoryBackfill {

    /// Why a run ended.
    public enum Stop: String, Equatable, Sendable {
        /// Every recording was looked at.
        case finished
        /// Parley started recording or transcribing: start it again later, it goes on where it was.
        case paused
        case cancelled
        /// `speaker_memory` is off: nothing was opened or read.
        case off
        /// The store cannot be read or written: nothing more is tried.
        case storeUnreadable = "store_unreadable"
        /// The embedding model is not on this Mac.
        case embedderUnavailable = "embedder_unavailable"
        /// The recordings folder cannot be listed, or stopped answering.
        case folderNotAnswering = "folder_not_answering"
    }

    public struct Outcome: Equatable, Sendable {
        public var stop: Stop
        /// Transcripts found under the recordings folder.
        public var found = 0
        /// Recordings looked at and finished now: their named speakers' prints are saved, where they gave one.
        public var done = 0
        /// Recordings an earlier run did, or whose prints the store already holds from the pipeline.
        public var alreadyDone = 0
        /// Recordings nobody was named in, or that are not diarized.
        public var nothingNamed = 0
        /// Recordings whose audio is gone for every named row: left for a later run.
        public var audioGone = 0
        /// Transcripts that could not be read or written.
        public var unreadable = 0
        /// Recordings whose transcript changed while they were read (a re-detect in the dialog): left
        /// for the next run.
        public var changedMeanwhile = 0
        /// Recordings whose re-detected channels' old prints were dropped by this run (`stale_tracks`).
        public var staleCleared = 0
        /// Named rows whose print was saved to a person.
        public var rowsLearned = 0

        public init(stop: Stop) { self.stop = stop }
    }

    public struct Progress: Equatable, Sendable {
        /// Recordings looked at so far, of `found`.
        public let looked: Int
        public let found: Int
        public let rowsLearned: Int
    }

    /// Transcript metadata: the record speaker memory keeps of a recording.
    public static let recordKey = "speaker_recognition"
    /// In it: the recording's random reference, which its prints in the store are filed under.
    public static let refKey = "ref"
    /// In it: `{at, recipe, rows}`, written once the back-fill has done a recording.
    public static let stampKey = "backfill"
    /// In it, from a rename dialog's Save (spec §4.5): what was proposed per row and what the user did —
    /// person ids, scores, outcomes; never a name, never a vector.
    public static let speakersKey = "speakers"
    /// In it: when that Save's check ran.
    public static let ranAtKey = "ran_at"
    /// In it: the thresholds that check scored against.
    public static let thresholdsKey = "thresholds"

    /// How long one recording's folder reads, and its extraction, may take before the run stops.
    static let readSeconds: Double = 30
    static let extractionSeconds: Double = 300

    /// - Parameters:
    ///   - root: the recordings folder (`Config.recordingDirectory`).
    ///   - mode: `speaker_memory`. Off: nothing is listed, opened, read or embedded.
    ///   - gate: asked before every recording; closed, the run stops there (`paused`).
    public static func run(
        root: URL, mode: SpeakerMemoryMode, store: VoiceprintStore, embedder: any SpeakerEmbedding,
        gate: any SpeakerBackfillGating, audio: any SpeakerSpanAudioReading = SpeakerSpanAudio(),
        reads: FolderReads = .shared, now: @Sendable () -> Date = Date.init,
        onProgress: (@Sendable (Progress) -> Void)? = nil
    ) async -> Outcome {
        guard mode == .on else { return Outcome(stop: .off) }
        var outcome = Outcome(stop: .finished)
        defer {
            Logger.transcription.info(
                "Speaker memory back-fill \(outcome.stop.rawValue, privacy: .public): \(outcome.found, privacy: .public) found, \(outcome.done, privacy: .public) done, \(outcome.alreadyDone, privacy: .public) already done, \(outcome.nothingNamed, privacy: .public) with nobody named, \(outcome.audioGone, privacy: .public) without audio, \(outcome.unreadable, privacy: .public) unreadable, \(outcome.changedMeanwhile, privacy: .public) changed meanwhile, \(outcome.staleCleared, privacy: .public) with stale prints dropped, \(outcome.rowsLearned, privacy: .public) rows learned")
        }
        guard gate.mayRun else { return stopping(&outcome, .paused) }

        // The recordings whose prints the store already has: made by the pipeline, or saved from the
        // dialog. One read, and the first: an unreadable store stops the run before any audio is read.
        let known: Set<UUID>
        do { known = try await store.sources() } catch { return stopping(&outcome, .storeUnreadable) }

        guard let scan = await reads.read("back-fill: list", folder: root.path, seconds: readSeconds, {
            PastRecordings.scan(root: root, limit: .max)
        }), scan.folderReadable else { return stopping(&outcome, .folderNotAnswering) }
        outcome.found = scan.recordings.count

        var looked = 0
        for recording in scan.recordings {
            // Before every recording: never beside a recording or a transcription, and a cancel is at
            // most one recording late.
            guard gate.mayRun else { return stopping(&outcome, .paused) }
            guard !Task.isCancelled else { return stopping(&outcome, .cancelled) }
            if let stop = await one(recording.transcript, root: root, known: known, store: store, embedder: embedder,
                                    gate: gate, audio: audio, reads: reads, now: now, into: &outcome) {
                return stopping(&outcome, stop)
            }
            looked += 1
            onProgress?(Progress(looked: looked, found: outcome.found, rowsLearned: outcome.rowsLearned))
        }
        return outcome
    }

    private static func stopping(_ outcome: inout Outcome, _ stop: Stop) -> Outcome {
        outcome.stop = stop
        return outcome
    }

    private struct Unchecked<Value>: @unchecked Sendable {
        let value: Value
    }

    /// One recording. Returns why the whole run must stop, or nil to go on.
    private static func one(
        _ transcript: URL, root: URL, known: Set<UUID>, store: VoiceprintStore, embedder: any SpeakerEmbedding,
        gate: any SpeakerBackfillGating, audio: any SpeakerSpanAudioReading, reads: FolderReads, now: @Sendable () -> Date, into outcome: inout Outcome
    ) async -> Stop? {
        guard let read = await reads.read("back-fill: transcript", folder: root.path, seconds: readSeconds, {
            try? Data(contentsOf: transcript)
        }) else { return .folderNotAnswering }
        guard let data = read, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["segments"] is [Any]
        else {
            outcome.unreadable += 1
            return nil
        }
        let metadata = json["metadata"] as? [String: Any] ?? [:]
        let record = metadata[recordKey] as? [String: Any] ?? [:]
        let existing = (record[refKey] as? String).flatMap(UUID.init(uuidString:))

        // A channel re-detected while its prints could not be dropped (`stale_tracks`): they go now,
        // then the mark. In that order: a mark is never cleared over prints that are still there. (A
        // re-detect that files fresh prints between this read and the drop loses them: prints lost,
        // never a voice under another row's label.) What was learned from that channel is learned
        // again when it is next re-detected with speaker memory on.
        let stale = SpeakerRecognitionRecord.staleTracks(in: metadata)
        if let existing, !stale.isEmpty {
            do {
                for track in stale.sorted() { try await store.replacePrints(of: existing, track: track, with: []) }
            } catch is CancellationError {
                return .cancelled
            } catch {
                return .storeUnreadable
            }
            switch await stamp(transcript, root: root, reads: reads, { SpeakerRecognitionRecord.clearStale(stale, in: &$0) }) {
            case .written: outcome.staleCleared += 1
            case .failed:
                outcome.unreadable += 1
                return nil
            case .notAnswering: return .folderNotAnswering
            }
        }
        // Done by an earlier run; or the store has a record of it already — a recording made with speaker
        // memory on has its prints from the pipeline (the cleaned mic), and one a Save named has the
        // user's own record. Neither is read again from its archive.
        if record[stampKey] != nil || existing.map(known.contains) == true {
            outcome.alreadyDone += 1
            return nil
        }

        // Only rows somebody named: a label the pipeline wrote is nobody yet, and is not even embedded.
        let plan = SpeakerPrintExtractor.plan(json: json)
        let named = Set(plan.rows.filter { VoiceprintStore.validName($0.label) != nil })
        guard !named.isEmpty else {
            outcome.nothingNamed += 1
            return nil
        }

        // Rows are embedded one after the other; before each, the gate and a cancel are asked again, so
        // a recording that starts is never beside more than the row in hand. Past its bound the
        // extraction is cancelled, not left reading.
        let boxed = Unchecked(value: json)
        let extraction: SpeakerPrintExtractor.Extraction
        let cancelled: Bool
        do {
            (extraction, cancelled) = try await withCancellingDeadline(seconds: extractionSeconds, label: "back-fill: extraction") {
                let extraction = await SpeakerPrintExtractor.extract(
                    json: boxed.value, mode: .on, embedder: embedder, audio: audio, rows: named,
                    shouldContinue: { !Task.isCancelled && gate.mayRun })
                return (extraction, Task.isCancelled)
            }
        } catch {
            return .folderNotAnswering
        }
        if extraction.status == .embedderUnavailable { return .embedderUnavailable }
        if extraction.status == .interrupted { return cancelled || Task.isCancelled ? .cancelled : .paused }
        // A cancel during the last row: nothing of this recording is written.
        guard !Task.isCancelled else { return .cancelled }
        let prints = extraction.candidates
        if named.contains(where: { extraction.skipped[$0] == .audioUnavailable }) {
            // Audio of a named row is gone (the storage limit, a moved file): nothing is saved from part
            // of a recording and nothing says it was done, so a run after the audio is back does all of it.
            outcome.audioGone += 1
            return nil
        }

        var learned = 0
        if !prints.isEmpty {
            // The reference first, in a write of its own: prints are never in the store under a
            // reference no transcript holds, and a run interrupted here does the recording again
            // under the same one.
            let ref: UUID
            if let existing {
                ref = existing
            } else {
                ref = UUID()
                let proposed = ref.uuidString
                switch await stamp(transcript, root: root, reads: reads, {
                    if ($0[refKey] as? String).flatMap(UUID.init(uuidString:)) == nil { $0[refKey] = proposed }
                }) {
                case .written(let held):
                    // Another reference is there now: a re-detect wrote it while this recording was
                    // read, and its rows are no longer the ones just embedded. Nothing is filed under
                    // either; the next run reads it afresh.
                    guard held == proposed else {
                        outcome.changedMeanwhile += 1
                        return nil
                    }
                case .failed:
                    outcome.unreadable += 1
                    return nil
                case .notAnswering: return .folderNotAnswering
                }
            }
            let recorded = (metadata["recorded_at"] as? String).flatMap(date(from:)) ?? now()
            let contribution = VoiceprintContribution(recorded: recorded, namings: prints.map { .init(name: $0.row.label, print: $0) })
            do {
                // Asked again under the store's lock: a Save made in the dialog while this recording
                // was embedded is the user's record of it, and is not replaced.
                guard try await store.replaceContributionIfUnrecorded(of: ref, with: contribution) != nil else {
                    outcome.alreadyDone += 1
                    return nil
                }
                learned = try await store.prints(of: ref).named.count
            } catch is CancellationError {
                return .cancelled
            } catch {
                return .storeUnreadable
            }
        }

        let at = ISO8601DateFormatter().string(from: now())
        let stampValue: [String: Any] = ["at": at, "recipe": SpeakerPrintExtractor.recipeVersion, "rows": learned]
        switch await stamp(transcript, root: root, reads: reads, { $0[stampKey] = stampValue }) {
        case .written: break
        case .failed:
            outcome.unreadable += 1
            return nil
        case .notAnswering: return .folderNotAnswering
        }
        outcome.done += 1
        outcome.rowsLearned += learned
        return nil
    }

    /// `written` carries the reference the transcript holds after the write.
    enum StampResult: Sendable { case written(ref: String?), failed, notAnswering }

    /// Changes `metadata.speaker_recognition` of the transcript as it is on disk NOW, under the
    /// transcript's lock: a rename or a re-detect made since it was read is kept.
    private static func stamp(
        _ transcript: URL, root: URL, reads: FolderReads, _ update: @escaping (inout [String: Any]) -> Void
    ) async -> StampResult {
        await stamp(transcript, folder: root.path, reads: reads, update)
    }

    /// The same, the read bounded on `folder`'s reader (a rename dialog's Save: the transcript's own folder).
    static func stamp(
        _ transcript: URL, folder: String, reads: FolderReads, _ update: @escaping (inout [String: Any]) -> Void
    ) async -> StampResult {
        let update = Unchecked(value: update)
        let result = await reads.read("speaker memory: stamp", folder: folder, seconds: readSeconds) { () -> StampResult in
            let written: StampResult? = try? TranscriptWrites.exclusive(transcript) {
                guard var json = try JSONSerialization.jsonObject(with: Data(contentsOf: transcript)) as? [String: Any] else { return .failed }
                var metadata = json["metadata"] as? [String: Any] ?? [:]
                var record = metadata[recordKey] as? [String: Any] ?? [:]
                update.value(&record)
                metadata[recordKey] = record
                json["metadata"] = metadata
                try DurableFile.replace(transcript, with: JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]))
                return .written(ref: record[refKey] as? String)
            }
            return written ?? .failed
        }
        return result ?? .notAnswering
    }

    private static func date(from raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
    }
}

/// The library index's gate is the back-fill's (spec §4.9.5: "the same signal as the library index's
/// `LibraryIndexGating`"): open only while Parley neither records nor transcribes.
extension LibraryIndexGate: SpeakerBackfillGating {
    public var mayRun: Bool { mayIndex }
}

/// Whether a rename dialog's diarizer is in use (open, re-detecting, or a Save's learning after it
/// closed). The back-fill loads a model stack of its own; beside the dialog's that is two, on an 8 GB Mac
/// (#68 review): it does not start while this is in use, and stops at its next check when one opens.
public final class SpeakerModelsInUse: @unchecked Sendable {
    public static let renameDialog = SpeakerModelsInUse()
    private let lock = NSLock()
    private var count = 0

    public init() {}
    public func begin() { lock.withLock { count += 1 } }
    public func end() { lock.withLock { count = max(0, count - 1) } }
    public var isInUse: Bool { lock.withLock { count > 0 } }
}

/// The back-fill's gate: Parley idle (the library index's gate) and no rename dialog's models in use.
public struct SpeakerBackfillGate: SpeakerBackfillGating {
    public let idle: any SpeakerBackfillGating
    public let models: SpeakerModelsInUse

    public init(idle: any SpeakerBackfillGating, models: SpeakerModelsInUse = .renameDialog) {
        self.idle = idle
        self.models = models
    }

    public var mayRun: Bool { idle.mayRun && !models.isInUse }
}
