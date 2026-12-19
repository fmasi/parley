import AVFoundation
import Foundation
import Testing
@testable import TranscriberCore

/// An embedding diarizer that also keeps its analysis, as `FluidAudioDiarizer` does (#341).
final class ReusingEmbeddingDiarizer: SpeakerAnalysisReusing, SpeakerEmbedding, @unchecked Sendable {
    let base = EmbeddingDiarizer()
    private let lock = NSLock()
    private var _prepares = 0
    var prepares: Int { lock.withLock { _prepares } }
    let preparationIdentity = "test"

    func diarize(audioPath: URL, numSpeakers: Int?) async throws -> DiarizationResult { try await base.diarize(audioPath: audioPath, numSpeakers: numSpeakers) }
    func diarize(audio: [Float], numSpeakers: Int?, progress: (@Sendable (Int, Int) -> Void)?) async throws -> DiarizationResult {
        try await base.diarize(audio: audio, numSpeakers: numSpeakers, progress: progress)
    }
    func prepare(audio: [Float], speakerCountHint: Int?, progress: (@Sendable (Int, Int) -> Void)?) async throws -> PreparedSpeakerAnalysis {
        lock.withLock { _prepares += 1 }
        return PreparedSpeakerAnalysis(payload: "prepared", sampleCount: audio.count, embeddingCount: 1, samples: audio)
    }
    func cluster(_ prepared: PreparedSpeakerAnalysis, numSpeakers: Int?) async throws -> DiarizationResult { base.result }
    func embeddingIdentity() async throws -> VoiceprintModelIdentity { try await base.embeddingIdentity() }
    func embed(audio: [Float], spans: [Range<TimeInterval>]) async throws -> [[Float]] { try await base.embed(audio: audio, spans: spans) }
}

/// A re-detect and speaker memory (#68, owner decision 2026-12-17): the re-detected channel's prints
/// are dropped and fresh ones made from the audio the re-detect itself decoded.
@Suite(.serialized) struct SpeakerRedetectPrintsTests {
    typealias T = SpeakerPrintExtractorTests

