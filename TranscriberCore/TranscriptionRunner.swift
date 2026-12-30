import Foundation
import os

public struct TranscriptionResult {
    public let jsonPath: URL
    /// Older recordings whose audio the session's chunk passes deleted for the storage limit (#224).
    public var removedRecordings: [String]
    /// The quota pass the transcript's write queued (#224): it runs after the record is written, never waited for there —
    /// the completion notice waits for it, bounded, to say what it removed. nil when no pass was queued.
    public var quotaPass: QuotaOutcome?

    public init(jsonPath: URL, removedRecordings: [String] = [], quotaPass: QuotaOutcome? = nil) {
        self.jsonPath = jsonPath
        self.removedRecordings = removedRecordings
        self.quotaPass = quotaPass
    }
}

/// What a queued quota pass removed (#224), once it has run: the recordings whose audio it deleted
/// (`StorageManager.QuotaReport.removedRecordings`). Waited for only with a bound.
public final class QuotaOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var removed: [String]?
    private var waiters: [@Sendable ([String]) -> Void] = []

    public init() {}

    /// The pass ran (or failed: `[]`). Only the first delivery counts.
    public func deliver(removedRecordings: [String]) {
        let waiting = lock.withLock { () -> [@Sendable ([String]) -> Void] in
            guard removed == nil else { return [] }
            removed = removedRecordings
            defer { waiters = [] }
            return waiters
        }
        for waiter in waiting { waiter(removedRecordings) }
    }

    /// What the pass removed, or nil when it had not run within `seconds`.
    public func removedRecordings(within seconds: Double) async -> [String]? {
        let answer: Result<[String], Error> = await boundedReply("quota pass", seconds: seconds) { done in
            let now = lock.withLock { () -> [String]? in
                if let removed { return removed }
                waiters.append { done(.success($0)) }
                return nil
            }
            if let now { done(.success(now)) }
        }
        return try? answer.get()
    }
}

@MainActor
public final class TranscriptionRunner {
    public enum RunnerError: LocalizedError {
        case engineNotReady(String)
        case engineUnavailable(String)
        case failed(String)

        public var errorDescription: String? {
            switch self {
            case .engineNotReady(let name):
                return "Engine '\(name)' is not ready. It may need to download a model first."
            case .engineUnavailable(let name):
                return "Engine '\(name)' is not available on this version of macOS."
            case .failed(let msg):
                return msg
            }
        }
    }

    private var transcriber: (any TranscriptionEngine)?
    private var lastEngineID: EngineID?
    private var diarizer: (any DiarizationProvider)? = FluidAudioDiarizer()
    /// False once `disableDiarization()` turns diarization off, so config changes never clobber
    /// that explicit choice.
    private var diarizerIsDefault = true
    /// The settings the current default diarizer was built with. Rebuilding it on every job would
    /// discard the actor's cached OfflineDiarizerManager and reload the ML models each recording.
    private var diarizerSettings: (threshold: Double?, maxSpeakers: Int?, excludeOverlap: Bool, computeUnits: DiarizationComputeUnits)?
    private let vadSpeechMap = VadSpeechMap()

    public private(set) var chunkRotator: ChunkRotator?
    public private(set) var chunkProcessor: ChunkProcessor?
    /// Where a finished recording's unnamed voice prints go (#68). nil: the store at its default place,
    /// opened only when `speaker_memory` is on and there is a print to keep. Tests hand in a fake-backed one.
    var speakerPrintStoreForTesting: VoiceprintStore?

    /// Test seam: `setupChunkedPipeline` throws before creating the processor.
    var failSetupForTesting = false
    /// Test seam: the engines the chunked pipeline is set up with, in place of the configured ones.
    var enginesForTesting: (transcriber: any TranscriptionEngine, diarizer: (any DiarizationProvider)?)?
    /// Test seam: `finalize` sleeps this long before doing anything.
    var finalizeDelayForTesting: Duration?
    /// Test seam: `run` takes its engine and diarizer from here rather than `prepareEngine`. Never set in production.
    var engineFactoryForTesting: ((Config) throws -> (any TranscriptionEngine, (any DiarizationProvider)?))?
    /// Where the transcript's looks at its folder run — which chunk files are there, the leftover WAVs, the mic file —
    /// off the main actor, bounded (L review 158). The coordinator hands over its own; tests inject one that hangs.
    public var folderReads: FolderReads = .shared
    /// The bound on one such look, in awake seconds; a folder that does not answer throws `FolderNotAnswering`.
    public var folderReadSeconds: Double = 15
    /// The bound on the transcript's writes (L review 185), in awake seconds: longer than a look — a slow share writes a
    /// long meeting's record — but never unbounded. Past it the write is not waited for: `FolderNotAnswering`, and nothing
    /// is claimed.
    public var folderWriteSeconds: Double = 30
    /// The leftover WAVs' deletes (L review 215): run after the record is written, never inside a bounded read — the list the
    /// look found (L review 240). Tests slow them.
    var leftoverRemoval: @Sendable ([URL]) -> Void = { TranscriptionRunner.removeLeftoverWAVs($0) }
    private enum SetupFailure: Error { case forTesting }

    /// The thermal and Low Power policy (`ProcessingPolicy`, `.fileTranscription`): a file's echo cancellation and far-end
    /// lift run at its QoS (utility at most while hot or in Low Power Mode). Its ASR and diarization run in the caller's
    /// task, at the caller's priority. Tests hand in their own.
    public var throttle: ProcessingThrottle = .shared

    private let wavHeaderSize = 44
    private var detectedLanguages: [String] = []

    public init() {}

    /// Transcribes one recording's files: the CLI, and the legacy single-file recovery. Dual-stream input is archived to
    /// AAC in `outputDirectory`; the source WAVs are then deleted unless `keepInputs` (the CLI: files it was handed are the
    /// user's, #362) or `preserve_source_wav`.
    public func run(
        systemAudio: URL,
        micAudio: URL?,
        outputDirectory: URL,
        config: Config,
        provenance: CaptureProvenance? = nil,
        micEchoCancel: MicEchoCancelSetup = .off,
        keepInputs: Bool = false
    ) async throws -> TranscriptionResult {
        let (transcriber, diarizer) = try engineFactoryForTesting?(config) ?? prepareEngine(config: config)
        // The run's models go when it ends, whether it wrote a transcript or threw: nothing else needs them until the
        // next job, which reloads them from the local cache.
        let vad = vadSpeechMap
        func release() async {
            await transcriber.releaseModels(.pipelineIdle)
            await diarizer?.releaseModels(.pipelineIdle)
            await vad.releaseModels(.pipelineIdle)
        }
        do {
            let result = try await runPass(systemAudio: systemAudio, micAudio: micAudio, outputDirectory: outputDirectory,
                                           config: config, provenance: provenance, micEchoCancel: micEchoCancel,
                                           keepInputs: keepInputs, transcriber: transcriber, diarizer: diarizer)
            await release()
            return result
        } catch {
            await release()
            throw error
        }
    }

