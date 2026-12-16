import AVFoundation
import CoreVideo
import Foundation
import Testing
@testable import TranscriberCore

/// Synthetic media for the import tests: generated tones and frames, never a real recording.
enum ImportFixtures {
    static func makeDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("import-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A tone per channel (amplitude 0 = silence), written with `settings` (WAV by default, AAC for `.m4a`). `noise`: a
    /// deterministic hiss over it, so an AAC of it is not mostly empty frames.
    static func writeTone(at url: URL, seconds: Double = 2, rate: Double = 48_000, amplitudes: [Float], aac: Bool = false,
                          noise: Float = 0) throws {
        let channels = AVAudioChannelCount(amplitudes.count)
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)!
        let settings: [String: Any] = aac
            ? [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: 96_000]
            : [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels, AVLinearPCMBitDepthKey: 16,
               AVLinearPCMIsFloatKey: false]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = AVAudioFrameCount(seconds * rate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for (c, amplitude) in amplitudes.enumerated() {
            let data = buffer.floatChannelData![c]
            var seed: UInt32 = 0x2545_F491 &+ UInt32(c)
            for i in 0..<Int(frames) {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                let hiss = noise * (Float(seed >> 8) / Float(1 << 24) * 2 - 1)
                data[i] = amplitude * sinf(2 * .pi * 440 * Float(i) / Float(rate)) + hiss
            }
        }
        try file.write(from: buffer)
    }

    /// A 60 s stereo AAC archive with 16 KB zeroed in the middle of its audio data: AVFoundation opens it, decodes about
    /// the first half and then fails ("Cannot Decode") — the shape of a real damaged archive (23–30 s of 60 readable).
    static func writeDamagedArchive(at url: URL, seconds: Double = 60) throws {
        try writeTone(at: url, seconds: seconds, amplitudes: [0.3, 0.3], aac: true, noise: 0.2)
        var bytes = try Data(contentsOf: url)
        let middle = bytes.count / 2
        bytes.replaceSubrange(middle..<(middle + 16_384), with: Data(count: 16_384))
        try bytes.write(to: url)
    }

    /// A short H.264 movie: frames only, or (with `audioFrom`) the audio of that file added in a passthrough export.
    static func writeMovie(at url: URL, audioFrom audio: URL? = nil) async throws {
        let videoOnly = audio == nil ? url : url.deletingLastPathComponent().appendingPathComponent("v-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: videoOnly, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 64,
            kCVPixelBufferHeightKey as String: 64,
        ])
        writer.add(input)
        try #require(writer.startWriting(), "the movie writer did not start: \(String(describing: writer.error))")
        writer.startSession(atSourceTime: .zero)
        let pool = try #require(adaptor.pixelBufferPool, "no pixel buffer pool once writing started")
        for frame in 0..<4 {
            // Bounded: a writer that never asks for more fails the test, it never hangs CI.
            var waited = 0
            while !input.isReadyForMoreMediaData {
                try #require(waited < 400, "the movie writer never became ready (2 s)")
                try await Task.sleep(for: .milliseconds(5))
                waited += 1
            }
            var pixel: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel)
            try #require(adaptor.append(try #require(pixel), withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 2)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        try #require(writer.status == .completed, "the movie was not written: \(String(describing: writer.error))")
        guard let audio else { return }
        defer { try? FileManager.default.removeItem(at: videoOnly) }
        let composition = AVMutableComposition()
        let video = AVURLAsset(url: videoOnly), sound = AVURLAsset(url: audio)
        let soundTrack = try await sound.loadTracks(withMediaType: .audio)[0]
        let range = CMTimeRange(start: .zero, duration: try await sound.load(.duration))
        try composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
            .insertTimeRange(CMTimeRange(start: .zero, duration: try await video.load(.duration)),
                             of: try await video.loadTracks(withMediaType: .video)[0], at: .zero)
        try composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
            .insertTimeRange(range, of: soundTrack, at: .zero)
        let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)!
        try await export.export(to: url, as: .mov)
    }

    /// A movie with two audio tracks: the first silent, the voice (a tone) on the second — as a screen recording with a
    /// separate mic track, or a dub, holds them.
    static func writeTwoTrackMovie(at url: URL) async throws {
        let dir = url.deletingLastPathComponent()
        let silent = dir.appendingPathComponent("silent-\(UUID().uuidString).wav"), tone = dir.appendingPathComponent("tone-\(UUID().uuidString).wav")
        defer { for f in [silent, tone] { try? FileManager.default.removeItem(at: f) } }
        try writeTone(at: silent, amplitudes: [0])
        try writeTone(at: tone, amplitudes: [0.4])
        let composition = AVMutableComposition()
        for file in [silent, tone] {
            let asset = AVURLAsset(url: file)
            let track = try await asset.loadTracks(withMediaType: .audio)[0]
            try #require(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
                .insertTimeRange(CMTimeRange(start: .zero, duration: try await asset.load(.duration)), of: track, at: .zero)
        }
        let export = try #require(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        try await export.export(to: url, as: .mov)
        try #require(try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).count == 2)
    }

    /// RMS of a mono WAV's samples, and its frame count and rate.
    static func measure(_ url: URL) throws -> (rms: Float, frames: Int, rate: Double, channels: Int) {
        let file = try AVAudioFile(forReading: url)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        let data = buffer.floatChannelData![0], n = Int(buffer.frameLength)
        var sum: Float = 0
        for i in 0..<n { sum += data[i] * data[i] }
        return (n > 0 ? sqrtf(sum / Float(n)) : 0, n, file.processingFormat.sampleRate, Int(file.processingFormat.channelCount))
    }
}

@Suite struct ImportedRecordingTests {

    @Test func probeCountsEveryAudioTrack() async throws {
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let movie = dir.appendingPathComponent("screen.mov")
        try await ImportFixtures.writeTwoTrackMovie(at: movie)
        let probe = try await ImportedRecording.probe(movie)
        #expect(probe.audioTrackCount == 2)
        #expect(abs((probe.durationSeconds ?? 0) - 2) < 0.1)
        #expect(probe.sampleRate == 48_000)
    }

    @Test func aVoiceOnTheSecondAudioTrackIsImported() async throws {
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let movie = dir.appendingPathComponent("screen.mov"), out = dir.appendingPathComponent("out.wav")
        try await ImportFixtures.writeTwoTrackMovie(at: movie)
        try await ImportedRecording.extractMono(from: movie, to: out)
        let m = try ImportFixtures.measure(out)
        #expect(m.rms > 0.05, "the second track's voice is in the mix, never only the silent first track")
        #expect(abs(m.frames - 96_000) < 2_000)
    }

