import AVFoundation
import FluidAudio
import Foundation
import Testing
@testable import TranscriberCore

/// The real embedding model behind `SpeakerEmbedding` (#68), on synthetic speech (`say`): the vectors
/// tell two voices apart, and a print made from a stereo archive is the voice of its own channel.
/// `.serialized`: Core ML and `say` are clients of shared media daemons (see `DiarizationRegressionTests`).
@Suite(.serialized, .timeLimit(.minutes(5))) struct SpeakerEmbeddingRealModelTests {

    private static func samples(_ url: URL) throws -> [Float] { try AudioDecode.mono16kHzFloat(contentsOf: url) }

    private static func cosine(_ a: [Float], _ b: [Float]) -> Double { VoiceprintMath.cosine(a, b) ?? -1 }

    @Test func theIdentityNamesThePinnedModelAndItsFiles() async throws {
        guard try await TestModels.ensureDiarization() else { return }
        let diarizer = FluidAudioDiarizer()
        let identity = try await diarizer.embeddingIdentity()
        #expect(identity.provider == "fluidaudio-offline-diarizer")
        #expect(!identity.revision.isEmpty)
        #expect(identity.dimension == 256)
        #expect(identity.recipe == SpeakerPrintExtractor.recipeVersion)
        #expect(identity.digest.count == 64 && identity.digest.allSatisfy(\.isHexDigit))
        // The same files, the same identity: from this diarizer again, from another one, and on the
        // Neural Engine (compute units are not part of a model's identity).
        #expect(try await diarizer.embeddingIdentity() == identity)
        #expect(try await FluidAudioDiarizer(computeUnits: .neuralEngine).embeddingIdentity() == identity)
        // It is the digest of the two model folders the vectors come from.
        let folders = FluidAudioDiarizer.embeddingModelFolders()
        #expect(folders.map(\.lastPathComponent) == ["FBank.mlmodelc", "Embedding.mlmodelc"])
        #expect(try SpeakerEmbeddingModelDigest.digest(ofModelFoldersAt: folders) == identity.digest)
    }

    @Test func twoHalvesOfOneVoiceAreCloserThanTwoVoices() async throws {
        guard try await TestModels.ensureDiarization() else { return }
        let clips = try SyntheticSpeech.speakerClips(2)
        let first = try Self.samples(clips[0]), second = try Self.samples(clips[1])
        let a = Double(first.count) / 16_000, b = Double(second.count) / 16_000
        #expect(a > 8 && b > 8, "the shared clips are about 15 s each")

        let diarizer = FluidAudioDiarizer()
        let vectors = try await diarizer.embed(
            audio: first + second,
            spans: [0..<(a / 2), (a / 2)..<a, a..<(a + b / 2), (a + b / 2)..<(a + b)])

        #expect(vectors.count == 4)
        #expect(vectors.allSatisfy { $0.count == 256 && VoiceprintMath.normalised($0) != nil })
        let same = min(Self.cosine(vectors[0], vectors[1]), Self.cosine(vectors[2], vectors[3]))
        let cross = max(Self.cosine(vectors[0], vectors[2]), Self.cosine(vectors[0], vectors[3]),
                        Self.cosine(vectors[1], vectors[2]), Self.cosine(vectors[1], vectors[3]))
        #expect(same > cross + SpeakerMemoryPolicy.defaultMargin, "same voice \(same), other voice \(cross)")

        // No spans, no model call; a span outside the audio is refused, never a vector of nothing.
        #expect(try await diarizer.embed(audio: first, spans: []).isEmpty)
        await #expect(throws: (any Error).self) { _ = try await diarizer.embed(audio: first, spans: [(a + 5)..<(a + 9)]) }
    }

    /// Runs `work` while `use` holds the diarizer's gate, and says whether it finished before the gate
    /// was let go (it must not). The work is then awaited: it runs once the gate is free.
    private static func finishesWhileHeld(_ diarizer: FluidAudioDiarizer, _ use: SpeakerModelGate.Use,
                                          _ work: @escaping @Sendable () async throws -> Void) async throws -> Bool {
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set() { lock.lock(); value = true; lock.unlock() }
            var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        }
        let done = Flag()
        await diarizer.modelGate.begin(use)
        let task = Task {
            try await work()
            done.set()
        }
        // Long against the work itself (a second or two of audio: well under a second on any Mac).
        try await Task.sleep(for: .seconds(3))
        let finished = done.isSet
        await diarizer.modelGate.end(use)
        try await task.value
        #expect(done.isSet, "the work runs once the gate is free")
        return finished
    }

    /// FluidAudio's `embedSpans` must not run beside `process` / `prepare` on the same models (gotcha
    /// 107). The gate's own rules are `SpeakerModelGateTests`; this is the wiring: the diarizer's
    /// embedding waits while a pass holds the gate, and each kind of pass waits while an embedding does.
    @Test func anEmbeddingAndAPassOnOneDiarizerNeverOverlap() async throws {
        guard try await TestModels.ensureDiarization() else { return }
        let clip = try SyntheticSpeech.speakerClips(1)[0]
        let audio = try Self.samples(clip)
        let diarizer = FluidAudioDiarizer()
        // Models loaded and warm before anything is timed.
        _ = try await diarizer.embed(audio: audio, spans: [0..<4])

        #expect(try await Self.finishesWhileHeld(diarizer, .pass) {
            _ = try await diarizer.embed(audio: audio, spans: [0..<4])
        } == false, "an embedding ran while a pass held the models")
        #expect(try await Self.finishesWhileHeld(diarizer, .embedding) {
            _ = try await diarizer.embed(audio: audio, spans: [0..<4])
        } == false, "two embeddings ran at once")
        #expect(try await Self.finishesWhileHeld(diarizer, .embedding) {
            _ = try await diarizer.diarize(audio: audio, numSpeakers: nil, progress: nil)
        } == false, "a pass over samples ran while an embedding held the models")
        #expect(try await Self.finishesWhileHeld(diarizer, .embedding) {
            _ = try await diarizer.diarize(audioPath: clip, numSpeakers: nil)
        } == false, "a pass over a file ran while an embedding held the models")
        #expect(try await Self.finishesWhileHeld(diarizer, .embedding) {
            _ = try await diarizer.prepare(audio: audio, speakerCountHint: nil, progress: nil)
        } == false, "a prepare ran while an embedding held the models")
        // A clustering alone: the analysis made first, outside the gate.
        let prepared = try await diarizer.prepare(audio: audio, speakerCountHint: nil, progress: nil)
        #expect(prepared.samples == audio, "the analysis hands on the samples it was made from: a later re-detect's prints")
        #expect(try await Self.finishesWhileHeld(diarizer, .embedding) {
            _ = try await diarizer.cluster(prepared, numSpeakers: nil)
        } == false, "a clustering ran while an embedding held the models")
        // And passes do not wait for each other: the pipeline's two streams are not slowed.
        #expect(try await Self.finishesWhileHeld(diarizer, .pass) {
            _ = try await diarizer.diarize(audio: audio, numSpeakers: nil, progress: nil)
        } == true, "a pass waited for another pass")
    }

    /// Waits (briefly) for the diarizer's live model stacks to settle at `count`: a manager is let go
    /// when the last call holding it returns, which can be a moment after the call the test awaited.
    private static func liveManagers(_ diarizer: FluidAudioDiarizer, settleAt count: Int) async -> Int {
        for _ in 0..<40 where await diarizer.liveManagerCount != count { try? await Task.sleep(for: .milliseconds(50)) }
        return await diarizer.liveManagerCount
    }

    /// An embedding never makes a second model stack (an idle manager holds about 0.9 GB after a
    /// pass): none is loaded for no spans; the one it loads from cold is held where a forced count's
    /// is, so a later re-detect at a stated count releases it first and a later unforced pass takes
    /// it over; and a diarizer that has diarized loads nothing more.
    @Test func anEmbeddingNeverLeavesASecondModelStack() async throws {
        guard try await TestModels.ensureDiarization() else { return }
        let audio = try Self.samples(try SyntheticSpeech.speakerClips(1)[0])
        let own = FluidAudioDiarizer.embeddingSlot
        // The dialog's order: prints when it opens, then a re-detect at a stated count, then prints again.
        let dialog = FluidAudioDiarizer()
        #expect(try await dialog.embed(audio: audio, spans: []).isEmpty)
        #expect(await dialog.liveManagerCount == 0)
        let cold = try await dialog.embed(audio: audio, spans: [0..<4])
        #expect(cold.count == 1 && cold[0].count == 256)
        _ = try await dialog.embed(audio: audio, spans: [0..<2, 2..<4])
        #expect(await Self.liveManagers(dialog, settleAt: 1) == 1, "the second embedding loaded its own models again")
        #expect(await dialog.heldForcedCounts == [own])
        _ = try await dialog.diarize(audio: audio, numSpeakers: 2, progress: nil)
        #expect(await Self.liveManagers(dialog, settleAt: 1) == 1, "the embedding's stack is held beside the forced one")
        #expect(await dialog.heldForcedCounts == [2])
        let warm = try await dialog.embed(audio: audio, spans: [0..<4])
        #expect(warm.count == 1 && warm[0].count == 256)
        #expect(await Self.liveManagers(dialog, settleAt: 1) == 1, "the embedding loaded a second model stack")
        #expect(await dialog.heldForcedCounts == [2])

        // Prints first, then an unforced pass: the pass takes the embedding's manager over.
        let taken = FluidAudioDiarizer()
        _ = try await taken.embed(audio: audio, spans: [0..<4])
        _ = try await taken.diarize(audio: audio, numSpeakers: nil, progress: nil)
        #expect(await Self.liveManagers(taken, settleAt: 1) == 1, "the unforced pass loaded the same models again")
        #expect(await taken.heldForcedCounts.isEmpty)
        // And it is now the unforced manager, which a forced count does not evict (as before #68).
        _ = try await taken.diarize(audio: audio, numSpeakers: 2, progress: nil)
        #expect(await Self.liveManagers(taken, settleAt: 2) == 2)

        // An unforced manager a pass loaded is the pipeline's own: an embedding uses it and leaves it.
        let pipeline = FluidAudioDiarizer()
        _ = try await pipeline.diarize(audio: audio, numSpeakers: nil, progress: nil)
        _ = try await pipeline.embed(audio: audio, spans: [0..<4])
        #expect(await Self.liveManagers(pipeline, settleAt: 1) == 1)
        #expect(await pipeline.heldForcedCounts.isEmpty)
    }

    /// The manager an embedding runs on is chosen once it has the models to itself. Chosen before the
    /// wait, it can be evicted by a pass at another count meanwhile, and the embedding then keeps a
    /// second model stack alive for as long as it waits and runs.
    @Test func anEmbeddingThatWaitedRunsOnTheManagerLoadedNow() async throws {
        guard try await TestModels.ensureDiarization() else { return }
        let audio = try Self.samples(try SyntheticSpeech.speakerClips(1)[0])
        let diarizer = FluidAudioDiarizer()
        _ = try await diarizer.diarize(audio: audio, numSpeakers: 2, progress: nil)
        #expect(await Self.liveManagers(diarizer, settleAt: 1) == 1)

        // A re-detect's pass at another count in flight (held here: it began before the embedding
        // arrived; one that arrives later waits its turn behind the embedding), an embedding waiting
        // on it, and the pass then loading its manager, which evicts the one loaded before.
        await diarizer.modelGate.begin(.pass)
        let embedding = Task { try await diarizer.embed(audio: audio, spans: [0..<4]) }
        try await Task.sleep(for: .milliseconds(500))
        try await diarizer.loadManagerAsAPassDoes(forcedSpeakerCount: 3)
        #expect(await diarizer.heldForcedCounts == [3])
        #expect(await Self.liveManagers(diarizer, settleAt: 1) == 1, "the waiting embedding holds the evicted manager")
        await diarizer.modelGate.end(.pass)
        #expect(try await embedding.value.count == 1)
        #expect(await Self.liveManagers(diarizer, settleAt: 1) == 1)
    }

    /// A pass loads its manager inside the gate too: while an embedding has the models, nothing is
    /// evicted from under it and nothing is loaded beside it.
    @Test func noManagerIsLoadedOrEvictedWhileAnEmbeddingRuns() async throws {
        guard try await TestModels.ensureDiarization() else { return }
        let audio = try Self.samples(try SyntheticSpeech.speakerClips(1)[0])
        let diarizer = FluidAudioDiarizer()
        _ = try await diarizer.diarize(audio: audio, numSpeakers: 2, progress: nil)

        await diarizer.modelGate.begin(.embedding)
        let pass = Task { try await diarizer.diarize(audio: audio, numSpeakers: 3, progress: nil) }
        try await Task.sleep(for: .seconds(3))   // long against a load (about 0.1 s from the cache)
        #expect(await diarizer.heldForcedCounts == [2], "a pass changed the managers under an embedding")
        #expect(await diarizer.liveManagerCount == 1)
        await diarizer.modelGate.end(.embedding)
        _ = try await pass.value
        #expect(await diarizer.heldForcedCounts == [3])
        #expect(await Self.liveManagers(diarizer, settleAt: 1) == 1)
    }

    /// The identity is of the pinned revision's files only (no model is loaded, none is needed here):
    /// a cache that is missing, from before markers or under another revision's marker has none.
    @Test func theIdentityNeedsTheCacheOfThePinnedRevision() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("spk-identity-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        #expect(throws: FluidAudioEngineError.self) { _ = try FluidAudioDiarizer.embeddingIdentity(baseDir: base) }

        let repoDir = base.appendingPathComponent(Repo.diarizer.folderName)
        for name in ModelNames.OfflineDiarizer.requiredModels {
            let folder = repoDir.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(name.utf8).write(to: folder.appendingPathComponent("model.mil"))
        }
        let marker = repoDir.appendingPathComponent(ModelRevisionMarker.fileName)
        #expect(throws: FluidAudioEngineError.self) { _ = try FluidAudioDiarizer.embeddingIdentity(baseDir: base) }
        try Data("0000000000000000000000000000000000000000\n".utf8).write(to: marker)
        #expect(throws: FluidAudioEngineError.self) { _ = try FluidAudioDiarizer.embeddingIdentity(baseDir: base) }

        try Data((Repo.diarizer.revision + "\n").utf8).write(to: marker)
        let identity = try FluidAudioDiarizer.embeddingIdentity(baseDir: base)
        #expect(identity.revision == Repo.diarizer.revision && identity.dimension == 256)
        // The two folders that make a vector, and no other: a change in either is another model, a
        // change in the segmentation model or in the marker's spacing is not.
        let fbank = repoDir.appendingPathComponent(ModelNames.OfflineDiarizer.fbankPath)
        let embedding = repoDir.appendingPathComponent(ModelNames.OfflineDiarizer.embeddingPath)
        #expect(identity.digest == (try SpeakerEmbeddingModelDigest.digest(ofModelFoldersAt: [fbank, embedding])))
        for folder in [fbank, embedding] {
            let file = folder.appendingPathComponent("model.mil")
            let before = try Data(contentsOf: file)
            try Data("changed".utf8).write(to: file)
            #expect(try FluidAudioDiarizer.embeddingIdentity(baseDir: base).digest != identity.digest, "\(folder.lastPathComponent)")
            try before.write(to: file)
        }
        #expect(try FluidAudioDiarizer.embeddingIdentity(baseDir: base) == identity)
    }

    /// The whole path with the real model, through a real archive (AAC, L = mic, R = system): the mic
    /// row's print is the mic's voice and the remote row's the system audio's. A print read from the
    /// wrong channel, or from a mix of both, fails here.
    @Test func aPrintFromAnArchiveIsTheVoiceOfItsOwnChannel() async throws {
        guard try await TestModels.ensureDiarization() else { return }
        let clips = try SyntheticSpeech.speakerClips(2)
        let mine = try Self.samples(clips[0]), theirs = try Self.samples(clips[1])
        let a = Double(mine.count) / 16_000, b = Double(theirs.count) / 16_000
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("spk-archive-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        // The mic speaks first, the other side after it: neither line overlaps the other side's speech.
        let gap = 2.0, total = a + gap + b + 1
        func track(_ voice: [Float], at offset: Double) -> [Float] {
            var samples = [Float](repeating: 0, count: Int(total * 16_000))
            samples.replaceSubrange(Int(offset * 16_000)..<(Int(offset * 16_000) + voice.count), with: voice)
            return samples
        }
        let system = folder.appendingPathComponent("101500-standup.wav")
        let mic = folder.appendingPathComponent("101500-standup_mic.wav")
        try MonoWavWriter(url: mic, sampleRate: 16_000).write(track(mine, at: 0))
        try MonoWavWriter(url: system, sampleRate: 16_000).write(track(theirs, at: a + gap))
        let archive = try await AudioArchiver.archive(
            systemAudio: system, micAudio: mic, outputDirectory: folder, bitrateKbps: 64, preserveSourceWAV: true)

        let json: [String: Any] = [
            "segments": [
                ["speaker": "Local Speaker 1", "source": "local", "start": 0.0, "end": a, "text": "words"],
                ["speaker": "Remote Speaker 1", "source": "remote", "start": a + gap, "end": a + gap + b, "text": "words"],
            ],
            "metadata": ["diarization": true, "audio_paths": [archive.archivePath.path]],
        ]
        let diarizer = FluidAudioDiarizer()
        let result = await SpeakerPrintExtractor.extract(json: json, mode: .on, embedder: diarizer)

        #expect(result.status == .extracted)
        let local = try #require(result.candidates.first { $0.row.isLocal })
        let remote = try #require(result.candidates.first { $0.row.isRemote })
        #expect(local.vector.count == 256 && remote.vector.count == 256)
        #expect(abs(local.seconds - (a - 0.3)) < 0.1 && abs(remote.seconds - (b - 0.3)) < 0.1)
        #expect(local.model == (try await diarizer.embeddingIdentity()))

        // Each voice straight from its clean clip, never through the archive.
        let direct = try await diarizer.embed(audio: mine + theirs, spans: [0..<a, a..<(a + b)])
        let own = min(Self.cosine(local.vector, direct[0]), Self.cosine(remote.vector, direct[1]))
        let other = max(Self.cosine(local.vector, direct[1]), Self.cosine(remote.vector, direct[0]))
        #expect(own > other + SpeakerMemoryPolicy.defaultMargin, "own channel \(own), other channel \(other)")
        #expect(Self.cosine(local.vector, remote.vector) < own)
    }
}

