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
    static func makeRecording(_ chunks: [Chunk], offsets: [Double]? = nil, cancelled: Bool, segments: [[String: Any]]? = nil,
                              tracksIssues: Bool = true, in dir: URL) async throws -> (transcript: URL, archives: [URL]) {
        var archives: [URL] = []
        for (i, chunk) in chunks.enumerated() {
            let sys = dir.appendingPathComponent("call-\(i).wav"), mic = dir.appendingPathComponent("call-\(i)_mic.wav")
            try AudioDecodeStreamingTests.writeWav([chunk.system], rate: 48_000, int16: false, at: sys)
            try AudioDecodeStreamingTests.writeWav([chunk.mic], rate: 48_000, int16: false, at: mic)
            archives.append(try await AudioArchiver.archive(systemAudio: sys, micAudio: mic, outputDirectory: dir, bitrateKbps: 64).archivePath)
        }
        var metadata: [String: Any] = ["audio_paths": archives.map(\.path), "diarization": true,
                                       "chunk_durations": chunks.map { Double($0.mic.count) / 48_000 }]
        if let offsets { metadata["chunk_offsets"] = offsets }
        if cancelled { metadata["mic_echo_cancel"] = ["chunks": chunks.count, "chunks_failed": 0] }
        // A tracked session's transcript holds the key even when clean (`TranscriptAssembler`).
        if tracksIssues { metadata["processing_issues"] = [[String: Any]]() }
        let transcript = dir.appendingPathComponent("t.json")
        try JSONSerialization.data(withJSONObject: [
            "metadata": metadata,
            "segments": segments ?? [["start": 0.5, "end": 3.5, "text": "hi", "speaker": "Local Speaker 1", "source": "local"],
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
    /// canceller gave over the whole decoded channels — the near-end guard's reverts included (a guard that gives back
    /// every loud frame with the far end silent, so it acts on this signal). Two chunks, so the second lands after the
    /// first's cleaned audio.
    @Test func aRecancelledMicIsWhatTheInMemoryCancellerGave() async throws {
        let dir = try Self.scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        var chunks: [Chunk] = []
        for seed in [11, 21] as [UInt64] {
            // The far end talks for the first 5 s, the near end after: long enough a silence of the far end for the guard.
            let split = 5 * 48_000
            let far = Self.voice(seconds: 9.3, rate: 48_000, seed: seed, level: 0.25).enumerated().map { $0.offset < split ? $0.element : 0 }
            let near = Self.voice(seconds: 9.3, rate: 48_000, seed: seed + 1, level: 0.12).enumerated().map { $0.offset >= split ? $0.element : 0 }
            let delay = 2_400  // the far end heard on the mic 50 ms late
            let mic = (0..<far.count).map { i in near[i] + (i >= delay ? 0.4 * far[i - delay] : 0) }
            chunks.append(Chunk(mic: mic, system: far))
        }
        let (t, archives) = try await Self.makeRecording(chunks, cancelled: true, in: dir)
        var strict = NearEndGuard.Parameters()
        strict.maxCutDB = -200
        let canceller = LocalVQEMicEchoCanceller(assetsDirectory: Self.assets, guardParameters: strict)
        var expected: [Float] = []
        var reverted = 0
        for archive in archives {
            let mic = try await Self.wholeDecode(archive, .local, in: dir), far = try await Self.wholeDecode(archive, .remote, in: dir)
            let cleaned = try canceller.cancelEcho(microphone: mic, reference: far)
            reverted += cleaned.framesReverted
            #expect(cleaned.samples != mic, "the canceller acted")
            expected += cleaned.samples
        }
        #expect(reverted > 0, "the guard gave frames back, so its reverts are compared too")
        let d = RecordingDiarizer()
        let outcome = try await TranscriptRediarizer.rediarize(transcript: t, source: "local", speakerCount: 1, diarizer: d,
                                                               scratchDirectory: dir, echoCanceller: canceller)
        #expect(d.audio == expected, "\(Self.describe(d.audio, expected))")
        #expect(outcome.echoCancelFallbacks == 0)
        let record = try Self.metadata(t)["mic_echo_cancel"] as? [String: Any]
        #expect(record?["redetect"] as? [String: Int] == ["files": 2, "files_failed": 0], "the re-detect says it cancelled both")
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

    static func metadata(_ transcript: URL) throws -> [String: Any] {
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: transcript)) as? [String: Any])
        return json["metadata"] as? [String: Any] ?? [:]
    }

    static func redetectIssues(_ transcript: URL) throws -> [[String: Any]] {
        (try metadata(transcript)["processing_issues"] as? [[String: Any]] ?? []).filter { $0["stage"] as? String == "redetect" }
    }

    static func twoChunks() -> [Chunk] {
        [Chunk(mic: Self.voice(seconds: 5.2, rate: 48_000, seed: 31, level: 0.2), system: Self.voice(seconds: 5.2, rate: 48_000, seed: 32, level: 0.2)),
         Chunk(mic: Self.voice(seconds: 3.1, rate: 48_000, seed: 33, level: 0.2), system: Self.voice(seconds: 3.1, rate: 48_000, seed: 34, level: 0.2))]
    }

    /// The fallback is never silent (owner rule): the outcome counts it, the dialog says it, and the transcript records
    /// it — an `echo_cancel_failed` issue on the mic and the re-detect's line beside the pipeline's `mic_echo_cancel`.
    @Test func aCleanedMicThatCannotBeReadFallsBackToTheRawMic() async throws {
        let dir = try Self.scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let (t, archives) = try await Self.makeRecording(Self.twoChunks(), cancelled: true, in: dir)
        var expected: [Float] = []
        for archive in archives { expected += try await Self.wholeDecode(archive, .local, in: dir) }
        let d = RecordingDiarizer()
        let outcome = try await TranscriptRediarizer.rediarize(transcript: t, source: "local", speakerCount: 1, diarizer: d,
                                                               scratchDirectory: dir, echoCanceller: UnreadableOutputCanceller())
        #expect(d.audio == expected, "\(Self.describe(d.audio, expected))")
        #expect(outcome.echoCancelFallbacks == 2)
        #expect(EchoNotice.redetectEchoCancelFallback(outcome)?.contains("2 audio files") == true)
        let issues = try Self.redetectIssues(t)
        #expect(issues.count == 1)
        #expect(issues.first?["code"] as? String == "echo_cancel_failed" && issues.first?["track"] as? String == "local")
        #expect(issues.first?["count"] as? Int == 2 && issues.first?["chunk"] == nil)
        let record = try #require(try Self.metadata(t)["mic_echo_cancel"] as? [String: Any])
        #expect(record["redetect"] as? [String: Int] == ["files": 2, "files_failed": 2])
        #expect(record["chunks"] as? Int == 2, "the pipeline's own figures stay")
        #expect(CaptureQualityNotice.echoNotRemovedChunkCount(inTranscriptAt: t) > 0, "the record's readers see it")
    }

    /// A transcript that does not track issues (no `processing_issues`: the CLI's `run()`) is not made to look tracked
    /// by a fallback: the re-detect's line beside `mic_echo_cancel` says it there.
    @Test func aFallbackInATranscriptThatTracksNoIssuesStaysBesideTheEchoRecord() async throws {
        let dir = try Self.scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let (t, _) = try await Self.makeRecording(Self.twoChunks(), cancelled: true, tracksIssues: false, in: dir)
        let outcome = try await TranscriptRediarizer.rediarize(transcript: t, source: "local", speakerCount: 1, diarizer: RecordingDiarizer(),
                                                               scratchDirectory: dir, echoCanceller: UnreadableOutputCanceller())
        #expect(outcome.echoCancelFallbacks == 2)
        let metadata = try Self.metadata(t)
        #expect(metadata["processing_issues"] == nil, "absence is never read as clean, nor turned into tracked")
        #expect((metadata["mic_echo_cancel"] as? [String: Any])?["redetect"] as? [String: Int] == ["files": 2, "files_failed": 2])
    }

    /// The echo of each archive cancelled again by a canceller that works: the mic, as given back to 16 kHz.
    struct PassThroughCanceller: MicEchoCancelling {
        func cancelEcho(micURL: URL, systemURL: URL, outputURL: URL) throws -> MicEchoCancelRecord {
            let mic = try AudioDecode.mono16kHzFloat(contentsOf: micURL)
            try LocalVQEMicEchoCanceller.writeWAV(mic, to: outputURL, sampleRate: 16_000)
            return MicEchoCancelRecord(engine: "pass-through", modelSHA256: "", framesReverted: 0, seconds: Double(mic.count) / 16_000)
        }
    }

    /// A later re-detect whose cancellation works replaces the earlier one's record: it said what that decode did.
    @Test func aLaterReDetectThatCancelsReplacesTheFallbacksRecord() async throws {
        let dir = try Self.scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let (t, _) = try await Self.makeRecording(Self.twoChunks(), cancelled: true, in: dir)
        _ = try await TranscriptRediarizer.rediarize(transcript: t, source: "local", speakerCount: 1, diarizer: RecordingDiarizer(),
                                                     scratchDirectory: dir, echoCanceller: UnreadableOutputCanceller())
        #expect(try Self.redetectIssues(t).count == 1)
        let outcome = try await TranscriptRediarizer.rediarize(transcript: t, source: "local", speakerCount: 1, diarizer: RecordingDiarizer(),
                                                               scratchDirectory: dir, echoCanceller: PassThroughCanceller())
        #expect(outcome.echoCancelFallbacks == 0)
        #expect(EchoNotice.redetectEchoCancelFallback(outcome) == nil)
        #expect(try Self.redetectIssues(t).isEmpty)
        #expect((try Self.metadata(t)["mic_echo_cancel"] as? [String: Any])?["redetect"] as? [String: Int] == ["files": 2, "files_failed": 0])
        // A re-detect of the far end runs no canceller and leaves the mic's record alone.
        _ = try await TranscriptRediarizer.rediarize(transcript: t, source: "remote", speakerCount: 1, diarizer: RecordingDiarizer(),
                                                     scratchDirectory: dir, echoCanceller: UnreadableOutputCanceller())
        #expect((try Self.metadata(t)["mic_echo_cancel"] as? [String: Any])?["redetect"] as? [String: Int] == ["files": 2, "files_failed": 0])
    }

    /// Speaker memory (#68): a decode where cancellation fell back holds the other side's voice on the mic, so no print
    /// is made from it — where the same recording, cancelled, gives one.
    @Test func noVoicePrintIsMadeFromAFallbackDecode() async throws {
        let dir = try Self.scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let chunk = Chunk(mic: Self.voice(seconds: 26, rate: 48_000, seed: 41, level: 0.2), system: Self.voice(seconds: 26, rate: 48_000, seed: 42, level: 0.2))
        let lines: [[String: Any]] = (0..<4).map { i in
            ["start": Double(i) * 6, "end": Double(i) * 6 + 5, "text": "mine \(i) alpha beta gamma delta", "speaker": "Local Speaker 1",
             "source": "local", "confidence": 0.9]
        }
        let (t, _) = try await Self.makeRecording([chunk], cancelled: true, segments: lines, in: dir)
        let (store, _, _) = SpeakerPipelinePrintsTests.store()
        let diarizer = EmbeddingDiarizer()
        let prints = TranscriptRediarizer.SpeakerPrints(embedder: diarizer, store: store)
        let cancelled = try await TranscriptRediarizer.rediarize(transcript: t, source: "local", speakerCount: 1, diarizer: diarizer,
                                                                 scratchDirectory: dir, echoCanceller: PassThroughCanceller(), speakerPrints: prints)
        #expect(cancelled.printsMade == 1, "the recording gives a print when its echo is cancelled")
        let fellBack = try await TranscriptRediarizer.rediarize(transcript: t, source: "local", speakerCount: 1, diarizer: diarizer,
                                                                scratchDirectory: dir, echoCanceller: UnreadableOutputCanceller(), speakerPrints: prints)
        #expect(fellBack.echoCancelFallbacks == 1)
        #expect(fellBack.printsMade == 0)
        let ref = try #require(SpeakerRecognitionRecord.reference(in: try Self.metadata(t)))
        #expect(try await store.prints(of: ref).unnamed.filter { $0.row.isLocal }.isEmpty, "the old print went, no fresh one came")
    }

    /// A canceller that stops on a cancel: never a fallback to the raw mic, the re-detect ends, the transcript as it was.
    struct CancelledCanceller: MicEchoCancelling {
        func cancelEcho(micURL: URL, systemURL: URL, outputURL: URL) throws -> MicEchoCancelRecord { throw CancellationError() }
    }

    @Test func aCancelInsideTheCancellerIsNotAFallback() async throws {
        let dir = try Self.scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let (t, _) = try await Self.makeRecording(Self.twoChunks(), cancelled: true, in: dir)
        let before = try Data(contentsOf: t)
        let d = RecordingDiarizer()
        await #expect(throws: CancellationError.self) {
            _ = try await TranscriptRediarizer.rediarize(transcript: t, source: "local", speakerCount: 1, diarizer: d,
                                                         scratchDirectory: dir, echoCanceller: CancelledCanceller())
        }
        #expect(d.audio.isEmpty, "nothing was diarized")
        #expect(try Data(contentsOf: t) == before)
    }

    /// Runs until it is stopped (or 10 s), so a test can see a re-detect's cancel reach it on its own queue.
    final class StallingCanceller: MicEchoCancelling, @unchecked Sendable {
        let started = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var _sawStop = false
        var sawStop: Bool { lock.withLock { _sawStop } }
        struct NotTheStoppableEntry: Error {}

        func cancelEcho(micURL: URL, systemURL: URL, outputURL: URL) throws -> MicEchoCancelRecord { throw NotTheStoppableEntry() }
        func cancelEcho(micURL: URL, systemURL: URL, outputURL: URL, stop: MicEchoCancelStop,
                        inputsRead: () -> Void) throws -> MicEchoCancelRecord {
            started.signal()
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                if stop.isStopped { lock.withLock { _sawStop = true }; throw CancellationError() }
                usleep(2_000)
            }
            return MicEchoCancelRecord(engine: "stalled", modelSHA256: "", framesReverted: 0, seconds: 0)
        }
    }

    @Test func aCancelOfTheReDetectReachesTheCanceller() async throws {
        let dir = try Self.scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let (t, _) = try await Self.makeRecording(Self.twoChunks(), cancelled: true, in: dir)
        let canceller = StallingCanceller()
        let started = ContinuousClock.now
        let task = Task {
            try await TranscriptRediarizer.rediarize(transcript: t, source: "local", speakerCount: 1, diarizer: RecordingDiarizer(),
                                                     scratchDirectory: dir, echoCanceller: canceller)
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async { canceller.started.wait(); done.resume() }
        }
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { _ = try result.get() }
        #expect(canceller.sawStop, "the canceller was told, on its own queue")
        #expect(ContinuousClock.now - started < .seconds(8))
    }

    /// Looks, once the canceller has read its inputs, at what the re-detect left on disk then.
    final class LookingCanceller: MicEchoCancelling, @unchecked Sendable {
        private let lock = NSLock()
        private var _seen: [(farEndLeft: Bool, output: String, inputs: [String])] = []
        var seen: [(farEndLeft: Bool, output: String, inputs: [String])] { lock.withLock { _seen } }
        func cancelEcho(micURL: URL, systemURL: URL, outputURL: URL) throws -> MicEchoCancelRecord { throw CancellationError() }
        func cancelEcho(micURL: URL, systemURL: URL, outputURL: URL, stop: MicEchoCancelStop,
                        inputsRead: () -> Void) throws -> MicEchoCancelRecord {
            let mic = try AudioDecode.mono16kHzFloat(contentsOf: micURL)
            inputsRead()
            lock.withLock {
                _seen.append((FileManager.default.fileExists(atPath: systemURL.path), outputURL.lastPathComponent,
                              [micURL.lastPathComponent, systemURL.lastPathComponent]))
            }
            try LocalVQEMicEchoCanceller.writeWAV(mic, to: outputURL, sampleRate: 16_000)
            return MicEchoCancelRecord(engine: "looking", modelSHA256: "", framesReverted: 0, seconds: Double(mic.count) / 16_000)
        }
    }

    /// The far end's split goes as soon as the canceller has read it (at 2 hours it is 0.7 GB the canceller's own
    /// working files would sit beside), and the cleaned mic is named as the pipeline names one, `parley-mic-aec-<UUID>`:
    /// every working file a re-detect makes is one the launch sweep knows (`TemporaryAudioSweep`), should a crash leave it.
    @Test func theFarEndsSplitGoesOnceTheCancellerHasReadIt() async throws {
        let dir = try Self.scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let (t, _) = try await Self.makeRecording(Self.twoChunks(), cancelled: true, in: dir)
        let canceller = LookingCanceller()
        _ = try await TranscriptRediarizer.rediarize(transcript: t, source: "local", speakerCount: 1, diarizer: RecordingDiarizer(),
                                                     scratchDirectory: dir, echoCanceller: canceller)
        let seen = canceller.seen
        #expect(seen.count == 2)
        #expect(seen.allSatisfy { !$0.farEndLeft }, "the far end's split was still on disk")
        for (_, output, inputs) in seen {
            let stem = output.dropFirst("parley-mic-aec-".count).dropLast(".wav".count)
            #expect(output.hasPrefix("parley-mic-aec-") && output.hasSuffix(".wav") && UUID(uuidString: String(stem)) != nil, "\(output)")
            for name in [output] + inputs {
                #expect(TemporaryAudioSweep.isOwned(name: name, isDirectory: false), "the sweep does not know \(name)")
            }
        }
    }

    /// The file canceller looks at its stop switch between blocks, in every pass, and says when its inputs are closed.
    @Test func theFileCancellerStopsBetweenBlocksAndSaysWhenItsInputsAreRead() throws {
        let dir = try Self.scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let mic = dir.appendingPathComponent("mic.wav"), far = dir.appendingPathComponent("far.wav")
        try AudioDecodeStreamingTests.writeWav([Self.voice(seconds: 13, rate: 48_000, seed: 51, level: 0.2)], rate: 48_000, int16: true, at: mic)
        try AudioDecodeStreamingTests.writeWav([Self.voice(seconds: 13, rate: 48_000, seed: 52, level: 0.2)], rate: 48_000, int16: true, at: far)
        let canceller = LocalVQEMicEchoCanceller(assetsDirectory: Self.assets)
        // Read in full, then stopped: pass 2 never starts.
        let stop = MicEchoCancelStop()
        var read = 0
        #expect(throws: CancellationError.self) {
            _ = try canceller.cancelEcho(micURL: mic, systemURL: far, outputURL: dir.appendingPathComponent("out.wav"), stop: stop,
                                         inputsRead: {
                                             read += 1
                                             // Both closed: deleting them frees their space now.
                                             try? FileManager.default.removeItem(at: mic)
                                             try? FileManager.default.removeItem(at: far)
                                             stop.stop()
                                         })
        }
        #expect(read == 1)
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(left.isEmpty, "a stopped cancellation leaves nothing: \(left)")
    }

    /// A split of a 2-hour archive is long: a cancel of its task stops it at the next buffer, its file removed.
    @Test func aSplitStopsWhenItsTaskIsCancelled() async throws {
        let dir = try Self.scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let (_, archives) = try await Self.makeRecording([Self.twoChunks()[0]], cancelled: false, in: dir)
        let out = dir.appendingPathComponent("split")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AudioSourceResolver.splitChannel(stereoAac: archives[0], outputDirectory: out, channel: .local)
        }
        let result = await task.result
        #expect(throws: CancellationError.self) { _ = try result.get() }
        #expect((try? FileManager.default.contentsOfDirectory(atPath: out.path))?.isEmpty ?? true)
    }

    /// Too little free space for one audio file's working files: refused before any is written, the transcript as it
    /// was, with how much it needs. Unknown free space never refuses.
    @Test func tooLittleScratchSpaceIsRefusedBeforeAnythingIsWritten() async throws {
        let dir = try Self.scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let (t, archives) = try await Self.makeRecording(Self.twoChunks(), cancelled: true, in: dir)
        let before = try Data(contentsOf: t)
        let entries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let firstLength = try #require(SpeakerSampleLocator.durations(of: archives)[0])
        let d = RecordingDiarizer()
        do {
            _ = try await TranscriptRediarizer.rediarize(transcript: t, source: "local", speakerCount: 1, diarizer: d, scratchDirectory: dir,
                                                         freeScratchBytes: { _ in 150_000_000 }, echoCanceller: PassThroughCanceller())
            Issue.record("the re-detect ran with 150 MB free")
        } catch TranscriptRediarizer.RediarizeError.notEnoughScratchSpace(let needed, let free) {
            #expect(free == 150_000_000)
            #expect(needed == TranscriptRediarizer.scratchBytesNeeded(seconds: firstLength, cancelling: true))
            let message = TranscriptRediarizer.RediarizeError.notEnoughScratchSpace(neededBytes: needed, freeBytes: free).errorDescription ?? ""
            #expect(message.contains("150 MB is free"), "\(message)")
        }
        #expect(d.audio.isEmpty)
        #expect(try Data(contentsOf: t) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == entries.sorted(), "no working file was written")
        _ = try await TranscriptRediarizer.rediarize(transcript: t, source: "local", speakerCount: 1, diarizer: d, scratchDirectory: dir,
                                                     freeScratchBytes: { _ in nil }, echoCanceller: PassThroughCanceller())
        #expect(!d.audio.isEmpty, "unknown free space: it runs")
    }

    /// What one audio file's decode holds on disk at once: its split side, and with echo cancellation the far end's too
    /// and the canceller's 16 kHz copies — 2.3 GB for a 2-hour file, 0.7 GB without, each with the headroom on top.
    @Test func theScratchSpaceNeededIsWhatTheDecodeHoldsAtOnce() {
        let twoHours = 7_200.0, headroom = DiskSpaceCheck.headroomBytes
        #expect(TranscriptRediarizer.scratchBytesNeeded(seconds: twoHours, cancelling: false) == 691_200_000 + headroom)
        #expect(TranscriptRediarizer.scratchBytesNeeded(seconds: twoHours, cancelling: true) == 2 * 691_200_000 + 2 * 460_800_000 + headroom)
        #expect(TranscriptRediarizer.scratchBytesNeeded(seconds: -1, cancelling: true) == headroom)
        #expect(TranscriptRediarizer.RediarizeError.size(2_304_000_000) == "2.3 GB")
        #expect(TranscriptRediarizer.RediarizeError.size(640_000_000) == "640 MB")
    }
}