    /// A mic-only chunk (30 s, level 1) then a system-only chunk (30 s, level 0.5), laid end to end:
    /// the mic's lines are in the first half minute, the far end's in the second.
    final class Recording {
        let dir: URL, transcript: URL
        init(ref: UUID? = nil) throws {
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("spk-redetect-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let files = [dir.appendingPathComponent("call-0_mic.wav"), dir.appendingPathComponent("call-1.wav")]
            try T.writeWav(files[0], sections: [(30, [1])])
            try T.writeWav(files[1], sections: [(30, [0.5])])
            var metadata: [String: Any] = ["audio_paths": files.map(\.path), "chunk_durations": [30.0, 30.0], "diarization": true]
            if let ref { metadata["speaker_recognition"] = ["ref": ref.uuidString] }
            var segments: [[String: Any]] = []
            for i in 0..<3 {
                segments.append(["start": Double(i) * 6, "end": Double(i) * 6 + 5, "speaker": "Local Speaker 1", "source": "local",
                                 "text": "mine \(i) alpha beta gamma delta", "confidence": 0.9])
                segments.append(["start": 30 + Double(i) * 6, "end": 35 + Double(i) * 6, "speaker": "Remote Speaker 1", "source": "remote",
                                 "text": "theirs \(i) one two three four", "confidence": 0.9])
            }
            transcript = dir.appendingPathComponent("t.json")
            try JSONSerialization.data(withJSONObject: ["metadata": metadata, "segments": segments]).write(to: transcript)
        }
        deinit { try? FileManager.default.removeItem(at: dir) }

        func json() throws -> [String: Any] {
            try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: transcript)) as? [String: Any])
        }
        func ref() throws -> UUID? {
            let record = (try json()["metadata"] as? [String: Any])?["speaker_recognition"] as? [String: Any]
            return (record?["ref"] as? String).flatMap(UUID.init(uuidString:))
        }
        func labels(_ source: String) throws -> Set<String> {
            Set((try json()["segments"] as? [[String: Any]] ?? []).filter { $0["source"] as? String == source }.compactMap { $0["speaker"] as? String })
        }
    }

    static func store() -> (store: VoiceprintStore, file: FakeVoiceprintFile, keychain: FakeKeychainStore) { SpeakerPipelinePrintsTests.store() }

    static func old(_ label: String, _ track: String) -> CandidatePrint {
        CandidatePrint(row: SpeakerRow(track: track, label: label), vector: T.direction(0.25), seconds: 40, consistency: 0.8,
                       model: VoiceprintModelIdentity(provider: "test", revision: "r1", digest: "abc", dimension: T.dimension, recipe: 1))
    }

    @discardableResult
    func redetect(
        _ recording: Recording, _ source: String, diarizer: any DiarizationProvider & SpeakerEmbedding = EmbeddingDiarizer(),
        store: VoiceprintStore?, cache: SpeakerAnalysisCache? = nil
    ) async throws -> TranscriptRediarizer.Outcome {
        try await TranscriptRediarizer.rediarize(
            transcript: recording.transcript, source: source, speakerCount: 1, diarizer: diarizer, speakerAnalysis: cache,
            echoCanceller: nil,
            speakerPrints: store.map { TranscriptRediarizer.SpeakerPrints(embedder: diarizer, store: $0) })
    }

    @Test func theChannelsOldPrintsGoAndFreshOnesAreMadeFromTheReDetectsOwnAudio() async throws {
        let ref = UUID(), recording = try Recording(ref: ref), (store, _, _) = Self.store()
        try await store.storePending([Self.old("Local Speaker 1", "local"), Self.old("Local Speaker 2", "local"), Self.old("Remote Speaker 1", "remote")], of: ref)

        let outcome = try await redetect(recording, "local", store: store)
        #expect(outcome.printsMade == 1)
        let kept = try await store.prints(of: ref).unnamed
        #expect(kept.contains(Self.old("Remote Speaker 1", "remote")), "the other channel is as it was")
        let locals = kept.filter { $0.row.isLocal }
        #expect(locals.count == 1, "the old clustering's two rows are gone")
        let local = try #require(locals.first)
        #expect(try recording.labels("local") == [local.row.label], "under the label the re-detect gave")
        #expect(VoiceprintMath.cosine(local.vector, T.direction(1))! > 0.999, "the mic's own audio")
        #expect(abs(local.seconds - 14.1) < 0.01)
        #expect(try recording.ref() == ref, "the recording keeps its reference")
    }

    /// Cancels the task it runs in while the fresh prints are made — the last work before the transcript's write.
    final class CancellingEmbedder: DiarizationProvider, SpeakerEmbedding, @unchecked Sendable {
        let base = EmbeddingDiarizer()
        func diarize(audioPath: URL, numSpeakers: Int?) async throws -> DiarizationResult { try await base.diarize(audioPath: audioPath, numSpeakers: numSpeakers) }
        func diarize(audio: [Float], numSpeakers: Int?, progress: (@Sendable (Int, Int) -> Void)?) async throws -> DiarizationResult {
            try await base.diarize(audio: audio, numSpeakers: numSpeakers, progress: progress)
        }
        func embeddingIdentity() async throws -> VoiceprintModelIdentity { try await base.embeddingIdentity() }
        func embed(audio: [Float], spans: [Range<TimeInterval>]) async throws -> [[Float]] {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await base.embed(audio: audio, spans: spans)
        }
    }

    /// A recording starting under a Re-detect cancels it as late as the last checkpoint before the write: the transcript's
    /// bytes, the backup and the stored prints are all as they were (the dialog's "stopped" notice is true).
    @Test func aCancelAtTheLastCheckpointLeavesTheTranscriptAndThePrintsAlone() async throws {
        let ref = UUID(), recording = try Recording(ref: ref), (store, _, _) = Self.store()
        try await store.storePending([Self.old("Local Speaker 1", "local")], of: ref)
        let before = try Data(contentsOf: recording.transcript)
        let printsBefore = try await store.prints(of: ref).unnamed
        let embedder = CancellingEmbedder()
        let task = Task {
            try await TranscriptRediarizer.rediarize(
                transcript: recording.transcript, source: "local", speakerCount: 1, diarizer: embedder, echoCanceller: nil,
                speakerPrints: TranscriptRediarizer.SpeakerPrints(embedder: embedder, store: store))
        }
        do {
            _ = try await task.value
            Issue.record("expected a CancellationError")
        } catch is CancellationError {
            // expected
        }
        #expect(try Data(contentsOf: recording.transcript) == before)
        #expect(!FileManager.default.fileExists(atPath: TranscriptRediarizer.backupURL(for: recording.transcript).path))
        #expect(try await store.prints(of: ref).unnamed == printsBefore)
    }

    @Test func theFarEndIsReadWhereTheTimelinePutsIt() async throws {
        let ref = UUID(), recording = try Recording(ref: ref), (store, _, _) = Self.store()
        try await redetect(recording, "remote", store: store)
        let kept = try await store.prints(of: ref).unnamed
        let print = try #require(kept.first)
        #expect(kept.count == 1 && print.row.isRemote)
        #expect(VoiceprintMath.cosine(print.vector, T.direction(0.5))! > 0.999, "the system chunk, half a minute in")
    }

    @Test func aRecordingWithoutAReferenceGetsOneAndNothingElse() async throws {
        let recording = try Recording(), (store, _, _) = Self.store()
        try await redetect(recording, "local", store: store)
        let ref = try #require(try recording.ref())
        #expect(try await store.prints(of: ref).unnamed.count == 1)
        let record = try #require((try recording.json()["metadata"] as? [String: Any])?["speaker_recognition"] as? [String: Any])
        #expect(Set(record.keys) == ["ref"], "a reference: no vector, no name")
    }

    @Test func aReDetectThatGivesNoPrintStampsNoReference() async throws {
        // The remote channel's lines here are on the mic chunk's half of the timeline for the mic only;
        // re-detecting a channel whose speaker has under ten seconds gives nothing to file.
        let recording = try Recording(), (store, file, _) = Self.store()
        var json = try recording.json()
        json["segments"] = (try #require(json["segments"] as? [[String: Any]])).filter {
            $0["source"] as? String != "local" || ($0["start"] as? Double ?? 0) < 6
        }
        try JSONSerialization.data(withJSONObject: json).write(to: recording.transcript)
        let outcome = try await redetect(recording, "local", store: store)
        #expect(outcome.printsMade == 0)
        #expect(try recording.ref() == nil)
        #expect(file.reads == 0 && file.writes == 0, "no reference: no prints to drop, the store is not opened")
    }

    @Test func aNamedPrintOfTheReDetectedChannelIsDroppedToo() async throws {
        let ref = UUID(), recording = try Recording(ref: ref), (store, _, _) = Self.store()
        let named = Self.old("Local Speaker 1", "local")
        try await store.storePending([named], of: ref)
        try await store.replaceContribution(of: ref, with: VoiceprintContribution(recorded: Date(), namings: [.init(name: "Sam", print: named)]))
        try await redetect(recording, "local", store: store)
        let prints = try await store.prints(of: ref)
        #expect(prints.named.isEmpty && prints.unnamed.count == 1)
        #expect(try await store.people().first?.prints.isEmpty == true)
    }

    @Test func withoutSpeakerMemoryAReDetectEmbedsNothingAndStampsNothing() async throws {
        let recording = try Recording(), diarizer = EmbeddingDiarizer()
        let outcome = try await redetect(recording, "local", diarizer: diarizer, store: nil)
        #expect(outcome.printsMade == nil)
        #expect(diarizer.embedder.embeds.isEmpty && diarizer.embedder.identityCalls == 0)
        #expect(try recording.ref() == nil)
        #expect(TranscriptRediarizer.SpeakerPrints.ifOn(.default, embedder: diarizer, store: Self.store().store) == nil, "off: not even the store")
        #expect(TranscriptRediarizer.SpeakerPrints.ifOn(SpeakerPipelinePrintsTests.on(), embedder: diarizer, store: Self.store().store) != nil)
    }

    @Test func makingPrintsAddsNoDiarizationPass() async throws {
        let plain = EmbeddingDiarizer(), withPrints = EmbeddingDiarizer()
        try await redetect(try Recording(), "local", diarizer: plain, store: nil)
        try await redetect(try Recording(), "local", diarizer: withPrints, store: Self.store().store)
        #expect(withPrints.passes == plain.passes)
        #expect(withPrints.embedder.embeds.count == 1, "one embedding for the one speaker")
    }

    @Test func aSecondReDetectOnTheKeptAnalysisStillMakesItsPrintsFromThatAudio() async throws {
        let ref = UUID(), recording = try Recording(ref: ref), (store, _, _) = Self.store()
        let diarizer = ReusingEmbeddingDiarizer(), cache = SpeakerAnalysisCache()
        try await redetect(recording, "local", diarizer: diarizer, store: store, cache: cache)
        try await store.replacePrints(of: ref, track: "local", with: [])
        try await redetect(recording, "local", diarizer: diarizer, store: store, cache: cache)
        #expect(diarizer.prepares == 1, "the second run decoded nothing")
        let kept = try await store.prints(of: ref).unnamed
        #expect(kept.count == 1)
        #expect(VoiceprintMath.cosine(try #require(kept.first).vector, T.direction(1))! > 0.999)
        await cache.close()
    }

    @Test func aStoreThatCannotBeWrittenDoesNotFailTheReDetect() async throws {
        let recording = try Recording(), (store, file, _) = Self.store()
        file.writeError = CocoaError(.fileWriteNoPermission)
        let outcome = try await redetect(recording, "local", store: store)
        #expect(outcome.segmentsRelabeled == 3)
        #expect(outcome.printsMade == 1, "made; not kept")
    }

    func staleTracks(_ recording: Recording) throws -> Set<String> {
        SpeakerRecognitionRecord.staleTracks(in: try #require(try recording.json()["metadata"] as? [String: Any]))
    }

    @Test func withSpeakerMemoryOffAReDetectMarksTheChannelsPrintsStaleAndOpensNoStore() async throws {
        // The recording has prints from when speaker memory was on. Off now: the store is not opened,
        // and the transcript says that channel's prints no longer belong to its rows.
        let ref = UUID(), recording = try Recording(ref: ref), (store, file, keychain) = Self.store()
        try await store.storePending([Self.old("Local Speaker 1", "local"), Self.old("Remote Speaker 1", "remote")], of: ref)
        let (reads, gets) = (file.reads, keychain.getCallCount)
        try await redetect(recording, "local", store: nil)
        #expect(try staleTracks(recording) == ["local"])
        #expect(try recording.ref() == ref)
        #expect(file.reads == reads && keychain.getCallCount == gets, "off: the store is not opened")
        let usable = try await SpeakerRecognitionRecord.usablePrints(of: try #require(try recording.json()["metadata"] as? [String: Any]), in: store)
        #expect(usable.unnamed.map(\.row.track) == ["remote"], "the old mic print is under a label the re-detect reassigned")
    }

    @Test func aRecordingWithNoPrintsGetsNoMark() async throws {
        let recording = try Recording()
        try await redetect(recording, "local", store: nil)
        #expect((try recording.json()["metadata"] as? [String: Any])?["speaker_recognition"] == nil)
    }

    @Test func whenTheOldPrintsCannotBeDroppedTheChannelIsMarkedStaleAndNothingFreshIsFiled() async throws {
        let ref = UUID(), recording = try Recording(ref: ref), (store, file, _) = Self.store()
        try await store.storePending([Self.old("Local Speaker 1", "local"), Self.old("Local Speaker 2", "local")], of: ref)
        let sealed = file.data
        file.writeError = CocoaError(.fileWriteNoPermission)
        let outcome = try await redetect(recording, "local", store: store)
        #expect(outcome.segmentsRelabeled == 3)
        #expect(try staleTracks(recording) == ["local"])
        #expect(file.data == sealed)
    }

    @Test func aStoreThatFailsOnceThenAnswersGetsNothingFreshBesideTheOldPrints() async throws {
        // The drop fails, the store answers again a moment later: the fresh prints are still not filed
        // beside the old ones — the channel is stale until its old prints are really gone.
        let ref = UUID(), recording = try Recording(ref: ref), (store, file, _) = Self.store()
        let old = [Self.old("Local Speaker 1", "local"), Self.old("Local Speaker 2", "local")]
        try await store.storePending(old, of: ref)
        file.failingWrites = 1
        let outcome = try await redetect(recording, "local", store: store)
        #expect(outcome.printsMade == 1)
        #expect(try staleTracks(recording) == ["local"])
        #expect(try await store.prints(of: ref).unnamed == old)
    }

    @Test func aReDetectThatMakesNoPrintAsksTheStoreOnce() async throws {
        let ref = UUID(), recording = try Recording(ref: ref), (store, file, _) = Self.store()
        try await store.storePending([Self.old("Local Speaker 1", "local")], of: ref)
        let diarizer = EmbeddingDiarizer()
        diarizer.embedder.embedError = CocoaError(.featureUnsupported)
        let reads = file.reads
        let outcome = try await redetect(recording, "local", diarizer: diarizer, store: store)
        #expect(outcome.printsMade == 0)
        #expect(file.reads == reads + 1, "the drop; nothing fresh to file")
        #expect(try await store.prints(of: ref).unnamed.isEmpty)
        #expect(try staleTracks(recording).isEmpty)
    }

    // MARK: What landed in the transcript while the channel was re-detected

    /// A diarizer whose first embedding (after the diarization, before the transcript is written)
    /// changes the transcript's `speaker_recognition` on disk, as the back-fill does.
    static func diarizer(changing recording: Recording, _ change: @escaping @Sendable (inout [String: Any]) -> Void) -> EmbeddingDiarizer {
        let diarizer = EmbeddingDiarizer(), transcript = recording.transcript, done = LockedBox(false)
        diarizer.embedder.rewrite = { vectors in
            guard !done.value else { return vectors }
            done.with { $0 = true }
            guard var json = (try? JSONSerialization.jsonObject(with: Data(contentsOf: transcript))) as? [String: Any],
                  var metadata = json["metadata"] as? [String: Any] else { return vectors }
            var record = metadata["speaker_recognition"] as? [String: Any] ?? [:]
            change(&record)
            metadata["speaker_recognition"] = record
            json["metadata"] = metadata
            try? JSONSerialization.data(withJSONObject: json).write(to: transcript)
            return vectors
        }
        return diarizer
    }

    func record(_ recording: Recording) throws -> [String: Any]? {
        (try recording.json()["metadata"] as? [String: Any])?["speaker_recognition"] as? [String: Any]
    }

    @Test func aBackfillStampThatLandedMeanwhileIsNotOverwritten() async throws {
        let ref = UUID(), recording = try Recording(ref: ref), (store, _, _) = Self.store()
        let diarizer = Self.diarizer(changing: recording) { $0["backfill"] = ["rows": 2, "recipe": 1] }
        try await redetect(recording, "local", diarizer: diarizer, store: store)
        let record = try #require(try record(recording))
        #expect((record["backfill"] as? [String: Any])?["rows"] as? Int == 2, "the re-detect wrote back the record it read before diarizing")
        #expect(record["ref"] as? String == ref.uuidString)
        #expect(try await store.prints(of: ref).unnamed.count == 1, "its own prints are filed as usual")
    }

    @Test func aReferenceThatLandedMeanwhileIsKeptAndTheChannelMarkedStale() async throws {
        // No reference when the re-detect read the transcript; the back-fill stamps one, and files a
        // named row's print under the old label, while the channel is diarized.
        let recording = try Recording(), (store, _, _) = Self.store(), theirs = UUID()
        try await store.storePending([Self.old("Local Speaker 1", "local")], of: theirs)
        let diarizer = Self.diarizer(changing: recording) { $0["ref"] = theirs.uuidString; $0["backfill"] = ["rows": 1] }
        let outcome = try await redetect(recording, "local", diarizer: diarizer, store: store)
        #expect(outcome.printsMade == 1)
        let record = try #require(try record(recording))
        #expect(record["ref"] as? String == theirs.uuidString, "a second reference replaced the one on disk")
        #expect(record["backfill"] != nil)
        #expect(try staleTracks(recording) == ["local"], "prints filed under the old labels were not dropped")
        #expect(try await store.prints(of: theirs).unnamed == [Self.old("Local Speaker 1", "local")], "nothing fresh beside them")
        let usable = try await SpeakerRecognitionRecord.usablePrints(of: try #require(try recording.json()["metadata"] as? [String: Any]), in: store)
        #expect(usable.unnamed.isEmpty)
    }

    @Test func aTranscriptThatCannotBeReadAtTheWriteKeepsTheRecordItWasReadWith() async throws {
        // Gone from disk when the re-detect writes (it writes it back): the reference read before is
        // kept, so the recording's prints are not orphaned.
        let ref = UUID(), recording = try Recording(ref: ref), (store, _, _) = Self.store(), transcript = recording.transcript
        let diarizer = EmbeddingDiarizer(), done = LockedBox(false)
        diarizer.embedder.rewrite = { vectors in
            if !done.value { done.with { $0 = true }; try? FileManager.default.removeItem(at: transcript) }
            return vectors
        }
        try await redetect(recording, "local", diarizer: diarizer, store: store)
        #expect(try recording.ref() == ref)
        #expect(try await store.prints(of: ref).unnamed.count == 1)
    }

    @Test func aMarkTheBackfillClearedMeanwhileStaysCleared() async throws {
        let ref = UUID(), recording = try Recording(ref: ref), (store, _, _) = Self.store()
        try await redetect(recording, "remote", store: nil)
        #expect(try staleTracks(recording) == ["remote"])
        let diarizer = Self.diarizer(changing: recording) { $0["stale_tracks"] = nil }
        try await redetect(recording, "local", diarizer: diarizer, store: store)
        #expect(try staleTracks(recording).isEmpty, "the mark the re-detect read came back")
    }

    @Test func aReDetectWithSpeakerMemoryOnClearsAnEarlierMark() async throws {
        let ref = UUID(), recording = try Recording(ref: ref), (store, _, _) = Self.store()
        try await store.storePending([Self.old("Local Speaker 1", "local"), Self.old("Remote Speaker 1", "remote")], of: ref)
        try await redetect(recording, "local", store: nil)
        try await redetect(recording, "remote", store: nil)
        #expect(try staleTracks(recording) == ["local", "remote"])
        try await redetect(recording, "local", store: store)
        #expect(try staleTracks(recording) == ["remote"], "the mic's prints are fresh; the far end's are still the old rows'")
        let kept = try await store.prints(of: ref).unnamed
        #expect(kept.filter { $0.row.isLocal }.allSatisfy { VoiceprintMath.cosine($0.vector, T.direction(1))! > 0.999 })
        #expect(kept.contains(Self.old("Remote Speaker 1", "remote")), "untouched in the store, and marked in the transcript")
    }

    @Test func theOldPrintsAreGoneBeforeTheTranscriptCarriesTheNewLabels() async throws {
        // Whatever happens after the write, there is no moment with the new labels on disk and the
        // old voices under them in the store, unmarked.
        let ref = UUID(), recording = try Recording(ref: ref), (store, file, _) = Self.store()
        try await store.storePending([Self.old("Local Speaker 1", "local")], of: ref)
        let transcript = recording.transcript, before = try Data(contentsOf: recording.transcript)
        let order = LockedBox<[String]>([])
        file.onWrite = { order.with { $0.append((try? Data(contentsOf: transcript)) == before ? "store before transcript" : "store after transcript") } }
        try await redetect(recording, "local", store: store)
        #expect(order.value.first == "store before transcript")
    }

    @Test func aReDetectThatIsRefusedLeavesThePrintsAlone() async throws {
        let ref = UUID(), recording = try Recording(ref: ref), (store, file, _) = Self.store()
        try await store.storePending([Self.old("Local Speaker 1", "local")], of: ref)
        let writes = file.writes
        await #expect(throws: (any Error).self) {
            try await TranscriptRediarizer.rediarize(
                transcript: recording.transcript, source: "local", speakerCount: 0, diarizer: EmbeddingDiarizer(), echoCanceller: nil,
                speakerPrints: .init(embedder: EmbeddingDiarizer(), store: store))
        }
        #expect(file.writes == writes)
        #expect(try await store.prints(of: ref).unnamed.count == 1)
    }
}
