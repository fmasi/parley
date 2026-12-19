import Foundation
import Testing
@testable import TranscriberCore

/// Speech models at rest: when Parley no longer needs them they are let go (an idle diarizer manager holds about
/// 0.9 GB on the GPU, the Parakeet model about 0.43 GB on the Neural Engine), and a release never takes the models out
/// from under a pass in flight.
@Suite struct ModelResidencyTests {

    // MARK: - The rule (pure)

    @Test func aReleaseWithNoPassInFlightHappensNow() {
        var residency = ModelResidency()
        let r1 = residency.requestRelease(.pipelineIdle)
        #expect(r1)
        #expect(residency.pendingRelease == nil)
    }

    @Test func aReleaseDuringAPassWaitsForItsEnd() {
        var residency = ModelResidency()
        residency.began()
        let r2 = residency.requestRelease(.memoryPressure)
        #expect(!r2, "never under a pass")
        #expect(residency.pendingRelease == .memoryPressure)
        let r3 = residency.ended()
        #expect(r3 == .memoryPressure, "the pass ended: release now")
        #expect(residency.pendingRelease == nil)
        let r4 = residency.ended()
        #expect(r4 == nil, "said once")
    }

    @Test func aReleaseWaitsForEveryPassInFlightIncludingOnesThatBeganMeanwhile() {
        var residency = ModelResidency()
        residency.began()
        let r5 = residency.requestRelease(.pipelineIdle)
        #expect(!r5)
        residency.began()  // the mic stream's pass, begun after the request
        let r6 = residency.ended()
        #expect(r6 == nil, "one pass still holds the models")
        let r7 = residency.ended()
        #expect(r7 == .pipelineIdle)
    }

    @Test func theFirstReasonAskedForIsTheOneReported() {
        var residency = ModelResidency()
        residency.began()
        _ = residency.requestRelease(.pipelineIdle)
        _ = residency.requestRelease(.memoryPressure)
        let r8 = residency.ended()
        #expect(r8 == .pipelineIdle)
    }

    @Test func aPassThatEndsWithNoReleaseWaitingReleasesNothing() {
        var residency = ModelResidency()
        residency.began()
        let r9 = residency.ended()
        #expect(r9 == nil)
        // An end without a begin is not counted below zero: the next release still happens at once.
        let r10 = residency.ended()
        #expect(r10 == nil)
        #expect(residency.passes == 0)
        let r11 = residency.requestRelease(.pipelineIdle)
        #expect(r11)
    }

    // MARK: - Every holder alive

    private final class Holder: ModelReleasing, @unchecked Sendable {
        private let lock = NSLock()
        private var reasons: [ModelReleaseReason] = []
        var released: [ModelReleaseReason] { lock.withLock { reasons } }
        func releaseModels(_ reason: ModelReleaseReason) async { lock.withLock { reasons.append(reason) } }
    }

    @Test func memoryPressureReleasesEveryHolderAlive() async {
        let first = Holder(), second = Holder()
        ResidentModels.register(first)
        ResidentModels.register(second)
        await ResidentModels.releaseAll(.memoryPressure)
        #expect(first.released == [.memoryPressure])
        #expect(second.released == [.memoryPressure])
    }

    @Test func aHolderThatIsGoneIsNotKept() {
        var gone: Holder? = Holder()
        weak var weakGone = gone
        ResidentModels.register(gone!)
        gone = nil
        #expect(weakGone == nil, "the list holds its holders weakly")
        #expect(!ResidentModels.holders.contains { $0 === weakGone })
    }

    @Test func theRealHoldersRegisterThemselves() {
        let engine = FluidAudioEngine(), diarizer = FluidAudioDiarizer(), vad = VadSpeechMap()
        let holders = ResidentModels.holders
        #expect(holders.contains { $0 === engine })
        #expect(holders.contains { $0 === diarizer })
        #expect(holders.contains { $0 === vad })
    }
}

/// Counts the releases it is asked for. One class for both seams, so a test sees both from one place.
final class ReleaseCountingModels: TranscriptionEngine, DiarizationProvider, @unchecked Sendable {
    let name = "Counting"
    private let lock = NSLock()
    private var reasons: [ModelReleaseReason] = []
    /// Every release asked for, as the engine or as the diarizer (one object plays both).
    var releases: [ModelReleaseReason] { lock.withLock { reasons } }
    let gates: Gates?
    let fails: Bool
    init(gates: Gates? = nil, fails: Bool = false) { self.gates = gates; self.fails = fails }

