import CoreML
import Foundation
import os
import FluidAudio

/// Where the diarizer's segmentation, embedding and PLDA models run (`diarization_compute_units`).
/// `.all` lets Core ML choose, which on Apple silicon puts them on the GPU: the fastest, and the largest
/// footprint. `.neuralEngine` measured the same speakers at about half the memory (30-min stream on an
/// M5 Pro: 1.02 -> 0.53 GB, 3.4 -> 5.2 s); `.cpuOnly` the same memory as the Neural Engine at twice its
/// time (three times the GPU's). An unknown value reads as `.all`, with a warning in the log.
public enum DiarizationComputeUnits: String, Codable, Equatable, Sendable {
    case all
    case neuralEngine = "neural_engine"
    case cpuOnly = "cpu_only"

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let value = DiarizationComputeUnits(rawValue: raw) else {
            Logger.config.warning("diarization_compute_units \"\(raw, privacy: .public)\" is not all, neural_engine or cpu_only — using all (the GPU)")
            self = .all
            return
        }
        self = value
    }

    /// The model configuration to load with; nil keeps FluidAudio's own default (`.all`) exactly.
    var modelConfiguration: MLModelConfiguration? {
        switch self {
        case .all: return nil
        case .neuralEngine: return MLModelConfigurationUtils.defaultConfiguration(computeUnits: .cpuAndNeuralEngine)
        case .cpuOnly: return MLModelConfigurationUtils.defaultConfiguration(computeUnits: .cpuOnly)
        }
    }
}

