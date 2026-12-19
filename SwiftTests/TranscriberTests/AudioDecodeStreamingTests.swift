import AVFoundation
import Foundation
import Testing
@testable import TranscriberCore

/// Where two sample arrays first differ: -1 when one is a prefix of the other.
func firstDifference(_ a: [Float], _ b: [Float]) -> Int {
    zip(a, b).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? -1
}

/// The whole-file decode re-detect used before it streamed: the file read whole at its own rate, mixed to
/// mono, then resampled to 16 kHz in ONE `AVAudioConverter` pass. Kept here, verbatim in substance, as the
/// oracle the streamed decode must equal bit for bit: re-detect's diarizer input, and so its labels, must
/// not change. (For a 2-hour 48 kHz channel it held 1.38 GB, a 1.38 GB copy and the 0.46 GB result.)
enum WholeFileDecode {
    static func mono16kHzFloat(contentsOf url: URL) throws -> [Float] {
        let audioFile = try AVAudioFile(forReading: url)
        let format = audioFile.processingFormat
        let chunkSize = max(4096, Int(format.sampleRate))
        var monoSamples: [Float] = []
        monoSamples.reserveCapacity(Int(audioFile.length))
        while audioFile.framePosition < audioFile.length {
            let remaining = Int(audioFile.length - audioFile.framePosition)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(min(chunkSize, remaining))))
            try audioFile.read(into: buffer)
            if buffer.frameLength == 0 { break }
            monoSamples.append(contentsOf: try AudioDecode.monoFloat32(from: buffer))
        }
        guard format.sampleRate != 16_000 else { return monoSamples }
        return try AudioDecode.resample(monoSamples, from: format.sampleRate, to: 16_000)
    }
}

/// `AudioDecode` reads a file a block at a time (`Mono16kReader`) straight into the caller's buffer: re-detect's
/// decode of a 2-hour merged archive no longer holds the channel at 48 kHz (≈3.7 GB peak before).
@Suite(.serialized) struct AudioDecodeStreamingTests {
    enum Source: String, CaseIterable, CustomTestStringConvertible {
        case wav48kInt16, wav48kFloat32, wav44_1kInt16, wav24kInt16, wav16kInt16, stereoWav48k, stereoArchive, splitArchiveChannel
        var testDescription: String { rawValue }
    }

    static func signal(seconds: Double, rate: Double, seed: UInt64) -> [Float] {
        var state = seed
        return (0..<Int(seconds * rate)).map { i in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let noise = Float(Int64(bitPattern: state >> 11) % 1_000) / 20_000
            let t = Double(i) / rate
            return Float(0.2 * sin(2 * .pi * 220 * t) + 0.1 * sin(2 * .pi * 3_100 * t + 0.3)) + noise
        }
    }

