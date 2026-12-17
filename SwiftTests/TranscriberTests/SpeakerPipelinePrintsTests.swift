import AVFoundation
import Foundation
import Testing
@testable import TranscriberCore

/// A diarizer that can also embed, as `FluidAudioDiarizer` can: one speaker per stream, and the fake
/// embedder's level-to-direction vectors.
final class EmbeddingDiarizer: DiarizationProvider, SpeakerEmbedding, @unchecked Sendable {
    let embedder = SpeakerPrintExtractorTests.FakeEmbedder()
    private let lock = NSLock()
    private var _passes = 0
    /// Diarization passes run (a file or samples).
    var passes: Int { lock.withLock { _passes } }
    var result = DiarizationResult(segments: [DiarizedSegment(start: 0, end: 600, speaker: "S1")], speakerDatabase: ["S1": [1, 0, 0]])
    /// Files (by the end of their name) whose pass labels the lines and hands back no speaker vectors.
    var withoutVoices: String?

    func diarize(audioPath: URL, numSpeakers: Int?) async throws -> DiarizationResult {
        lock.withLock { _passes += 1 }
        if let withoutVoices, audioPath.lastPathComponent.hasSuffix(withoutVoices) {
            return DiarizationResult(segments: result.segments, speakerDatabase: [:])
        }
        return result
    }
    func diarize(audio: [Float], numSpeakers: Int?, progress: (@Sendable (Int, Int) -> Void)?) async throws -> DiarizationResult {
        lock.withLock { _passes += 1 }
        return result
    }
    func embeddingIdentity() async throws -> VoiceprintModelIdentity { try await embedder.embeddingIdentity() }
    func embed(audio: [Float], spans: [Range<TimeInterval>]) async throws -> [[Float]] { try await embedder.embed(audio: audio, spans: spans) }
}

/// Lines per stream, different words on each side so the echo check has nothing to match.
struct TwoSidedEngine: TranscriptionEngine {
    let name = "TwoSided"
    var system: [(Double, Double)] = [(0, 6), (13, 19)]
    var mic: [(Double, Double)] = [(6.5, 12.5), (19.5, 25.5)]
    /// How many of the system's lines the mic also hears, a fifth of a second late, word for word.
    var echoed = 0
    static func remoteText(_ index: Int) -> String { "remote\(index)a remote\(index)b remote\(index)c remote\(index)d remote\(index)e remote\(index)f" }
    func transcribe(audioPath: URL, language: String?, audioSource: AudioSourceType) async throws -> [TranscriptSegment] {
        if audioSource == .system {
            return system.enumerated().map { TranscriptSegment(start: $1.0, end: $1.1, text: Self.remoteText($0), language: "en") }
        }
        let echo = system.prefix(echoed).enumerated().map {
            TranscriptSegment(start: $1.0 + 0.2, end: $1.1 + 0.2, text: Self.remoteText($0), language: "en")
        }
        let own = mic.enumerated().map { TranscriptSegment(start: $1.0, end: $1.1, text: "mine\($0)a mine\($0)b mine\($0)c mine\($0)d", language: "en") }
        return (echo + own).sorted { $0.start < $1.start }
    }
    func isReady() -> Bool { true }
    func prepare() async throws {}
}

/// Writes the cleaned copy as a file of another level than the raw mic, so a print says which was read.
struct LevelCanceller: MicEchoCancelling {
    let level: Float
    func cancelEcho(micURL: URL, systemURL: URL, outputURL: URL) throws -> MicEchoCancelRecord {
        try SpeakerPipelinePrintsTests.writeLevelWav(outputURL, seconds: 26, level: level)
        return MicEchoCancelRecord(engine: "fake", modelSHA256: String(repeating: "a", count: 64), framesReverted: 0, seconds: 26)
    }
}

/// Speaker memory in the recording pipeline (#68): prints are made per chunk from the audio the
/// diarizer read, held in memory, and kept unnamed in the store at finalize.
@MainActor
@Suite struct SpeakerPipelinePrintsTests {
    typealias T = SpeakerPrintExtractorTests