    private func runPass(
        systemAudio: URL,
        micAudio: URL?,
        outputDirectory: URL,
        config: Config,
        provenance: CaptureProvenance?,
        micEchoCancel: MicEchoCancelSetup,
        keepInputs: Bool,
        transcriber: any TranscriptionEngine,
        diarizer: (any DiarizationProvider)?
    ) async throws -> TranscriptionResult {
        let startTime = ContinuousClock.now
        detectedLanguages = []

        let isDualStream = micAudio != nil
        // No mic — tuples with system-only URLs (the mic is skipped below).
        let discoveryMic = micAudio ?? systemAudio
        let folder = systemAudio.deletingLastPathComponent().path, runKey = folder + "#run:" + systemAudio.lastPathComponent
        // Discovery, header repair and every file size the run needs: one look on the folder's queue, bounded — never on the
        // main actor (L review 217). The repair writes: the write bound. A folder that does not answer is never transcribed
        // blind.
        guard let found = await folderReads.read("transcript: segments", folder: folder, key: runKey, seconds: folderWriteSeconds, {
            let segments = TranscriberCore.discoverSegments(systemAudio: systemAudio, micAudio: discoveryMic)
            // Repair any orphaned segment whose header was never finalized (writer killed
            // mid-recording) so the recovered PCM is decodable — the chunked path repairs in
            // ChunkProcessor, this is the single-file / crash-recovery / CLI path (#85).
            _ = repairSegmentHeaders(segments)
            let files = segments.flatMap { [$0.system, $0.mic] }
            return RunLook(segments: segments, sizes: Dictionary(files.map { ($0.path, Self.fileSize(of: $0)) }, uniquingKeysWith: { first, _ in first }))
        }) else { throw FolderNotAnswering() }
        let segments = found.segments
        var allSegments: [LabeledSegment] = []
        var audioPaths: [URL] = []
        // Captured from a single-segment embedding (length == dim) before any accumulation,
        // so EchoDeduplicator can pool multi-segment embeddings without inferring the dim.
        var embeddingDim = 0
        // #93: every segment that actually contributed audio, so each (not just the base pair)
        // is archived to its own AAC and reflected in the transcript's audio_paths.
        var contributingPairs: [AudioArchiver.SegmentPair] = []
        // Each per-segment WAV starts at its own file-relative t=0 (#135 H2): segment 2's
        // "minute 2" is not the same instant as segment 1's "minute 2". Collected here, per
        // segment, so a cumulative offset can be added to every timestamp below before merge —
        // segment 0 keeps offset 0, so single-file behaviour is unchanged.
        var perSegmentSystem: [[LabeledSegment]] = []
        var perSegmentMic: [[LabeledSegment]] = []
        // Each segment is diarized independently, so segment 1's "Speaker 1" and segment 2's
        // "Speaker 1" are unrelated raw labels (#135 H3). Kept per-segment (never merged with
        // `existing + new` — that concatenated two different people's embeddings under one key)
        // so `reconcileRecoverySegments` can reconcile them into one global namespace below.
        var perSegmentRemoteDb: [[String: [Float]]] = []
        var perSegmentLocalDb: [[String: [Float]]] = []
        // Mic echo cancellation (#342), per segment: the CLI's `--echo-cancel`. The cleaned copies are scratch.
        var echoRecords: [MicEchoCancelRecord] = []
        // Which recovery segment each record is for, to place it on the timeline (#365).
        var echoRecordSegments: [Int] = []
        var echoFailures = 0
        // Each recovery segment's far-end lift (#374), with cancellation or without it: echo dedup's headphone guard.
        var liftRecords: [(segment: Int, lift: FarEndLiftRecord)] = []
        var echoScratch: [URL] = []
        defer { for url in echoScratch { try? FileManager.default.removeItem(at: url) } }

        for (index, segmentPair) in segments.enumerated() {
            if index > 0 {
                Logger.transcription.info("Transcribing recovery segment \(index + 1)")
            }

            let systemResult = try await transcribeStream(
                audioPath: segmentPair.system,
                fileSize: found.sizes[segmentPair.system.path] ?? 0,
                source: "remote",
                transcriber: transcriber,
                diarizer: diarizer,
                label: "system\(index > 0 ? "-\(index + 1)" : "")",
                audioSource: .system,
                config: config,
                echoReference: nil
            )
            perSegmentSystem.append(systemResult.segments)
            if embeddingDim == 0 {
                embeddingDim = systemResult.speakerDatabase.values.first(where: { !$0.isEmpty })?.count ?? 0
            }
            perSegmentRemoteDb.append(systemResult.speakerDatabase)
            audioPaths.append(segmentPair.system)

            var segmentMic: URL?
            var micSegments: [LabeledSegment] = []
            var micSpeakerDb: [String: [Float]] = [:]
            if isDualStream {
                let micPath = segmentPair.mic
                // Off the main actor, bounded (L review 158).
                guard let micThere = await folderReads.read("transcript: mic file", folder: micPath.deletingLastPathComponent().path,
                                                            key: micPath.path, seconds: folderReadSeconds, { FileManager.default.fileExists(atPath: micPath.path) })
                else { throw FolderNotAnswering() }
                if micThere {
                    var micForASR = micPath
                    var cancelled: MicEchoCancelRecord?
                    if case .on(let canceller) = micEchoCancel {
                        let cleaned = FileManager.default.temporaryDirectory
                            .appendingPathComponent("parley-mic-aec-\(UUID().uuidString).wav")
                        do {
                            let system = segmentPair.system
                            let record = try await ChunkProcessor.offThePool(qos: throttle.plan(for: .fileTranscription, configuredQoS: config.resolvedQos).qos) {
                                try canceller.cancelEcho(micURL: micPath, systemURL: system, outputURL: cleaned)
                            }
                            echoRecords.append(record)
                            echoRecordSegments.append(index)
                            cancelled = record
                            echoScratch.append(cleaned)
                            micForASR = cleaned
                        } catch {
                            try? FileManager.default.removeItem(at: cleaned)
                            echoFailures += 1
                            Logger.transcription.error("Mic echo cancellation failed, the raw mic is used: \(ChunkProcessor.echoCancelFailureDetail(error), privacy: .private)")
                        }
                    } else if case .unavailable = micEchoCancel {
                        echoFailures += 1
                    }
                    if let lift = await Self.farEndLift(cancelled: cancelled, micURL: micPath, systemURL: segmentPair.system,
                                                        qos: throttle.plan(for: .fileTranscription, configuredQoS: config.resolvedQos).qos) {
                        liftRecords.append((index, lift))
                    }
                    let micResult = try await transcribeStream(
                        audioPath: micForASR,
                        fileSize: found.sizes[micPath.path] ?? 0,
                        source: "local",
                        transcriber: transcriber,
                        diarizer: diarizer,
                        label: "mic\(index > 0 ? "-\(index + 1)" : "")",
                        audioSource: .microphone,
                        config: config,
                        // Judged for echo against this segment's system lines before absorption (#249).
                        echoReference: systemResult.segments
                    )
                    micSegments = micResult.segments
                    micSpeakerDb = micResult.speakerDatabase
                    audioPaths.append(micPath)
                    segmentMic = micPath
                }
            }
            perSegmentMic.append(micSegments)
            perSegmentLocalDb.append(micSpeakerDb)

            // #93: record this segment for archival if it carried real audio (system payload
            // past the WAV header, or a mic file existed). Skips header-only orphans.
            let sysSize = found.sizes[segmentPair.system.path] ?? 0
            if sysSize > wavHeaderSize || segmentMic != nil {
                contributingPairs.append(AudioArchiver.SegmentPair(system: segmentPair.system, mic: segmentMic))
            }
        }

        // Reconcile each channel's per-segment speaker labels into one global namespace (#135
        // H3), reusing SpeakerReconciler's cosine matching exactly as finalize() does across
        // chunks — never a hand-rolled comparator. Each channel is its own namespace (mirrors
        // how finalize() reconciles Local/Remote separately for dual-stream): a mic speaker never
        // merges with a system speaker even if their embeddings happen to be similar.
        let remoteMapping = Self.reconcileRecoverySegments(databases: perSegmentRemoteDb, threshold: 0.65)
        let localMapping = isDualStream
            ? Self.reconcileRecoverySegments(databases: perSegmentLocalDb, threshold: 0.65)
            : [:]

        // Global speaker databases keyed by the RECONCILED label, built from the per-segment
        // databases above — one representative embedding per global speaker (the first segment
        // it appears in), never the old `existing + new` concatenation of two different people's
        // vectors under a shared per-segment label.
        var remoteSpeakerDb: [String: [Float]] = [:]
        for (index, db) in perSegmentRemoteDb.enumerated() {
            for (localLabel, embedding) in db {
                let globalLabel = remoteMapping["\(index):\(localLabel)"] ?? localLabel
                if remoteSpeakerDb[globalLabel] == nil {
                    remoteSpeakerDb[globalLabel] = embedding
                }
            }
        }
        var localSpeakerDb: [String: [Float]] = [:]
        for (index, db) in perSegmentLocalDb.enumerated() {
            for (localLabel, embedding) in db {
                let globalLabel = localMapping["\(index):\(localLabel)"] ?? localLabel
                if localSpeakerDb[globalLabel] == nil {
                    localSpeakerDb[globalLabel] = embedding
                }
            }
        }

        // Each segment's physical duration: prefer the actual WAV length on disk (accurate even
        // when ASR/VAD trims trailing silence from the transcript) — falling back to that
        // segment's own transcript max `end` only when the WAV can't be read (corrupt/missing
        // even after header repair above), since some duration beats leaving later segments
        // un-offset entirely. When BOTH are unavailable (unreadable WAV *and* the engine returned
        // no segments, e.g. a silent chunk) fall back to the configured chunk length rather than
        // 0: a zero would give the next segment this segment's own offset — collapsing timestamps
        // across the boundary, exactly what no offset logic would do — whereas the chunk length
        // keeps offsets monotonic (over-shooting a truncated final chunk is harmless; collapsing
        // is not).
        let chunkLengthFallback = Double(config.validatedChunkDuration) * 60
        // The segments' physical lengths and the recording's creation: read on the folder's queue, bounded (L review 217).
        let systems = segments.map(\.system)
        guard let lengths = await folderReads.read("transcript: segment lengths", folder: folder, key: runKey + "#lengths", seconds: folderReadSeconds, {
            RunLengths(physical: systems.map { SpeakerSampleLocator.durations(of: [$0]).first ?? nil },
                       created: try? systemAudio.resourceValues(forKeys: [.creationDateKey]).creationDate)
        }) else { throw FolderNotAnswering() }
        let segmentDurations: [Double] = zip(zip(segments, lengths.physical), zip(perSegmentSystem, perSegmentMic)).map { segment, streams in
            let (pair, measured) = segment
            let (system, mic) = streams
            if let physical = measured {
                return physical
            }
            Logger.transcription.warning("Recovery segment: could not read physical WAV duration for \(pair.system.lastPathComponent, privacy: .sensitive); falling back to transcript end (then configured chunk length) for the offset of the next segment")
            return (system + mic).map(\.end).max() ?? chunkLengthFallback
        }
        let segmentOffsets = Self.segmentStartOffsets(durations: segmentDurations)

        for (index, offset) in segmentOffsets.enumerated() {
            var systemSegs = perSegmentSystem[index]
            var micSegs = perSegmentMic[index]
            // Relabel with the globally-reconciled speaker (#135 H3) before merging segments
            // across segments — otherwise segment 1's "Speaker 1" and segment 2's "Speaker 1"
            // (unrelated people, both diarized locally as "Speaker 1") would collide in the
            // merged transcript. A label with no mapping entry (e.g. "Unknown", which carries no
            // embedding) is left as-is.
            for i in systemSegs.indices {
                if let global = remoteMapping["\(index):\(systemSegs[i].speaker)"] {
                    systemSegs[i].speaker = global
                }
            }
            for i in micSegs.indices {
                if let global = localMapping["\(index):\(micSegs[i].speaker)"] {
                    micSegs[i].speaker = global
                }
            }
            if offset > 0 {
                for i in systemSegs.indices {
                    systemSegs[i].start += offset
                    systemSegs[i].end += offset
                }
                for i in micSegs.indices {
                    micSegs[i].start += offset
                    micSegs[i].end += offset
                }
            }
            allSegments.append(contentsOf: systemSegs)
            allSegments.append(contentsOf: micSegs)
        }

        if isDualStream && !allSegments.isEmpty {
            SpeakerAssignment.resolveUnknownsWithinSource(&allSegments, sourceSpeakerCounts: [
                "local": localSpeakerDb.count,
                "remote": remoteSpeakerDb.count,
            ])
            SpeakerAssignment.tagWithSourcePrefix(&allSegments)
        }

        allSegments.sort { $0.start < $1.start }
        Logger.transcription.info("Total segments after merge: \(allSegments.count, privacy: .public)")

        // Echo dedup (flag mic bleed of the remote side), once over the whole file: its cluster
        // verdicts carry no chunk.
        var echoFlagged = 0
        var echoClusters: [[String: Any]]?
        // Each record at its recovery segment's place on the timeline the segments now carry (#365).
        let echoPerChunk = zip(echoRecordSegments, echoRecords).map { segment, record in
            EchoDeduplicator.AcousticCoupling.metadataEntry(chunk: segment, start: segmentOffsets[segment], record: record)
        }
        // And each segment's far-end lift, measured with cancellation or without it (#374).
        let liftPerChunk = liftRecords.map { segment, lift in
            EchoDeduplicator.AcousticCoupling.metadataEntry(chunk: segment, start: segmentOffsets[segment], lift: lift)
        }
        let acousticCoupling = EchoDeduplicator.AcousticCoupling.metadataDictionary(perChunk: liftPerChunk)
        if isDualStream {
            let dedupResult = EchoDeduplicator.deduplicate(
                segments: allSegments,
                localSpeakerDatabase: localSpeakerDb,
                remoteSpeakerDatabase: remoteSpeakerDb,
                temporalThreshold: config.echoTemporalThreshold,
                textThreshold: config.echoTextThreshold,
                embeddingDim: embeddingDim > 0 ? embeddingDim : nil,
                localLeadMarginSeconds: config.resolvedEchoLocalLeadMarginSeconds,
                coupling: EchoDeduplicator.AcousticCoupling(
                    transcriptMetadata: [EchoDeduplicator.AcousticCoupling.metadataKey: acousticCoupling ?? [:]]),
                // Who is late, per recovery segment as the chunk path judges per chunk (#252 review).
                chunkStarts: Array(segmentOffsets.dropFirst())
            )
            allSegments = dedupResult.segments
            echoFlagged = dedupResult.flaggedCount
            echoClusters = dedupResult.clusters.map { $0.metadataDictionary(chunk: nil) }
        }

        let uniqueLanguages = Set(detectedLanguages)
        let detectedLanguage: String
        switch uniqueLanguages.count {
        case 0: detectedLanguage = "auto"
        case 1: detectedLanguage = uniqueLanguages.first!
        default: detectedLanguage = "multilingual"
        }

        let json = TranscriptAssembler.assemble(
            segments: allSegments,
            audioPaths: audioPaths,
            outputFormat: config.outputFormat,
            language: detectedLanguage,
            numSpeakers: nil,
            diarization: diarizer != nil,
            dualStream: isDualStream,
            echoSegmentsFlagged: echoFlagged,
            echoClusters: echoClusters,
            micEchoCancel: Self.micEchoCancelDictionary(records: echoRecords, failed: echoFailures, perChunk: echoPerChunk),
            acousticCoupling: acousticCoupling,
            provenance: provenance,
            // No in-memory session start here (CLI / crash-recovery / single-file path), so
            // use the source audio's creation time as the recording-start stamp (#49).
            recordedAt: lengths.created
        )

        let baseName = systemAudio.deletingPathExtension().lastPathComponent
        let jsonPath = outputDirectory.appendingPathComponent(baseName + ".json")
        // The transcript and its format file: on the folder's queue, bounded by the write bound (L review 217). Past it
        // nothing is claimed — the write may still land.
        let data = try TranscriptAssembler.encode(json)
        guard let written = await folderReads.read("transcript: write", folder: outputDirectory.path, key: runKey + "#write", seconds: folderWriteSeconds, {
            Result {
                try Self.writeTranscript(data, to: jsonPath)
                do {
                    try TranscriptWriter.writeFormatFile(fromJSON: jsonPath)
                } catch {
                    Logger.files.error("Failed to write format file: \(error, privacy: .private)")
                }
            }
        }) else {
            Logger.files.error("The transcript's write did not finish within \(self.folderWriteSeconds, privacy: .public) s — the recording folder is not answering")
            throw FolderNotAnswering()
        }
        try written.get()

        // #93: archive EVERY contributing segment to its own stereo AAC (L=mic, R=system),
        // not just the base pair — a crash-recovered recording has multiple segments and the
        // pre-#93 code silently dropped all but the first. archiveAll is per-segment isolated:
        // a failed segment keeps its WAV rather than aborting the whole archive.
        var quotaPass: QuotaOutcome?
        // The CLI's files (#362): an archive already there under the same name is the user's too — never overwritten (the
        // archiver replaces its output); that pair stays WAV, and the transcript lists the WAVs.
        var pairsToArchive = contributingPairs
        if keepInputs && !pairsToArchive.isEmpty {
            let candidates = pairsToArchive, out = outputDirectory
            guard let free = await folderReads.read("transcript: archive names", folder: outputDirectory.path, key: runKey + "#names",
                                                    seconds: folderReadSeconds, {
                candidates.filter { pair in
                    let name = pair.system.deletingPathExtension().lastPathComponent + ".m4a"
                    return !FileManager.default.fileExists(atPath: out.appendingPathComponent(name).path)
                }
            }) else { throw FolderNotAnswering() }
            if free.count < pairsToArchive.count {
                Logger.files.info("Not archived: \(pairsToArchive.count - free.count, privacy: .public) segment(s) whose archive name is taken")
            }
            pairsToArchive = free
        }
        if isDualStream && !pairsToArchive.isEmpty {
            let archived = await AudioArchiver.archiveAll(
                pairs: pairsToArchive,
                outputDirectory: outputDirectory,
                bitrateKbps: config.archiveBitrateKbps,
                // Files the CLI was handed are the user's, never Parley's to delete (#362).
                preserveSourceWAV: keepInputs || (config.preserveSourceWAV ?? false)
            )
            Logger.files.info("Archived \(archived.count, privacy: .public) segment(s)")
            // The transcript's audio paths: on the folder's queue, bounded (L review 217). Unanswered, the transcript is
            // written all the same — its paths may still name the WAVs until the update lands.
            let limitHours = config.audioArchiveLimitHours, bitrateKbps = config.archiveBitrateKbps, writeSeconds = folderWriteSeconds
            let updated = await folderReads.read("transcript: archive paths", folder: outputDirectory.path, key: runKey + "#archive",
                                                 seconds: folderWriteSeconds) { () -> Bool in
                TranscriptAssembler.reconcileAudioPaths(in: jsonPath, to: archived)
                return true
            }
            if updated == nil {
                Logger.files.error("The transcript's archive paths did not answer — the recording folder is not answering")
            }
            // The quota, fire-and-forget and bounded, as finalize's (L review 251): a slow share's walk never holds a read.
            // Over the whole recordings tree when this is a day folder of it (#224). Never for the CLI's files (#362): its
            // output folder may hold the user's own .m4a files, which are not Parley's archives to age out.
            if !keepInputs {
                let scope = StorageManager.quotaScope(for: outputDirectory, recordingRoot: config.recordingDirectory)
                let pass = QuotaOutcome()
                quotaPass = pass
                folderReads.enqueue("transcript: quota", folder: outputDirectory.path) {
                    do {
                        let report = try StorageManager.enforceQuotaReport(
                            scope: scope,
                            limitHours: limitHours,
                            bitrateKbps: bitrateKbps,
                            protectedFiles: archived,   // every file the transcript lists (round 7 item 1)
                            deadline: SuspendingClock.now + .milliseconds(Int64(writeSeconds * 1000))
                        )
                        pass.deliver(removedRecordings: report.removedRecordings)
                    } catch {
                        Logger.files.error("Quota enforcement failed: \(error, privacy: .private)")
                        pass.deliver(removedRecordings: [])
                    }
                }
            }
        }

        let elapsed = ContinuousClock.now - startTime
        Logger.transcription.info("Transcription pipeline complete — \(elapsed.components.seconds)s, output: \(jsonPath.lastPathComponent, privacy: .sensitive)")

        return TranscriptionResult(jsonPath: jsonPath, quotaPass: quotaPass)
    }