    @Test func noAudioTrackIsToldFromNoMediaAtAll() {
        #expect(ImportedRecording.noAudioVerdict(name: "a.mov", readable: false, hasAnyTrack: false)
                == .unreadable("a.mov", reason: "not a format macOS can read"))
        #expect(ImportedRecording.noAudioVerdict(name: "a.mov", readable: false, hasAnyTrack: true) == .noAudioTrack("a.mov"))
        #expect(ImportedRecording.noAudioVerdict(name: "a.mov", readable: true, hasAnyTrack: false) == .noAudioTrack("a.mov"))
    }

    // MARK: The decode-and-write: never a shorter file that looks complete

    /// A source that hands out `buffers`, then stops — completed, or failed with `failure`.
    private func source(_ buffers: [[Int16]], starts: Bool = true, failure: String? = nil,
                        onNext: @escaping (Int) -> Void = { _ in }) -> PCMSource {
        var left = buffers[...], served = 0
        return PCMSource(start: { starts }, next: {
            // A reader that refused to start is never read: what it would hand out is not the file.
            if !starts { Issue.record("read after the reader refused to start") }
            guard let next = left.popFirst() else { return nil }
            served += 1
            onNext(served)
            return next
        }, failure: { failure })
    }

    private let tone: [Int16] = (0..<4_800).map { Int16(truncatingIfNeeded: $0 * 7) }

    @Test func aReaderThatDoesNotStartIsRefused() throws {
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: ImportError.unreadable("a.mov", reason: "damaged")) {
            try ImportedRecording.writeMono(source([tone], starts: false, failure: "damaged"), to: dir.appendingPathComponent("o.wav"),
                                            sampleRate: 48_000, name: "a.mov", token: ImportToken())
        }
    }

    @Test func aDecodeThatStopsPartWayIsRefused() throws {
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: ImportError.unreadable("a.mov", reason: "truncated")) {
            try ImportedRecording.writeMono(source([tone, tone], failure: "truncated"), to: dir.appendingPathComponent("o.wav"),
                                            sampleRate: 48_000, name: "a.mov", token: ImportToken())
        }
    }

    @Test func aFileOfUnknownLengthIsStoppedAtTheLimit() throws {
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: ImportError.tooLong("a.mov", hours: nil)) {
            try ImportedRecording.writeMono(source([tone, tone, tone]), to: dir.appendingPathComponent("o.wav"), sampleRate: 48_000,
                                            name: "a.mov", token: ImportToken(), maxSamples: 2 * 4_800)
        }
        #expect(try ImportedRecording.writeMono(source([tone, tone]), to: dir.appendingPathComponent("p.wav"), sampleRate: 48_000,
                                                name: "a.mov", token: ImportToken(), maxSamples: 2 * 4_800) == 2 * 4_800)
    }

    @Test func noSamplesAtAllIsEmptyAudio() throws {
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: ImportError.emptyAudio("a.mov")) {
            try ImportedRecording.writeMono(source([]), to: dir.appendingPathComponent("o.wav"), sampleRate: 48_000, name: "a.mov",
                                            token: ImportToken())
        }
    }

    @Test func aWriteTheDiskRefusedIsRefused() throws {
        struct DiskFull: Error {}
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        var writer: WavFileWriter?
        // The second buffer's write fails, as on a full disk.
        let failing = source([tone, tone, tone], onNext: { n in if n == 2 { writer?.noteWriteFailure(DiskFull(), context: "test") } })
        #expect(throws: ImportError.writeFailed("a.mov")) {
            try ImportedRecording.writeMono(failing, to: dir.appendingPathComponent("o.wav"), sampleRate: 48_000, name: "a.mov",
                                            token: ImportToken(), configureWriter: { writer = $0 })
        }
    }

    @Test func moreThanTheWAVHoldsIsRefusedNotClamped() throws {
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        // A writer that holds 1 000 samples, handed 9 600: written, it would be a shorter recording that looks complete.
        #expect(throws: ImportError.tooLong("a.mov", hours: nil)) {
            try ImportedRecording.writeMono(source([tone, tone]), to: dir.appendingPathComponent("o.wav"), sampleRate: 48_000,
                                            name: "a.mov", token: ImportToken(), configureWriter: { $0.dataCapacityBytes = 2_000 })
        }
        let ok = try ImportedRecording.writeMono(source([tone, tone]), to: dir.appendingPathComponent("p.wav"), sampleRate: 48_000,
                                                 name: "a.mov", token: ImportToken())
        #expect(ok == 9_600)
        #expect(try ImportFixtures.measure(dir.appendingPathComponent("p.wav")).frames == 9_600)
    }

    @Test func aStoppedImportStopsAtItsNextBuffer() throws {
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let token = ImportToken()
        #expect(throws: ImportCancelled.self) {
            try ImportedRecording.writeMono(source([tone, tone, tone], onNext: { n in if n == 2 { token.cancel() } }),
                                            to: dir.appendingPathComponent("o.wav"), sampleRate: 48_000, name: "a.mov", token: token)
        }
    }

    @Test func theWriteReportsItsProgressToTheStallWatch() throws {
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let token = ImportToken()
        // A slow decode — each buffer 150 ms — is progress, never a stall.
        _ = try ImportedRecording.writeMono(source([tone, tone, tone], onNext: { _ in Thread.sleep(forTimeInterval: 0.15) }),
                                            to: dir.appendingPathComponent("o.wav"), sampleRate: 48_000, name: "a.mov", token: token)
        #expect(token.awakeSecondsSinceProgress() < 0.3, "the last buffer was noted")
    }

    @Test func theStallWindowStartsWithTheWatchNotBeforeIt() async throws {
        let token = ImportToken()
        try await Task.sleep(for: .milliseconds(400))   // the probe and the folder read took this long
        let value = try await ImportedRecording.watched("a.mov", token: token, stallSeconds: 0.3) {
            try await Task.sleep(for: .milliseconds(100))
            return 3
        }
        #expect(value == 3 && !token.isCancelled)
    }

    @Test func aFileThatStopsAnsweringIsNamedAndStopped() async throws {
        let token = ImportToken()
        let started = ContinuousClock.now
        await #expect(throws: ImportError.notAnswering("a.mov")) {
            try await ImportedRecording.watched("a.mov", token: token, stallSeconds: 0.3) {
                try? await Task.sleep(for: .seconds(20))   // a read that never returns
                return 1
            }
        }
        #expect(started.duration(to: .now) < .seconds(5))
        #expect(token.isCancelled, "the abandoned extraction stops at its next buffer")
        // Progress keeps it going: a body that keeps reporting runs past the stall bound.
        let busy = ImportToken()
        let value = try await ImportedRecording.watched("b.mov", token: busy, stallSeconds: 0.3) {
            for _ in 0..<10 { busy.noteProgress(); try await Task.sleep(for: .milliseconds(80)) }
            return 7
        }
        #expect(value == 7 && !busy.isCancelled)
    }

    // MARK: The archive split: never a damaged archive split short

    private func stereo(_ frames: Int) -> [Int16] { (0..<frames * 2).map { Int16(truncatingIfNeeded: $0) } }

    @Test func aDamagedArchiveIsNeverSplitShort() throws {
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: AudioSourceResolverError.decodeFailed(fileName: "101500-x.m4a", reason: "no start")) {
            try AudioSourceResolver.split(source([stereo(100)], starts: false, failure: "no start"), fileName: "101500-x.m4a",
                                          sampleRate: 48_000, outputDirectory: dir, wantLocal: true, wantRemote: true)
        }
        #expect(throws: AudioSourceResolverError.decodeFailed(fileName: "101500-x.m4a", reason: "truncated")) {
            try AudioSourceResolver.split(source([stereo(100), stereo(100)], failure: "truncated"), fileName: "101500-x.m4a",
                                          sampleRate: 48_000, outputDirectory: dir, wantLocal: true, wantRemote: true)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty, "no split file left of a failed split")
        let split = try AudioSourceResolver.split(source([stereo(100), stereo(50)]), fileName: "101500-x.m4a", sampleRate: 48_000,
                                                  outputDirectory: dir, wantLocal: true, wantRemote: true)
        #expect(try ImportFixtures.measure(try #require(split.local)).frames == 150)
        #expect(try ImportFixtures.measure(try #require(split.remote)).frames == 150)
    }

    @Test func aFullDiskDuringASplitIsSaidAsTheDiskNotTheFile() throws {
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        // The write fails and the split stops reading: the reader then says it stopped short too. The disk is the cause.
        #expect(throws: AudioSourceResolverError.writeFailed(fileName: "101500-x.m4a")) {
            try AudioSourceResolver.split(source([stereo(100), stereo(100)], failure: "the reader was still reading"),
                                          fileName: "101500-x.m4a", sampleRate: 48_000, outputDirectory: dir, wantLocal: true,
                                          wantRemote: true, configureWriter: { $0.dataCapacityBytes = 100 })
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    @Test func aRecoverySplitKeepsWhatItReadOfADamagedArchive() throws {
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        var kept: (frames: Int, reason: String)?
        let split = try AudioSourceResolver.split(source([stereo(100), stereo(50)], failure: "Cannot Decode"), fileName: "101500-x.m4a",
                                                  sampleRate: 48_000, outputDirectory: dir, wantLocal: true, wantRemote: true,
                                                  keepReadable: { kept = ($0, $1) })
        #expect(kept?.frames == 150 && kept?.reason == "Cannot Decode")
        #expect(try ImportFixtures.measure(try #require(split.local)).frames == 150)
        #expect(try ImportFixtures.measure(try #require(split.remote)).frames == 150)
        // Nothing read is nothing kept: still a failure.
        let empty = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: empty) }
        #expect(throws: AudioSourceResolverError.decodeFailed(fileName: "101500-x.m4a", reason: "Cannot Decode")) {
            try AudioSourceResolver.split(source([], failure: "Cannot Decode"), fileName: "101500-x.m4a", sampleRate: 48_000,
                                          outputDirectory: empty, wantLocal: true, wantRemote: true, keepReadable: { _, _ in })
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: empty.path).isEmpty)
        // A throw part-way (a buffer that could not be copied) is kept the same way.
        let thrown = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: thrown) }
        var calls = 0
        let throwing = PCMSource(start: { true }, next: {
            calls += 1
            if calls == 2 { throw PCMSourceError.copyFailed(-1) }
            return calls == 1 ? (0..<200).map { Int16($0) } : nil
        }, failure: { nil })
        var reason: String?
        _ = try AudioSourceResolver.split(throwing, fileName: "101500-x.m4a", sampleRate: 48_000, outputDirectory: thrown,
                                          wantLocal: true, wantRemote: true, keepReadable: { _, why in reason = why })
        #expect(reason == PCMSourceError.copyFailed(-1).localizedDescription)
    }

    @Test func aRealDamagedArchiveIsRefusedWholeAndKeptInPartForRecovery() async throws {
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let archive = dir.appendingPathComponent("101500-x.m4a")
        try ImportFixtures.writeDamagedArchive(at: archive)
        // The reader's own status is what tells the damage: its buffers simply end.
        let out = dir.appendingPathComponent("out")
        await #expect(throws: AudioSourceResolverError.self) {
            _ = try await AudioSourceResolver.splitChannels(stereoAac: archive, outputDirectory: out)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty, "never split short")
        let kept = try await AudioSourceResolver.splitChannelsKeepingReadable(stereoAac: archive, outputDirectory: out)
        let truncated = try #require(kept.truncated)
        #expect(truncated.readableSeconds > 10 && truncated.readableSeconds < 50, "\(truncated)")
        #expect(abs((truncated.expectedSeconds ?? 0) - 60) < 0.5)
        let frames = try ImportFixtures.measure(kept.remote).frames
        #expect(abs(Double(frames) / 48_000 - truncated.readableSeconds) < 0.01)
        // The undamaged file splits whole, with nothing to say.
        let whole = dir.appendingPathComponent("101501-y.m4a")
        try ImportFixtures.writeTone(at: whole, seconds: 5, amplitudes: [0.3, 0.3], aac: true, noise: 0.2)
        #expect(try await AudioSourceResolver.splitChannelsKeepingReadable(stereoAac: whole, outputDirectory: out).truncated == nil)
    }

    @Test func aStoppedSplitLeavesNothing() throws {
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        var calls = 0
        #expect(throws: CancellationError.self) {
            try AudioSourceResolver.split(source([stereo(100), stereo(100)]), fileName: "101500-x.m4a", sampleRate: 48_000,
                                          outputDirectory: dir, wantLocal: true, wantRemote: true, onBuffer: { calls += 1; return calls < 2 })
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    @Test func aSplitTheWAVCannotHoldIsRefused() throws {
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: AudioSourceResolverError.writeFailed(fileName: "101500-x.m4a")) {
            try AudioSourceResolver.split(source([stereo(100), stereo(100)]), fileName: "101500-x.m4a", sampleRate: 48_000,
                                          outputDirectory: dir, wantLocal: true, wantRemote: true,
                                          configureWriter: { $0.dataCapacityBytes = 100 })
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    // MARK: Work files

    @Test func aThrowAfterTheStreamsWereWrittenLeavesNothing() async throws {
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("101500-standup.m4a")
        try ImportFixtures.writeTone(at: source, amplitudes: [0.2, 0.4], aac: true)
        let plan = ImportPlan.make(source: source, recordingRoot: dir.appendingPathComponent("rec"), now: Date(),
                                   mode: .parleyArchive, existingNames: [])
        // The mic stream's name is taken by a folder: the split succeeds, the second move fails.
        try FileManager.default.createDirectory(at: plan.micWAV, withIntermediateDirectories: true)
        await #expect(throws: (any Error).self) { try await ImportedRecording.writeStreams(for: plan) }
        let left = try FileManager.default.contentsOfDirectory(atPath: plan.dayFolder.path)
        #expect(left.isEmpty, "left behind: \(left)")
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test func theWorkFilesGoTheirIntermediatesTooButNeverTheSource() throws {
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let day = dir.appendingPathComponent("2026-03-04")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let plan = ImportPlan(source: dir.appendingPathComponent("101500-call.m4a"), dayFolder: day, baseName: "090807-call",
                              mode: .parleyArchive)
        // The split's intermediates carry the import's own name; the source's stem names someone else's file.
        let names = ["090807-call.wav", "090807-call_mic.wav", "090807-call_split_mic.wav", "090807-call_split_system.wav",
                     "101500-call_split_mic.wav", "090807-call.json", "090807-call.m4a"]
        for name in names { try Data("x".utf8).write(to: day.appendingPathComponent(name)) }
        ImportedRecording.removeWorkFiles(of: plan)
        #expect(try FileManager.default.contentsOfDirectory(atPath: day.path).sorted()
                == ["090807-call.json", "090807-call.m4a", "101500-call_split_mic.wav"],
                "a transcript, an archive and a file this import never named are not work files")

        // A single stream writes one WAV: a mic WAV under its name is not its own.
        let single = ImportPlan(source: dir.appendingPathComponent("x.mp3"), dayFolder: day, baseName: "090900-x", mode: .singleStream)
        for name in ["090900-x.wav", "090900-x_mic.wav", "090900-x_split_mic.wav"] {
            try Data("x".utf8).write(to: day.appendingPathComponent(name))
        }
        ImportedRecording.removeWorkFiles(of: single)
        #expect(!FileManager.default.fileExists(atPath: single.systemWAV.path))
        #expect(FileManager.default.fileExists(atPath: single.micWAV.path))
        #expect(FileManager.default.fileExists(atPath: day.appendingPathComponent("090900-x_split_mic.wav").path))

        // A source that happens to carry a work file's name (it sits in the day folder) is never removed.
        let own = ImportPlan(source: day.appendingPathComponent("090807-call.wav"), dayFolder: day, baseName: "090807-call",
                             mode: .singleStream)
        try Data("the user's".utf8).write(to: own.source)
        ImportedRecording.removeWorkFiles(of: own)
        #expect(FileManager.default.fileExists(atPath: own.source.path))
    }

    // MARK: The launch's sweep of an import left in flight

    @Test func theSweepRemovesAnUnfinishedImportsFilesOnly() throws {
        #expect(ImportRecord.sweepAction(transcriptExists: false) == .removeWorkFiles)
        #expect(ImportRecord.sweepAction(transcriptExists: true) == .keepWorkFiles)

        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let day = dir.appendingPathComponent("2026-03-04")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let plan = ImportPlan(source: dir.appendingPathComponent("call.mp3"), dayFolder: day, baseName: "090807-call", mode: .singleStream)
        try ImportRecord.write(ImportRecord(plan: plan), directory: dir)
        #expect(ImportRecord.read(directory: dir) == ImportRecord(plan: plan))
        #expect(ImportRecord.read(directory: dir)?.plan.mode == .singleStream)
        // An archive's record sweeps the archive's work files: the mode is recorded, not assumed.
        let archive = ImportPlan(source: dir.appendingPathComponent("101500-c.m4a"), dayFolder: day, baseName: "090808-c",
                                 mode: .parleyArchive)
        try ImportRecord.write(ImportRecord(plan: archive), directory: dir)
        try Data("x".utf8).write(to: archive.micWAV)
        #expect(ImportRecord.read(directory: dir)?.sweep() == .removeWorkFiles)
        #expect(!FileManager.default.fileExists(atPath: archive.micWAV.path))
        try ImportRecord.write(ImportRecord(plan: plan), directory: dir)
        try Data("x".utf8).write(to: plan.systemWAV)
        #expect(ImportRecord(plan: plan).sweep() == .removeWorkFiles)
        #expect(!FileManager.default.fileExists(atPath: plan.systemWAV.path))

        try Data("x".utf8).write(to: plan.systemWAV)
        try Data("{}".utf8).write(to: plan.transcript)
        #expect(ImportRecord(plan: plan).sweep() == .keepWorkFiles)
        #expect(FileManager.default.fileExists(atPath: plan.systemWAV.path), "a transcript names it")
        ImportRecord.delete(directory: dir)
        #expect(ImportRecord.read(directory: dir) == nil)
    }

    @Test func theSummaryDatesAnImportByTheFilesOwnDate() {
        let path = URL(fileURLWithPath: "/nonexistent/x.json")
        let date = MeetingSummarizer.resolveRecordingDate(
            metadata: ["recorded_at": "2026-12-16T10:00:00Z", "import": ["source_created": "2025-02-03T04:05:06Z"]], transcriptPath: path)
        #expect(date == ISO8601DateFormatter().date(from: "2025-02-03T04:05:06Z"))
        let recorded = MeetingSummarizer.resolveRecordingDate(metadata: ["recorded_at": "2026-12-16T10:00:00Z", "import": [:]],
                                                              transcriptPath: path)
        #expect(recorded == ISO8601DateFormatter().date(from: "2026-12-16T10:00:00Z"))
    }

    @Test func probeReadsTheFirstAudioTrack() async throws {
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let wav = dir.appendingPathComponent("mono.wav"), m4a = dir.appendingPathComponent("101500-call.m4a")
        try ImportFixtures.writeTone(at: wav, amplitudes: [0.3])
        try ImportFixtures.writeTone(at: m4a, amplitudes: [0, 0.3], aac: true)
        let mono = try await ImportedRecording.probe(wav)
        #expect(mono.channelCount == 1 && !mono.isAAC)
        #expect(mono.created != nil)
        let stereo = try await ImportedRecording.probe(m4a)
        #expect(stereo.channelCount == 2 && stereo.isAAC)
    }

    @Test func probeRefusesWhatHasNoAudio() async throws {
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        await #expect(throws: ImportError.notFound("gone.wav")) { try await ImportedRecording.probe(dir.appendingPathComponent("gone.wav")) }

        let text = dir.appendingPathComponent("notes.mp3")
        try Data("not audio".utf8).write(to: text)
        await #expect { try await ImportedRecording.probe(text) } throws: { error in
            if case ImportError.unreadable("notes.mp3", _)? = error as? ImportError { return true }
            return false
        }

        let movie = dir.appendingPathComponent("silent film.mov")
        try await ImportFixtures.writeMovie(at: movie)
        await #expect(throws: ImportError.noAudioTrack("silent film.mov")) { try await ImportedRecording.probe(movie) }
    }

    @Test func aStereoFileIsMixedToOneStream() async throws {
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("interview.wav"), out = dir.appendingPathComponent("out.wav")
        try ImportFixtures.writeTone(at: source, seconds: 1.5, rate: 44_100, amplitudes: [0, 0.4])
        try await ImportedRecording.extractMono(from: source, to: out)
        let m = try ImportFixtures.measure(out)
        #expect(m.channels == 1 && m.rate == 48_000)
        #expect(abs(m.frames - 72_000) < 2_000)
        #expect(m.rms > 0.05, "the right channel's voice is in the mix")
    }

    @Test func aVideosAudioIsExtracted() async throws {
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let tone = dir.appendingPathComponent("tone.m4a"), movie = dir.appendingPathComponent("meeting.mov")
        try ImportFixtures.writeTone(at: tone, amplitudes: [0.3], aac: true)
        try await ImportFixtures.writeMovie(at: movie, audioFrom: tone)
        let out = dir.appendingPathComponent("out.wav")
        try await ImportedRecording.extractMono(from: movie, to: out)
        let m = try ImportFixtures.measure(out)
        #expect(m.frames > 48_000 && m.rms > 0.05)
    }

    @Test func aParleyArchiveIsSplitIntoItsTwoStreams() async throws {
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("101500-standup.m4a")
        try ImportFixtures.writeTone(at: source, amplitudes: [0, 0.4], aac: true)   // L = mic silent, R = system
        let plan = ImportPlan.make(source: source, recordingRoot: dir.appendingPathComponent("rec"), now: Date(),
                                   mode: .parleyArchive, existingNames: [])
        let streams = try await ImportedRecording.writeStreams(for: plan)
        #expect(streams.system == plan.systemWAV && streams.mic == plan.micWAV)
        #expect(try ImportFixtures.measure(plan.systemWAV).rms > 0.05)
        #expect(try ImportFixtures.measure(plan.micWAV).rms < 0.01)
        let left = try FileManager.default.contentsOfDirectory(atPath: plan.dayFolder.path).sorted()
        #expect(left == [plan.systemWAV.lastPathComponent, plan.micWAV.lastPathComponent].sorted(), "no split leftovers")
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test func aFailedExtractionLeavesNothingBehind() async throws {
        let dir = try ImportFixtures.makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let movie = dir.appendingPathComponent("film.mov")
        try await ImportFixtures.writeMovie(at: movie)
        let plan = ImportPlan.make(source: movie, recordingRoot: dir.appendingPathComponent("rec"), now: Date(),
                                   mode: .singleStream, existingNames: [])
        await #expect(throws: ImportError.noAudioTrack("film.mov")) { try await ImportedRecording.writeStreams(for: plan) }
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: plan.dayFolder.path)) ?? []).isEmpty)
        #expect(FileManager.default.fileExists(atPath: movie.path))
    }

    @Test func theImportStampSaysWhereTheRecordingCameFrom() throws {
        let plan = ImportPlan(source: URL(fileURLWithPath: "/x/call.mp3"), dayFolder: URL(fileURLWithPath: "/r/2026-03-04"),
                              baseName: "090807-call", mode: .singleStream)
        let probe = ImportedRecording.Probe(channelCount: 2, isAAC: false, created: Date(timeIntervalSince1970: 0), modified: nil)
        let entry = ImportedRecording.importDictionary(plan: plan, probe: probe, importedAt: Date(timeIntervalSince1970: 86_400))
        #expect(entry["source_name"] as? String == "call.mp3")
        #expect(entry["mode"] as? String == "single_stream")
        #expect(entry["source_created"] as? String == "1970-01-01T00:00:00Z")
        #expect(entry["source_modified"] == nil, "a date the file system did not give is left out")
        #expect(entry["imported_at"] as? String == "1970-01-02T00:00:00Z")
        #expect(entry["source_channels"] as? Int == 2)
        #expect(entry["source_audio_tracks"] as? Int == 1)
    }
}