    static func writeWav(_ channels: [[Float]], rate: Double, int16: Bool, at url: URL) throws {
        let pf = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                            channels: AVAudioChannelCount(channels.count), interleaved: false))
        var settings = pf.settings
        if int16 { settings[AVLinearPCMBitDepthKey] = 16; settings[AVLinearPCMIsFloatKey] = false }
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let count = channels[0].count
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: pf, frameCapacity: AVAudioFrameCount(count)))
        buffer.frameLength = AVAudioFrameCount(count)
        for (c, samples) in channels.enumerated() {
            samples.withUnsafeBufferPointer { buffer.floatChannelData![c].update(from: $0.baseAddress!, count: count) }
        }
        try file.write(from: buffer)
    }

    /// A file of `source`'s kind, 20.3 s long: past the reader's 64k-sample blocks and its 1 s native blocks.
    static func make(_ source: Source, in dir: URL) async throws -> URL {
        let seconds = 20.3
        func wav(_ name: String, rate: Double, int16: Bool, channels: Int = 1) throws -> URL {
            let url = dir.appendingPathComponent(name)
            try writeWav((0..<channels).map { signal(seconds: seconds, rate: rate, seed: UInt64(7 + $0)) }, rate: rate, int16: int16, at: url)
            return url
        }
        switch source {
        case .wav48kInt16: return try wav("a.wav", rate: 48_000, int16: true)
        case .wav48kFloat32: return try wav("a.wav", rate: 48_000, int16: false)
        case .wav44_1kInt16: return try wav("a.wav", rate: 44_100, int16: true)
        case .wav24kInt16: return try wav("a.wav", rate: 24_000, int16: true)
        case .wav16kInt16: return try wav("a.wav", rate: 16_000, int16: true)
        case .stereoWav48k: return try wav("a.wav", rate: 48_000, int16: true, channels: 2)
        case .stereoArchive, .splitArchiveChannel:
            let sys = try wav("call-0.wav", rate: 48_000, int16: false)
            let mic = dir.appendingPathComponent("call-0_mic.wav")
            try writeWav([signal(seconds: seconds, rate: 48_000, seed: 99)], rate: 48_000, int16: false, at: mic)
            let archive = try await AudioArchiver.archive(systemAudio: sys, micAudio: mic, outputDirectory: dir, bitrateKbps: 64)
            if source == .stereoArchive { return archive.archivePath }
            // What re-detect decodes: one side of the archive, split to a 48 kHz Int16 WAV.
            return try await AudioSourceResolver.splitChannel(stereoAac: archive.archivePath, outputDirectory: dir, channel: .local)
        }
    }

    static func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("decode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Every PCM source. Not an AAC file read directly: Apple's AAC decode itself is not repeatable to the last bit
    /// (gotcha 120), so two decodes of one `.m4a` cannot be pinned against each other; see the next test.
    @Test(arguments: Source.allCases.filter { $0 != .stereoArchive })
    func theStreamedDecodeIsTheWholeFileDecodeBitForBit(_ source: Source) async throws {
        let dir = try Self.scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = try await Self.make(source, in: dir)
        let whole = try WholeFileDecode.mono16kHzFloat(contentsOf: url)
        #expect(whole.count > 300_000)
        var streamed: [Float] = []
        let appended = try AudioDecode.appendMono16kHzFloat(contentsOf: url, to: &streamed)
        #expect(appended == whole.count)
        #expect(streamed == whole, "first difference at \(firstDifference(streamed, whole))")
        #expect(try AudioDecode.mono16kHzFloat(contentsOf: url) == whole)
    }

    /// An AAC archive read directly: as many samples, each within the decoder's own run-to-run noise. Two decodes of
    /// one 2-hour archive differed by at most 2.4e-7 (gotcha 120); the streaming going wrong — the resampler started
    /// again at each block, a block lost or read twice — is off by 1e-3 or more at the first block's end.
    @Test func anAACFileDecodesAsBeforeWithinItsDecodersOwnNoise() async throws {
        let dir = try Self.scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = try await Self.make(.stereoArchive, in: dir)
        let whole = try WholeFileDecode.mono16kHzFloat(contentsOf: url)
        #expect(whole.count > 300_000)
        var streamed: [Float] = []
        let appended = try AudioDecode.appendMono16kHzFloat(contentsOf: url, to: &streamed)
        #expect(appended == whole.count)
        try #require(streamed.count == whole.count)
        let worst = zip(streamed, whole).reduce(Float(0)) { max($0, abs($1.0 - $1.1)) }
        #expect(worst <= 1e-6, "largest difference \(worst)")
    }

    /// The AMI fixture (16 kHz, 17 min): the input the golden diarization tests pin.
    @Test func theAMIFixtureDecodesAsBefore() throws {
        let ami = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("fixtures/diarization/ES2004a.Mix-Headset.wav")
        guard FileManager.default.fileExists(atPath: ami.path) else {
            #expect(ProcessInfo.processInfo.environment["PARLEY_REQUIRE_AMI_FIXTURE"] != "1", "the AMI fixture is missing")
            return
        }
        let whole = try WholeFileDecode.mono16kHzFloat(contentsOf: ami)
        #expect(try AudioDecode.mono16kHzFloat(contentsOf: ami) == whole)
    }

    /// Appended after what the buffer already holds; the count appended is returned.
    @Test func itAppendsAfterWhatIsThere() async throws {
        let dir = try Self.scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = try await Self.make(.wav48kInt16, in: dir)
        var samples: [Float] = [1, 2, 3]
        let appended = try AudioDecode.appendMono16kHzFloat(contentsOf: url, to: &samples)
        let whole = try WholeFileDecode.mono16kHzFloat(contentsOf: url)
        #expect(appended == whole.count)
        #expect(samples == [1, 2, 3] + whole)
    }

    /// The point of streaming: a buffer sized for the channel is filled where it is, never copied to a bigger
    /// one, and nothing the size of the file at its own rate is made beside it.
    @Test func aBufferSizedForTheChannelIsFilledInPlace() async throws {
        let dir = try Self.scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = try await Self.make(.wav48kInt16, in: dir)
        let expected = try WholeFileDecode.mono16kHzFloat(contentsOf: url).count
        var samples: [Float] = []
        samples.reserveCapacity(expected + 16_000)
        let capacity = samples.capacity
        let base = samples.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }
        try AudioDecode.appendMono16kHzFloat(contentsOf: url, to: &samples)
        #expect(samples.count == expected)
        #expect(samples.capacity == capacity)
        #expect(samples.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) } == base)
    }

    /// A WAV cut short after it was opened reads short of the length it stated: refused, nothing appended —
    /// re-detect would otherwise land every later chunk early on the timeline. (`AVAudioFile` says so itself here,
    /// `eofErr`; a PCM read that ends early without a word is refused by the length check, `aKnownLengthReadShortIsRefused`.)
    @Test func aPCMFileCutShortUnderTheReaderIsRefused() async throws {
        let dir = try Self.scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = try await Self.make(.wav48kInt16, in: dir)
        let reader = try Mono16kReader(url: url)
        let size = try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(size / 2))
        try handle.close()
        var samples: [Float] = [4, 2]
        #expect(throws: (any Error).self) { try AudioDecode.append(from: reader, to: &samples) }
        #expect(samples == [4, 2])
    }

    @Test func anEmptyFileAppendsNothing() throws {
        let dir = try Self.scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("empty.wav")
        let pf = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        _ = try AVAudioFile(forWriting: url, settings: pf.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        var samples: [Float] = [5]
        #expect(try AudioDecode.appendMono16kHzFloat(contentsOf: url, to: &samples) == 0)
        #expect(samples == [5])
    }

    /// A header claiming more audio than the file holds: the audio that is there, as the whole-file decode read it.
    @Test(arguments: [16_000.0, 48_000.0])
    func aHeaderThatOverReportsReadsTheAudioThatIsThere(rate: Double) throws {
        let dir = try Self.scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("short.wav")
        try RecoveryFixtures.writeFakeWav(at: url, seconds: 1, sampleRate: Int(rate))
        var data = try Data(contentsOf: url)
        let claimed = UInt32(2 * rate) * 2  // two seconds of 16-bit mono, against one written
        withUnsafeBytes(of: (36 + claimed).littleEndian) { data.replaceSubrange(4..<8, with: $0) }
        withUnsafeBytes(of: claimed.littleEndian) { data.replaceSubrange(40..<44, with: $0) }
        try data.write(to: url)
        let samples = try AudioDecode.mono16kHzFloat(contentsOf: url)
        #expect(abs(samples.count - 16_000) <= 64, "read \(samples.count) samples")
        #expect(samples == (try WholeFileDecode.mono16kHzFloat(contentsOf: url)))
    }
}

