import AVFoundation
import Foundation
import Testing
@testable import TranscriberCore

/// Re-detect streams each archive into the channel's buffer (`AudioDecode.appendMono16kHzFloat`) and cancels a
/// re-cancelled mic through the file canceller, a 4 s block at a time, instead of decoding whole files at 48 kHz
/// and cancelling three channel-length arrays. The diarizer must be handed exactly the samples the whole-file
/// path gave it: these pin that, sample for sample, against that path rebuilt here (`WholeFileDecode`, the
/// in-memory canceller).
@Suite(.serialized) struct RedetectStreamedDecodeTests {
    final class RecordingDiarizer: DiarizationProvider, @unchecked Sendable {
        private(set) var audio: [Float] = []
        func diarize(audioPath: URL, numSpeakers: Int?) async throws -> DiarizationResult {
            try await FakeDiarizer().diarize(audioPath: audioPath, numSpeakers: numSpeakers)
        }
        func diarize(audio: [Float], numSpeakers: Int?, progress: (@Sendable (Int, Int) -> Void)?) async throws -> DiarizationResult {
            self.audio = audio
            return try await FakeDiarizer().diarize(audio: audio, numSpeakers: numSpeakers, progress: progress)
        }
    }

    static let assets = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("ThirdParty/LocalVQE-CoreML")

    /// A voice-like signal: a pitch sweeping under noise, bursts of it, so the canceller and its guard both act.
    static func voice(seconds: Double, rate: Double, seed: UInt64, level: Float) -> [Float] {
        var state = seed
        return (0..<Int(seconds * rate)).map { i in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let noise = Float(Int64(bitPattern: state >> 11) % 1_000) / 1_000
            let t = Double(i) / rate
            let burst: Float = sin(2 * .pi * 0.35 * t + Double(seed)) > -0.2 ? 1 : 0
            return level * burst * (Float(sin(2 * .pi * (180 + 40 * sin(2 * .pi * 3 * t)) * t)) + 0.2 * noise)
        }
    }

    struct Chunk { let mic: [Float]; let system: [Float] }

    /// One stereo archive per chunk (L = mic, R = system) and a transcript over them.
    static func makeRecording(_ chunks: [Chunk], offsets: [Double]? = nil, cancelled: Bool,
                              in dir: URL) async throws -> (transcript: URL, archives: [URL]) {
        var archives: [URL] = []
        for (i, chunk) in chunks.enumerated() {
            let sys = dir.appendingPathComponent("call-\(i).wav"), mic = dir.appendingPathComponent("call-\(i)_mic.wav")
            try AudioDecodeStreamingTests.writeWav([chunk.system], rate: 48_000, int16: false, at: sys)
            try AudioDecodeStreamingTests.writeWav([chunk.mic], rate: 48_000, int16: false, at: mic)
            archives.append(try await AudioArchiver.archive(systemAudio: sys, micAudio: mic, outputDirectory: dir, bitrateKbps: 64).archivePath)
        }
        var metadata: [String: Any] = ["audio_paths": archives.map(\.path),
                                       "chunk_durations": chunks.map { Double($0.mic.count) / 48_000 }]
        if let offsets { metadata["chunk_offsets"] = offsets }
        if cancelled { metadata["mic_echo_cancel"] = ["chunks": chunks.count, "chunks_failed": 0] }
        let transcript = dir.appendingPathComponent("t.json")
        try JSONSerialization.data(withJSONObject: [
            "metadata": metadata,
            "segments": [["start": 0.5, "end": 3.5, "text": "hi", "speaker": "Local Speaker 1", "source": "local"],
                         ["start": 4.0, "end": 6.0, "text": "there", "speaker": "Remote Speaker 1", "source": "remote"]],
        ]).write(to: transcript)
        return (transcript, archives)
    }

    /// The archive's side as the whole-file path decoded it: split to a 48 kHz WAV, then read whole.
    static func wholeDecode(_ archive: URL, _ channel: AudioSourceResolver.Channel, in dir: URL) async throws -> [Float] {
        let split = try await AudioSourceResolver.splitChannel(stereoAac: archive, outputDirectory: dir, channel: channel)
        defer { try? FileManager.default.removeItem(at: split) }
        return try WholeFileDecode.mono16kHzFloat(contentsOf: split)
    }

    static func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("redetect-stream-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func describe(_ a: [Float], _ b: [Float]) -> String {
        "counts \(a.count) / \(b.count), first difference at \(firstDifference(a, b))"
    }

    @Test(arguments: ["local", "remote"])
    func eachChannelReachesTheDiarizerAsTheWholeFileDecodeGaveIt(source: String) async throws {
        let dir = try Self.scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let chunk = Chunk(mic: Self.voice(seconds: 9.7, rate: 48_000, seed: 3, level: 0.2),
                          system: Self.voice(seconds: 9.7, rate: 48_000, seed: 4, level: 0.2))
        let (t, archives) = try await Self.makeRecording([chunk], cancelled: false, in: dir)
        let expected = try await Self.wholeDecode(archives[0], source == "local" ? .local : .remote, in: dir)
        let d = RecordingDiarizer()
        _ = try await TranscriptRediarizer.rediarize(transcript: t, source: source, speakerCount: 1, diarizer: d,
                                                     scratchDirectory: dir, echoCanceller: nil)
        #expect(d.audio == expected, "\(Self.describe(d.audio, expected))")
    }