    /// What `run` reads of its folder before it transcribes (L review 217): the segments, their headers repaired, and every
    /// file's size (0 when it cannot be read).
    struct RunLook {
        let segments: [(system: URL, mic: URL)]
        let sizes: [String: Int]
    }

    /// Each segment's physical length (nil when unreadable) and the recording's creation, for `run` (L review 217).
    struct RunLengths {
        let physical: [TimeInterval?]
        let created: Date?
    }

    nonisolated static func fileSize(of url: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    }

    /// Finalize a chunked recording session: reconcile speakers, merge chunks, write transcript.
    /// - Parameter speakerPrints: the chunk prints of the processor that built `sessionState`, when it is
    ///   not this runner's own (crash recovery). nil: this runner's processor's.
    public func finalize(
        sessionState: SessionState,
        outputDirectory: URL,
        config: Config,
        speakerPrints: SpeakerChunkPrints? = nil
    ) async throws -> TranscriptionResult {
        if let d = finalizeDelayForTesting { try await Task.sleep(for: d) }
        let signpost = PerformanceSignposts.begin(PerformanceSignposts.Stage.finalize, count: sessionState.chunks.count)
        defer { PerformanceSignposts.end(PerformanceSignposts.Stage.finalize, signpost) }
        let startTime = ContinuousClock.now

        // 1. Speaker reconciliation — chunks must be in recording order so the reconciler's
        // greedy cosine matching builds reference embeddings chronologically. (#56)
        let sortedChunks = sessionState.chunks.sorted { $0.index < $1.index }
        // Dual-stream chunks carry `Local/Remote Speaker N` segment labels; the reconciler must
        // reconcile each channel in its own prefixed namespace so its output keys match those labels
        // (otherwise the remap is inert — the #64/#71 bug).
        //
        // Read the flag the WRITER persisted rather than re-deriving it here. Inferring it from
        // "does any chunk contain a local segment" could disagree with the per-chunk decision that
        // actually produced the labels — and when they disagreed, the reconciler's keys matched
        // nothing, the remap silently fell back to the identity, and chunk-local speaker numbering
        // was laundered into the global namespace.
        let chunksAreDualStream = sortedChunks.contains(where: \.isDualStream)
        Logger.transcription.info("Reconciling speakers across \(sortedChunks.count) chunks (dual-stream: \(chunksAreDualStream), cosine threshold: 0.65)")
        let speakerMapping = SpeakerReconciler.reconcile(
            chunks: sortedChunks,
            isDualStream: chunksAreDualStream,
            threshold: 0.65
        )

        // 2. Merge chunks
        let mergeResult = TranscriptMerger.merge(
            chunks: sortedChunks,
            speakerMapping: speakerMapping,
            meetingStart: sessionState.meetingStart
        )

        // 3. Convert MergedSegments to LabeledSegments for the assembler.
        //
        // This loop used to be a hand-rolled duplicate of TranscriptMerger.merge — so the merger
        // shipped nothing while carrying all the tests, and the code that actually produced every
        // transcript had none. Any fix applied to the tested merger would pass CI and change
        // nothing at runtime. Consume the merger instead, so the tests guard the real path.
        for (chunkIndex, labels) in mergeResult.unmappedLabels.sorted(by: { $0.key < $1.key }) {
            // Never silent: a miss means the reconciler's namespace and the chunk's labels disagree,
            // so the remap fell back to the identity and this chunk's speaker numbering may be wrong.
            Logger.transcription.error(
                "Speaker remap MISS in chunk \(chunkIndex, privacy: .public): labels \(labels.joined(separator: ", "), privacy: .private) are not in the reconciler's mapping. Speaker identity for this chunk may be wrong."
            )
        }

        var allSegments: [LabeledSegment] = mergeResult.segments.map { seg in
            LabeledSegment(
                start: seg.elapsed,
                end: seg.elapsedEnd,
                speaker: seg.speaker,
                text: seg.text,
                source: seg.source,
                confidence: seg.qualityScore,
                filtered: seg.filtered,
                echo: seg.echo,
                duplicate: seg.duplicate
            )
        }

        allSegments.sort { $0.start < $1.start }

        // 4. Dual-stream tagging
        // The capture-time flag the chunk writer persisted (P8, §7.2) — never re-derived from "did a
        // local segment survive": a dual-stream meeting where you said nothing is still dual-stream.
        let isDualStream = chunksAreDualStream
        if isDualStream {
            SpeakerAssignment.tagWithSourcePrefix(&allSegments)
        }

        // 5. Audio paths from chunks — must be in index order so AudioConcatenator
        // stitches them chronologically. (#56)
        let chunkAudioPaths = sortedChunks.map {
            outputDirectory.appendingPathComponent($0.audioPath)
        }

        // 4b. WAVs left next to an archived, registered chunk — a crash after the session.json write and
        // before their deletion (R2a M7). Never those the user keeps (preserve_source_wav), never an
        // ASR-failed chunk's (they are for re-transcription), never a chunk whose audio IS the WAV. Listed INSIDE the look,
        // while each archive is still beside them (L review 240) — the merge deletes the archives — and deleted from that list
        // once the record is written (L review 215), below.
        // Which chunk files are there (5b) — and, for a re-run whose chunks an earlier finalize merged, the merged
        // file's length, the surviving chunks' and that finalize's merged-audio block: one look at the folder, off the main
        // actor, bounded (L reviews 158, 185) — a folder that does not answer is never finalized blind.
        let mergedURL = outputDirectory.appendingPathComponent("\(sessionState.sessionId).m4a")
        let transcriptURL = outputDirectory.appendingPathComponent(sessionState.sessionId + ".json")
        let removeLeftovers = !(config.preserveSourceWAV ?? false), leftoverChunks = sortedChunks, removal = leftoverRemoval
        let finalizingId = sessionState.sessionId
        guard let look = await folderReads.read("transcript: chunk files", folder: outputDirectory.path,
                                                key: outputDirectory.path + "#finalize:" + sessionState.sessionId, seconds: folderReadSeconds, {
            // Its own guard (L review 197): a session already finalized — its transcript verifies — is never finalized again
            // over it, whatever a gate upstream could or could not look at. Its leftovers are cleaned up (R2), and that is all.
            if CrashRecoveryPlanner.isFinalized(outputDirectory: outputDirectory, sessionId: finalizingId), TranscriptAssembler.verifies(transcriptURL) {
                return FinalizeLook(present: [], alreadyFinalized: true)
            }
            var look = Self.lookBeforeFinalize(chunkAudioPaths: chunkAudioPaths, mergedURL: mergedURL, transcriptURL: transcriptURL)
            look.leftoverWAVs = removeLeftovers ? Self.leftoverWAVs(of: leftoverChunks, in: outputDirectory) : []
            return look
        }) else { throw FolderNotAnswering() }
        if look.alreadyFinalized {
            Logger.state.error("A finalize found its session already finalized — its transcript is kept as it is, never written over")
            // Its cleanup is a mutation (L reviews 215, 241): queued after the look, never inside its bound — and it checks
            // again, there, that the session is finalized and its transcript verifies.
            folderReads.enqueue("transcript: cleanup finalized", folder: outputDirectory.path) {
                _ = CrashRecoveryPlanner.cleanupFinalized(outputDirectory: outputDirectory, sessionId: finalizingId)
            }
            throw SessionAlreadyFinalized(transcript: transcriptURL.lastPathComponent)
        }
        let present = look.present

        // 5b. Concatenate chunk audio files into a single archive (if enabled and more than 1 chunk).
        // Each chunk carries its start time so a gap (crash restart, sleep) is kept as silence and the
        // merged audio stays on the transcript's wall-clock timeline (P9).
        let audioPaths: [URL]
        var mergedAudio: [String: Any]?
        var finalizeIssues: [SessionIssue] = []
        // Where the transcript placed each audio file on its wall-clock timeline (seconds from the
        // meeting start, as TranscriptMerger does) — re-detect rebuilds the same timeline from it.
        let perChunkOffsets = sortedChunks.map { $0.startTime.timeIntervalSince(sessionState.meetingStart) }
        var chunkOffsets = perChunkOffsets
        // A finalize RE-RUN after the first run merged the chunks and deleted them: the surviving
        // `<session>.m4a` is the recording's audio — list it, say so, and let the quota protect it.
        // A chunk whose own file still exists is NOT in it (a rebuild ingested it after the merge):
        // it is listed too, in time order with its offset, so every segment has audio behind it
        // (round 6 item 1). Not re-merged: the merged file is the only copy of the chunks it holds.
        let sourcesGone = present.contains(false)
        let mergedSeconds = look.mergedSeconds
        if chunkAudioPaths.count > 1, sourcesGone, mergedSeconds > 0 {
            // The merged file starts at the earliest chunk. A chunk is outside it only when it ENDS
            // past the merged file's end — never merely because its own file survived: with
            // preserve_source_wav on, the merged chunks' files survive too (round 7 item 2). The
            // merge keeps every chunk within one gap threshold of its wall-clock offset (sub-second
            // gaps are not padded), so a chunk inside it ends no later than the merged end plus that
            // threshold; one after it ends a whole chunk later (round 8 item 3: a tiny final chunk
            // was listed twice when measured from its start).
            let mergedOffset = perChunkOffsets.min() ?? 0
            let mergedEnd = mergedOffset + mergedSeconds + AudioConcatenator.gapThresholdSeconds
            let alongside = zip(zip(chunkAudioPaths, perChunkOffsets), zip(present, look.chunkSeconds))
                .filter { $0.1.0 && $0.0.1 + $0.1.1 > mergedEnd }.map(\.0)
            let listed = ([(mergedURL, mergedOffset)] + alongside).sorted { $0.1 < $1.1 }
            Logger.files.info("Chunk audio already merged into \(mergedURL.lastPathComponent, privacy: .sensitive) by an earlier finalize — using it, with \(alongside.count, privacy: .public) chunk file(s) not in it")
            audioPaths = listed.map(\.0)
            chunkOffsets = listed.map(\.1)
            var previous = look.previousMergedAudio ?? [:]
            previous["reused_existing"] = true
            if !alongside.isEmpty { previous["chunks_not_in_merge"] = alongside.count }
            mergedAudio = previous
        } else if config.mergeChunkedAudio && chunkAudioPaths.count > 1 {
            do {
                let concatResult = try await AudioConcatenator.concatenate(
                    chunks: sortedChunks.map {
                        ChunkAudio(url: outputDirectory.appendingPathComponent($0.audioPath), startTime: $0.startTime)
                    },
                    outputDirectory: outputDirectory,
                    outputName: sessionState.sessionId,
                    deleteSources: !(config.preserveSourceWAV ?? false),
                    // Its file steps on the folder's queue, each within the write bound (L review 231).
                    steps: FolderMergeSteps(reads: folderReads, folder: outputDirectory.path, seconds: folderWriteSeconds)
                )
                audioPaths = [concatResult.outputPath]
                // The merged file starts at the earliest chunk and carries its gaps as silence.
                chunkOffsets = [perChunkOffsets.min() ?? 0]
                mergedAudio = [
                    "passthrough": concatResult.usedPassthrough,
                    "gaps_inserted_seconds": concatResult.gapsInsertedSeconds,
                ]
                Logger.files.info(
                    "Concatenated \(chunkAudioPaths.count, privacy: .public) chunks → \(concatResult.outputPath.lastPathComponent, privacy: .sensitive) (passthrough: \(concatResult.usedPassthrough, privacy: .public))"
                )
            } catch AudioConcatenatorError.folderNotAnswering(let step) {
                // A step did not answer within its bound (L review 231): skipped, never "Finishing…" forever — the chunk
                // files are the audio, untouched (the refusal path), and the record says why.
                Logger.files.error("Audio not merged — the recording folder did not answer (\(step, privacy: .public)); keeping separate files")
                audioPaths = chunkAudioPaths
                finalizeIssues.append(SessionIssue(chunk: nil, issue: ChunkIssue(
                    code: .mergeSkippedFolderNotAnswering, track: nil, count: nil,
                    detail: "\(step) did not answer within \(Int(folderWriteSeconds)) s")))
            } catch AudioConcatenatorError.implausibleTiming(let why) {
                // Refused before anything was written: the chunk files are the audio, and the record
                // says why they were not merged (round 5), with the reason (round 7 item 3).
                Logger.files.error("Audio not merged — implausible chunk timing (\(why, privacy: .public)); keeping separate files")
                audioPaths = chunkAudioPaths
                finalizeIssues.append(SessionIssue(chunk: nil, issue: ChunkIssue(code: .mergeSkippedImplausibleTiming, track: nil, count: nil, detail: why)))
            } catch {
                // concatenate() only deletes sources after a verified successful export,
                // so on throw the chunk files are still intact. The error can name files: private.
                Logger.files.error("Audio concatenation failed, keeping separate files: \(error, privacy: .private)")
                audioPaths = chunkAudioPaths
            }
        } else {
            audioPaths = chunkAudioPaths
        }

        // 6. Language detection
        let languages = Set(allSegments.compactMap(\.language))
        let detectedLanguage: String
        switch languages.count {
        case 0: detectedLanguage = "auto"
        case 1: detectedLanguage = languages.first!
        default: detectedLanguage = "multilingual"
        }

        // 6b. The lengths the record lists: on the folder's queue, bounded — never on the main actor (L review 185) — and
        // never FATAL (L review 227): lengths that do not answer are written unknown (left out: readers measure the files).
        let limitHours = config.audioArchiveLimitHours, bitrateKbps = config.archiveBitrateKbps, sessionId = sessionState.sessionId
        let protectedFiles = audioPaths + chunkAudioPaths + [mergedURL], listedAudio = audioPaths
        let lengths = await folderReads.read("transcript: lengths", folder: outputDirectory.path,
                                             key: outputDirectory.path + "#finalize-lengths:" + sessionId, seconds: folderReadSeconds, {
            listedAudio.map(TranscriptAssembler.duration(of:))
        })
        if lengths == nil {
            Logger.files.error("The listed audio's lengths did not answer within \(self.folderReadSeconds, privacy: .public) s — written unknown")
            finalizeIssues.append(SessionIssue(chunk: nil, issue: ChunkIssue(code: .audioLengthsUnknown, track: nil, count: nil,
                                                                             detail: "the recording folder did not answer within \(Int(folderReadSeconds)) s")))
        }

        // 6b. The screenshots and marked moments (#209, spec §6.3): the session's journal and the images beside it, looked at
        // on the folder's queue, bounded. A look that does not answer is a processing issue, the journal is kept for the next
        // finalize, and the write carries the blocks the transcript on disk holds (a re-run), never drops them.
        let screenshotLook = await folderReads.read("transcript: screenshots", folder: outputDirectory.path,
                                                    key: outputDirectory.path + "#finalize-shots:" + sessionId, seconds: folderReadSeconds, {
            ScreenshotFolder.look(sessionID: sessionId, in: outputDirectory, transcriptURL: transcriptURL)
        })
        if screenshotLook == nil {
            Logger.files.error("The screenshots' look did not answer within \(self.folderReadSeconds, privacy: .public) s — the journal is kept for the next finalize")
            finalizeIssues.append(SessionIssue(chunk: nil, issue: ChunkIssue(
                code: .screenshotsNotRead, track: nil, count: nil,
                detail: "the recording folder did not answer within \(Int(folderReadSeconds)) s")))
        }

        // 7. Assemble JSON
        let totalEchoFlagged = sessionState.chunks.reduce(0) { $0 + $1.echoSegmentsFlagged }
        let processingIssues = Self.processingIssueDictionaries(chunks: sortedChunks, sessionIssues: sessionState.issues + finalizeIssues)
        var json = TranscriptAssembler.assemble(
            segments: allSegments,
            audioPaths: audioPaths,
            outputFormat: config.outputFormat,
            language: detectedLanguage,
            numSpeakers: nil,
            // Diarization happened only if a diarizer ran AND no chunk's diarization failed (§7.2).
            diarization: diarizer != nil && !processingIssues.contains { $0["code"] as? String == ChunkIssue.Code.diarizationFailed.rawValue },
            dualStream: isDualStream,
            echoSegmentsFlagged: totalEchoFlagged,
            // Each chunk's own verdicts (no second dedup pass here), in the transcript's speaker
            // namespace: the same per-chunk mapping the merger applied to the segments.
            echoClusters: isDualStream ? Self.echoClusterDictionaries(chunks: sortedChunks, speakerMapping: speakerMapping) : nil,
            micEchoCancel: Self.micEchoCancelDictionary(chunks: sortedChunks, meetingStart: sessionState.meetingStart),
            acousticCoupling: Self.acousticCouplingDictionary(chunks: sortedChunks, meetingStart: sessionState.meetingStart),
            provenance: sessionState.provenance,
            // The wall-clock time the meeting actually began (#49).
            recordedAt: sessionState.meetingStart,
            captureGaps: sessionState.gaps,
            processingIssues: processingIssues,
            mergedAudio: mergedAudio,
            chunkDurations: lengths,
            chunkOffsets: chunkOffsets,
            // The reference late audio is judged from (L review 220): a rewrite never moves it.
            writtenAt: Date()
        )

        // 7-shots. The look above, folded into the record with the merger's placement (§4).
        if let screenshotLook {
            var metadata = json["metadata"] as? [String: Any] ?? [:]
            ScreenshotMetadata.apply(screenshotLook.look, sessionID: sessionId,
                                     chunkStarts: ScreenshotTimeline.chunkStarts(sortedChunks),
                                     meetingStart: sessionState.meetingStart,
                                     previousMetadata: screenshotLook.previousMetadata, to: &metadata)
            json["metadata"] = metadata
        }

        // 7a. Speaker memory (#68): the prints this recording's chunks gave, pooled per speaker under the
        // transcript's labels. Only its own (the processor's of THIS session), only its chunks', only
        // rows the transcript has. The transcript gets a random reference and nothing else of a print;
        // the prints go to the encrypted store, unnamed, once the record is written (below).
        var printsToKeep: (ref: UUID, prints: [CandidatePrint])?
        if config.speakerMemory == .on, let chunkPrints = speakerPrints ?? chunkProcessor?.speakerPrints,
           chunkPrints.session == SpeakerChunkPrints.key(sessionId: sessionState.sessionId, in: outputDirectory) {
            let rows = Set(allSegments.map {
                SpeakerRow(track: $0.source.isEmpty ? SpeakerRow.remoteTrack : $0.source, label: $0.speaker)
            })
            let prints = chunkPrints.candidates(mapping: speakerMapping, only: Set(sortedChunks.map(\.index)))
                .filter { rows.contains($0.row) }
            if !prints.isEmpty {
                let ref = UUID()
                var metadata = json["metadata"] as? [String: Any] ?? [:]
                metadata[SpeakerMemoryBackfill.recordKey] = [SpeakerMemoryBackfill.refKey: ref.uuidString]
                json["metadata"] = metadata
                printsToKeep = (ref, prints)
            }
        }

        // 7b–10. The record's writes — the transcript, its finalized marker, the format file, the progress file's delete —
        // on the folder's queue, bounded, never on the main actor (L review 185): a share that stops answering mid-write
        // leaves the UI on "Finishing…", responsive. Past the bound nothing is claimed: `FolderNotAnswering`, and the
        // caller keeps the session for when the folder answers. The write may still land then — the finalized marker
        // it leaves is what the next pass finds.
        let data = try TranscriptAssembler.encode(json)
        let jsonPath = transcriptURL
        let carryScreenshots = screenshotLook == nil
        guard let written = await folderReads.read("transcript: write", folder: outputDirectory.path,
                                                   key: outputDirectory.path + "#finalize-write:" + sessionId, seconds: folderWriteSeconds, {
            Result {
                // The look did not answer: what the transcript on disk says of its screenshots goes into this write.
                let data = carryScreenshots ? ScreenshotMetadata.carryingBlocks(onDiskAt: jsonPath, into: data) : data
                return try Self.writeRecord(data, to: jsonPath, sessionId: sessionId, in: outputDirectory)
            }
        }) else {
            Logger.files.error("The transcript's write did not finish within \(self.folderWriteSeconds, privacy: .public) s — the recording folder is not answering")
            throw FolderNotAnswering(duringWrite: true)   // it may land later (L review 228)
        }
        try written.get()
        // 7a's prints, now that the transcript that refers to them exists. Bounded, and never this
        // finalize's failure: prints that could not be kept are no prints (the reference then finds none).
        if let printsToKeep {
            let store = speakerPrintStoreForTesting ?? VoiceprintStore.atDefaultLocation(for: config)
            let (ref, prints) = printsToKeep
            let kept = await VoiceprintStore.onTheWayOut("keeping a recording's prints") {
                try await store.storePending(prints, of: ref)
            }
            Logger.transcription.info(
                "Speaker prints: \(prints.count, privacy: .public) row(s) of this recording \(kept ? "kept unnamed" : "not kept", privacy: .public)")
        }
        // 4b's deletes, fire-and-forget on the folder's queue once the record is written (L review 215): a mutation never
        // held under a bounded read, so a slow but healthy share is never called "not answering" for it. The list the look
        // found, never looked at again — the merge may have deleted the archives since (L review 240).
        // The journal goes once the record holds it (§6.3), like the live diagnostic log; kept when its look did not answer.
        if screenshotLook?.look.journalMayBeDeleted == true {
            let journal = outputDirectory.appendingPathComponent(ScreenshotFiles.journalName(sessionID: sessionId))
            folderReads.enqueue("transcript: screenshot journal", folder: outputDirectory.path) {
                try? FileManager.default.removeItem(at: journal)
            }
        }
        let leftovers = look.leftoverWAVs
        if !leftovers.isEmpty {
            folderReads.enqueue("transcript: leftover WAVs", folder: outputDirectory.path) { removal(leftovers) }
        }
        // The storage quota, the same way (L review 251): it walks the whole recordings tree — every day folder (#224) — and
        // deletes files, so it runs only once the record is written — never queued ahead of the write, where a slow share's
        // walk made the Stop "not answering" — and it stops walking at its own bound. Never a file backing this record: every
        // listed audio file, every chunk file, and every archive of the session in the folder (rounds 7-8 item 1). What it
        // finds is logged: the record is already written (each chunk's own pass records an overrun in it). What it removed
        // goes to the completion notice through `quotaPass`, which the notice waits for with a bound.
        let writeSeconds = folderWriteSeconds, recordingRoot = config.recordingDirectory
        let quotaPass = QuotaOutcome()
        folderReads.enqueue("transcript: quota", folder: outputDirectory.path) {
            _ = Self.quota(in: outputDirectory, recordingRoot: recordingRoot, sessionId: sessionId, limitHours: limitHours,
                           bitrateKbps: bitrateKbps, protectedFiles: protectedFiles,
                           deadline: SuspendingClock.now + .milliseconds(Int64(writeSeconds * 1000)),
                           delivered: { quotaPass.deliver(removedRecordings: $0) })
        }

        let elapsed = ContinuousClock.now - startTime
        Logger.transcription.info("Chunked pipeline finalized — \(elapsed.components.seconds)s, \(mergeResult.chunkCount) chunks, output: \(jsonPath.lastPathComponent, privacy: .sensitive)")

        return TranscriptionResult(jsonPath: jsonPath, removedRecordings: sessionState.quotaRemovedRecordings, quotaPass: quotaPass)
    }