/// `AudioDecode.append(blocks:to:)`: all of a stream or none of it. Re-detect appends a chunk's cleaned mic
/// and, should reading it fail part-way, falls back to the raw mic: a half-appended chunk would shift every
/// later chunk on the timeline.
struct AudioDecodeAppendBlocksTests {
    struct ReadFailed: Error {}

    @Test func everyBlockIsAppendedInOrderUntilTheEmptyOne() throws {
        var blocks: [[Float]] = [[1, 2], [3], [4, 5, 6], []]
        var samples: [Float] = [0]
        let appended = try AudioDecode.append(blocks: { blocks.removeFirst() }, to: &samples)
        #expect(appended == 6)
        #expect(samples == [0, 1, 2, 3, 4, 5, 6])
    }

    @Test func aReadThatFailsPartWayLeavesTheBufferAsItWas() throws {
        var calls = 0
        var samples: [Float] = [9, 8]
        samples.reserveCapacity(64)
        let capacity = samples.capacity
        #expect(throws: ReadFailed.self) {
            try AudioDecode.append(blocks: {
                calls += 1
                if calls == 3 { throw ReadFailed() }
                return [Float](repeating: Float(calls), count: 5)
            }, to: &samples)
        }
        #expect(samples == [9, 8])
        #expect(samples.capacity == capacity, "the buffer keeps its size: it is the channel's")
    }

    /// A cancel of the calling task stops the append at its next block (a recording's start cancels a re-detect: a
    /// 2-hour file must not be read out first), with nothing of it left in the buffer and never as another error.
    @Test func aCancelOfTheTaskStopsItAtTheNextBlock() async throws {
        let (calls, samples, cancelled) = await Task { () -> (Int, [Float], Bool) in
            var calls = 0
            var samples: [Float] = [7]
            do {
                try AudioDecode.append(blocks: {
                    calls += 1
                    if calls == 2 { withUnsafeCurrentTask { $0?.cancel() } }
                    return calls <= 50 ? [1, 2] : []
                }, to: &samples)
                return (calls, samples, false)
            } catch is CancellationError {
                return (calls, samples, true)
            } catch {
                return (calls, samples, false)
            }
        }.value
        #expect(cancelled, "a cancel is a CancellationError")
        #expect(calls == 2, "no block is read after the cancel")
        #expect(samples == [7])
    }

    /// A file whose length is known (PCM) and reads short of it is refused, nothing appended: the chunks after it
    /// would land early on the timeline. A resampler's rounding is allowed; an estimated length (AAC) is not held to.
    @Test func aKnownLengthReadShortIsRefused() throws {
        func run(_ count: Int, expected: Int, estimate: Bool) throws -> [Float] {
            var given = false
            var samples: [Float] = [3]
            try AudioDecode.append(blocks: {
                defer { given = true }
                return given ? [] : [Float](repeating: 1, count: count)
            }, to: &samples, expected: expected, lengthIsEstimate: estimate)
            return samples
        }
        var samples: [Float] = [3]
        do {
            samples = try run(10_000, expected: 16_000, estimate: false)
            Issue.record("a short read was kept")
        } catch AudioDecode.DecodeError.shortRead(let read, let expected) {
            #expect(read == 10_000 && expected == 16_000)
        }
        #expect(samples == [3])
        let tolerance = LocalVQEMicEchoCanceller.lengthToleranceFrames
        #expect(try run(16_000 - tolerance, expected: 16_000, estimate: false).count == 1 + 16_000 - tolerance)
        #expect(try run(10_000, expected: 16_000, estimate: true).count == 10_001)
    }
}
