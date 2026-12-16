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

    /// A tone per channel (amplitude 0 = silence), written with `settings` (WAV by default, AAC for `.m4a`).
    static func writeTone(at url: URL, seconds: Double = 2, rate: Double = 48_000, amplitudes: [Float], aac: Bool = false) throws {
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
            for i in 0..<Int(frames) { data[i] = amplitude * sinf(2 * .pi * 440 * Float(i) / Float(rate)) }
        }
        try file.write(from: buffer)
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
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<4 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            var pixel: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pixel)
            adaptor.append(pixel!, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 2))
        }
        input.markAsFinished()
        await writer.finishWriting()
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
        #expect(h.notified.value.allSatisfy { $0.title.contains("Couldn") })
        #expect(!FileManager.default.fileExists(atPath: dayFolder(h).path))
        h.appState.phase = .idle
        #expect(h.coordinator.importBlockedReason == nil)
    }
}