    /// What `finalize` reads of the folder before it merges (L reviews 158, 185): which chunk files are there and — only
    /// for a re-run whose chunks an earlier finalize merged and deleted — the merged file's length, each surviving
    /// chunk's, and that finalize's `merged_audio` block. Blocking file work: only through `folderReads`.
    struct FinalizeLook {
        var present: [Bool]
        /// The session was already finalized, its transcript verifies (L review 197): nothing more is looked at or written.
        var alreadyFinalized = false
        var mergedSeconds: Double = 0
        /// Per chunk, its length when its file is there (0 otherwise).
        var chunkSeconds: [Double] = []
        var previousMergedAudio: [String: Any]?
        /// The leftover WAVs beside their chunk's archive, as the look found them (L review 240).
        var leftoverWAVs: [URL] = []
    }

    nonisolated static func lookBeforeFinalize(chunkAudioPaths: [URL], mergedURL: URL, transcriptURL: URL) -> FinalizeLook {
        let present = chunkAudioPaths.map { FileManager.default.fileExists(atPath: $0.path) }
        guard chunkAudioPaths.count > 1, present.contains(false) else { return FinalizeLook(present: present) }
        let mergedSeconds = TranscriptAssembler.duration(of: mergedURL)
        guard mergedSeconds > 0 else { return FinalizeLook(present: present) }
        return FinalizeLook(present: present, mergedSeconds: mergedSeconds,
                            chunkSeconds: zip(chunkAudioPaths, present).map { $1 ? TranscriptAssembler.duration(of: $0) : 0 },
                            previousMergedAudio: previousMergedAudio(transcriptAt: transcriptURL))
    }