    struct Boom: Error {}
    func transcribe(audioPath: URL, language: String?, audioSource: AudioSourceType) async throws -> [TranscriptSegment] {
        if fails { throw Boom() }
        if let gates { await gates.pass(audioPath.deletingPathExtension().lastPathComponent) }
        return [TranscriptSegment(start: 0, end: 1, text: "hi", language: "en")]
    }
    func isReady() -> Bool { true }
    func prepare() async throws {}
    func diarize(audioPath: URL, numSpeakers: Int?) async throws -> DiarizationResult {
        DiarizationResult(segments: [DiarizedSegment(start: 0, end: 1, speaker: "S1")], speakerDatabase: ["S1": [1, 0, 0]])
    }
    func diarize(audio: [Float], numSpeakers: Int?, progress: (@Sendable (Int, Int) -> Void)?) async throws -> DiarizationResult {
        try await diarize(audioPath: URL(fileURLWithPath: "/dev/null"), numSpeakers: numSpeakers)
    }

    // Both protocols ask for the same method: one implementation serves both.
    func releaseModels(_ reason: ModelReleaseReason) async { lock.withLock { reasons.append(reason) } }
}

/// When the pipeline lets the models go.
@MainActor @Suite struct PipelineModelReleaseTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("PipelineModelRelease-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func processor(dir: URL, models: ReleaseCountingModels) -> ChunkProcessor {
        ChunkProcessor(config: .default, outputDirectory: dir,
                       sessionState: SessionState(sessionId: "meeting", meetingStart: Date(timeIntervalSince1970: 0), engine: "fluidAudio",
                                                  chunkDurationMinutes: 10, chunks: []),
                       transcriber: models, diarizer: models)
    }

    private func chunk(_ index: Int, in dir: URL) throws -> ChunkRotator.FinalizedChunk {
        let sys = dir.appendingPathComponent("meeting-\(index).wav")
        try RecoveryFixtures.writeFakeWav(at: sys, seconds: 1)
        return ChunkRotator.FinalizedChunk(index: index, systemPath: sys.path,
                                           micPath: dir.appendingPathComponent("meeting-\(index)_mic.wav").path,
                                           startTime: Date(timeIntervalSince1970: Double(index) * 600))
    }

    /// The last chunk in flight ended: the engine's and the diarizer's models go, once each.
    @Test func theModelsGoWhenTheLastChunkInFlightEnds() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let models = ReleaseCountingModels()
        let processor = processor(dir: dir, models: models)
        await processor.processLastChunk(try chunk(0, in: dir))
        #expect(models.releases == [.pipelineIdle, .pipelineIdle], "the engine and the diarizer, asked once each")
        #expect(processor.unfinishedCount == 0)
    }

    /// Two chunks in flight (a Stop just after a rotation): nothing goes until both have ended.
    @Test func nothingGoesWhileAnotherChunkIsStillInFlight() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let gates = Gates()
        let models = ReleaseCountingModels(gates: gates)
        let processor = processor(dir: dir, models: models)
        let first = try chunk(0, in: dir), second = try chunk(1, in: dir)
        processor.processChunk(first)
        processor.processChunk(second)
        await gates.arrival("meeting-0")
        await gates.arrival("meeting-1")
        await gates.open("meeting-0")
        for _ in 0..<200 where processor.unfinishedCount > 1 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(processor.unfinishedCount == 1)
        #expect(models.releases.isEmpty, "chunk 1 still holds the models")
        await gates.open("meeting-1")
        await processor.awaitAllProcessed()
        #expect(models.releases == [.pipelineIdle, .pipelineIdle])
    }

    /// A run (the CLI, an import, a legacy recovery) lets its models go when it ends, whether it wrote a transcript or not.
    @Test func aRunLetsItsModelsGoWhenItEnds() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let sys = dir.appendingPathComponent("m.wav")
        try RecoveryFixtures.writeFakeWav(at: sys, seconds: 1)
        let models = ReleaseCountingModels()
        let runner = TranscriptionRunner()
        runner.engineFactoryForTesting = { _ in (models, models) }
        _ = try await runner.run(systemAudio: sys, micAudio: nil, outputDirectory: dir, config: .default, keepInputs: true)
        #expect(models.releases == [.pipelineIdle, .pipelineIdle])

        let failing = ReleaseCountingModels(fails: true)
        runner.engineFactoryForTesting = { _ in (failing, failing) }
        _ = try? await runner.run(systemAudio: sys, micAudio: nil, outputDirectory: dir, config: .default, keepInputs: true)
        #expect(failing.releases == [.pipelineIdle, .pipelineIdle], "a run that failed lets them go too")
    }
}

