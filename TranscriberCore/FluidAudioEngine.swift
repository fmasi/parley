import Foundation
import os
import FluidAudio

/// A token with timing information, matching FluidAudio's token timing output.
public struct TokenTiming: Sendable {
    public let startTime: Double
    public let endTime: Double
    public let token: String

    public init(startTime: Double, endTime: Double, token: String) {
        self.startTime = startTime
        self.endTime = endTime
        self.token = token
    }
}

/// Transcription engine backed by FluidAudio (Parakeet model, CoreML/ANE).
/// Fastest engine in benchmarks (~7s for 17min audio). Supports 25 EU languages.
public actor FluidAudioEngine: TranscriptionEngine, ModelReleasing {
    /// Hugging Face repo slug for the Parakeet TDT 0.6B v3 (CoreML) model.
    /// Bump alongside FluidAudio if the SDK starts pulling a different default repo.
    public static let parakeetRepoSlug = "FluidInference/parakeet-tdt-0.6b-v3-coreml"
    /// Label written into manifest records for forensic identification of the SDK at download time.
    /// `GoldenConfigTests` compares it with the FluidAudio version in Package.resolved, so a bump moves it.
    public static let sdkLabel = "FluidAudio 0.18.x"

    private var manager: AsrManager?
    /// The transcribes in flight, and a release waiting for them: the model is never dropped under a pass.
    private var residency = ModelResidency()
    private lazy var textNormalizer = TextNormalizer()

    public nonisolated let name = "FluidAudio"

    /// Loads the model (the cache, or a test's stand-in) and the gate it waits on; both fixed at init.
    private let loader: @Sendable () async throws -> AsrManager
    private let downloads: ModelDownloadGate

    /// Released on memory pressure with every other holder (`ResidentModels`).
    public init() {
        self.init(downloads: FluidAudioRuntime.downloads, loader: { try await FluidAudioEngine.loadFromCache() })
    }

    /// A test's engine: its own download gate and loader (`ModelResidencyTests`).
    init(downloads: ModelDownloadGate, loader: @escaping @Sendable () async throws -> AsrManager) {
        self.downloads = downloads
        self.loader = loader
        ResidentModels.register(self)
    }

    /// Whether the Parakeet model is loaded now (the tests' view).
    var isLoaded: Bool { manager != nil }
    /// Transcriptions in flight (tests).
    var passesInFlight: Int { residency.passes }

    public nonisolated func isReady() -> Bool {
        Self.isModelCached()
    }

    public func prepare() async throws {
        let _ = try await ensureLoaded()
    }

    /// Returns true if the Parakeet model files are already present in the local cache.
    /// This is a synchronous disk check — cheap but not free.
    public static func isModelCached() -> Bool {
        AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory())
    }

    /// Download the Parakeet model files to the local cache without loading them into memory.
    /// Safe to call even if models are already cached — returns immediately in that case.
    public static func preDownloadModel(
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        try await FluidAudioRuntime.allowingDownloads {
            _ = try await AsrModels.download(
                progressHandler: progress.map { handler in
                    { @Sendable p in handler(p.fractionCompleted) }
                }
            )
        }
        await recordManifest()
        Logger.transcription.info("FluidAudio model pre-download complete")
    }

    /// The top-level entries of the Parakeet repo this engine loads — what a model update check
    /// compares (#349). Follows the encoder precision `AsrModels.download()` and `loadFromCache()`
    /// use by default (`.int8`); change both together (#350).
    public static let loadedModelEntries: Set<String> =
        ModelNames.ASR.requiredModelsV3(precision: .int8).union([ModelNames.ASR.vocabularyFile])

    /// Download the Parakeet model again, from Hugging Face's current files, even though it is cached
    /// (#349): to apply an update, restore a model that failed verification, or record a missing
    /// manifest. Staged: the cached model is replaced only by a complete download.
    public static func redownloadModel(
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        try await ModelRedownload.run(
            cacheDir: AsrModels.defaultCacheDirectory(),
            download: { staged in
                try await FluidAudioRuntime.allowingDownloads {
                    _ = try await AsrModels.download(
                        to: staged,
                        progressHandler: progress.map { handler in
                            { @Sendable p in handler(p.fractionCompleted) }
                        }
                    )
                }
            },
            isComplete: { AsrModels.modelsExist(at: $0) }
        )
        // The swap is done: record what is now on disk even if the caller was cancelled meanwhile — a
        // cancelled record would write an empty commit SHA, and the next check would say "no record".
        await Task.detached { await recordManifest() }.value
        Logger.transcription.info("FluidAudio model re-download complete")
    }

    /// Re-hash the cached Parakeet files against their manifest.
    public static func verifyManifest() async -> ManifestVerification {
        await ModelManifestService.shared.verify(
            repo: Self.parakeetRepoSlug, cacheRoot: AsrModels.defaultCacheDirectory()
        )
    }

    private static func recordManifest() async {
        let cacheRoot = AsrModels.defaultCacheDirectory()
        do {
            _ = try await ModelManifestService.shared.record(
                repo: Self.parakeetRepoSlug,
                cacheRoot: cacheRoot,
                sdkLabel: Self.sdkLabel
            )
        } catch {
            Logger.transcription.warning("Manifest record failed: \(error, privacy: .private)")
        }
    }

    public func transcribe(audioPath: URL, language: String? = nil, audioSource: AudioSourceType = .system) async throws -> [TranscriptSegment] {
        residency.began()
        defer { if let reason = residency.ended() { unloadModel(reason) } }
        let mgr = try await ensureLoaded()

        let startTime = ContinuousClock.now

        Logger.transcription.info("Transcribing: \(audioPath.lastPathComponent, privacy: .sensitive) with FluidAudio (source: \(String(describing: audioSource), privacy: .public))")

        // FluidAudio v0.14 dropped the `source:` parameter — caller now manages decoder state.
        // We allocate a fresh state per transcribe() since each call is an offline file pass.
        var decoderState = try TdtDecoderState()
        let result = try await mgr.transcribe(audioPath, decoderState: &decoderState, language: nil)

        let elapsed = ContinuousClock.now - startTime
        let seconds = elapsed.components.seconds
        let confidence = result.confidence

        // Group token timings into sentence-level segments by splitting on punctuation.
        // Disambiguate against FluidAudio.TokenTiming which now shares the name in scope.
        let timings: [TokenTiming] = (result.tokenTimings ?? []).map { t in
            TokenTiming(startTime: t.startTime, endTime: t.endTime, token: t.token)
        }
        var segments = Self.groupTokensIntoSegments(timings, language: language, confidence: confidence)

        // Apply Inverse Text Normalization (spoken → written form, e.g. "two hundred" → "200")
        let normalizer = textNormalizer
        if normalizer.isNativeAvailable {
            segments = segments.map { seg in
                let normalized = normalizer.normalizeSentence(seg.text)
                if normalized != seg.text {
                    // Keep word timings alive through ITN so the assignment layer can still split
                    // this segment at a diarization boundary (issue #120). ITN only reformats the
                    // whole-segment text — `words[*].text` stays the raw PRE-ITN token text. If this
                    // segment IS later split, the resulting piece(s) are reconstructed from those raw
                    // tokens and will NOT carry ITN formatting (documented known limitation, PR #121).
                    // `words: seg.words` here has no dedicated unit test — this whole block runs inside
                    // an actor method behind real ASR inference, not directly unit-testable. Tracked in
                    // #124: if this line silently dropped `words`, all current tests would still pass.
                    return TranscriptSegment(start: seg.start, end: seg.end, text: normalized, language: seg.language, confidence: seg.confidence, words: seg.words)
                }
                return seg
            }
            Logger.transcription.debug("ITN applied to \(segments.count) segments")
        }

        Logger.transcription.info("FluidAudio complete: \(segments.count) segments in \(seconds)s (confidence: \(confidence))")

        // Deduplication happens in the callers' transcribeStream, where the dropped count is recorded (P2).
        return segments
    }

    // MARK: - ASR configuration

    /// The long-form seam settings FluidAudio 0.18 moved under Parley (gotcha 103). `nil` takes FluidAudio's
    /// default: since 0.18, a repair probe on inter-word gaps from 0.5 s (was 1.5 s) and seam word timing
    /// realigned to the window that heard the word (new; off is the 0.17.7 behaviour). The OWNER decides after
    /// comparing recordings on main and on 0.18: to keep 0.17.7's values, set `(1.5, false)`. 0.18's rewritten
    /// seam merge has no switch and is not covered by this line.
    static let seamOverrides: (gapRepairMinGapSeconds: Double?, timingRealignment: Bool?) = (nil, nil)

    /// The exact `ASRConfig` this engine loads with: FluidAudio's defaults with `seamOverrides` applied. Public so
    /// `GoldenConfigTests` snapshots the real config, and a FluidAudio bump that moves an ASR default fails there.
    public static func makeAsrConfig() -> ASRConfig {
        let base = ASRConfig.default
        return ASRConfig(
            sampleRate: base.sampleRate,
            tdtConfig: base.tdtConfig,
            encoderHiddenSize: base.encoderHiddenSize,
            parallelChunkConcurrency: base.parallelChunkConcurrency,
            streamingEnabled: base.streamingEnabled,
            streamingThreshold: base.streamingThreshold,
            melChunkContext: base.melChunkContextOverride,
            dualDecodeArbitration: base.dualDecodeArbitration,
            seamGapRepair: base.seamGapRepair,
            seamGapRepairMinGapSeconds: seamOverrides.gapRepairMinGapSeconds ?? base.seamGapRepairMinGapSeconds,
            seamTimingRealignment: seamOverrides.timingRealignment ?? base.seamTimingRealignment,
            // FluidAudio 0.18.4+ (its #1134): the resampler `transcribe(url)` applies to Parley's 48 kHz chunks.
            // `.balanced` is FluidAudio's default and is kept (gotcha 108).
            resamplerQuality: base.resamplerQuality
        )
    }

    // MARK: - Lifecycle

    private func ensureLoaded() async throws -> AsrManager {
        if let mgr = manager {
            Logger.transcription.debug("FluidAudio already loaded")
            return mgr
        }
        // Offline, and never while a model download has FluidAudio online (#351).
        try await FluidAudioRuntime.prepareOfflineLoad(gate: downloads)
        if let mgr = manager { return mgr }  // another transcribe loaded it meanwhile
        let mgr = try await loader()
        manager = mgr
        return mgr
    }

    /// The Parakeet model from the local cache, FluidAudio offline: a model that fails to load throws here; FluidAudio
    /// never deletes and re-downloads it (#351).
    static func loadFromCache() async throws -> AsrManager {
        guard isModelCached() else {
            Logger.transcription.error("FluidAudio model not cached — download from Settings first")
            throw FluidAudioEngineError.modelNotDownloaded
        }
        let loadStart = ContinuousClock.now
        Logger.transcription.info("Loading FluidAudio model (Parakeet) from cache...")

        let models = try await AsrModels.loadFromCache()
        let mgr = AsrManager(config: makeAsrConfig())
        try await mgr.loadModels(models)

        let loadElapsed = ContinuousClock.now - loadStart
        Logger.transcription.info("FluidAudio model loaded in \(loadElapsed.components.seconds)s")
        return mgr
    }

    /// Let the Parakeet model go (about 0.43 GB, most of it on the Neural Engine, outside this process's own
    /// footprint) until the next `transcribe` reloads it from the local cache: under half a second, FluidAudio
    /// offline. Asked for during a `transcribe`, it happens when the last one in flight ends.
    ///
    /// While a model download is in progress only memory pressure releases it: the reload would have to wait for the
    /// download (`FluidAudioRuntime.prepareOfflineLoad`).
    public func releaseModels(_ reason: ModelReleaseReason) async {
        guard reason == .memoryPressure || !downloads.isAllowing else {
            Logger.transcription.info("FluidAudio model kept (\(reason.rawValue, privacy: .public)): a model download is in progress")
            return
        }
        guard residency.requestRelease(reason) else {
            Logger.transcription.info("FluidAudio model release (\(reason.rawValue, privacy: .public)) waits for the transcription in flight")
            return
        }
        unloadModel(reason)
    }

    private func unloadModel(_ reason: ModelReleaseReason) {
        guard manager != nil else { return }
        manager = nil
        Logger.transcription.info("FluidAudio model released (\(reason.rawValue, privacy: .public))")
    }
}