    /// The quota pass (L reviews 185, 227, 251): the protected overrun, or nil when the pass failed or stopped at `deadline`
    /// (logged). It deletes files: run only through `folderReads.enqueue`, after the record is written. With
    /// `recordingRoot`, over the whole recordings tree when `directory` is a day folder of it (#224); `delivered` gets the
    /// recordings it removed — what it deleted before a deadline included — and `[]` when it failed.
    nonisolated static func quota(in directory: URL, recordingRoot: String? = nil, sessionId: String, limitHours: Int, bitrateKbps: Int,
                                  protectedFiles: [URL], deadline: SuspendingClock.Instant,
                                  delivered: ([String]) -> Void = { _ in }) -> Int? {
        do {
            let scope = recordingRoot.map { StorageManager.quotaScope(for: directory, recordingRoot: $0) } ?? .folder(directory)
            let report = try StorageManager.enforceQuotaReport(
                scope: scope, limitHours: limitHours, bitrateKbps: bitrateKbps,
                protectedFiles: protectedFiles + CrashRecoveryPlanner.sessionArchives(outputDirectory: directory, sessionId: sessionId),
                deadline: deadline
            )
            delivered(report.removedRecordings)
            guard report.finished else { return nil }
            if let overrun = report.overrunDescription {
                // Not necessarily this session's (#294): the description says whose.
                Logger.files.error("The recordings are \(overrun, privacy: .public)")
            }
            return report.protectedOverrunBytes
        } catch {
            Logger.files.error("Quota enforcement failed: \(error, privacy: .private)")
            delivered([])
            return nil
        }
    }