/// The plumbing of speaker memory on real conversational audio (#68, spec §6 "In CI"), with the
/// fixture CI already fetches: AMI ES2004a's headset mix, four people.
///
/// Diarize, then print each cluster from the first half of its speech and from the second half: every
/// cluster's best match is itself, and beats the best other cluster by the matcher's margin. This pins
/// the path (diarizer lines → spans → the file → `embedSpans` → pooling), not the thresholds: those are
/// the calibration report's (docs/benchmarks/2026-12-speaker-memory-calibration.md).
///
/// Skip semantics as `DiarizationRegressionTests`: with `PARLEY_REQUIRE_AMI_FIXTURE=1` (CI) a missing
/// fixture or model is a failure; locally without the fixture the tests are disabled, visibly.
@Suite(.serialized, .timeLimit(.minutes(10))) struct SpeakerMemoryAMITests {

    private static var amiFixture: URL? {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // TranscriberTests
            .deletingLastPathComponent()   // SwiftTests
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent("fixtures/diarization/ES2004a.Mix-Headset.wav")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private static var fixtureRequired: Bool {
        ProcessInfo.processInfo.environment["PARLEY_REQUIRE_AMI_FIXTURE"] == "1"
    }

    private static var canRun: Bool { amiFixture != nil || fixtureRequired }

    /// CI must be unable to skip the test below (as `DiarizationRegressionTests.guardJobCannotSkip`).
    @Test func guardJobCannotSkip() async throws {
        guard Self.fixtureRequired else { return }
        #expect(Self.amiFixture != nil,
                "PARLEY_REQUIRE_AMI_FIXTURE=1 but the AMI fixture is missing — did scripts/fetch-diarization-fixtures.sh run?")
        #expect(try await TestModels.ensureDiarization(), "PARLEY_REQUIRE_AMI_FIXTURE=1 but diarization models are unavailable")
    }

    @Test(.enabled(if: SpeakerMemoryAMITests.canRun))
    func eachClusterMatchesItselfAcrossTheTwoHalvesOfItsSpeech() async throws {
        let fixture = try #require(Self.amiFixture, "AMI fixture missing — run scripts/fetch-diarization-fixtures.sh")
        guard try await TestModels.ensureDiarization() else { return }

        let diarizer = FluidAudioDiarizer()
        let result = try await diarizer.diarize(audioPath: fixture, numSpeakers: nil)
        let clusters = Set(result.segments.map(\.speaker)).sorted()
        #expect(clusters.count == 4, "ES2004a has four people; the diarizer found \(clusters.count)")

        // A transcript per half: each cluster's turns as lines, split where half of its speech is said.
        var halves: [[[String: Any]]] = [[], []]
        for (index, cluster) in clusters.enumerated() {
            let turns = result.segments.filter { $0.speaker == cluster }.sorted { $0.start < $1.start }
            let total = turns.reduce(0) { $0 + ($1.end - $1.start) }
            var said = 0.0
            for turn in turns {
                let half = said < total / 2 ? 0 : 1
                said += turn.end - turn.start
                halves[half].append([
                    "speaker": "Remote Speaker \(index + 1)", "source": "remote",
                    "start": turn.start, "end": turn.end, "text": "words",
                ])
            }
        }
        func prints(_ segments: [[String: Any]]) async -> [String: CandidatePrint] {
            let json: [String: Any] = ["segments": segments, "metadata": ["diarization": true, "audio_paths": [fixture.path]]]
            let extraction = await SpeakerPrintExtractor.extract(json: json, mode: .on, embedder: diarizer)
            #expect(extraction.status == .extracted)
            return Dictionary(extraction.candidates.map { ($0.row.label, $0) }, uniquingKeysWith: { first, _ in first })
        }
        let first = await prints(halves[0]), second = await prints(halves[1])
        #expect(first.count == clusters.count && second.count == clusters.count,
                "every cluster has a print from each half (\(first.count) and \(second.count) of \(clusters.count))")

        for (label, probe) in first {
            let scores = second.mapValues { VoiceprintMath.cosine(probe.vector, $0.vector) ?? -1 }
            let own = try #require(scores[label])
            let other = scores.filter { $0.key != label }.values.max() ?? -1
            #expect(own > other, "a cluster's best match is itself (own \(own), best other \(other))")
            #expect(own - other >= SpeakerMemoryPolicy.defaultMargin,
                    "…by the matcher's margin (own \(own), best other \(other))")
            // A cluster of one person, from a minute of its speech, is one voice.
            #expect(probe.consistency >= SpeakerMemoryPolicy.provisionalConsistency)
            #expect(probe.vector.count == 256)
        }
    }

    /// Extraction is not a diarization pass: it embeds the spans it chose. On the diarizer that just
    /// diarized the meeting it loads no second model stack, and takes a small part of that pass's time.
    @Test(.enabled(if: SpeakerMemoryAMITests.canRun))
    func extractionCostsAFractionOfADiarizationPass() async throws {
        let fixture = try #require(Self.amiFixture, "AMI fixture missing — run scripts/fetch-diarization-fixtures.sh")
        guard try await TestModels.ensureDiarization() else { return }
        let diarizer = FluidAudioDiarizer()
        let clock = ContinuousClock()
        var result: TranscriberCore.DiarizationResult?
        let pass = try await clock.measure { result = try await diarizer.diarize(audioPath: fixture, numSpeakers: nil) }
        let labels = Dictionary(uniqueKeysWithValues: Set((result?.segments ?? []).map(\.speaker)).sorted().enumerated().map { ($1, "Remote Speaker \($0 + 1)") })
        let segments: [[String: Any]] = (result?.segments ?? []).map {
            ["speaker": labels[$0.speaker] ?? "Remote Unknown", "source": "remote", "start": $0.start, "end": $0.end, "text": "words"]
        }
        let json: [String: Any] = ["segments": segments, "metadata": ["diarization": true, "audio_paths": [fixture.path]]]
        var extraction: SpeakerPrintExtractor.Extraction?
        let extract = await clock.measure { extraction = await SpeakerPrintExtractor.extract(json: json, mode: .on, embedder: diarizer) }
        #expect(extraction?.candidates.count == labels.count)
        #expect(extract < pass / 2, "extraction \(extract) against a diarization pass of \(pass)")
    }
}