extension FluidAudioEngine {
    /// Group token timings into sentence-level segments by splitting on punctuation (.!?).
    /// Pure logic, no SDK dependency — testable.
    public nonisolated static func groupTokensIntoSegments(
        _ timings: [TokenTiming],
        language: String?,
        confidence: Float? = nil
    ) -> [TranscriptSegment] {
        var segments: [TranscriptSegment] = []
        var currentText = ""
        var currentWords: [WordTiming] = []
        var segStart: Double = 0
        var segEnd: Double = 0

        for (i, t) in timings.enumerated() {
            if currentText.isEmpty { segStart = t.startTime }
            currentText += t.token
            // Retain per-token timing so the assignment layer can split a segment that spans a
            // diarization speaker boundary (issue #120). `token` carries its own leading spacing,
            // matching how `currentText` is assembled, so a piece reconstructs by concatenation.
            currentWords.append(WordTiming(start: t.startTime, end: t.endTime, text: t.token))
            segEnd = t.endTime
            let endsWithPunct = t.token.last.map { ".!?".contains($0) } ?? false
            // Don't split on "." when the next token starts with a digit (e.g. "1." + "5 million")
            let isDecimalDot: Bool = endsWithPunct && t.token.last == "." && i + 1 < timings.count
                && timings[i + 1].token.first?.isNumber == true
            let isSentenceEnd = (endsWithPunct && !isDecimalDot) || i == timings.count - 1
            if isSentenceEnd {
                let trimmed = currentText.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty {
                    segments.append(TranscriptSegment(
                        start: segStart,
                        end: segEnd,
                        text: trimmed,
                        language: language,
                        confidence: confidence,
                        words: currentWords
                    ))
                }
                currentText = ""
                currentWords = []
            }
        }
        return segments
    }
}

public enum FluidAudioEngineError: LocalizedError {
    case modelNotDownloaded

    public var errorDescription: String? {
        "FluidAudio model not downloaded. Complete Setup or open Settings to download it."
    }
}
