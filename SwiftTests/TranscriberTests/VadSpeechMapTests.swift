import AVFoundation
import Testing
import Foundation
import FluidAudio
@testable import TranscriberCore

struct VadSpeechMapTests {

    // MARK: - speechOverlap

    @Test func fullOverlapReturnsOne() {
        let regions = [SpeechRegion(start: 0.0, end: 10.0, probability: 0.95)]
        let result = SpeechRegion.speechOverlap(regions: regions, start: 2.0, end: 5.0, threshold: 0.5)
        #expect(result == 1.0)
    }

    @Test func noOverlapReturnsZero() {
        let regions = [SpeechRegion(start: 0.0, end: 2.0, probability: 0.95)]
        let result = SpeechRegion.speechOverlap(regions: regions, start: 5.0, end: 8.0, threshold: 0.5)
        #expect(result == 0.0)
    }

    @Test func partialOverlapReturnsProportionalValue() {
        let regions = [SpeechRegion(start: 0.0, end: 3.0, probability: 0.95)]
        let result = SpeechRegion.speechOverlap(regions: regions, start: 2.0, end: 6.0, threshold: 0.5)
        // 1s overlap out of 4s segment = 0.25
        #expect(abs(result - 0.25) < 0.001)
    }

    @Test func multipleRegionsSpanningOneSegment() {
        let regions = [
            SpeechRegion(start: 0.0, end: 2.0, probability: 0.9),
            SpeechRegion(start: 4.0, end: 6.0, probability: 0.9),
        ]
        let result = SpeechRegion.speechOverlap(regions: regions, start: 0.0, end: 8.0, threshold: 0.5)
        // 4s overlap out of 8s segment = 0.5
        #expect(abs(result - 0.5) < 0.001)
    }

    @Test func emptyRegionsReturnsZero() {
        let result = SpeechRegion.speechOverlap(regions: [], start: 0.0, end: 5.0, threshold: 0.5)
        #expect(result == 0.0)
    }

    @Test func zeroDurationSegmentReturnsZero() {
        let regions = [SpeechRegion(start: 0.0, end: 10.0, probability: 0.95)]
        let result = SpeechRegion.speechOverlap(regions: regions, start: 5.0, end: 5.0, threshold: 0.5)
        #expect(result == 0.0)
    }

    @Test func regionBelowThresholdIsIgnored() {
        let regions = [SpeechRegion(start: 0.0, end: 10.0, probability: 0.3)]
        let result = SpeechRegion.speechOverlap(regions: regions, start: 2.0, end: 5.0, threshold: 0.5)
        #expect(result == 0.0)
    }

    @Test func mixedProbabilityRegions() {
        let regions = [
            SpeechRegion(start: 0.0, end: 5.0, probability: 0.9),  // above threshold
            SpeechRegion(start: 5.0, end: 10.0, probability: 0.2), // below threshold
        ]
        let result = SpeechRegion.speechOverlap(regions: regions, start: 0.0, end: 10.0, threshold: 0.5)
        // 5s overlap out of 10s segment = 0.5
        #expect(abs(result - 0.5) < 0.001)
    }
}

/// `analyze(samples:)` (#204): lets a caller that already decoded the audio for another consumer
/// (the diarizer, in `TranscriptRediarizer`) share that buffer instead of handing `analyze` a path
/// and paying for a second decode of identical audio.
@Suite("VadSpeechMap analyze(samples:)")
struct VadSpeechMapAnalyzeSamplesTests {

    /// CI (and most dev machines running this suite) has no cached VAD model, so this exercises
    /// the real graceful-degradation branch shared with `analyze(audioPath:)` — not a stub. If a
    /// machine DOES have the model cached, there is nothing to assert here (VAD would actually
    /// run), so the test is a no-op rather than a false failure.
    @Test("returns nil when the VAD model is not cached, matching analyze(audioPath:)")
    func returnsNilWhenModelNotCached() async throws {
        guard !VadSpeechMap.isModelCached() else { return }
        let samples = [Float](repeating: 0, count: 1600)
        let result = try await VadSpeechMap().analyze(samples: samples)
        #expect(result == nil)
    }
}

/// The VAD streams (#perf): `analyze` reads a file a block at a time and hands the model one 4096-sample window
/// at a time through FluidAudio's `processStreamingChunk`, carrying the model's state, instead of holding the
/// stream at 16 kHz and letting `VadManager.process(_:)` copy it into windows (each stream held twice, ~230 MB
/// an hour). The windows are the ones `process` cuts — from sample 0, 4096 each, the last one partial — so the
/// probabilities are the same, bit for bit.
@Suite("VadSpeechMap streaming")
struct VadSpeechMapStreamingTests {
    /// Blocks of the given sizes over 0, 1, 2, …
    static func blocks(_ sizes: [Int]) -> (read: () -> [Float], all: [Float]) {
        var next = 0
        var pieces = sizes.map { n -> [Float] in defer { next += n }; return (next..<(next + n)).map(Float.init) }
        let all = pieces.flatMap { $0 }
        return ({ pieces.isEmpty ? [] : pieces.removeFirst() }, all)
    }