/// The import through the coordinator: phases, the finished recording's files, the presentation, the refusals.
@MainActor
@Suite struct RecordingCoordinatorImportTests {
    private func dayFolder(_ h: Harness) -> URL {
        URL(fileURLWithPath: h.config.config.recordingDirectory).appendingPathComponent(ImportPlan.dayAndTime(Date()).day)
    }

    @Test func aFileBecomesANormalRecording() async throws {
        let h = try Harness(); defer { try? FileManager.default.removeItem(at: h.tmp) }
        h.runner.engineFactoryForTesting = { _ in (FakeEngine(), FakeDiarizer()) }
        let source = h.tmp.appendingPathComponent("team sync.wav")
        try ImportFixtures.writeTone(at: source, amplitudes: [0.3])
        let original = try Data(contentsOf: source)

        let json = try #require(await h.coordinator.importRecording(from: source))
        #expect(json.deletingLastPathComponent().lastPathComponent == dayFolder(h).lastPathComponent)
        #expect(json.lastPathComponent.hasSuffix("-team sync.json"))
        let base = json.deletingPathExtension().lastPathComponent
        let files = try FileManager.default.contentsOfDirectory(atPath: json.deletingLastPathComponent().path)
        #expect(files.contains(base + ".m4a"), "archived as a recording is")
        #expect(!files.contains(base + ".wav"), "the work WAV is gone once archived")
        #expect(try Data(contentsOf: source) == original, "the user's file is never touched")
        #expect(h.presented.value == [json], "the rename dialog (and the auto-summary after it)")
        #expect(h.notified.value.count == 1 && !h.notified.value[0].title.contains("Couldn"))
        #expect(h.appState.isIdle && h.appState.errorMessage == nil)
        #expect(h.appState.lastJsonPath == json.path)

        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: Any])
        let metadata = try #require(root["metadata"] as? [String: Any])
        #expect((metadata["import"] as? [String: Any])?["source_name"] as? String == "team sync.wav")
        #expect((metadata["audio_files"] as? [String]) == [base + ".m4a"])
        #expect(!((root["segments"] as? [[String: Any]]) ?? []).isEmpty)
    }

    @Test func aParleyArchiveComesBackWithBothSides() async throws {
        let h = try Harness(); defer { try? FileManager.default.removeItem(at: h.tmp) }
        h.runner.engineFactoryForTesting = { _ in (FakeEngine(), FakeDiarizer()) }
        let source = h.tmp.appendingPathComponent("101500-standup.m4a")
        try ImportFixtures.writeTone(at: source, amplitudes: [0.3, 0.3], aac: true)

        let json = try #require(await h.coordinator.importRecording(from: source))
        #expect(json.lastPathComponent.hasSuffix("-standup.json"))
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: Any])
        let metadata = try #require(root["metadata"] as? [String: Any])
        #expect((metadata["import"] as? [String: Any])?["mode"] as? String == "parley_archive")
        let sources = Set(((root["segments"] as? [[String: Any]]) ?? []).compactMap { $0["source"] as? String })
        #expect(sources == ["local", "remote"])
        let files = try FileManager.default.contentsOfDirectory(atPath: json.deletingLastPathComponent().path)
        #expect(files.contains(json.deletingPathExtension().lastPathComponent + ".m4a"))
        #expect(!files.contains { $0.hasSuffix(".wav") })
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test func aVideoWithNoSoundIsRefusedAndSaysSo() async throws {
        let h = try Harness(); defer { try? FileManager.default.removeItem(at: h.tmp) }
        h.runner.engineFactoryForTesting = { _ in (FakeEngine(), FakeDiarizer()) }
        let movie = h.tmp.appendingPathComponent("screen.mov")
        try await ImportFixtures.writeMovie(at: movie)

        #expect(await h.coordinator.importRecording(from: movie) == nil)
        #expect(h.appState.isIdle)
        #expect(h.appState.errorMessage?.contains("no audio track") == true)
        #expect(h.notified.value.last?.title.contains("Couldn") == true)
        #expect(h.presented.value.isEmpty)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: dayFolder(h).path)) ?? []).isEmpty)
    }

    @Test func aFailedTranscriptionSaysSoAndLeavesNoWorkFiles() async throws {
        struct EngineDown: Error {}
        let h = try Harness(); defer { try? FileManager.default.removeItem(at: h.tmp) }
        h.runner.engineFactoryForTesting = { _ in throw EngineDown() }
        let source = h.tmp.appendingPathComponent("call.wav")
        try ImportFixtures.writeTone(at: source, amplitudes: [0.3])

        #expect(await h.coordinator.importRecording(from: source) == nil)
        #expect(h.appState.isIdle && h.appState.errorMessage?.contains("call.wav") == true)
        #expect(ImportRecord.read(directory: h.tmp) == nil, "the record goes once the failure is cleaned up")
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: dayFolder(h).path)) ?? []).isEmpty)
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test func onlyFromIdle() async throws {
        let h = try Harness(); defer { try? FileManager.default.removeItem(at: h.tmp) }
        let source = h.tmp.appendingPathComponent("call.wav")
        try ImportFixtures.writeTone(at: source, amplitudes: [0.3])
        for phase in [AppState.Phase.recording(since: Date()), .transcribing(progress: "Transcribing…")] {
            h.appState.phase = phase
            #expect(h.coordinator.importBlockedReason != nil)
            #expect(await h.coordinator.importRecording(from: source) == nil)
            #expect(h.appState.phase == phase, "a refusal never touches the phase")
        }
        #expect(h.notified.value.count == 2, "each refusal is said")
        #expect(h.notified.value.allSatisfy { $0.title.contains("Couldn") })
        #expect(!FileManager.default.fileExists(atPath: dayFolder(h).path))
        h.appState.phase = .idle
        #expect(h.coordinator.importBlockedReason == nil)
    }

    @Test func aStartInFlightTheRecoveryAndTheNamingDialogEachBlockAnImport() async throws {
        let h = try Harness(); defer { try? FileManager.default.removeItem(at: h.tmp) }
        let source = h.tmp.appendingPathComponent("call.wav")
        try ImportFixtures.writeTone(at: source, amplitudes: [0.3])
        h.coordinator.announceStart()
        #expect(h.coordinator.importBlockedReason == "Not while recording")
        #expect(await h.coordinator.importRecording(from: source) == nil)

        let r = try Harness(launchRecoveryPending: true); defer { try? FileManager.default.removeItem(at: r.tmp) }
        #expect(r.coordinator.importBlockedReason?.contains("recovered") == true)
        #expect(await r.coordinator.importRecording(from: source) == nil)

        // Item 6: a Record being named would stop the import it let start.
        let n = try Harness(); defer { try? FileManager.default.removeItem(at: n.tmp) }
        n.coordinator.isNamingRecording = { true }
        #expect(n.coordinator.importBlockedReason == "Not while a recording is being named")
        #expect(await n.coordinator.importRecording(from: source) == nil)
        #expect(n.notified.value.count == 1 && n.notified.value[0].body.contains("named"))
        #expect(n.appState.isIdle)

        // One import at a time: one finishing in the background behind a recording, the phase idle again, still counts.
        let b = try Harness(); defer { try? FileManager.default.removeItem(at: b.tmp) }
        let background = ImportJob(source: source)
        background.ownsPhase = false
        b.coordinator.importJob = background
        #expect(b.appState.isIdle && !b.coordinator.isImporting)
        #expect(b.coordinator.importBlockedReason == "Wait until the current transcription finishes")
    }

    @Test func thePhaseIsTakenBeforeTheFirstAwait() async throws {
        let h = try Harness(); defer { try? FileManager.default.removeItem(at: h.tmp) }
        let gate = ImportGate()
        h.coordinator.importProbe = { _ in await gate.wait(); throw ImportError.noAudioTrack("x.wav") }
        let task = Task { await h.coordinator.importRecording(from: h.tmp.appendingPathComponent("x.wav")) }
        await Harness.until { h.coordinator.isImporting }
        #expect(h.coordinator.isImporting)
        #expect(h.appState.isTranscribing, "taken before the probe's await: no Start gets in meanwhile")
        #expect(h.coordinator.importBlockedReason != nil)
        await gate.open()
        #expect(await task.value == nil)
        #expect(h.appState.isIdle && !h.coordinator.isImporting)
    }

    @Test func aFileThatDoesNotAnswerIsRefusedAsSuch() async throws {
        let h = try Harness(); defer { try? FileManager.default.removeItem(at: h.tmp) }
        h.coordinator.importProbeBound = .milliseconds(200)
        h.coordinator.importProbe = { _ in try await Task.sleep(for: .seconds(30)); throw ImportError.noAudioTrack("x") }
        #expect(await h.coordinator.importRecording(from: h.tmp.appendingPathComponent("far away.wav")) == nil)
        #expect(h.appState.errorMessage == ImportError.notAnswering("far away.wav").localizedDescription)
        #expect(h.appState.isIdle)
    }

    @Test func aRecordingFolderThatDoesNotAnswerIsRefused() async throws {
        let h = try Harness(); defer { try? FileManager.default.removeItem(at: h.tmp) }
        h.runner.engineFactoryForTesting = { _ in (FakeEngine(), FakeDiarizer()) }
        let source = h.tmp.appendingPathComponent("call.wav")
        try ImportFixtures.writeTone(at: source, amplitudes: [0.3])
        h.coordinator.folderReadDeadline = .milliseconds(200)
        h.diskReadHook.value = { Thread.sleep(forTimeInterval: 1.5) }
        #expect(await h.coordinator.importRecording(from: source) == nil)
        #expect(h.appState.errorMessage?.contains("isn’t answering") == true)
        #expect(h.presented.value.isEmpty)
        h.diskReadHook.value = nil
        try? await Task.sleep(for: .seconds(1.6))   // the hung read ends before the folder is looked at
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: dayFolder(h).path)) ?? []).isEmpty)
    }

    @Test func notEnoughSpaceAndTooLongAreRefusedBeforeAnythingIsWritten() async throws {
        let h = try Harness(); defer { try? FileManager.default.removeItem(at: h.tmp) }
        h.runner.engineFactoryForTesting = { _ in (FakeEngine(), FakeDiarizer()) }
        let source = h.tmp.appendingPathComponent("call.wav")
        try ImportFixtures.writeTone(at: source, amplitudes: [0.3])
        h.freeBytes.value = 50_000_000
        #expect(await h.coordinator.importRecording(from: source) == nil)
        #expect(h.appState.errorMessage?.contains("MB free") == true)

        h.freeBytes.value = Int.max
        let real = try await ImportedRecording.probe(source)
        h.coordinator.importProbe = { _ in
            ImportedRecording.Probe(channelCount: 1, isAAC: false, created: nil, modified: nil, audioTrackCount: 1,
                                    durationSeconds: 13 * 3600, sampleRate: real.sampleRate)
        }
        #expect(await h.coordinator.importRecording(from: source) == nil)
        #expect(h.appState.errorMessage?.contains("13.0 hours long") == true)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: dayFolder(h).path)) ?? []).isEmpty)
    }

    @Test func aTwoTrackVideoImportsBothTracks() async throws {
        let h = try Harness(); defer { try? FileManager.default.removeItem(at: h.tmp) }
        h.runner.engineFactoryForTesting = { _ in (FakeEngine(), FakeDiarizer()) }
        let movie = h.tmp.appendingPathComponent("screen.mov")
        try await ImportFixtures.writeTwoTrackMovie(at: movie)
        let json = try #require(await h.coordinator.importRecording(from: movie))
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: Any])
        let stamp = try #require((root["metadata"] as? [String: Any])?["import"] as? [String: Any])
        #expect(stamp["source_audio_tracks"] as? Int == 2)
        #expect(stamp["mode"] as? String == "single_stream")
        #expect(h.runner.folderReads === h.coordinator.folderReads, "the transcript's reads and writes go through the coordinator's reader")
        #expect(ImportRecord.read(directory: h.tmp) == nil, "the import's record is gone once it ended")
    }

    @Test func workFilesAreKeptOnceATranscriptNamesThem() async throws {
        struct LateFailure: Error {}
        let h = try Harness(); defer { try? FileManager.default.removeItem(at: h.tmp) }
        let source = h.tmp.appendingPathComponent("call.wav")
        try ImportFixtures.writeTone(at: source, amplitudes: [0.3])
        let now = Date()
        let day = dayFolder(h), base = ImportPlan.dayAndTime(now).time + "-call"
        // The run fails after its transcript landed (a write past its bound): the transcript names the WAV.
        h.runner.engineFactoryForTesting = { _ in
            try Data("{}".utf8).write(to: day.appendingPathComponent(base + ".json"))
            throw LateFailure()
        }
        #expect(await h.coordinator.importRecording(from: source, now: now) == nil)
        #expect(FileManager.default.fileExists(atPath: day.appendingPathComponent(base + ".wav").path))
    }

    @Test func theStorageLimitRunsAfterASingleStreamImport() async throws {
        let h = try Harness(); defer { try? FileManager.default.removeItem(at: h.tmp) }
        h.runner.engineFactoryForTesting = { _ in (FakeEngine(), FakeDiarizer()) }
        h.config.update { $0.audioArchiveLimitHours = 1 }
        let root = URL(fileURLWithPath: h.config.config.recordingDirectory)
        let oldDay = root.appendingPathComponent("2020-01-01")
        try FileManager.default.createDirectory(at: oldDay, withIntermediateDirectories: true)
        let old = oldDay.appendingPathComponent("101500-old.m4a")
        FileManager.default.createFile(atPath: old.path, contents: nil)
        let handle = try FileHandle(forWritingTo: old)
        try handle.truncate(atOffset: 60_000_000)   // two hours at 64 kbit/s, sparse
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: old.path)
        let source = h.tmp.appendingPathComponent("call.wav")
        try ImportFixtures.writeTone(at: source, amplitudes: [0.3])

        let json = try #require(await h.coordinator.importRecording(from: source))
        await Harness.until(within: 5) { !FileManager.default.fileExists(atPath: old.path) }
        #expect(!FileManager.default.fileExists(atPath: old.path), "the oldest archive goes, as after a recording")
        #expect(FileManager.default.fileExists(atPath: json.deletingPathExtension().path + ".m4a"), "never the import's own")
    }

    // MARK: A meeting comes first

    @Test func anExtractionWithNoProgressIsCalledNotAnswering() async throws {
        let h = try Harness(); defer { try? FileManager.default.removeItem(at: h.tmp) }
        h.runner.engineFactoryForTesting = { _ in (FakeEngine(), FakeDiarizer()) }
        h.coordinator.importStallBound = .zero   // no buffer within no time at all: the watch fires at once
        let source = h.tmp.appendingPathComponent("call.wav")
        try ImportFixtures.writeTone(at: source, amplitudes: [0.3])
        #expect(await h.coordinator.importRecording(from: source) == nil)
        #expect(h.appState.errorMessage == ImportError.notAnswering("call.wav").localizedDescription)
    }

    @Test func aRecordWaitsForTheStoppedImportsCleanupBeforeItStarts() async throws {
        let h = try Harness(); defer { try? FileManager.default.removeItem(at: h.tmp) }
        h.runner.engineFactoryForTesting = { _ in (FakeEngine(), FakeDiarizer()) }
        h.coordinator.importStopBound = .seconds(5)
        let source = h.tmp.appendingPathComponent("call.wav")
        try ImportFixtures.writeTone(at: source, amplitudes: [0.3])
        let gate = ImportGate()
        h.coordinator.importProbe = { url in await gate.wait(); return try await ImportedRecording.probe(url) }
        let task = Task { await h.coordinator.importRecording(from: source) }
        await Harness.until { h.coordinator.isImporting }
        // The import gets going again only well after the Record began: a start that did not wait for it would reach the
        // helper first.
        Task { try? await Task.sleep(for: .milliseconds(300)); await gate.open() }
        let coordinator = h.coordinator
        var importLeftAtHelperStart: Bool?
        h.client.onStart = { importLeftAtHelperStart = coordinator.importJob != nil }
        #expect(await h.coordinator.startRecording(sessionName: "Standup", microphoneDeviceId: "mic-1"))
        #expect(importLeftAtHelperStart == false, "the stopped import had removed its files before the helper started")
        #expect(await task.value == nil)
    }

    @Test func aRecordStopsAnImportStillPreparingAndSaysSo() async throws {
        let h = try Harness(); defer { try? FileManager.default.removeItem(at: h.tmp) }
        h.runner.engineFactoryForTesting = { _ in (FakeEngine(), FakeDiarizer()) }
        h.coordinator.importStopBound = .milliseconds(300)
        let source = h.tmp.appendingPathComponent("call.wav")
        try ImportFixtures.writeTone(at: source, amplitudes: [0.3])
        let gate = ImportGate()
        h.coordinator.importProbe = { url in await gate.wait(); return try await ImportedRecording.probe(url) }
        let task = Task { await h.coordinator.importRecording(from: source) }
        await Harness.until { h.coordinator.isImporting }

        #expect(await h.coordinator.startRecording(sessionName: "Standup", microphoneDeviceId: "mic-1"), "the recording starts")
        #expect(h.appState.isRecording)
        #expect(h.notified.value.contains { $0.title == "File Transcription Stopped" && $0.body.contains("call.wav") })
        await gate.open()
        #expect(await task.value == nil)
        #expect(h.appState.isRecording, "the stopped import never touches the recording's phase")
        #expect(!h.notified.value.contains { $0.title.contains("Couldn") }, "stopped on purpose, never a failure")
        #expect(!(try FileManager.default.contentsOfDirectory(atPath: dayFolder(h).path)).contains { $0.contains("-call") })
        #expect(h.presented.value.isEmpty)
    }

    @Test func aRecordLetsAnImportAlreadyTranscribingFinishInTheBackground() async throws {
        let h = try Harness(); defer { try? FileManager.default.removeItem(at: h.tmp) }
        let gate = ImportGate()
        h.runner.engineFactoryForTesting = { _ in (ImportHeldEngine(gate: gate), FakeDiarizer()) }
        let source = h.tmp.appendingPathComponent("call.wav")
        try ImportFixtures.writeTone(at: source, amplitudes: [0.3])
        let task = Task { await h.coordinator.importRecording(from: source) }
        await Harness.until(within: 5) { h.appState.phase == .transcribing(progress: "Transcribing…") }

        #expect(ImportRecord.read(directory: h.tmp) != nil, "while it runs, the next launch could sweep it")
        #expect(await h.coordinator.startRecording(sessionName: "Standup", microphoneDeviceId: "mic-1"))
        #expect(h.notified.value.contains { $0.title == "Still Transcribing the File" })
        // In the background it is still work an exit would cut short, and its transcript is not to be renamed.
        #expect(h.coordinator.holdsWorkThePhaseDoesNotShow)
        let writing = try #require(h.coordinator.importJob?.plan?.transcript)
        #expect(h.coordinator.isSessionInFlight(transcript: writing))
        #expect(!h.coordinator.isSessionInFlight(transcript: writing.deletingLastPathComponent().appendingPathComponent("000000-other.json")))
        await gate.open()
        let json = try #require(await task.value, "its transcript is kept")
        #expect(h.notified.value.last?.body.hasSuffix("\n" + RecordingCoordinator.backgroundImportNote) == true,
                "the notice says no summary was made: \(String(describing: h.notified.value.last))")
        #expect(!h.coordinator.holdsWorkThePhaseDoesNotShow)
        #expect(FileManager.default.fileExists(atPath: json.path))
        #expect(h.appState.isRecording, "never the phase of the recording that took over")
        #expect(h.presented.value.isEmpty, "no rename dialog over the live recording")
        #expect(h.appState.lastJsonPath == json.path)
        #expect(ImportRecord.read(directory: h.tmp) == nil)
    }

    @Test func aRecordThePreflightRefusesLeavesTheImportRunning() async throws {
        let h = try Harness(); defer { try? FileManager.default.removeItem(at: h.tmp) }
        h.runner.engineFactoryForTesting = { _ in (FakeEngine(), FakeDiarizer()) }
        let source = h.tmp.appendingPathComponent("call.wav")
        try ImportFixtures.writeTone(at: source, amplitudes: [0.3])
        let gate = ImportGate()
        h.coordinator.importProbe = { url in await gate.wait(); return try await ImportedRecording.probe(url) }
        let task = Task { await h.coordinator.importRecording(from: source) }
        await Harness.until { h.coordinator.isImporting }

        h.freeBytes.value = 0   // the recording's disk check refuses
        #expect(await h.coordinator.startRecording(sessionName: "Standup", microphoneDeviceId: "mic-1") == false)
        #expect(h.coordinator.isImporting, "a start that never happened takes nothing from the import")
        #expect(!h.notified.value.contains { $0.title == "File Transcription Stopped" })
        h.freeBytes.value = .max
        await gate.open()
        #expect(await task.value != nil, "the import finishes")
    }

    @Test func quitWithARecordingStopsTheImportOnlyOnceConfirmed() async throws {
        let h = try Harness(); defer { try? FileManager.default.removeItem(at: h.tmp) }
        let gate = ImportGate()
        h.runner.engineFactoryForTesting = { _ in (ImportHeldEngine(gate: gate), FakeDiarizer()) }
        let source = h.tmp.appendingPathComponent("call.wav")
        try ImportFixtures.writeTone(at: source, amplitudes: [0.3])
        let task = Task { await h.coordinator.importRecording(from: source) }
        await Harness.until(within: 5) { h.appState.phase == .transcribing(progress: "Transcribing…") }
        #expect(await h.coordinator.startRecording(sessionName: "Standup", microphoneDeviceId: "mic-1"))
        let job = try #require(h.coordinator.importJob)

        #expect(await h.coordinator.prepareForQuit(confirm: { false }, confirmImport: { Issue.record("asked with the recording"); return true })
                == false)
        #expect(!job.token.isCancelled && h.appState.isRecording, "Cancel keeps both")
        #expect(await h.coordinator.prepareForQuit(confirm: { true }, confirmImport: { Issue.record("asked with the recording"); return true }))
        #expect(job.token.isCancelled, "Quit: the import is stopped with the recording")
        await gate.open()
        _ = await task.value
    }

    @Test func aRecoveredDamagedArchiveIsNamedInTheCompletionNotice() async throws {
        let h = try Harness(); defer { try? FileManager.default.removeItem(at: h.tmp) }
        let url = h.tmp.appendingPathComponent("090807-call.json")
        try JSONSerialization.data(withJSONObject: [
            "metadata": ["processing_issues": [
                ["chunk": 0, "code": "transcribed_from_archive"],
                ["chunk": 0, "code": "archive_truncated", "count": 23, "detail": "23.4 s of 60.0 s readable"],
            ]],
            "segments": [["start": 0.0, "end": 1.0, "text": "x", "speaker": "Remote Speaker 1", "source": "remote"]],
        ]).write(to: url)
        h.appState.phase = .transcribing(progress: "")
        await h.coordinator.presentCompletedTranscription(TranscriptionResult(jsonPath: url))
        let notice = try #require(h.notified.value.last)
        #expect(notice.title == "Transcription Complete — 1 chunk had processing problems")
        #expect(notice.body.contains("only 23.4 s of 60.0 s readable; the rest of it is missing"), "\(notice.body)")
    }

    @Test func quitAsksThenStopsAnImportAndLeavesNoWorkFiles() async throws {
        let h = try Harness(); defer { try? FileManager.default.removeItem(at: h.tmp) }
        h.runner.engineFactoryForTesting = { _ in (FakeEngine(), FakeDiarizer()) }
        h.coordinator.importStopBound = .milliseconds(300)
        let source = h.tmp.appendingPathComponent("call.wav")
        try ImportFixtures.writeTone(at: source, amplitudes: [0.3])
        let gate = ImportGate()
        h.coordinator.importProbe = { url in await gate.wait(); return try await ImportedRecording.probe(url) }
        let task = Task { await h.coordinator.importRecording(from: source) }
        await Harness.until { h.coordinator.isImporting }

        var asked = 0
        #expect(await h.coordinator.prepareForQuit(confirm: { Issue.record("not a recording"); return true },
                                                   confirmImport: { asked += 1; return false }) == false, "Cancel: Parley stays")
        #expect(asked == 1 && h.coordinator.isImporting)
        #expect(await h.coordinator.prepareForQuit(confirm: { true }, confirmImport: { asked += 1; return true }))
        #expect(asked == 2 && !h.coordinator.isImporting && h.appState.isIdle)
        await gate.open()
        #expect(await task.value == nil)
        #expect(!h.notified.value.contains { $0.title.contains("Couldn") })
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: dayFolder(h).path)) ?? []).isEmpty)
    }

    @Test func anOutsideQuitStopsAnImport() async throws {
        let h = try Harness(); defer { try? FileManager.default.removeItem(at: h.tmp) }
        h.runner.engineFactoryForTesting = { _ in (FakeEngine(), FakeDiarizer()) }
        h.coordinator.importStopBound = .milliseconds(300)
        let source = h.tmp.appendingPathComponent("call.wav")
        try ImportFixtures.writeTone(at: source, amplitudes: [0.3])
        let gate = ImportGate()
        h.coordinator.importProbe = { url in await gate.wait(); return try await ImportedRecording.probe(url) }
        let task = Task { await h.coordinator.importRecording(from: source) }
        await Harness.until { h.coordinator.isImporting }
        await h.coordinator.prepareForTermination(bound: .seconds(2))
        #expect(!h.coordinator.isImporting && h.appState.isIdle)
        await gate.open()
        #expect(await task.value == nil)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: dayFolder(h).path)) ?? []).isEmpty)
    }

    @Test func theLaunchSweepsAnImportTheLastRunLeft() async throws {
        let h = try Harness(launchRecoveryPending: true); defer { try? FileManager.default.removeItem(at: h.tmp) }
        let day = dayFolder(h)
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let left = ImportPlan(source: h.tmp.appendingPathComponent("call.mp3"), dayFolder: day, baseName: "090807-call", mode: .singleStream)
        try ImportRecord.write(ImportRecord(plan: left), directory: h.tmp)
        try Data("x".utf8).write(to: left.systemWAV)
        let finished = ImportPlan(source: h.tmp.appendingPathComponent("b.mp3"), dayFolder: day, baseName: "090808-b", mode: .singleStream)
        try Data("x".utf8).write(to: finished.systemWAV)   // a recording's, no record: never touched

        await h.coordinator.recoverAtLaunch()
        #expect(!FileManager.default.fileExists(atPath: left.systemWAV.path))
        #expect(FileManager.default.fileExists(atPath: finished.systemWAV.path))
        #expect(ImportRecord.read(directory: h.tmp) == nil)
    }

    @Test func aStuckRecoveryFileQueueIsNotWaitedOutForTheSweep() async throws {
        let h = try Harness(); defer { try? FileManager.default.removeItem(at: h.tmp) }
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let io = SentinelIO(label: "import-sweep-\(UUID().uuidString)", beforeEach: { if $0 == "stuck" { release.wait() } })
        h.coordinator.sentinelIO = io
        _ = await io.run("stuck", seconds: 0.05) { () }
        #expect(io.isStalled)
        h.coordinator.sentinelDeadline = .seconds(3)
        let started = ContinuousClock.now
        await h.coordinator.sweepImportLeftAtLaunch()
        #expect(ContinuousClock.now - started < .seconds(1), "the launch went on at once: the sweep is next launch's")
    }
}

/// Opens once: everything waiting on it, and every later wait, goes on.
actor ImportGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

/// `FakeEngine`, held until its gate opens: an import caught in its transcription.
struct ImportHeldEngine: TranscriptionEngine {
    let gate: ImportGate
    let name = "Gated"
    func transcribe(audioPath: URL, language: String?, audioSource: AudioSourceType) async throws -> [TranscriptSegment] {
        await gate.wait()
        return [TranscriptSegment(start: 0, end: 5, text: "hello", language: "en")]
    }
    func isReady() -> Bool { true }
    func prepare() async throws {}
}