    /// 16-bit PCM of one constant level, as the capture helper writes its chunks.
    nonisolated static func writeLevelWav(_ url: URL, seconds: Double, level: Float, sampleRate: Int = 48_000) throws {
        let frames = Int(seconds * Double(sampleRate)), dataBytes = frames * 2
        func le<V: FixedWidthInteger>(_ v: V) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        var data = Data()
        data.append(Data("RIFF".utf8)); data.append(le(UInt32(36 + dataBytes))); data.append(Data("WAVE".utf8))
        data.append(Data("fmt ".utf8)); data.append(le(UInt32(16))); data.append(le(UInt16(1))); data.append(le(UInt16(1)))
        data.append(le(UInt32(sampleRate))); data.append(le(UInt32(sampleRate * 2))); data.append(le(UInt16(2))); data.append(le(UInt16(16)))
        data.append(Data("data".utf8)); data.append(le(UInt32(dataBytes)))
        // Little-endian samples, as the host's are.
        [Int16](repeating: Int16(level * 32_767), count: frames).withUnsafeBytes { data.append(contentsOf: $0) }
        try data.write(to: url)
    }

    nonisolated static func on() -> Config {
        var config = Config.default
        config.speakerMemory = .on
        return config
    }

    @MainActor final class Recording {
        let dir: URL
        init() throws {
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("spk-pipeline-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("scratch"), withIntermediateDirectories: true)
        }
        deinit { try? FileManager.default.removeItem(at: dir) }

        func chunk(_ index: Int, micLevel: Float = 1, seconds: Double = 26) throws -> ChunkRotator.FinalizedChunk {
            let system = dir.appendingPathComponent("meeting-\(index).wav"), mic = dir.appendingPathComponent("meeting-\(index)_mic.wav")
            try SpeakerPipelinePrintsTests.writeLevelWav(system, seconds: seconds, level: 0)
            try SpeakerPipelinePrintsTests.writeLevelWav(mic, seconds: seconds, level: micLevel)
            return ChunkRotator.FinalizedChunk(index: index, systemPath: system.path, micPath: mic.path,
                                               startTime: Date(timeIntervalSince1970: Double(index) * 1800))
        }

        func processor(
            _ config: Config, diarizer: any DiarizationProvider, echo: MicEchoCancelSetup = .off, engine: TwoSidedEngine = TwoSidedEngine()
        ) -> ChunkProcessor {
            ChunkProcessor(
                config: config, outputDirectory: dir,
                sessionState: SessionState(sessionId: "meeting", meetingStart: Date(timeIntervalSince1970: 0), engine: "fluidAudio",
                                           chunkDurationMinutes: 30, chunks: []),
                transcriber: engine, diarizer: diarizer, scratchDirectory: dir.appendingPathComponent("scratch"),
                micEchoCancel: echo)
        }
    }

    nonisolated static func store() -> (store: VoiceprintStore, file: FakeVoiceprintFile, keychain: FakeKeychainStore) {
        let file = FakeVoiceprintFile(), keychain = FakeKeychainStore()
        return (VoiceprintStore(file: file, keychain: keychain, keyService: "test.voiceprints"), file, keychain)
    }