    /// The transcript's write, under the transcript's lock (#152 review). The file may exist already (a recovery
    /// finishing a session again, a recording transcribed again): a writer that read it under the lock — a rename, the
    /// disclosure's stamp — must not write that older content back over this one, and the lock's observers are told, so
    /// what this write drops (the stamp) is looked for at once. Only the write is inside: the lock is not reentrant.
    nonisolated static func writeTranscript(_ data: Data, to jsonPath: URL) throws {
        try TranscriptWrites.exclusive(jsonPath) { try TranscriptAssembler.write(data: data, to: jsonPath) }
    }

    /// The record's writes, in order (L review 185): stray temporaries swept, the transcript written durably, then —
    /// durably: this session is finished, so a lingering recovery file never re-finalizes over it (R2a item 12) — its
    /// marker (a failure leaves the transcript itself as the weaker marker), the format file, and the progress file's
    /// delete. Blocking file work: only through `folderReads`.
    nonisolated static func writeRecord(_ data: Data, to jsonPath: URL, sessionId: String, in directory: URL) throws {
        SessionState.sweepTemporaries(directory: directory, sessionId: sessionId)
        try Self.writeTranscript(data, to: jsonPath)
        do {
            try SessionState.markFinalized(directory: directory, sessionId: sessionId, transcript: jsonPath.lastPathComponent)
        } catch {
            Logger.state.error("Could not mark the session finalized: \(error, privacy: .private)")
        }
        do {
            try TranscriptWriter.writeFormatFile(fromJSON: jsonPath)
        } catch {
            Logger.files.error("Failed to write format file: \(error, privacy: .private)")
        }
        SessionState.delete(directory: directory, sessionId: sessionId)
    }

    /// See step 4b of `finalize`: the WAVs left beside an archived, registered chunk's archive — its archive there now. Blocking
    /// file work: only inside the finalize's look (L review 240).
    nonisolated static func leftoverWAVs(of chunks: [ProcessedChunk], in directory: URL) -> [URL] {
        let fm = FileManager.default
        return chunks.filter { $0.audioPath.hasSuffix(".m4a") && !$0.issues.contains(where: { $0.code == .asrFailed }) }
            .filter { fm.fileExists(atPath: directory.appendingPathComponent($0.audioPath).path) }
            .flatMap { chunk -> [URL] in
                let base = (chunk.audioPath as NSString).deletingPathExtension
                return [base + ".wav", base + "_mic.wav"].map { directory.appendingPathComponent($0) }.filter { fm.fileExists(atPath: $0.path) }
            }
    }

    /// Deletes the leftover WAVs the look listed — never looking for their archive again: the merge may have deleted it, its
    /// audio kept in the merged file (L review 240).
    nonisolated static func removeLeftoverWAVs(_ wavs: [URL]) {
        for url in wavs {
            do {
                try FileManager.default.removeItem(at: url)
                Logger.files.info("Removed a leftover WAV of an archived chunk")
            } catch {
                Logger.files.error("Could not remove a leftover WAV: \(error, privacy: .private)")
            }
        }
    }

    /// The `merged_audio` block of a transcript an earlier finalize wrote, if any.
    private nonisolated static func previousMergedAudio(transcriptAt url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return (json["metadata"] as? [String: Any])?["merged_audio"] as? [String: Any]
    }

    /// Flatten per-chunk issues and session-level issues into `metadata.processing_issues`
    /// (`ChunkIssue.metadataDictionary`).
    static func processingIssueDictionaries(chunks: [ProcessedChunk], sessionIssues: [SessionIssue]) -> [[String: Any]] {
        chunks.flatMap { c in c.issues.map { $0.metadataDictionary(chunk: c.index) } }
            + sessionIssues.map { $0.issue.metadataDictionary(chunk: $0.chunk) }
    }

    /// `metadata.mic_echo_cancel` (#342): what mic echo cancellation did across the session — chunks
    /// cancelled and failed, seconds processed, frames the near-end guard gave back, the engine and
    /// model. nil (the key left out) when it neither ran nor failed on any chunk: the setting was off.
    /// With `meetingStart`, each cancelled chunk's measure is kept with its place on the transcript's timeline
    /// (`per_chunk`), so a re-detect's echo check knows where the mic heard the far end (#365).
    nonisolated static func micEchoCancelDictionary(chunks: [ProcessedChunk], meetingStart: Date? = nil) -> [String: Any]? {
        let placed = meetingStart.map { start in
            chunks.compactMap { chunk in
                chunk.micEchoCancel.map { EchoDeduplicator.AcousticCoupling.metadataEntry(
                    chunk: chunk.index, start: chunk.startTime.timeIntervalSince(start), record: $0) }
            }
        }
        return micEchoCancelDictionary(records: chunks.compactMap(\.micEchoCancel),
                                       failed: chunks.filter { $0.issues.contains { $0.code == .echoCancelFailed } }.count,
                                       perChunk: placed)
    }