/// Speaker diarization using FluidAudio's OfflineDiarizerManager.
/// Uses pyannote segmentation + WeSpeaker embeddings + VBx clustering.
/// Models must be pre-downloaded via preDownloadModels() during setup.
public actor FluidAudioDiarizer: ExactCountClustering, SpeakerEmbedding, ModelReleasing {
    /// Keyed by effective forced speaker count; 0 = unforced (the hot path).
    private var managers: [Int: OfflineDiarizerManager] = [:]

    /// Euclidean distance threshold for unit-normalized embeddings. LOWER = stricter = more
    /// speakers kept apart; HIGHER = more merging. nil uses FluidAudio's default (0.6).
    ///
    /// Exposed because the default under-clusters real conference calls: on a 5-speaker call
    /// over compressed Meet audio, one cluster absorbed 28.7 of 51 minutes and a participant
    /// who genuinely spoke got no cluster at all.
    private let clusteringThreshold: Double?
    /// Upper bound on speakers. Helps VBx when the true count is known.
    private let maxSpeakers: Int?

    /// Whether to EXCLUDE overlapped speech when computing speaker embeddings.
    ///
    /// MUST default to true (FluidAudio's own default). Setting it false was catastrophic: an
    /// embedding computed over a window containing two voices is a blend of both, so with overlap
    /// included EVERY embedding converges and the clusterer sees a single speaker.
    ///
    /// Measured on AMI ES2004a (a 4-speaker reference meeting, clean audio), before FluidAudio 0.16
    /// fixed its inverted threshold (an effective cut of 0.894):
    ///   excludeOverlap = false -> 1 speaker  (639 of 642 embeddings in one cluster)
    ///   excludeOverlap = true  -> 4 speakers (correct; healthy cluster sizes 226/170/91/51)
    /// Since FluidAudio 0.18.7 fixed VBx, that file no longer separates the two at any cut (gotcha 108);
    /// other audio has not been measured, so the default stays true.
    private let excludeOverlap: Bool

    /// Exposed so a model-free unit test can assert the shipping default. The ground-truth AMI guard
    /// cannot run in CI (the fixture is git-ignored and the ML models are not downloaded there), so
    /// without this a revert to `false` would ship with the whole suite green — which is exactly how
    /// the original bug survived.
    public nonisolated var excludeOverlapSetting: Bool { excludeOverlap }

    /// The exact FluidAudio configuration this diarizer runs with — the single construction
    /// point, used by `ensureLoaded()` AND by the golden-config snapshot test. Public so the
    /// test snapshots the REAL config production builds, not a hand-rolled copy of it (a copy
    /// is how TranscriptMerger shipped six passing tests and zero production bytes). Any change
    /// to these values — ours or a FluidAudio default moving under a dependency bump — must
    /// show up as a red diff against the checked-in golden.
    /// - Parameter forcedSpeakerCount: the number of speakers the USER stated for this specific
    ///   recording. Overrides the diarizer's own `maxSpeakers`. Non-positive values are ignored —
    ///   "0 speakers" is not an answer, and pinning clustering to it would be worse than the
    ///   default. `nil` means "no answer given"; the configured/default behaviour applies.
    ///
    ///   `maxSpeakers` is a ceiling (FluidAudio 0.18.7's `SpeakerCountConstraints`: min 1, max N; VBx
    ///   re-clusters only when its count falls outside them). It gave exactly 2/3/4 on a speakerphone call
    ///   whose unbounded default found ONE speaker (2026-09-02), but a clusterer that finds two voices
    ///   where four were stated has met "at most four" and stops there (#407). A user's answer is routed
    ///   here first, so the diarizer's own count stands when it is within it; only a shortfall asks for
    ///   `exactSpeakerCount`.
    /// - Parameter exactSpeakerCount: exactly this many voices (`clustering.numSpeakers`: min = max), for
    ///   a re-detect's regrouping of an analysis that found fewer than stated (#407). Non-positive is no
    ///   count. When given, `forcedSpeakerCount` is not read.
    /// Segmentation windows per Core ML call. Fixed, not a config key: it changes memory only, never the output.
    public static let segmentationBatchSize = 8
    /// `clustering.warmStartFa`, pinned to FluidAudio 0.18.7's 0.07 (see `makeOfflineConfig`).
    public static let warmStartFa = 0.07

    public nonisolated func makeOfflineConfig(forcedSpeakerCount: Int? = nil, exactSpeakerCount: Int? = nil) -> OfflineDiarizerConfig {
        var config = OfflineDiarizerConfig(embeddingExcludeOverlap: excludeOverlap)
        // One speaker at every instant: SpeakerAssignment attributes ASR words by overlap, and echo dedup, the
        // re-detect's label overlap and the speaker-count merge all read the segments as turns. FluidAudio 0.18.2
        // changed its default to keep overlapping speech (`false`, its #1081); Parley keeps the output it was
        // tuned and tested on. Changing it is a transcript-shaping decision, not a dependency bump (gotcha 103).
        config.postProcessing.exclusiveSegments = true
        // 8 segmentation windows per model call instead of FluidAudio's 32: bit-identical segments, labels and
        // embeddings (AMI ES2004a and a 30-min file, GPU and Neural Engine) at about 300 MB less peak footprint,
        // in about the same time (gotcha 104, docs/parameters.md).
        config.segmentation.batchSize = Self.segmentationBatchSize
        // FluidAudio 0.18.8 moved the community clustering default `warmStartFa` 0.07 -> 0.1 (its #1277). On the AMI
        // re-detect harness that over-split single-speaker channels on its own (7 own over-splits against 2, and 1
        // regrouped voice recovered against 6), so Parley keeps the value it was measured with (gotcha 126).
        // Clustering only: not part of `preparationIdentity` or any cache key, so an analysis is shared as before.
        config.clustering.warmStartFa = Self.warmStartFa
        if let clusteringThreshold {
            config.clustering.threshold = clusteringThreshold
        }
        if let exact = exactSpeakerCount, exact > 0 {
            // min = max = exact: VBx's count outside it is re-clustered to it (K-Means on the analysis's embeddings).
            config.clustering.numSpeakers = exact
        } else if let forced = forcedSpeakerCount, forced > 0 {
            config.clustering.maxSpeakers = forced
        } else if let maxSpeakers {
            config.clustering.maxSpeakers = maxSpeakers
        }
        return config
    }

    /// One embedding at a time, never beside a pass, on these managers' models (`SpeakerModelGate`, #68).
    /// Not private: the tests hold it to see that every pass and every embedding goes through it.
    let modelGate = SpeakerModelGate()
    /// The embedding model's identity, hashed from its files once per diarizer.
    private var cachedEmbeddingIdentity: VoiceprintModelIdentity?

    /// Where the models run (`DiarizationComputeUnits`).
    private let computeUnits: DiarizationComputeUnits
    public nonisolated var computeUnitsSetting: DiarizationComputeUnits { computeUnits }

    public init(clusteringThreshold: Double? = nil, maxSpeakers: Int? = nil, excludeOverlap: Bool = true,
                computeUnits: DiarizationComputeUnits = .all) {
        self.clusteringThreshold = clusteringThreshold
        self.maxSpeakers = maxSpeakers
        self.excludeOverlap = excludeOverlap
        self.computeUnits = computeUnits
        ResidentModels.register(self)
    }

    // MARK: - Releasing the models

    /// The passes and embeddings in flight on these managers, and a release waiting for them.
    private var residency = ModelResidency()

    /// `body` on the models, through the gate, counted in flight: a release asked for meanwhile waits for it, and
    /// happens when the last one ends.
    private func onModels<T>(_ use: SpeakerModelGate.Use, _ body: () async throws -> T) async rethrows -> T {
        residency.began()
        defer { if let reason = residency.ended() { dropManagers(reason) } }
        switch use {
        case .pass: return try await modelGate.pass(body)
        case .embedding: return try await modelGate.embedding(body)
        }
    }

    /// Let every manager go — the unforced one, the forced count's and an embedding's own — until the next pass
    /// reloads from the local cache (about 135 ms, FluidAudio offline). An idle manager holds about 0.9 GB on the GPU
    /// (about half that on the Neural Engine). Asked for during a pass or an embedding, it happens when the last one in
    /// flight ends: a pass never loses its models and never loads a second stack beside one dropped under it.
    ///
    /// While a model download is in progress only memory pressure releases them: the reload would have to wait for the
    /// download (`FluidAudioRuntime.prepareOfflineLoad`).
    public func releaseModels(_ reason: ModelReleaseReason) async {
        guard reason == .memoryPressure || !downloads.isAllowing else {
            Logger.transcription.info("Diarization models kept (\(reason.rawValue, privacy: .public)): a model download is in progress")
            return
        }
        guard residency.requestRelease(reason) else {
            Logger.transcription.info("Diarization models release (\(reason.rawValue, privacy: .public)) waits for the pass in flight")
            return
        }
        dropManagers(reason)
    }

    private func dropManagers(_ reason: ModelReleaseReason) {
        guard !managers.isEmpty else { return }
        let count = managers.count
        managers.removeAll()
        forcedSlots = ForcedManagerSlots()
        Logger.transcription.info("Diarization models released (\(reason.rawValue, privacy: .public)): \(count, privacy: .public) model stack(s)")
    }

    /// - Parameter numSpeakers: the user's stated speaker count for this recording, or `nil`.
    ///   Until #67 this parameter was accepted and silently discarded — the body loaded one manager
    ///   and called `process` regardless — so every caller that passed a hint got the default
    ///   behaviour and no error. It is now routed to `clustering.maxSpeakers`.
    public func diarize(audioPath: URL, numSpeakers: Int?) async throws -> DiarizationResult {
        let startTime = ContinuousClock.now
        Logger.transcription.info("FluidAudio diarization starting: \(audioPath.lastPathComponent, privacy: .sensitive)")

        let result = try await onModels(.pass) {
            try await self.ensureLoaded(forcedSpeakerCount: numSpeakers).process(audioPath)
        }
        return Self.makeResult(segments: result.segments, speakerDatabase: result.speakerDatabase, startTime: startTime)
    }

    /// - Parameter audio: mono samples at the diarizer's target sample rate (16 kHz), already
    ///   decoded by the caller. See the protocol doc for why this overload exists (#204).
    public func diarize(
        audio: [Float],
        numSpeakers: Int?,
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> DiarizationResult {
        let startTime = ContinuousClock.now
        Logger.transcription.info("FluidAudio diarization starting: \(audio.count, privacy: .public) samples (pre-decoded)")

        let result = try await onModels(.pass) {
            try await self.ensureLoaded(forcedSpeakerCount: numSpeakers).process(audio: audio, progressCallback: progress)
        }
        return Self.makeResult(segments: result.segments, speakerDatabase: result.speakerDatabase, startTime: startTime)
    }

    // MARK: - The analysis kept for a re-detect (#341)

    /// The settings `prepare` reads — segmentation and embedding, and where the models run — spelled
    /// out by FluidAudio's own descriptions, so a field it adds (0.18 adds `segmentation.batchSize`)
    /// is part of the identity without a change here. The clustering settings are not: the forced
    /// count is exactly what differs between the passes that share an analysis.
    public nonisolated var preparationIdentity: String {
        let config = makeOfflineConfig()
        return "segmentation=\(config.segmentation) embedding=\(config.embedding) computeUnits=\(computeUnits.rawValue)"
    }

    /// FluidAudio's `prepare` (segmentation + embeddings), on the manager for `speakerCountHint` —
    /// the one the first clustering loads anyway. `prepare` reads only the segmentation and embedding
    /// settings, which every manager here shares, so the result is the same whichever runs it.
    public func prepare(
        audio: [Float],
        speakerCountHint: Int?,
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> PreparedSpeakerAnalysis {
        let startTime = ContinuousClock.now
        let prepared = try await onModels(.pass) {
            try await self.ensureLoaded(forcedSpeakerCount: speakerCountHint).prepare(audio: audio, progressCallback: progress)
        }
        let elapsed = ContinuousClock.now - startTime
        Logger.transcription.info(
            "FluidAudio speaker analysis prepared: \(prepared.embeddingCount, privacy: .public) embeddings over \(audio.count, privacy: .public) samples in \(elapsed.components.seconds, privacy: .public)s")
        // `audio` is the buffer `prepared` already holds (an array's storage is shared, never copied here).
        return PreparedSpeakerAnalysis(payload: prepared, sampleCount: audio.count, embeddingCount: prepared.embeddingCount, samples: audio)
    }

    /// FluidAudio's `cluster` of a prepared analysis, on the manager for `numSpeakers`: what
    /// `diarize(audio:numSpeakers:)` gives, without its model pass over the audio.
    public func cluster(_ prepared: PreparedSpeakerAnalysis, numSpeakers: Int?) async throws -> DiarizationResult {
        guard let analysis = prepared.payload as? PreparedDiarization else { throw ForeignSpeakerAnalysis() }
        let startTime = ContinuousClock.now
        let result = try await onModels(.pass) {
            try await self.ensureLoaded(forcedSpeakerCount: numSpeakers).cluster(analysis)
        }
        return Self.makeResult(segments: result.segments, speakerDatabase: result.speakerDatabase, startTime: startTime)
    }

    /// FluidAudio's `cluster` of a prepared analysis at exactly `count` voices (#407), on a manager of its
    /// own (`exactCountKey`): VBx's answer outside [count, count] is re-clustered to `count` from the same
    /// embeddings. No model pass over the audio. A count under 1 is 1.
    public func cluster(_ prepared: PreparedSpeakerAnalysis, exactly count: Int) async throws -> DiarizationResult {
        guard let analysis = prepared.payload as? PreparedDiarization else { throw ForeignSpeakerAnalysis() }
        // It loads a manager of its own (`ensureLoaded(key:)`), as a pass does: the scratch lease the launch
        // sweep respects (`ScratchLease`), as `embed` takes it. The `prepare` that made the analysis took it
        // already in this process; held again here, the rule does not lean on that.
        ScratchLease.hold()
        let startTime = ContinuousClock.now
        let result = try await onModels(.pass) {
            try await self.ensureLoaded(key: Self.exactCountKey(count)).cluster(analysis)
        }
        return Self.makeResult(segments: result.segments, speakerDatabase: result.speakerDatabase, startTime: startTime)
    }

    // MARK: - Speaker embedding (speaker memory, #68)

    /// The folders of the two models a speaker vector is made by (FBANK features, then WeSpeaker).
    static func embeddingModelFolders(baseDir: URL = OfflineDiarizerModels.defaultModelsDirectory()) -> [URL] {
        let repoDir = baseDir.appendingPathComponent(Repo.diarizer.folderName)
        return [ModelNames.OfflineDiarizer.fbankPath, ModelNames.OfflineDiarizer.embeddingPath].map {
            repoDir.appendingPathComponent($0)
        }
    }

    /// Length of a WeSpeaker vector.
    static let embeddingDimension = 256
    static let embeddingProvider = "fluidaudio-offline-diarizer"

    /// Which model makes the speaker vectors of the diarizer cached under `baseDir`: the pinned
    /// revision and the SHA-256 of the two model folders. A look at the files, never a load and never a
    /// download. It throws unless the cache is this revision's (`isDiarizationCached`: files under
    /// another revision's marker are another model, whatever they hash to).
    static func embeddingIdentity(baseDir: URL = OfflineDiarizerModels.defaultModelsDirectory()) throws -> VoiceprintModelIdentity {
        guard isDiarizationCached(baseDir: baseDir) else { throw FluidAudioEngineError.modelNotDownloaded }
        return VoiceprintModelIdentity(
            provider: embeddingProvider, revision: Repo.diarizer.revision,
            digest: try SpeakerEmbeddingModelDigest.digest(ofModelFoldersAt: embeddingModelFolders(baseDir: baseDir)),
            dimension: embeddingDimension, recipe: SpeakerPrintExtractor.recipeVersion)
    }

    /// The identity of this diarizer's embedding model, hashed from its files once per diarizer.
    public func embeddingIdentity() async throws -> VoiceprintModelIdentity {
        if let cachedEmbeddingIdentity { return cachedEmbeddingIdentity }
        // About 20 MB of files: hashed off the actor, once.
        let identity = try await Task.detached(priority: .utility) { try Self.embeddingIdentity() }.value
        cachedEmbeddingIdentity = identity
        return identity
    }

    /// How many of the managers (model stacks) this diarizer made are still alive, held in `managers`
    /// or by a call in flight: the tests' view of what is loaded. One an eviction dropped while a
    /// caller still holds it is alive, and counts.
    var liveManagerCount: Int { made.filter { $0.manager != nil }.count }

    /// The forced counts whose managers are held, least recently used first (the tests' view).
    var heldForcedCounts: [Int] { forcedSlots.held }

    /// Loads the manager of a forced count as a pass does once it is inside the gate, for a test that
    /// holds the gate's pass itself: a second pass begun while an embedding waits goes after that
    /// embedding (`SpeakerModelGate`), so the test cannot run a whole `diarize` there.
    func loadManagerAsAPassDoes(forcedSpeakerCount: Int) async throws {
        _ = try await ensureLoaded(forcedSpeakerCount: forcedSpeakerCount)
    }

    private final class MadeManager {
        weak var manager: OfflineDiarizerManager?
        init(_ manager: OfflineDiarizerManager) { self.manager = manager }
    }
    private var made: [MadeManager] = []

    /// One vector per span of `audio` (16 kHz mono), as the model gives it: FluidAudio's `embedSpans`,
    /// the same kind of vector as a diarization's speaker database. No segmentation, no clustering.
    ///
    /// Runs on a manager that is already loaded when there is one (the vectors do not depend on the
    /// clustering settings, the only thing the managers differ in), so a diarizer that has diarized
    /// loads nothing more. With none loaded it loads an unforced one from the local cache (FluidAudio
    /// offline, #351) into the forced managers' slot (`embeddingSlot`), not the unforced slot, which
    /// is never evicted: a later re-detect at a stated count releases it before its own manager
    /// loads, and a later unforced pass takes it over. One model stack either way.
    ///
    /// The manager is chosen inside the gate, as every pass loads its own inside the gate: while an
    /// embedding runs nothing is loaded or evicted, and a manager picked before the wait could have
    /// been evicted during it, alive as a second model stack for as long as the embedding held it.
    public func embed(audio: [Float], spans: [Range<TimeInterval>]) async throws -> [[Float]] {
        guard !spans.isEmpty else { return [] }
        // It may load a manager (`ensureLoaded(key:)`), as a pass does: the same scratch lease the launch sweep
        // respects (`ScratchLease`), taken before anything the diarizer touches can land in the temp folder.
        ScratchLease.hold()
        return try await onModels(.embedding) {
            let mgr: OfflineDiarizerManager
            if let loaded = self.managers[0] ?? self.forcedSlots.held.last.flatMap({ self.managers[$0] }) {
                mgr = loaded
            } else {
                mgr = try await self.ensureLoaded(key: Self.embeddingSlot)
            }
            return try await mgr.embedSpans(audioSource: ArrayAudioSampleSource(samples: audio), spans: spans)
        }
    }

    /// Shared segment-mapping + completion logging behind both `diarize` overloads above.
    ///
    /// Takes FluidAudio's raw segments/database rather than its `DiarizationResult` struct: that
    /// type's name collides with OUR `DiarizationResult` (same bare name), and FluidAudio also
    /// ships a top-level `public struct FluidAudio` — so `FluidAudio.DiarizationResult` resolves
    /// to a (nonexistent) member of THAT struct, not a module-qualified type reference. Passing
    /// the two fields separately sidesteps needing to name the colliding type at all.
    private static func makeResult(
        segments rawSegments: [TimedSpeakerSegment],
        speakerDatabase rawSpeakerDatabase: [String: [Float]]?,
        startTime: ContinuousClock.Instant
    ) -> DiarizationResult {
        let segments = rawSegments.map { seg in
            DiarizedSegment(
                start: Double(seg.startTimeSeconds),
                end: Double(seg.endTimeSeconds),
                speaker: seg.speakerId,
                qualityScore: seg.qualityScore
            )
        }

        let speakerDatabase = rawSpeakerDatabase ?? [:]

        let elapsed = ContinuousClock.now - startTime
        let speakerCount = Set(segments.map(\.speaker)).count
        Logger.transcription.info(
            "FluidAudio diarization complete: \(segments.count) segments, \(speakerCount) speakers in \(elapsed.components.seconds)s"
        )

        return DiarizationResult(segments: segments, speakerDatabase: speakerDatabase)
    }

    /// Its diarization model is cached — VAD is optional: the quality gate skips it (L review 232). A look, never a download.
    public nonisolated func isReady() async -> Bool { Self.isDiarizationCached() }

    /// Returns true if all diarization model files are present in the local cache.
    /// Used by ensureLoaded() — does NOT require VAD so existing installs keep working.
    public static func isDiarizationCached(
        baseDir: URL = OfflineDiarizerModels.defaultModelsDirectory()
    ) -> Bool {
        let repoDir = baseDir.appendingPathComponent(Repo.diarizer.folderName)
        let fm = FileManager.default
        // Check directory existence first — primes the VFS metadata cache so
        // subsequent child-path checks reflect the current on-disk state.
        guard fm.fileExists(atPath: repoDir.path) else { return false }
        // The diarizer's revision is pinned: files from another revision (or from before FluidAudio
        // wrote markers) are not this model, and loading offline refuses them. Not cached, so Setup
        // fetches it instead of a transcription failing (#351).
        guard ModelRevisionMarker.matches(repoDir: repoDir, revision: Repo.diarizer.revision) else { return false }
        return ModelNames.OfflineDiarizer.requiredModels.allSatisfy {
            fm.fileExists(atPath: repoDir.appendingPathComponent($0).path)
        }
    }

    /// Returns true if ALL models (diarization + VAD) are present.
    /// Used by Setup/Settings UI to gate "ready" state — ensures full capability after setup.
    public static func isFullyReady() -> Bool {
        isDiarizationCached() && VadSpeechMap.isModelCached()
    }

    /// Download diarization + VAD models to the local cache without keeping them in memory.
    /// Safe to call if already cached — managers skip re-download.
    public static func preDownloadModels(
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        try await FluidAudioRuntime.allowingDownloads {
            let mgr = OfflineDiarizerManager()
            try await mgr.prepareModels()
        }
        Logger.transcription.info("FluidAudio diarization model pre-download complete")

        try await VadSpeechMap.preDownloadModel()
    }

    /// `OfflineDiarizerManager` takes its config at init and exposes no per-call override, so a
    /// forced speaker count needs its own manager. Managers are cached per effective count: the
    /// unforced one is the hot path and is never rebuilt, and a re-diarization at a user-stated
    /// count pays one model load (from the local cache — no download) the first time that count
    /// is used.
    ///
    /// Besides the unforced one (key 0, never evicted; all of them go together on `releaseModels`), ONE forced count is kept (`ForcedManagerSlots`),
    /// and it is released BEFORE another loads. Keying without a bound let every distinct count
    /// accumulate its own manager, each holding the full pyannote + WeSpeaker + VBx models — capped at
    /// 21 only by the UI stepper's 1...20 range, which is not a property this actor should depend on.
    ///
    /// One, not two, although a re-detect of the mic channel asks for N+1 voices and then, without an
    /// echo voice, for N (#265), so a clean channel reloads both on every re-detect. Measured in a
    /// release build (M5 Pro, GPU, 600 s of audio): a load from the local cache takes about 135 ms
    /// (200–550 ms the first in a process), while a manager kept idle after its pass holds about
    /// 0.9 GB — keeping the wider pass's beside the stated count's raised the peak from about 0.97 to
    /// 1.39 GB, and what stays held while the dialog is open from about 0.47 to 1.36 GB. Releasing
    /// before the load also keeps the peak below the earlier one-deep slot's, which released the old
    /// manager only after the new one had loaded.
    private var forcedSlots = ForcedManagerSlots()

    /// The download gate a load waits on and a release defers to (`FluidAudioRuntime.prepareOfflineLoad`).
    private(set) var downloads = FluidAudioRuntime.downloads
    /// A test's gate.
    func use(downloads gate: ModelDownloadGate) { downloads = gate }
    /// Passes and embeddings in flight on the models (tests).
    var passesInFlight: Int { residency.passes }

    /// The key of the unforced manager an embedding loaded for itself (`embed`). Held in the forced
    /// managers' slot, so it is evicted like one of them; never a speaker count.
    static let embeddingSlot = -1

    /// The key of an exact count's manager (#407): below `embeddingSlot`, so never a forced count's
    /// (positive), the unforced one's (0) or an embedding's. Held in the forced managers' slot like
    /// them: a re-detect's regrouping replaces the stated count's manager, never sits beside it.
    static func exactCountKey(_ count: Int) -> Int { embeddingSlot - max(count, 1) }

    /// The exact count a key stands for, nil for any other key.
    static func exactCount(ofKey key: Int) -> Int? { key < embeddingSlot ? embeddingSlot - key : nil }

    private func ensureLoaded(forcedSpeakerCount: Int? = nil) async throws -> OfflineDiarizerManager {
        // Every diarization pass comes through here, and FluidAudio's offline pass maps the channel to a
        // `fluidaudio-streaming-*.raw` in the temp folder: the lease the launch sweep respects (`ScratchLease`).
        ScratchLease.hold()
        // A non-positive count is a NO-OP by design, not an error: it means "no hint", and maps to
        // the same unforced slot as nil. Callers that consider 0 a caller bug reject it themselves —
        // `TranscriptRediarizer.rediarize` throws `invalidSpeakerCount` before reaching here — because
        // there it also disables absorption, which makes it meaningful rather than merely absent.
        return try await ensureLoaded(key: forcedSpeakerCount.map { $0 > 0 ? $0 : 0 } ?? 0)
    }

    /// - Parameter key: a forced speaker count, 0 for the unforced manager, `embeddingSlot`, or an
    ///   `exactCountKey`.
    private func ensureLoaded(key: Int) async throws -> OfflineDiarizerManager {
        if let mgr = managers[key] {
            if key != 0 { forcedSlots.used(key) }
            return mgr
        }
        // An embedding's own manager is an unforced one: the first unforced pass takes it over
        // rather than loading the same models beside it.
        if key == 0, let own = managers[Self.embeddingSlot] {
            managers[Self.embeddingSlot] = nil
            forcedSlots.handedOver(Self.embeddingSlot)
            managers[0] = own
            return own
        }

        guard Self.isDiarizationCached() else {
            Logger.transcription.error("Diarization models not cached — download from Settings first")
            throw FluidAudioEngineError.modelNotDownloaded
        }

        // Offline: load only, never a re-download, and never while a model download has FluidAudio online (#351).
        try await FluidAudioRuntime.prepareOfflineLoad(gate: downloads)
        if let mgr = managers[key] { return mgr }  // loaded meanwhile
        let loadStart = ContinuousClock.now
        Logger.transcription.info("Loading FluidAudio diarization models from cache...")

        // Exclude overlapped speech from embeddings (FluidAudio's default). The previous code
        // forced this to false, on the theory that on a mixed mono stream "all remote speech is
        // technically overlapping" so the mask would discard most embeddings. That reasoning is
        // wrong -- the mask marks frames where two SPEAKERS overlap, not merely remote speech --
        // and the override caused exactly the collapse it was meant to avoid (see excludeOverlap).
        if !excludeOverlap {
            Logger.transcription.warning(
                "Diarization: excludeOverlap is FALSE — speaker embeddings will blend overlapping voices and are expected to collapse into a single speaker. On a 4-speaker reference meeting it once gave 1 speaker instead of 4 (older FluidAudio, gotcha 108). Remove diarization_exclude_overlap from config.json."
            )
        }
        let exact = Self.exactCount(ofKey: key)
        let config = makeOfflineConfig(forcedSpeakerCount: key > 0 ? key : nil, exactSpeakerCount: exact)
        Logger.transcription.info(
            "Diarizer clustering: threshold=\(self.clusteringThreshold.map { String($0) } ?? "default", privacy: .public) maxSpeakers=\(config.clustering.maxSpeakers.map(String.init) ?? "default", privacy: .public) numSpeakers=\(config.clustering.numSpeakers.map(String.init) ?? "default", privacy: .public) forcedByUser=\(key > 0 ? String(key) : exact.map { "exactly \($0)" } ?? "no", privacy: .public) excludeOverlap=\(self.excludeOverlap, privacy: .public) computeUnits=\(self.computeUnits.rawValue, privacy: .public)"
        )
        // Room first: the evicted manager's models are released before the new ones load.
        if key != 0 {
            for evicted in forcedSlots.makeRoom(for: key) { managers[evicted] = nil }
        }
        let mgr = OfflineDiarizerManager(config: config)
        made.removeAll { $0.manager == nil }
        made.append(MadeManager(mgr))
        try await mgr.prepareModels(configuration: computeUnits.modelConfiguration)

        let elapsed = ContinuousClock.now - loadStart
        Logger.transcription.info("FluidAudio diarization models loaded in \(elapsed.components.seconds)s")

        // Actors re-enter at every `await`, and `prepareModels()` above is one. Two callers that
        // both missed the cache before it will both arrive here having loaded the full model stack.
        // Keep whichever landed first so concurrent callers converge on one manager.
        if let existing = managers[key] {
            if key != 0 { forcedSlots.used(key) }
            return existing
        }

        // Key 0 (unforced) is kept until the models are released (`releaseModels`) and evicts nothing. A forced count takes its slot; a
        // concurrent load may have filled the slots meanwhile, so whatever the bound now drops goes.
        if key != 0 {
            for evicted in forcedSlots.loaded(key) { managers[evicted] = nil }
        }
        managers[key] = mgr
        return mgr
    }
}

/// Which forced-count diarizer managers `FluidAudioDiarizer` keeps (#265 review): the `capacity` most
/// recently used, by speaker count, room made before a load. Pure, so the bound is tested without
/// loading a model.
struct ForcedManagerSlots {
    /// One: an idle manager holds about 0.9 GB after a pass, a reload costs about 135 ms.
    static let capacity = 1
    /// The counts held, least recently used first.
    private(set) var held: [Int] = []

    /// `count` was found held and used again.
    mutating func used(_ count: Int) {
        guard let i = held.firstIndex(of: count) else { return }
        held.append(held.remove(at: i))
    }

    /// Before `count` loads: the counts to evict so that at most `capacity - 1` are held during the load.
    mutating func makeRoom(for count: Int) -> [Int] {
        held.removeAll { $0 == count }
        let excess = max(0, held.count - (Self.capacity - 1))
        let evicted = Array(held.prefix(excess))
        held.removeFirst(excess)
        return evicted
    }

    /// `count`'s manager now lives elsewhere (an embedding's own, taken over as the unforced one): no
    /// longer held here, and not evicted.
    mutating func handedOver(_ count: Int) {
        held.removeAll { $0 == count }
    }

    /// `count` finished loading and is held: the counts the bound drops (normally none).
    @discardableResult
    mutating func loaded(_ count: Int) -> [Int] {
        held.removeAll { $0 == count }
        held.append(count)
        let excess = max(0, held.count - Self.capacity)
        let evicted = Array(held.prefix(excess))
        held.removeFirst(excess)
        return evicted
    }
}