    nonisolated static func metadata(_ transcript: URL) throws -> [String: Any] {
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: transcript)) as? [String: Any])
        return try #require(json["metadata"] as? [String: Any])
    }

    // MARK: The chunk

    @Test func aChunksSpeakersAreEmbeddedFromTheFilesTheDiarizerRead() async throws {
        let recording = try Recording(), diarizer = EmbeddingDiarizer()
        let processor = recording.processor(Self.on(), diarizer: diarizer)
        await processor.processLastChunk(try recording.chunk(0))

        let prints = try #require(processor.speakerPrints)
        #expect(prints.chunkCount == 1)
        let candidates = prints.candidates(mapping: [:])
        let remote = try #require(candidates.first { $0.row == T.remote1 }), local = try #require(candidates.first { $0.row == T.local1 })
        #expect(abs(remote.seconds - 11.4) < 0.01 && abs(local.seconds - 11.4) < 0.01, "two lines of six seconds, trimmed")
        #expect(VoiceprintMath.cosine(remote.vector, T.direction(0))! > 0.999, "the system file")
        #expect(VoiceprintMath.cosine(local.vector, T.direction(1))! > 0.999, "the mic file")
        #expect(diarizer.embedder.embeds.count == 2, "one embedding per speaker")
        #expect(diarizer.passes == 2, "and no diarization pass beyond the pipeline's own two")
    }

    @Test func withEchoCancellationOnTheMicPrintIsMadeFromTheCleanedCopy() async throws {
        let recording = try Recording(), diarizer = EmbeddingDiarizer()
        let processor = recording.processor(Self.on(), diarizer: diarizer, echo: .on(LevelCanceller(level: 0.5)))
        await processor.processLastChunk(try recording.chunk(0, micLevel: 1))
        let local = try #require(processor.speakerPrints?.candidates(mapping: [:]).first { $0.row == T.local1 })
        #expect(VoiceprintMath.cosine(local.vector, T.direction(0.5))! > 0.999, "the cleaned copy's level, not the raw mic's")
        #expect(VoiceprintMath.cosine(local.vector, T.direction(1))! < 0.9)
    }

    @Test func aMicClusterJudgedTheOtherSidesVoiceGivesNoPrint() async throws {
        // The mic hears four of the far end's lines (40 s of its 56 s) and has two lines of its own that
        // nothing flags: the cluster is the other side's voice, and its unflagged lines are not this side's print.
        var engine = TwoSidedEngine()
        engine.system = [(0, 10), (12, 22), (24, 34), (36, 46)]
        engine.mic = [(50, 58), (60, 68)]
        engine.echoed = 4
        let recording = try Recording(), diarizer = EmbeddingDiarizer()
        let processor = recording.processor(Self.on(), diarizer: diarizer, engine: engine)
        await processor.processLastChunk(try recording.chunk(0, seconds: 70))

        let chunk = try #require(await processor.getSessionState().chunks.first)
        #expect(chunk.echoClusters.map(\.verdict) == [.echo], "the fixture: one mic cluster, judged echo")
        #expect(chunk.segments.contains { $0.source == "local" && !$0.echo && !$0.filtered }, "with lines of its own left unflagged")
        let rows = processor.speakerPrints?.candidates(mapping: [:]).map(\.row) ?? []
        #expect(rows == [T.remote1])
    }

    @Test func aStreamWhoseVoicesCannotBeMatchedAcrossChunksGivesNoPrint() async throws {
        // A pass that labels the lines and returns no speaker vectors: the chunk is not matched to
        // the recording's speakers, so its "Speaker 1" may be anybody's — not a voice to pool.
        for (suffix, kept) in [("_mic.wav", T.remote1), ("meeting-0.wav", T.local1)] {
            let recording = try Recording(), diarizer = EmbeddingDiarizer()
            diarizer.withoutVoices = suffix
            let processor = recording.processor(Self.on(), diarizer: diarizer)
            await processor.processLastChunk(try recording.chunk(0))
            let chunk = try #require(await processor.getSessionState().chunks.first)
            #expect(Set(chunk.segments.map(\.speaker)) == ["Remote Speaker 1", "Local Speaker 1"], "the fixture: both sides labelled")
            #expect(processor.speakerPrints?.candidates(mapping: [:]).map(\.row) == [kept])
        }
    }

    @Test func aRecordingOfTheSystemAudioAloneKeepsItsSpeakersPrint() async throws {
        let recording = try Recording(), diarizer = EmbeddingDiarizer()
        let processor = recording.processor(Self.on(), diarizer: diarizer)
        var chunk = try recording.chunk(0)
        try FileManager.default.removeItem(atPath: chunk.micPath)
        chunk = ChunkRotator.FinalizedChunk(index: 0, systemPath: chunk.systemPath, micPath: chunk.micPath, startTime: chunk.startTime)
        await processor.processLastChunk(chunk)

        let (store, _, _) = Self.store()
        let runner = TranscriptionRunner()
        runner.speakerPrintStoreForTesting = store
        let result = try await runner.finalize(sessionState: await processor.getSessionState(), outputDirectory: recording.dir,
                                               config: Self.on(), speakerPrints: processor.speakerPrints)
        let record = try #require(try Self.metadata(result.jsonPath)["speaker_recognition"] as? [String: Any])
        let ref = try #require((record["ref"] as? String).flatMap(UUID.init(uuidString:)))
        let kept = try await store.prints(of: ref).unnamed
        #expect(kept.map(\.row) == [SpeakerRow(track: "remote", label: "Speaker 1")])
        #expect(abs((kept.first?.seconds ?? 0) - 11.4) < 0.01)
    }

    @Test func withSpeakerMemoryOffNothingIsEmbedded() async throws {
        let recording = try Recording(), diarizer = EmbeddingDiarizer()
        let processor = recording.processor(.default, diarizer: diarizer)
        await processor.processLastChunk(try recording.chunk(0))
        #expect(processor.speakerPrints == nil)
        #expect(diarizer.embedder.embeds.isEmpty && diarizer.embedder.identityCalls == 0)
    }

    @Test func aDiarizerThatCannotEmbedGivesNoPrints() async throws {
        let recording = try Recording()
        let processor = recording.processor(Self.on(), diarizer: FakeDiarizer())
        await processor.processLastChunk(try recording.chunk(0))
        #expect(processor.speakerPrints == nil)
        #expect(await processor.getSessionState().chunks.count == 1, "the chunk is processed as ever")
    }

    @Test func aPrintIsNeverInTheSessionFile() async throws {
        let recording = try Recording(), diarizer = EmbeddingDiarizer()
        let processor = recording.processor(Self.on(), diarizer: diarizer, echo: .on(LevelCanceller(level: 0.5)))
        await processor.processLastChunk(try recording.chunk(0))
        #expect(processor.speakerPrints?.chunkCount == 1)
        let session = try String(contentsOf: recording.dir.appendingPathComponent("session.json"), encoding: .utf8)
        // direction(0.5) is (0.7071…, 0.7071…): the cleaned mic's print.
        #expect(!session.contains("0.707"))
        let state = try JSONSerialization.jsonObject(with: Data(session.utf8)) as? [String: Any]
        let chunk = try #require((state?["chunks"] as? [[String: Any]])?.first)
        #expect(!chunk.keys.contains { $0.contains("print") || $0.contains("voice") })
    }

    // MARK: Finalize

    @Test func finalizeKeepsTheRecordingsPrintsUnnamedAndStampsOnlyAReference() async throws {
        let recording = try Recording(), diarizer = EmbeddingDiarizer()
        let processor = recording.processor(Self.on(), diarizer: diarizer)
        await processor.processLastChunk(try recording.chunk(0))
        await processor.processLastChunk(try recording.chunk(1))
        let (store, file, _) = Self.store()
        let runner = TranscriptionRunner()
        runner.speakerPrintStoreForTesting = store
        let result = try await runner.finalize(sessionState: await processor.getSessionState(), outputDirectory: recording.dir,
                                               config: Self.on(), speakerPrints: processor.speakerPrints)

        let record = try #require(try Self.metadata(result.jsonPath)["speaker_recognition"] as? [String: Any])
        #expect(Set(record.keys) == ["ref"])
        let ref = try #require((record["ref"] as? String).flatMap(UUID.init(uuidString:)))
        let kept = try await store.prints(of: ref)
        #expect(Set(kept.unnamed.map(\.row)) == [T.remote1, T.local1])
        #expect(kept.unnamed.allSatisfy { abs($0.seconds - 22.8) < 0.01 }, "both chunks of each speaker")
        #expect(kept.named.isEmpty)
        #expect(try await store.people().isEmpty)
        // Nothing of a print in the transcript or beside it.
        let transcript = try String(contentsOf: result.jsonPath, encoding: .utf8)
        #expect(!transcript.contains("vector") && !transcript.contains("consistency"))
        #expect(file.writes == 1)
    }

    @Test func withSpeakerMemoryOffFinalizeOpensNoStoreAndStampsNothing() async throws {
        let recording = try Recording(), diarizer = EmbeddingDiarizer()
        let processor = recording.processor(.default, diarizer: diarizer)
        await processor.processLastChunk(try recording.chunk(0))
        let (store, file, keychain) = Self.store()
        let runner = TranscriptionRunner()
        runner.speakerPrintStoreForTesting = store
        // Even handed this recording's prints (a setting turned off mid-recording): off means nothing is kept.
        let stray = SpeakerChunkPrints(session: SpeakerChunkPrints.key(sessionId: "meeting", in: recording.dir))
        stray.add(SpeakerChunkPoolingTests.chunk([T.remote1: SpeakerChunkPoolingTests.spans(3, seconds: 5, level: 0)]), chunk: 0)
        let result = try await runner.finalize(sessionState: await processor.getSessionState(), outputDirectory: recording.dir,
                                               config: .default, speakerPrints: stray)
        #expect(try Self.metadata(result.jsonPath)["speaker_recognition"] == nil)
        #expect(file.writes == 0 && keychain.getCallCount == 0 && keychain.setCallCount == 0)
    }

    @Test func aRecordingWithNoPrintStampsNothingAndOpensNoStore() async throws {
        let recording = try Recording()
        let processor = recording.processor(Self.on(), diarizer: FakeDiarizer())
        await processor.processLastChunk(try recording.chunk(0))
        let (store, file, keychain) = Self.store()
        let runner = TranscriptionRunner()
        runner.speakerPrintStoreForTesting = store
        let result = try await runner.finalize(sessionState: await processor.getSessionState(), outputDirectory: recording.dir, config: Self.on())
        #expect(try Self.metadata(result.jsonPath)["speaker_recognition"] == nil)
        #expect(file.writes == 0 && keychain.getCallCount == 0)
    }

    @Test func aRecordingWhoseSpeakersSaidTooLittleStampsNothing() async throws {
        // The collector is there and holds spans; nobody has ten seconds. No print, so no reference.
        var engine = TwoSidedEngine()
        engine.system = [(0, 4)]
        engine.mic = [(5, 9)]
        let recording = try Recording(), diarizer = EmbeddingDiarizer()
        let processor = recording.processor(Self.on(), diarizer: diarizer, engine: engine)
        await processor.processLastChunk(try recording.chunk(0))
        #expect(processor.speakerPrints?.chunkCount == 1)
        let (store, file, _) = Self.store()
        let runner = TranscriptionRunner()
        runner.speakerPrintStoreForTesting = store
        let result = try await runner.finalize(sessionState: await processor.getSessionState(), outputDirectory: recording.dir,
                                               config: Self.on(), speakerPrints: processor.speakerPrints)
        #expect(try Self.metadata(result.jsonPath)["speaker_recognition"] == nil)
        #expect(file.reads == 0 && file.writes == 0)
    }

    @Test func aChunksSpeakerIsPooledUnderTheNameTheTranscriptGivesIt() async throws {
        // The second chunk's "Speaker 1" is another voice: the transcript calls it Speaker 2, and so
        // does its print. Pooled by the chunk's own label it would be mixed into Speaker 1's.
        let recording = try Recording(), diarizer = EmbeddingDiarizer()
        let processor = recording.processor(Self.on(), diarizer: diarizer)
        await processor.processLastChunk(try recording.chunk(0, micLevel: 1))
        diarizer.result = DiarizationResult(segments: diarizer.result.segments, speakerDatabase: ["S1": [0, 1, 0]])
        await processor.processLastChunk(try recording.chunk(1, micLevel: 0.5))

        let (store, _, _) = Self.store()
        let runner = TranscriptionRunner()
        runner.speakerPrintStoreForTesting = store
        let result = try await runner.finalize(sessionState: await processor.getSessionState(), outputDirectory: recording.dir,
                                               config: Self.on(), speakerPrints: processor.speakerPrints)
        let record = try #require(try Self.metadata(result.jsonPath)["speaker_recognition"] as? [String: Any])
        let ref = try #require((record["ref"] as? String).flatMap(UUID.init(uuidString:)))
        let kept = try await store.prints(of: ref).unnamed
        let local2 = SpeakerRow(track: "local", label: "Local Speaker 2")
        #expect(Set(kept.map(\.row)) == [T.remote1, T.remote2, T.local1, local2])
        #expect(kept.allSatisfy { abs($0.seconds - 11.4) < 0.01 }, "one chunk each")
        let first = try #require(kept.first { $0.row == T.local1 }), second = try #require(kept.first { $0.row == local2 })
        #expect(VoiceprintMath.cosine(first.vector, T.direction(1))! > 0.999)
        #expect(VoiceprintMath.cosine(second.vector, T.direction(0.5))! > 0.999)
    }

    @Test func aLineWithNoSourceIsTheSystemSidesRow() async throws {
        // A session whose lines carry no source (one stream, one namespace): the print of the one
        // file's speaker is that row's.
        let recording = try Recording()
        let chunk = ProcessedChunk(
            index: 0, startTime: Date(timeIntervalSince1970: 0), audioPath: "meeting-0.m4a",
            segments: [.init(start: 0, end: 20, text: "words", speaker: "Speaker 1", source: "", qualityScore: 1)],
            speakerDatabase: ["Speaker 1": [1, 0, 0]], localSpeakerDatabase: [:], echoSegmentsFlagged: 0, isDualStream: false)
        let state = SessionState(sessionId: "meeting", meetingStart: Date(timeIntervalSince1970: 0), engine: "fluidAudio",
                                 chunkDurationMinutes: 30, chunks: [chunk])
        let prints = SpeakerChunkPrints(session: SpeakerChunkPrints.key(sessionId: "meeting", in: recording.dir))
        let row = SpeakerRow(track: "remote", label: "Speaker 1")
        prints.add(SpeakerChunkPoolingTests.chunk([row: SpeakerChunkPoolingTests.spans(3, seconds: 5, level: 0)]), chunk: 0)
        let (store, _, _) = Self.store()
        let runner = TranscriptionRunner()
        runner.speakerPrintStoreForTesting = store
        let result = try await runner.finalize(sessionState: state, outputDirectory: recording.dir, config: Self.on(), speakerPrints: prints)
        let record = try #require(try Self.metadata(result.jsonPath)["speaker_recognition"] as? [String: Any])
        let ref = try #require((record["ref"] as? String).flatMap(UUID.init(uuidString:)))
        #expect(try await store.prints(of: ref).unnamed.map(\.row) == [row])
    }

    @Test func aChunkTheSessionDoesNotHoldAndARowTheTranscriptDoesNotHaveGiveNothing() async throws {
        let recording = try Recording(), diarizer = EmbeddingDiarizer()
        let processor = recording.processor(Self.on(), diarizer: diarizer)
        await processor.processLastChunk(try recording.chunk(0))
        let state = await processor.getSessionState()   // holds chunk 0 only
        // This recording's collector, holding more than its transcript can carry: a row no line has
        // ("Remote Speaker 2"), and a chunk that was processed and never made it into the session.
        let prints = SpeakerChunkPrints(session: SpeakerChunkPrints.key(sessionId: state.sessionId, in: recording.dir))
        let P = SpeakerChunkPoolingTests.self
        prints.add(P.chunk([T.remote1: P.spans(3, seconds: 5, level: 0), T.remote2: P.spans(4, seconds: 5, level: 0)]), chunk: 0)
        prints.add(P.chunk([T.local1: P.spans(3, seconds: 5, level: 1)]), chunk: 1)

        let (store, _, _) = Self.store()
        let runner = TranscriptionRunner()
        runner.speakerPrintStoreForTesting = store
        let result = try await runner.finalize(sessionState: state, outputDirectory: recording.dir, config: Self.on(), speakerPrints: prints)
        let record = try #require(try Self.metadata(result.jsonPath)["speaker_recognition"] as? [String: Any])
        let ref = try #require((record["ref"] as? String).flatMap(UUID.init(uuidString:)))
        #expect(try await store.prints(of: ref).unnamed.map(\.row) == [T.remote1])
    }

    @Test func aRecoveredSessionKeepsThePrintsOfTheChunksItProcessed() async throws {
        let recording = try Recording()
        try RecoveryFixtures.writeSessionJSON(dir: recording.dir, sessionId: "m", meetingStart: Date(timeIntervalSince1970: 0), chunkIndices: [0])
        try Self.writeLevelWav(recording.dir.appendingPathComponent("m-1.wav"), seconds: 26, level: 0)
        try Self.writeLevelWav(recording.dir.appendingPathComponent("m-1_mic.wav"), seconds: 26, level: 1)
        let (store, _, _) = Self.store()
        let runner = TranscriptionRunner()
        runner.speakerPrintStoreForTesting = store
        let result = try #require(try await ChunkedSessionRecovery.recover(
            outputDirectory: recording.dir, sessionId: "m", config: Self.on(),
            transcriber: TwoSidedEngine(), diarizer: EmbeddingDiarizer(), runner: runner))
        let record = try #require(try Self.metadata(result.jsonPath)["speaker_recognition"] as? [String: Any])
        let ref = try #require((record["ref"] as? String).flatMap(UUID.init(uuidString:)))
        #expect(try await store.prints(of: ref).unnamed.contains { $0.row.isLocal && abs($0.seconds - 11.4) < 0.01 })
    }

    @Test func aStoreThatCannotBeWrittenNeverFailsTheTranscript() async throws {
        let recording = try Recording(), diarizer = EmbeddingDiarizer()
        let processor = recording.processor(Self.on(), diarizer: diarizer)
        await processor.processLastChunk(try recording.chunk(0))
        let (store, file, _) = Self.store()
        file.writeError = CocoaError(.fileWriteNoPermission)
        let runner = TranscriptionRunner()
        runner.speakerPrintStoreForTesting = store
        let result = try await runner.finalize(sessionState: await processor.getSessionState(), outputDirectory: recording.dir,
                                               config: Self.on(), speakerPrints: processor.speakerPrints)
        // The record first: the transcript is written whatever becomes of the prints. Its reference then
        // points at nothing, which reads as "no prints".
        #expect(FileManager.default.fileExists(atPath: result.jsonPath.path))
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: result.jsonPath)) as? [String: Any]
        let segments = json?["segments"] as? [Any]
        #expect(segments?.isEmpty == false)
    }

    @Test func anotherRecordingsChunkPrintsAreNotKeptUnderThisOne() async throws {
        let recording = try Recording(), diarizer = EmbeddingDiarizer()
        let processor = recording.processor(Self.on(), diarizer: diarizer)
        await processor.processLastChunk(try recording.chunk(0))
        let state = await processor.getSessionState()
        // The same chunk index, the same label, another recording's processor.
        let foreign = SpeakerChunkPrints(session: SpeakerChunkPrints.key(sessionId: "another", in: recording.dir))
        foreign.add(SpeakerChunkPoolingTests.chunk([T.remote1: SpeakerChunkPoolingTests.spans(3, seconds: 5, level: 1)]), chunk: 0)
        let (store, file, _) = Self.store()
        let runner = TranscriptionRunner()
        runner.speakerPrintStoreForTesting = store
        let result = try await runner.finalize(sessionState: state, outputDirectory: recording.dir, config: Self.on(), speakerPrints: foreign)
        #expect(try Self.metadata(result.jsonPath)["speaker_recognition"] == nil)
        #expect(file.writes == 0, "its own prints are kept by the test above; another recording's never")
    }
}