    /// `metadata.acoustic_coupling` (#374): each dual-stream chunk's far-end lift at its place on the transcript's
    /// timeline — its own measure, or for a chunk written before #374 the one echo cancellation took. nil (the
    /// key left out) without a meeting start to place them by, or when no chunk was measured.
    nonisolated static func acousticCouplingDictionary(chunks: [ProcessedChunk], meetingStart: Date?) -> [String: Any]? {
        guard let meetingStart else { return nil }
        return EchoDeduplicator.AcousticCoupling.metadataDictionary(perChunk: chunks.compactMap { chunk in
            chunk.measuredFarEndLift.map { EchoDeduplicator.AcousticCoupling.metadataEntry(
                chunk: chunk.index, start: chunk.startTime.timeIntervalSince(meetingStart), lift: $0) }
        })
    }

    /// One recovery segment's far-end lift (#374), per window from the raw mic's levels whether or not
    /// cancellation ran; the canceller's whole-chunk measure only when the levels could not be read. nil
    /// without frames on both sides or when nothing could be read (unknown, judged as before #365).
    nonisolated static func farEndLift(cancelled: MicEchoCancelRecord?, micURL: URL, systemURL: URL,
                                       qos: DispatchQoS.QoSClass) async -> FarEndLiftRecord? {
        guard ChunkProcessor.hasAudioFrames(micURL), ChunkProcessor.hasAudioFrames(systemURL) else {
            return cancelled.map(FarEndLiftRecord.init)
        }
        do {
            return try await ChunkProcessor.offThePool(qos: qos) { try FarEndLift.measure(micURL: micURL, systemURL: systemURL) }
        } catch {
            Logger.transcription.error("The far-end lift could not be measured from levels: \(ChunkProcessor.echoCancelFailureDetail(error), privacy: .private)")
            return cancelled.map(FarEndLiftRecord.init)
        }
    }

    /// The same, from the records and the failure count directly (the single-file path).
    nonisolated static func micEchoCancelDictionary(records: [MicEchoCancelRecord], failed: Int,
                                                    perChunk: [[String: Any]]? = nil) -> [String: Any]? {
        guard !records.isEmpty || failed > 0 else { return nil }
        var d: [String: Any] = [
            "chunks": records.count,
            "chunks_failed": failed,
            // Ran, but removed next to nothing (#361): counted in `chunks` too.
            "chunks_ineffective": records.filter(\.isIneffective).count,
            "seconds": records.reduce(0) { $0 + $1.seconds },
            "frames_reverted": records.reduce(0) { $0 + $1.framesReverted },
        ]
        // One engine and model per session in practice; a resume across an update could mix two.
        let engines = Set(records.map(\.engine)).sorted(), models = Set(records.map(\.modelSHA256)).sorted()
        if !engines.isEmpty { d["engine"] = engines.count == 1 ? engines[0] as Any : engines as Any }
        if !models.isEmpty { d["model_sha256"] = models.count == 1 ? models[0] as Any : models as Any }
        if let perChunk, !perChunk.isEmpty { d["per_chunk"] = perChunk }
        return d
    }

    /// `metadata.echo_clusters` for a chunked session: one entry per (chunk, local cluster), the
    /// labels remapped from the chunk's own speaker numbering to the transcript's global one with
    /// `speakerMapping` — what `TranscriptMerger.merge` applies to the segments. A label the mapping
    /// does not hold is kept as it is, as the merger does.
    static func echoClusterDictionaries(chunks: [ProcessedChunk], speakerMapping: [Int: [String: String]]) -> [[String: Any]] {
        chunks.flatMap { chunk in
            let labelMap = speakerMapping[chunk.index] ?? [:]
            return chunk.echoClusters.map { $0.metadataDictionary(chunk: chunk.index) { labelMap[$0] ?? $0 } }
        }
    }

    // MARK: - Chunked Pipeline

    /// Ensures the cached transcription engine + diarizer for `config` are ready — creating or
    /// rebuilding them as needed. This is the single source of truth for how the chunked pipeline
    /// and `run` pick their engine/diarizer from `config` (mirrors what `setupChunkedPipeline` used to do
    /// inline); crash recovery (`ChunkedSessionRecovery`) calls this too, so a recovered session is
    /// transcribed with the exact same engine construction as a live recording — never a second,
    /// diverging init path (#135).
    public func prepareEngine(config: Config) throws -> (transcriber: any TranscriptionEngine, diarizer: (any DiarizationProvider)?) {
        if let enginesForTesting { return enginesForTesting }
        let engineID = config.engine
        if transcriber == nil || lastEngineID != engineID {
            Logger.transcription.info("Creating engine: \(engineID.descriptor.displayName, privacy: .public)")
            transcriber = try createEngine(for: engineID, config: config)
            lastEngineID = engineID
        }
        applyDiarizerConfig(config)

        guard let transcriber else {
            throw RunnerError.failed("Failed to initialize transcription engine")
        }
        return (transcriber, diarizer)
    }

    /// Set up the chunked recording pipeline for a NEW session. `firstChunkIndex` is the index of
    /// the chunk being recorded now (0 for a fresh recording).
    public func setupChunkedPipeline(
        captureClient: any ChunkRotationClient,
        outputDirectory: URL,
        sessionBaseName: String,
        config: Config,
        firstChunkIndex: Int = 0
    ) throws {
        try setupPipeline(captureClient: captureClient, outputDirectory: outputDirectory, sessionBaseName: sessionBaseName,
                          config: config, seededState: nil, ownStateOnDisk: nil, firstChunkIndex: firstChunkIndex)
    }

    /// Set up the chunked pipeline RESUMING a persisted session after a relaunch (L7): its chunks,
    /// id and `meetingStart` carry over so completed chunks are not re-done. `firstChunkIndex` is
    /// required here — the index the capture restarted at (the relaunch plan's) — because a resume
    /// that restarted at an index the session already holds lost every word after it. An index at
    /// or below the seeded maximum is clamped to max + 1 (logged `.error`).
    ///
    /// The rotator is still anchored at the CURRENT time — the monotonic clock behind it cannot be
    /// persisted, so a resume re-anchors at resume time rather than at the seeded `meetingStart`.
    public func setupChunkedPipeline(
        captureClient: any ChunkRotationClient,
        outputDirectory: URL,
        sessionBaseName: String,
        config: Config,
        seededState: SessionState,
        ownStateOnDisk: SessionState? = nil,
        firstChunkIndex: Int
    ) throws {
        try setupPipeline(captureClient: captureClient, outputDirectory: outputDirectory, sessionBaseName: sessionBaseName,
                          config: config, seededState: seededState, ownStateOnDisk: ownStateOnDisk, firstChunkIndex: firstChunkIndex)
    }

    private func setupPipeline(
        captureClient: any ChunkRotationClient,
        outputDirectory: URL,
        sessionBaseName: String,
        config: Config,
        seededState: SessionState?,
        ownStateOnDisk: SessionState?,
        firstChunkIndex: Int
    ) throws {
        if failSetupForTesting { throw SetupFailure.forTesting }
        let (transcriber, diarizer) = try prepareEngine(config: config)

        let fresh = SessionState(
            sessionId: sessionBaseName,
            meetingStart: Date(),
            engine: config.engine.rawValue,
            chunkDurationMinutes: config.validatedChunkDuration,
            chunks: []
        )
        var sessionState = seededState ?? fresh
        // A seed from ANOTHER session is refused (C-I5): accepted, it kept the other id, so this
        // recording finalized as the other's `<id>.json`, merged into the other's `<id>.m4a` and
        // took the other meeting's chunks into its record. This session continues from its OWN state
        // when that is on disk (R2a M3: never an empty overwrite of it), else starts fresh; the
        // refusal is recorded as a problem. The seed's own file is untouched and stays recoverable
        // under its id. An engine change between crash and resume (a Settings change) is recorded as
        // information only, and still seeds. Its own state is the one the caller's bounded look found (`ownStateOnDisk`,
        // L review 234): this setup runs on the main actor and never reads the folder itself.
        if let seededState, seededState.sessionId != sessionBaseName {
            let own = ownStateOnDisk?.sessionId == sessionBaseName ? ownStateOnDisk : nil
            Logger.state.error(
                "Seeded session \(seededState.sessionId, privacy: .sensitive) does not match \(sessionBaseName, privacy: .sensitive) — not seeding; continuing from \(own == nil ? "a fresh state" : "this session's own state", privacy: .public)"
            )
            sessionState = own ?? fresh
            sessionState.issues.append(SessionIssue(chunk: nil, issue: ChunkIssue(code: .seedMismatch, track: nil, count: nil)))
        } else if let seededState, seededState.engine != config.engine.rawValue {
            Logger.state.info(
                "Seeded session was transcribed with \(seededState.engine, privacy: .public); resuming with \(config.engine.rawValue, privacy: .public)"
            )
            sessionState.issues.append(SessionIssue(chunk: nil, issue: ChunkIssue(code: .seedEngineChanged, track: nil, count: nil)))
        }

        var startIndex = firstChunkIndex
        if let seededMax = sessionState.chunks.map(\.index).max(), startIndex <= seededMax {
            Logger.state.error(
                "Resume asked to start at chunk \(firstChunkIndex, privacy: .public), but the session already holds chunk \(seededMax, privacy: .public) — starting at \(seededMax + 1, privacy: .public)"
            )
            startIndex = seededMax + 1
        }

        let processor = ChunkProcessor(
            config: config,
            outputDirectory: outputDirectory,
            sessionState: sessionState,
            transcriber: transcriber,
            diarizer: diarizer,
            // Its session.json writes on the folder's queue, within the write bound (L review 234).
            folderReads: folderReads,
            writeSeconds: folderWriteSeconds,
            micEchoCancel: .resolve(config)
        )
        self.chunkProcessor = processor
        // The session has state on disk from its start, not from its first chunk (#294): no quota pass deletes the first
        // chunk's archive while it is being saved.
        processor.writeInitialState()

        let rotator = ChunkRotator(
            captureClient: captureClient,
            outputDirectory: outputDirectory.path,
            sessionBaseName: sessionBaseName,
            chunkDurationMinutes: config.validatedChunkDuration,
            startIndex: startIndex,
            startTime: Date()
        ) { [weak processor] chunk in
            processor?.processChunk(chunk)
        }
        self.chunkRotator = rotator
    }