/// The real holders, on the real models (downloaded on CI; a local run without them skips).
@Suite(.serialized, .timeLimit(.minutes(5))) struct RealModelReleaseTests {

    private static func liveManagers(_ diarizer: FluidAudioDiarizer, settleAt count: Int) async -> Int {
        for _ in 0..<40 where await diarizer.liveManagerCount != count { try? await Task.sleep(for: .milliseconds(50)) }
        return await diarizer.liveManagerCount
    }

    /// After a release no model stack is alive — the unforced one included, which used to be kept for the process's
    /// life — and the next pass reloads from the local cache.
    @Test func aReleasedDiarizerHoldsNoModelStackAndReloads() async throws {
        guard try await TestModels.ensureDiarization() else { return }
        let audio = try AudioDecode.mono16kHzFloat(contentsOf: try SyntheticSpeech.speakerClips(1)[0])
        let diarizer = FluidAudioDiarizer()
        _ = try await diarizer.diarize(audio: audio, numSpeakers: nil, progress: nil)
        _ = try await diarizer.diarize(audio: audio, numSpeakers: 2, progress: nil)
        #expect(await Self.liveManagers(diarizer, settleAt: 2) == 2, "the unforced manager and one forced count")

        // Through the protocol, as the pipeline asks.
        let provider: any DiarizationProvider = diarizer
        await provider.releaseModels(.pipelineIdle)
        #expect(await Self.liveManagers(diarizer, settleAt: 0) == 0)
        #expect(await diarizer.heldForcedCounts.isEmpty)

        let again = try await diarizer.diarize(audio: audio, numSpeakers: nil, progress: nil)
        #expect(!again.segments.isEmpty, "reloaded from the cache")
        #expect(await Self.liveManagers(diarizer, settleAt: 1) == 1)

        // On the type itself, as the rename dialog asks: a sync method there would lose to the protocol's async no-op
        // default (gotcha 116).
        await diarizer.releaseModels(.dialogClosed)
        #expect(await Self.liveManagers(diarizer, settleAt: 0) == 0)
    }

    /// A release asked for while a pass is in flight waits for it: the pass keeps the model stack it found (no second
    /// one is loaded), and the stack goes when the pass ends.
    @Test func aReleaseDuringAPassWaitsForItToEnd() async throws {
        guard try await TestModels.ensureDiarization() else { return }
        let audio = try AudioDecode.mono16kHzFloat(contentsOf: try SyntheticSpeech.speakerClips(1)[0])
        let diarizer = FluidAudioDiarizer()
        _ = try await diarizer.diarize(audio: audio, numSpeakers: nil, progress: nil)
        #expect(await Self.liveManagers(diarizer, settleAt: 1) == 1)

        // An embedding holds the gate, so the pass below is in flight but not yet on the models.
        await diarizer.modelGate.begin(.embedding)
        let pass = Task { try await diarizer.diarize(audio: audio, numSpeakers: nil, progress: nil) }
        try await Task.sleep(for: .milliseconds(300))
        await diarizer.releaseModels(.memoryPressure)
        #expect(await diarizer.liveManagerCount == 1, "the pass in flight keeps its models")
        await diarizer.modelGate.end(.embedding)
        _ = try await pass.value
        #expect(await Self.liveManagers(diarizer, settleAt: 0) == 0, "released once the pass ended")
    }

    @Test func aReleasedVadHoldsNoModel() async throws {
        guard try await TestModels.ensureDiarization(), VadSpeechMap.isModelCached() else { return }
        let audio = try AudioDecode.mono16kHzFloat(contentsOf: try SyntheticSpeech.speakerClips(1)[0])
        let vad = VadSpeechMap()
        _ = try await vad.analyze(samples: audio)
        #expect(await vad.isLoaded)
        await vad.releaseModels(.pipelineIdle)
        #expect(await !vad.isLoaded)
        #expect(try await vad.analyze(samples: audio)?.isEmpty == false, "reloaded from the cache")
    }

    /// The Parakeet model, where it is downloaded (not on CI): released after a transcription, reloaded by the next.
    @Test func aReleasedEngineHoldsNoModel() async throws {
        guard FluidAudioEngine.isModelCached() else { return }
        let clip = try SyntheticSpeech.speakerClips(1)[0]
        let engine = FluidAudioEngine()
        _ = try await engine.transcribe(audioPath: clip, language: nil, audioSource: .system)
        #expect(await engine.isLoaded, "kept until released (no idle timer)")
        let asked: any TranscriptionEngine = engine
        await asked.releaseModels(.pipelineIdle)
        #expect(await !engine.isLoaded)
        #expect(try await !engine.transcribe(audioPath: clip, language: nil, audioSource: .system).isEmpty)
        await engine.releaseModels(.memoryPressure)  // on the type itself (gotcha 116)
        #expect(await !engine.isLoaded)
    }
}
