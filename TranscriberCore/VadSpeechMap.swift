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
public actor VadSpeechMap: ModelReleasing {
    private var manager: (any SpeechActivityDetecting)?
    /// The analyses in flight, and a release waiting for them.
    private var residency = ModelResidency()
    /// Whether the model is on disk, how it loads, and the download gate a load waits on (a test's stand-ins).
    private let isCached: @Sendable () -> Bool
    private let loader: @Sendable () async throws -> any SpeechActivityDetecting
    private let downloads: ModelDownloadGate

    /// Released on memory pressure with every other holder (`ResidentModels`).
    public init() {
        self.init(downloads: FluidAudioRuntime.downloads, isCached: { VadSpeechMap.isModelCached() },
                  loader: { try await VadSpeechMap.loadFromCache() })
    }

    /// A test's VAD: its own download gate, cache check and loader (`ModelResidencyTests`).
    init(downloads: ModelDownloadGate, isCached: @escaping @Sendable () -> Bool,
         loader: @escaping @Sendable () async throws -> any SpeechActivityDetecting) {
        self.downloads = downloads
        self.isCached = isCached
        self.loader = loader
        ResidentModels.register(self)
    }

    /// Whether the Silero model is loaded now (the tests' view).
    var isLoaded: Bool { manager != nil }
    /// Analyses in flight (tests).
    var passesInFlight: Int { residency.passes }

    /// Let the Silero model go until the next analysis reloads it from the local cache (FluidAudio offline).
    /// Asked for during an analysis, it happens when the last one in flight ends.
    /// While a model download is in progress only memory pressure releases it (`FluidAudioRuntime.prepareOfflineLoad`).
    public func releaseModels(_ reason: ModelReleaseReason) async {
        guard reason == .memoryPressure || !downloads.isAllowing else { return }
        guard residency.requestRelease(reason) else { return }
        unload(reason)
    }

    private func unload(_ reason: ModelReleaseReason) {
        guard manager != nil else { return }
        manager = nil
        Logger.transcription.info("VAD model released (\(reason.rawValue, privacy: .public))")
    }

    /// Analyze audio and return speech regions with probabilities.
    /// Returns nil if VAD model is not cached (graceful degradation), or if the file holds no samples.
    public func analyze(audioPath: URL) async throws -> [SpeechRegion]? {
        guard isCached() else {
            Logger.transcription.debug("VAD model not cached — skipping speech map analysis")
            return nil
        }
        let startTime = ContinuousClock.now
        residency.began()
        defer { if let reason = residency.ended() { unload(reason) } }
        let mgr = try await ensureLoaded()
        // Not `mgr.process(audioPath)`: FluidAudio's file path decodes the whole file at its own rate
        // first, then resamples it in one pass. A 61-minute 48 kHz chunk took 2.0 GB and 20 s that way;
        // read a block at a time to 16 kHz, the same audio takes about a fifth of that.
        let samples = try Self.samples16k(contentsOf: audioPath)
        guard !samples.isEmpty else { return nil }
        let results = try await mgr.process(samples)
        return Self.regions(from: results, startTime: startTime)
    }

    /// Analyze already-decoded mono samples at the VAD's target sample rate (16 kHz).
    ///
    /// Exists so a caller that has already decoded the same audio for another consumer (the
    /// diarizer, in `TranscriptRediarizer`, #204) can share that buffer here instead of handing
    /// this actor a path and paying for a second decode of identical audio.
    /// Returns nil if VAD model is not cached (graceful degradation), matching `analyze(audioPath:)`.
    public func analyze(samples: [Float]) async throws -> [SpeechRegion]? {
        guard isCached() else {
            Logger.transcription.debug("VAD model not cached — skipping speech map analysis")
            return nil
        }
        // `decodeChannelAudio` already throws `noAudioForChannel` before an empty `combined`
        // would ever reach here on the production path, so this shouldn't fire in practice — but
        // `mgr.process([])`'s behavior on an empty array isn't part of this type's contract with
        // FluidAudio, and the `try?` at the call site would otherwise turn a thrown/crashing edge
        // case into silent degradation with no signal at all. Nil here is the same graceful
        // degradation as the model-not-cached case above, just for an input that can't hold one.
        guard !samples.isEmpty else { return nil }
        let startTime = ContinuousClock.now
        residency.began()
        defer { if let reason = residency.ended() { unload(reason) } }
        let mgr = try await ensureLoaded()
        let results = try await mgr.process(samples)
        return Self.regions(from: results, startTime: startTime)
    }

    /// The file as 16 kHz mono samples, read a block at a time (only the 16 kHz result is ever whole).
    static func samples16k(contentsOf url: URL) throws -> [Float] {
        let reader = try Mono16kReader(url: url)
        var samples = [Float]()
        while true {
            let block = try reader.read(maxFrames: 1 << 16)
            if block.isEmpty { break }
            samples.append(contentsOf: block)
        }
        return samples
    }

    /// Shared region-building + logging behind both `analyze` overloads above.
    private static func regions(from results: [VadResult], startTime: ContinuousClock.Instant) -> [SpeechRegion] {
        let chunkDuration = Double(VadManager.chunkSize) / Double(VadManager.sampleRate)
        let regions = results.enumerated().map { (index, result) in
            SpeechRegion(
                start: Double(index) * chunkDuration,
                end: Double(index + 1) * chunkDuration,
                probability: result.probability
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

    private func ensureLoaded() async throws -> any SpeechActivityDetecting {
        if let mgr = manager {
            return mgr
        }
        // Offline, and never while a model download has FluidAudio online (#351).
        try await FluidAudioRuntime.prepareOfflineLoad(gate: downloads)
        if let mgr = manager { return mgr }
        let mgr = try await loader()
        manager = mgr
        return mgr
    }

    private static func loadFromCache() async throws -> any SpeechActivityDetecting {
        let loadStart = ContinuousClock.now
        Logger.transcription.info("Loading Silero VAD model from cache...")
        let mgr = try await VadManager()
        let elapsed = ContinuousClock.now - loadStart
        Logger.transcription.info("VAD model loaded in \(elapsed.components.seconds)s")
        return mgr
    }
}

/// What `VadSpeechMap` asks of a loaded VAD model: FluidAudio's `VadManager`, or a test's stand-in.
protocol SpeechActivityDetecting: Sendable {
    func process(_ samples: [Float]) async throws -> [VadResult]
}

extension VadManager: SpeechActivityDetecting {}