    /// Two chunks on the recorded timeline with a gap between them: the silence and each chunk where they were.
    @Test func chunksAndTheGapBetweenThemLandWhereTheyDid() async throws {
        let dir = try Self.scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let chunks = [Chunk(mic: Self.voice(seconds: 6.1, rate: 48_000, seed: 5, level: 0.2), system: Self.voice(seconds: 6.1, rate: 48_000, seed: 6, level: 0.2)),
                      Chunk(mic: Self.voice(seconds: 4.3, rate: 48_000, seed: 7, level: 0.2), system: Self.voice(seconds: 4.3, rate: 48_000, seed: 8, level: 0.2))]
        let (t, archives) = try await Self.makeRecording(chunks, offsets: [0, 9.5], cancelled: false, in: dir)
        var expected = try await Self.wholeDecode(archives[0], .local, in: dir)
        expected += [Float](repeating: 0, count: Int((9.5 * 16_000).rounded()) - expected.count)
        expected += try await Self.wholeDecode(archives[1], .local, in: dir)
        let d = RecordingDiarizer()
        _ = try await TranscriptRediarizer.rediarize(transcript: t, source: "local", speakerCount: 1, diarizer: d,
                                                     scratchDirectory: dir, echoCanceller: nil)
        #expect(d.audio == expected, "\(Self.describe(d.audio, expected))")
    }

    /// A re-cancelled mic (#342) with the real canceller: the file canceller's 4 s blocks give what the in-memory
    /// canceller gave over the whole decoded channels — the guard's reverts included. Two chunks, so the second
    /// lands after the first's cleaned audio.
    @Test func aRecancelledMicIsWhatTheInMemoryCancellerGave() async throws {
        let dir = try Self.scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        var chunks: [Chunk] = []
        for seed in [11, 21] as [UInt64] {
            let far = Self.voice(seconds: 9.3, rate: 48_000, seed: seed, level: 0.25)
            let near = Self.voice(seconds: 9.3, rate: 48_000, seed: seed + 1, level: 0.12)
            let delay = 2_400  // the far end heard on the mic 50 ms late
            let mic = (0..<far.count).map { i in near[i] + (i >= delay ? 0.4 * far[i - delay] : 0) }
            chunks.append(Chunk(mic: mic, system: far))
        }
        let (t, archives) = try await Self.makeRecording(chunks, cancelled: true, in: dir)
        let canceller = LocalVQEMicEchoCanceller(assetsDirectory: Self.assets)
        var expected: [Float] = []
        var reverted = 0
        for archive in archives {
            let mic = try await Self.wholeDecode(archive, .local, in: dir), far = try await Self.wholeDecode(archive, .remote, in: dir)
            let cleaned = try canceller.cancelEcho(microphone: mic, reference: far)
            reverted += cleaned.framesReverted
            #expect(cleaned.samples != mic, "the canceller acted")
            expected += cleaned.samples
        }
        let d = RecordingDiarizer()
        _ = try await TranscriptRediarizer.rediarize(transcript: t, source: "local", speakerCount: 1, diarizer: d,
                                                     scratchDirectory: dir, echoCanceller: canceller)
        #expect(d.audio == expected, "\(Self.describe(d.audio, expected))")
        // Nothing of the re-detect's own is left in its scratch folder.
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { !$0.hasSuffix(".m4a") && $0 != "t.json" && !$0.hasSuffix(".bak") }
        #expect(left.isEmpty, "left behind: \(left)")
    }

    /// A canceller that "succeeds" but leaves no readable audio: the raw mic, as for a canceller that throws.
    struct UnreadableOutputCanceller: MicEchoCancelling {
        func cancelEcho(micURL: URL, systemURL: URL, outputURL: URL) throws -> MicEchoCancelRecord {
            try Data("not audio".utf8).write(to: outputURL)
            return MicEchoCancelRecord(engine: "fake", modelSHA256: "", framesReverted: 0, seconds: 0)
        }
    }

    @Test func aCleanedMicThatCannotBeReadFallsBackToTheRawMic() async throws {
        let dir = try Self.scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let chunks = [Chunk(mic: Self.voice(seconds: 5.2, rate: 48_000, seed: 31, level: 0.2), system: Self.voice(seconds: 5.2, rate: 48_000, seed: 32, level: 0.2)),
                      Chunk(mic: Self.voice(seconds: 3.1, rate: 48_000, seed: 33, level: 0.2), system: Self.voice(seconds: 3.1, rate: 48_000, seed: 34, level: 0.2))]
        let (t, archives) = try await Self.makeRecording(chunks, cancelled: true, in: dir)
        var expected: [Float] = []
        for archive in archives { expected += try await Self.wholeDecode(archive, .local, in: dir) }
        let d = RecordingDiarizer()
        _ = try await TranscriptRediarizer.rediarize(transcript: t, source: "local", speakerCount: 1, diarizer: d,
                                                     scratchDirectory: dir, echoCanceller: UnreadableOutputCanceller())
        #expect(d.audio == expected, "\(Self.describe(d.audio, expected))")
    }
}
