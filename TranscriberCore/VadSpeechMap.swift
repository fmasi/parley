import Foundation
import os
import FluidAudio

/// Time-indexed speech probability from Silero VAD.
/// Used as a parallel quality signal in SpeakerAssignment.
public struct SpeechRegion: Sendable {
    public let start: Double
    public let end: Double
    public let probability: Float

    public init(start: Double, end: Double, probability: Float) {
        self.start = start
        self.end = end
        self.probability = probability
    }

    /// Calculate what fraction of [start, end] overlaps with speech regions
    /// whose probability meets the threshold.
    /// Returns 0.0–1.0.
    public static func speechOverlap(
        regions: [SpeechRegion],
        start: Double,
        end: Double,
        threshold: Float
    ) -> Double {
        let duration = end - start
        guard duration > 0 else { return 0.0 }

        var overlap = 0.0
        for region in regions {
            guard region.probability >= threshold else { continue }
            let overlapStart = max(start, region.start)
            let overlapEnd = min(end, region.end)
            let regionOverlap = max(0, overlapEnd - overlapStart)
            overlap += regionOverlap
        }

        return min(1.0, overlap / duration)
    }
}

/// Wraps FluidAudio's VadManager to produce a speech map for quality filtering.
/// Runs concurrently with diarization — near-zero added latency (RTFx ~100x).
public actor VadSpeechMap {
    private var manager: VadManager?

    public init() {}

    /// The window the model reads: FluidAudio's 4096 samples (256 ms at 16 kHz).
    static let windowSize = VadManager.chunkSize
    /// Samples read from a file, or taken from a buffer, per block.
    static let readBlock = 1 << 16

    /// Analyze audio and return speech regions with probabilities.
    /// Returns nil if VAD model is not cached (graceful degradation), or if the file holds no samples.
    public func analyze(audioPath: URL) async throws -> [SpeechRegion]? {
        guard Self.isModelCached() else {
            Logger.transcription.debug("VAD model not cached — skipping speech map analysis")
            return nil
        }
        let startTime = ContinuousClock.now
        let mgr = try await ensureLoaded()
        // Not `mgr.process(audioPath)`: FluidAudio's file path decodes the whole file at its own rate
        // first, then resamples it in one pass. A 61-minute 48 kHz chunk took 2.0 GB and 20 s that way
        // (gotcha 98). Nor the stream whole at 16 kHz into `mgr.process(samples)`, which copies it into
        // 4096-sample windows (the stream held twice, ~230 MB an hour): read a block at a time and hand
        // the model one window at a time.
        let reader = try Mono16kReader(url: audioPath)
        let probabilities = try await Self.streamedProbabilities(mgr) { try reader.read(maxFrames: Self.readBlock) }
        guard !probabilities.isEmpty else { return nil }
        return Self.regions(from: probabilities, startTime: startTime)
    }

    /// Analyze already-decoded mono samples at the VAD's target sample rate (16 kHz).
    ///
    /// Exists so a caller that has already decoded the same audio for another consumer can share
    /// that buffer here instead of handing this actor a path and paying for a second decode of
    /// identical audio. Windows are taken from the buffer one at a time, never a copy of it.
    /// Returns nil if VAD model is not cached (graceful degradation), matching `analyze(audioPath:)`.
    public func analyze(samples: [Float]) async throws -> [SpeechRegion]? {
        guard Self.isModelCached() else {
            Logger.transcription.debug("VAD model not cached — skipping speech map analysis")
            return nil
        }
        // An empty buffer has no window to analyse: nil, the same graceful degradation as the
        // model-not-cached case above, rather than an empty map that reads as "no speech anywhere".
        guard !samples.isEmpty else { return nil }
        let startTime = ContinuousClock.now
        let mgr = try await ensureLoaded()
        var offset = 0
        let probabilities = try await Self.streamedProbabilities(mgr) {
            let end = min(offset + Self.readBlock, samples.count)
            defer { offset = end }
            return Array(samples[offset..<end])
        }
        return Self.regions(from: probabilities, startTime: startTime)
    }

    /// The model over a stream, through FluidAudio's `processStreamingChunk`: the same `processChunk` that
    /// `process(_ samples:)` runs, on the same windows, with the state threaded from one window to the next —
    /// so the same probabilities, bit for bit (`VadSpeechMapStreamingTests`, on the AMI fixture).
    private static func streamedProbabilities(_ manager: VadManager, readBlock: () throws -> [Float]) async throws -> [Float] {
        try await probabilities(readBlock: readBlock, initial: VadStreamState.initial()) { window, state in
            let result = try await manager.processStreamingChunk(window, state: state)
            return (result.probability, result.state)
        }
    }

    /// Each window's speech probability, in order: the stream `readBlock` returns (until an empty block) cut into
    /// windows as `VadManager.process(_ samples:)` cuts it — `windowSize` samples from sample 0, the last one
    /// partial (the model pads it) — each handed to `step` with the state the window before it left. Only one
    /// window and one block are held. A cancel of the calling task stops it before the next window
    /// (`CancellationError`): an hour's chunk is some 14,000 of them.
    static func probabilities<State>(
        readBlock: () throws -> [Float],
        initial: State,
        step: ([Float], State) async throws -> (probability: Float, state: State)
    ) async throws -> [Float] {
        var probabilities: [Float] = []
        var state = initial
        var window: [Float] = []
        window.reserveCapacity(windowSize)
        func run() async throws {
            try Task.checkCancellation()
            let result = try await step(window, state)
            probabilities.append(result.probability)
            state = result.state
            window.removeAll(keepingCapacity: true)
        }
        while true {
            let block = try readBlock()
            if block.isEmpty { break }
            var offset = 0
            while offset < block.count {
                let take = min(windowSize - window.count, block.count - offset)
                window.append(contentsOf: block[offset..<(offset + take)])
                offset += take
                if window.count == windowSize { try await run() }
            }
        }
        if !window.isEmpty { try await run() }
        return probabilities
    }

    /// Shared region-building + logging behind both `analyze` overloads above.
    private static func regions(from probabilities: [Float], startTime: ContinuousClock.Instant) -> [SpeechRegion] {
        let chunkDuration = Double(windowSize) / Double(VadManager.sampleRate)
        let regions = probabilities.enumerated().map { (index, probability) in
            SpeechRegion(
                start: Double(index) * chunkDuration,
                end: Double(index + 1) * chunkDuration,
                probability: probability
            )
        }

        let elapsed = ContinuousClock.now - startTime
        let speechCount = regions.filter { $0.probability >= 0.5 }.count
        let speechRatio = regions.isEmpty ? 0.0 : Double(speechCount) / Double(regions.count)
        Logger.transcription.info(
            "VAD analysis: \(regions.count) chunks, \(String(format: "%.0f", speechRatio * 100))% speech in \(elapsed.components.seconds)s"
        )

        return regions
    }

    /// Check if the Silero VAD model is present in the local cache.
    public nonisolated static func isModelCached() -> Bool {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else { return false }
        let vadDir = appSupport
            .appendingPathComponent("FluidAudio", isDirectory: true)
            .appendingPathComponent("Models")
            .appendingPathComponent(Repo.vad.folderName)
        return ModelNames.VAD.requiredModels.allSatisfy {
            FileManager.default.fileExists(atPath: vadDir.appendingPathComponent($0).path)
        }
    }

    /// Download the Silero VAD model to the local cache.
    /// Safe to call if already cached.
    public static func preDownloadModel() async throws {
        let _ = try await FluidAudioRuntime.allowingDownloads { try await VadManager() }
        Logger.transcription.info("VAD model pre-download complete")
    }

    private func ensureLoaded() async throws -> VadManager {
        if let mgr = manager {
            return mgr
        }

        FluidAudioRuntime.configure()  // offline: load only, never a re-download (#351)
        let loadStart = ContinuousClock.now
        Logger.transcription.info("Loading Silero VAD model from cache...")

        let mgr = try await VadManager()

        let elapsed = ContinuousClock.now - loadStart
        Logger.transcription.info("VAD model loaded in \(elapsed.components.seconds)s")

        manager = mgr
        return mgr
    }
}