    /// The windows `VadManager.process(_ samples:)` cuts from the whole stream.
    static func processWindows(_ samples: [Float]) -> [[Float]] {
        stride(from: 0, to: samples.count, by: VadSpeechMap.windowSize).map {
            Array(samples[$0..<min($0 + VadSpeechMap.windowSize, samples.count)])
        }
    }

    @Test(arguments: [[65_536, 65_536, 1_000], [4_096, 4_096], [1, 4_095, 4_097, 3], [10_000], [100, 50], [8_192]])
    func theWindowsAreTheOnesProcessCuts(sizes: [Int]) async throws {
        let (read, all) = Self.blocks(sizes)
        var windows: [[Float]] = []
        var states: [Int] = []
        let probabilities = try await VadSpeechMap.probabilities(readBlock: read, initial: 0) { window, state in
            windows.append(window); states.append(state)
            return (Float(window.count), state + 1)
        }
        #expect(windows == Self.processWindows(all))
        #expect(states == Array(0..<windows.count), "each window gets the state the one before it left")
        #expect(probabilities == windows.map { Float($0.count) })
    }

    /// A cancel of the calling task stops the analysis before the next window, as a `CancellationError`.
    @Test func aCancelStopsItBeforeTheNextWindow() async throws {
        let (calls, cancelled) = await Task { () -> (Int, Bool) in
            let (read, _) = Self.blocks([40_000])
            var calls = 0
            do {
                _ = try await VadSpeechMap.probabilities(readBlock: read, initial: 0) { _, s in
                    calls += 1
                    if calls == 2 { withUnsafeCurrentTask { $0?.cancel() } }
                    return (0.5, s + 1)
                }
                return (calls, false)
            } catch is CancellationError {
                return (calls, true)
            } catch {
                return (calls, false)
            }
        }.value
        #expect(cancelled)
        #expect(calls == 2, "no window runs after the cancel")
    }

    @Test func noSamplesIsNoWindows() async throws {
        var calls = 0
        let probabilities = try await VadSpeechMap.probabilities(readBlock: { [] }, initial: 0) { _, s in calls += 1; return (1, s) }
        #expect(probabilities.isEmpty && calls == 0)
    }

    /// A failure of the model on one window is the analysis' failure, as `process` threw it.
    @Test func aWindowThatFailsFailsTheAnalysis() async throws {
        struct ModelFailed: Error {}
        let (read, _) = Self.blocks([20_000])
        await #expect(throws: ModelFailed.self) {
            _ = try await VadSpeechMap.probabilities(readBlock: read, initial: 0) { _, s in
                if s == 2 { throw ModelFailed() }
                return (0.5, s + 1)
            }
        }
    }

    static let ami = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("fixtures/diarization/ES2004a.Mix-Headset.wav")

    /// With the real Silero model: the streamed probabilities are `process(samples)`'s, bit for bit, over the AMI
    /// fixture (17 min, 4,099 windows and a partial one of 171 samples). The model is fetched where the tests may
    /// (`TestModels.ensureVAD`, as the diarization tests fetch theirs); skipped only locally without it, and with
    /// `PARLEY_REQUIRE_AMI_FIXTURE=1` a missing fixture or model fails.
    @Test func theStreamedProbabilitiesAreProcesssBitForBit() async throws {
        let required = ProcessInfo.processInfo.environment["PARLEY_REQUIRE_AMI_FIXTURE"] == "1"
        guard FileManager.default.fileExists(atPath: Self.ami.path), try await TestModels.ensureVAD() else {
            #expect(!required, "PARLEY_REQUIRE_AMI_FIXTURE=1 but the AMI fixture or the VAD model is missing")
            return
        }
        FluidAudioRuntime.configure()
        let manager = try await VadManager()
        let samples = try AudioDecode.mono16kHzFloat(contentsOf: Self.ami)
        #expect(samples.count % VadSpeechMap.windowSize != 0, "the fixture ends in a partial window")
        let whole = try await manager.process(samples).map(\.probability)

        let reader = try Mono16kReader(url: Self.ami)
        let streamed = try await VadSpeechMap.probabilities(readBlock: { try reader.read(maxFrames: 1 << 16) },
                                                            initial: VadStreamState.initial()) { window, state in
            let result = try await manager.processStreamingChunk(window, state: state)
            return (result.probability, result.state)
        }
        #expect(streamed.count == whole.count)
        #expect(streamed == whole, "first difference at \(firstDifference(streamed, whole))")

        // And through the actor's own two entry points: the regions they report are the windows' probabilities.
        let map = VadSpeechMap()
        let fromFile = try #require(try await map.analyze(audioPath: Self.ami))
        #expect(fromFile.map(\.probability) == whole)
        #expect(fromFile.last?.end == Double(whole.count) * Double(VadSpeechMap.windowSize) / 16_000)
        let fromSamples = try #require(try await map.analyze(samples: samples))
        #expect(fromSamples.map(\.probability) == whole)
    }
}