    /// Record a period with no capture (relaunch, sleep) into the live session; returns once it is
    /// persisted to session.json (or its write failure is reported). `finalize` stamps it into the
    /// transcript.
    public func recordCaptureGap(_ gap: CaptureGap) async {
        guard let processor = chunkProcessor else {
            Logger.state.error("Capture gap (\(gap.reason, privacy: .public), \(gap.seconds, privacy: .public)s) not recorded: no chunk pipeline is running")
            return
        }
        await processor.appendGap(gap)
    }

    public func startChunkRotation() {
        chunkRotator?.start()
    }

    public func stopChunkRotation() {
        chunkRotator?.stop()
    }

    public func teardownChunkedPipeline() {
        chunkRotator = nil
        chunkProcessor = nil
    }

    public func disableDiarization() {
        self.diarizer = nil
        self.diarizerIsDefault = false
    }

    /// Rebuild the default diarizer from config so clustering tuning actually reaches FluidAudio.
    /// The diarizer is constructed at init, before any config exists, so this must run per-job.
    private func applyDiarizerConfig(_ config: Config) {
        guard diarizerIsDefault else { return }
        let wanted = (
            threshold: config.diarizationClusteringThreshold,
            maxSpeakers: config.diarizationMaxSpeakers,
            excludeOverlap: config.resolvedDiarizationExcludeOverlap,
            computeUnits: config.diarizationComputeUnits
        )
        // Only rebuild when the settings actually changed — a fresh actor drops its cached
        // OfflineDiarizerManager, so an unconditional rebuild reloads the models every recording.
        if let current = diarizerSettings,
           current.threshold == wanted.threshold,
           current.maxSpeakers == wanted.maxSpeakers,
           current.excludeOverlap == wanted.excludeOverlap,
           current.computeUnits == wanted.computeUnits,
           diarizer != nil {
            return
        }
        diarizer = FluidAudioDiarizer(
            clusteringThreshold: wanted.threshold,
            maxSpeakers: wanted.maxSpeakers,
            excludeOverlap: wanted.excludeOverlap,
            computeUnits: wanted.computeUnits
        )
        diarizerSettings = wanted
    }

    /// Cumulative start offset for each segment in a multi-segment recovery/CLI run, given each
    /// segment's own physical duration in seconds. Segment 0 always starts at offset 0 (so a
    /// single-segment run is unaffected); segment k's offset is the sum of every prior segment's
    /// duration — turning each segment's file-relative timestamps into absolute ones once added
    /// to that segment's own `start`/`end` (#135 H2).
    public nonisolated static func segmentStartOffsets(durations: [Double]) -> [Double] {
        var acc = 0.0
        return durations.map { d in
            defer { acc += d }
            return acc
        }
    }

    /// Reconcile ONE channel's per-segment speaker databases (each segment diarized
    /// independently, so a raw label like "Speaker 1" in segment 0 and "Speaker 1" in segment 1
    /// are unrelated — they may be the same person or two different people) into a single global
    /// namespace, via `SpeakerReconciler`'s cosine-similarity matching (not a hand-rolled
    /// comparator — reuses the exact same greedy-match logic `finalize()` uses across chunks).
    ///
    /// `databases[i]` is segment `i`'s speaker database (friendly label → embedding). Each segment
    /// is wrapped in a throwaway `ProcessedChunk` (index = segment index) purely so
    /// `SpeakerReconciler.reconcile` — whose public API is chunk-shaped — can run its per-chunk
    /// greedy matching over them in recording order; no other `ProcessedChunk` field is read by
    /// the single-namespace (`isDualStream: false`) reconciliation path this uses.
    ///
    /// - Returns: `["<segmentIndex>:<localLabel>": "<globalLabel>"]` — namespaced by segment so
    ///   the same raw label reused across segments never collides in the output.
    public nonisolated static func reconcileRecoverySegments(
        databases: [[String: [Float]]],
        threshold: Double
    ) -> [String: String] {
        let stubChunks = databases.enumerated().map { index, db in
            ProcessedChunk(
                index: index,
                startTime: Date(timeIntervalSince1970: 0),
                audioPath: "",
                segments: [],
                speakerDatabase: db
            )
        }
        let perChunkMapping = SpeakerReconciler.reconcile(
            chunks: stubChunks,
            isDualStream: false,
            threshold: Float(threshold)
        )
        var flattened: [String: String] = [:]
        for (segmentIndex, mapping) in perChunkMapping {
            for (localLabel, globalLabel) in mapping {
                flattened["\(segmentIndex):\(localLabel)"] = globalLabel
            }
        }
        return flattened
    }

    // MARK: - Private

    static func discoverSegments(
        systemAudio: URL,
        micAudio: URL
    ) -> [(system: URL, mic: URL)] {
        TranscriberCore.discoverSegments(systemAudio: systemAudio, micAudio: micAudio)
    }

    private func createEngine(for id: EngineID, config: Config) throws -> any TranscriptionEngine {
        guard id.descriptor.isAvailableOnThisOS else {
            throw RunnerError.engineUnavailable(id.descriptor.displayName)
        }

        switch id {
        case .speechAnalyzer:
            if #available(macOS 26.0, *) {
                return SpeechAnalyzerEngine()
            }
            throw RunnerError.engineUnavailable("SpeechAnalyzer requires macOS 26")

        case .fluidAudio:
            return FluidAudioEngine()
        }
    }

    private struct StreamResult {
        let segments: [LabeledSegment]
        let speakerDatabase: [String: [Float]]
    }

    /// `fileSize`: the file's size, read with the run's discovery on the folder's queue (L review 217).
    /// `echoReference`: the other channel's lines, for the mic stream only (#249, as in `ChunkProcessor`).
    private func transcribeStream(
        audioPath: URL,
        fileSize: Int,
        source: String,
        transcriber: any TranscriptionEngine,
        diarizer: (any DiarizationProvider)?,
        label: String,
        audioSource: AudioSourceType,
        config: Config,
        echoReference: [LabeledSegment]?
    ) async throws -> StreamResult {
        if fileSize <= wavHeaderSize {
            Logger.transcription.info("Skipping empty \(label, privacy: .public) audio (\(fileSize) bytes)")
            return StreamResult(segments: [], speakerDatabase: [:])
        }

        Logger.transcription.info("Transcribing \(label, privacy: .public) audio: \(audioPath.lastPathComponent, privacy: .sensitive) (\(fileSize) bytes)")

        let rawSegments = try await transcriber.transcribe(audioPath: audioPath, language: nil, audioSource: audioSource)
        // This path has no chunk issues (the CLI `run()` semantics are a non-goal, §13): log the counts.
        let dedup = SpeakerAssignment.deduplicate(rawSegments)
        let segments = dedup.segments
        if !dedup.duplicates.isEmpty || dedup.zeroLength > 0 {
            Logger.transcription.info("\(label.capitalized, privacy: .public): flagged \(dedup.duplicates.count, privacy: .public) abutting repeat(s), dropped \(dedup.zeroLength, privacy: .public) zero-length segment(s)")
        }

        // Capture detected language from engine output
        if let lang = segments.lazy.compactMap(\.language).first {
            detectedLanguages.append(lang)
        }

        var labeled: [LabeledSegment]
        var speakerDatabase: [String: [Float]] = [:]
        // No words, nothing to label: the stream is not diarized (as in `ChunkProcessor`). FluidAudio throws
        // `noSpeechDetected` on audio it finds no speech in (#264); on a stream with a few words it is handled below (#302).
        if let diarizer, !segments.isEmpty {
            // Run VAD concurrently with diarization (both read the same audio file)
            async let diarizedResult = diarizer.diarize(audioPath: audioPath, numSpeakers: nil)
            async let speechMapResult = vadSpeechMap.analyze(audioPath: audioPath)

            let diarizationResult: DiarizationResult?
            do {
                diarizationResult = try await diarizedResult
            } catch where DiarizerThrow.isTooLittleSpeech(error) {
                // Too little speech to attribute (#302), as in `ChunkProcessor`: the lines are unattributed and the run
                // goes on. Every other diarizer throw still fails the run.
                diarizationResult = nil
                Logger.transcription.info("Too little speech to diarize \(label, privacy: .public): \(segments.count, privacy: .public) segment(s) left unattributed")
            }
            // analyze() returns [SpeechRegion]? — flatten the try? double-optional
            let speechMap: [SpeechRegion]? = (try? await speechMapResult) ?? nil

            if let diarizationResult {
                let result = StreamLabeling.withDiarization(
                    segments: segments,
                    diarizationResult: diarizationResult,
                    speechMap: speechMap,
                    vadSpeechThreshold: config.vadSpeechThreshold ?? 0.5,
                    minSpeakerShare: config.resolvedDiarizationMinSpeakerShare,
                    echoReference: echoReference.map {
                        StreamLabeling.EchoReference(segments: $0, temporalThreshold: config.echoTemporalThreshold,
                                                     textThreshold: config.echoTextThreshold,
                                                     localLeadMarginSeconds: config.resolvedEchoLocalLeadMarginSeconds)
                    }
                )
                labeled = result.labeled
                speakerDatabase = result.speakerDatabase
            } else {
                labeled = StreamLabeling.singleSpeaker(segments, speaker: SpeakerAssignment.unknownSpeaker)
            }
        } else {
            labeled = StreamLabeling.singleSpeaker(segments, speaker: "Speaker 1")
        }
        labeled = SpeakerAssignment.reattachDuplicates(dedup.duplicates, to: labeled)

        for i in labeled.indices {
            labeled[i].source = source
        }

        Logger.transcription.info("\(label.capitalized, privacy: .public) transcription: \(labeled.count) segments")
        return StreamResult(segments: labeled, speakerDatabase: speakerDatabase)
    }
}
