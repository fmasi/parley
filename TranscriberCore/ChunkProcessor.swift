import Foundation
import AVFoundation
import os

/// Processes finalized chunks in the background: transcribe both streams,
/// diarize, VAD, speaker assignment, archive to AAC, and persist to session.json.
///
/// The class is `@MainActor` so the per-chunk bookkeeping (`sourceByIndex`, `tasksByIndex`) is
/// serialized without a lock (#52).
/// The heavy per-chunk work (`processChunkAsync` / `transcribeStream`) is `nonisolated` so the ML
/// transcription, diarization, VAD and AAC encoding run off the main actor — only enqueueing and
/// awaiting tasks touches the main actor. Immutable dependencies are `nonisolated let` so the
/// off-actor work can read them without hopping back to the main actor.
@MainActor
public final class ChunkProcessor {
    private nonisolated let config: Config
    private nonisolated let outputDirectory: URL
    private nonisolated let transcriber: any TranscriptionEngine
    private nonisolated let diarizer: (any DiarizationProvider)?
    /// This recording's voice prints, made chunk by chunk (#68): nil unless `speaker_memory` is on and
    /// the diarizer can embed. In memory only — never part of the session state, so never in session.json.
    public nonisolated let speakerPrints: SpeakerChunkPrints?
    private nonisolated let vadSpeechMap = VadSpeechMap()
    private nonisolated let stateStore: StateStore
    /// The bound on one session.json write — and on the quota pass after a chunk's archive (#226).
    private nonisolated let writeSeconds: Double
    private nonisolated let wavHeaderSize = 44
    /// The thermal and Low Power policy's slots and QoS (`ProcessingThrottle`): hot or in Low Power Mode, one chunk at a
    /// time — of this recording (`throttleGroup`): a chunk another recording still holds never makes this one's wait.
    private nonisolated let throttle: ProcessingThrottle
    private nonisolated let throttleGroup = UUID()
    /// The QoS a chunk's own off-pool work runs at now: `chunk_processing_qos`, capped at utility while the Mac is hot or
    /// in Low Power Mode (`ProcessingPolicy`). Read when each piece of work starts.
    private nonisolated var workQoS: DispatchQoS.QoSClass {
        throttle.plan(for: .recordingChunk, configuredQoS: config.resolvedQos).qos
    }
    /// Where an archive-only chunk is split into scratch WAVs (the temp folder; a test's own folder).
    private nonisolated let scratchDirectory: URL
    /// Mic echo cancellation (#342): off, a canceller, or the setting on with no model to run.
    private nonisolated let micEchoCancel: MicEchoCancelSetup
    /// The recording file (base name, e.g. `meeting-0`) behind every chunk index this processor
    /// knows: the seeded session's settled chunks plus every chunk scheduled here. An index is never
    /// released. The same index from the SAME file again is a true duplicate (the orphan re-ingested
    /// by crash recovery, or the rotator repeating itself) and is skipped; the same index from a
    /// DIFFERENT file is a collision, and that audio is processed under a fresh index (L6/L7).
    private var sourceByIndex: [Int: String]
    /// The task processing each chunk scheduled here, so a duplicate can await the original and
    /// `awaitAllProcessed` covers every chunk, the last one included.
    private var tasksByIndex: [Int: Task<Void, Never>] = [:]
    /// Bookkeeping tasks (a duplicate's issue being recorded) that `awaitAllProcessed` also awaits.
    private var bookkeepingTasks: [Task<Void, Never>] = []
    /// When each chunk still being processed here began recording, by index (#226): what a bounded wait for them is
    /// scaled by. A chunk leaves once its processing ended — persisted or not.
    private var unfinishedStarts: [Int: Date] = [:]
    /// Chunks scheduled here whose processing has not ended.
    public var unfinishedCount: Int { unfinishedStarts.count }
    /// When the oldest of them began recording; nil when none is left.
    public var oldestUnfinishedStart: Date? { unfinishedStarts.values.min() }

    /// Called on the main actor when session.json could not be written: with the chunk index after
    /// a chunk, nil after a session-level change (a capture gap). The coordinator raises
    /// `sessionWriteFailed` (L10). The failure is also recorded in `SessionState.issues`, so the
    /// next successful write persists it.
    public var onSessionWriteFailure: ((_ chunkIndex: Int?) -> Void)?
    /// Called on the main actor after every successful session.json write (chunk or gap), the mirror
    /// of `onSessionWriteFailure`: the coordinator clears its sticky `sessionWriteFailed` alarm.
    public var onSessionWriteSucceeded: (() -> Void)?

    /// Actor-isolated mutable session state — replaces NSLock. It also owns every session.json
    /// write, so writes are serialized: a snapshot taken before another chunk's append can never be
    /// renamed over the newer one (B-M11). The writes themselves run on the folder's queue, within the write bound (L review
    /// 234) — never on the cooperative pool, where a hung folder held a thread and the pipeline with it: one that does not
    /// answer is a failed write (`sessionWriteFailed`, the existing alarm), and the pipeline goes on. On that serial queue a
    /// snapshot older than one already written is skipped, so a write that answers late never lands over a newer one.
    private actor StateStore {
        var sessionState: SessionState
        let directory: URL
        let reads: FolderReads
        let writeSeconds: Double
        /// Every persist attempt's number, in the order the writes happened (R2a M4).
        private var writeSequence: UInt64 = 0
        /// The newest snapshot written, by its number — read and set on the folder's queue.
        private let written = WrittenSequence()
        /// Sessions this one has displaced from the folder's session.json, recorded once each (R2a M5).
        private var displacedSessions: Set<String> = []
        /// Test seam: writes that may still succeed before every later one fails (nil = no fault).
        private var successfulWritesLeftForTesting: Int?

        init(sessionState: SessionState, directory: URL, reads: FolderReads, writeSeconds: Double) {
            self.sessionState = sessionState
            self.directory = directory
            self.reads = reads
            self.writeSeconds = writeSeconds
        }

        func appendChunk(_ chunk: ProcessedChunk) {
            sessionState.chunks.append(chunk)
        }

        func noteIssue(_ issue: SessionIssue) {
            sessionState.issues.append(issue)
        }

        func noteSessionWriteFailure(chunkIndex: Int?) {
            sessionState.issues.append(SessionIssue(
                chunk: chunkIndex, issue: ChunkIssue(code: .sessionWriteFailed, track: nil, count: nil)
            ))
        }

        /// Audio the quota may not delete — this session's, or another still in flight (#230, #294) — keeps usage over the
        /// quota: recorded once (round 8 item 2), the detail saying whose (`QuotaReport.overrunDescription`).
        func noteQuotaOverrun(_ description: String) {
            guard !sessionState.issues.contains(where: { $0.issue.code == .quotaExceededByCurrentSession }) else { return }
            sessionState.issues.append(SessionIssue(chunk: nil, issue: ChunkIssue(
                code: .quotaExceededByCurrentSession, track: nil, count: nil, detail: description)))
        }

        /// Older recordings whose audio a chunk's quota pass deleted (#224): once each, for the completion notice.
        func noteQuotaRemovals(_ recordings: [String]) {
            for recording in recordings where !sessionState.quotaRemovedRecordings.contains(recording) {
                sessionState.quotaRemovedRecordings.append(recording)
            }
        }

        func appendGap(_ gap: CaptureGap) {
            sessionState.gaps.append(gap)
        }

        func getSessionState() -> SessionState {
            sessionState
        }

        /// Write the current state; returns this write's sequence number and whether it failed.
        /// When the folder's session.json belonged to another recording it was moved aside (never
        /// overwritten); that is recorded once per displaced session and written with the state. If
        /// only that follow-up write fails, the state (and the chunk) WAS persisted: not a failure —
        /// the note stays in memory for the next write (R2a M5).
        func persist() async -> (sequence: UInt64, error: (any Error)?) {
            let (sequence, outcome) = await write()
            let displaced: DisplacedSession?
            switch outcome {
            case .success(let moved): displaced = moved
            case .failure(let error): return (sequence, error)
            }
            guard let displaced else { return (sequence, nil) }
            let key = displaced.sessionId ?? displaced.movedTo.lastPathComponent
            guard displacedSessions.insert(key).inserted else { return (sequence, nil) }
            sessionState.issues.append(SessionIssue(
                chunk: nil, issue: ChunkIssue(code: .sessionFileDisplaced, track: nil, count: nil)
            ))
            if case .failure(let error) = await write().outcome {
                Logger.state.error("session.json was written, but not the note that another session was moved aside (it will be written next time): \(error, privacy: .private)")
            }
            return (sequence, nil)
        }

        /// One write of the state as it stands now — numbered, the snapshot taken before any suspension — on the folder's
        /// queue, bounded (L review 234).
        private func write() async -> (sequence: UInt64, outcome: Result<DisplacedSession?, Error>) {
            writeSequence += 1
            let sequence = writeSequence
            if let left = successfulWritesLeftForTesting {
                guard left > 0 else { return (sequence, .failure(CocoaError(.fileWriteUnknown))) }
                successfulWritesLeftForTesting = left - 1
            }
            let snapshot = sessionState, directory = directory, written = written
            guard let result = await reads.read("chunk: session file", folder: directory.path, key: directory.path + "#session.json",
                                                seconds: writeSeconds, {
                written.writeIfNewer(sequence) { try SessionState.write(snapshot, directory: directory) }
            }) else {
                Logger.state.error("session.json did not answer within \(self.writeSeconds, privacy: .public) s — the recording folder is not answering")
                return (sequence, .failure(SessionWriteNotAnswering(seconds: writeSeconds)))
            }
            return (sequence, result)
        }

        func setFailWritesForTesting(after successes: Int) { successfulWritesLeftForTesting = successes }
    }

    /// The newest session.json snapshot written (L review 234): a write — on the folder's serial queue — whose snapshot is
    /// older than one already written is skipped, so a write that answered late never replaces a newer state.
    private final class WrittenSequence: @unchecked Sendable {
        private let lock = NSLock()
        private var newest: UInt64 = 0

        func writeIfNewer(_ sequence: UInt64, _ write: () throws -> DisplacedSession?) -> Result<DisplacedSession?, Error> {
            lock.lock(); defer { lock.unlock() }
            guard sequence > newest else {
                Logger.state.info("A session.json snapshot older than the one written is skipped")
                return .success(nil)
            }
            do {
                let displaced = try write()
                newest = sequence
                return .success(displaced)
            } catch {
                return .failure(error)
            }
        }
    }

    /// A session.json write that did not answer within its bound (L review 234).
    struct SessionWriteNotAnswering: Error, LocalizedError {
        let seconds: Double
        var errorDescription: String? { "the recording folder did not answer the progress file's write within \(Int(seconds)) s" }
    }

    /// Test seam: every later session.json write fails (after `successes` more that succeed).
    func failSessionWritesForTesting(after successes: Int = 0) async {
        await stateStore.setFailWritesForTesting(after: successes)
    }

    /// The last write outcome handed to the coordinator. Outcomes are delivered from different tasks,
    /// so an older write's success could land after a newer write's failure and clear its alarm: one
    /// older than this is dropped (R2a M4).
    private var lastDeliveredWriteSequence: UInt64 = 0

    /// Hand one write's outcome to the coordinator, in write order. `failedChunk` is nil for a
    /// success, `.some(chunkIndex)` for a failure (an inner nil = a session-level write).
    func deliverWriteOutcome(sequence: UInt64, failedChunk: Int??) {
        guard sequence > lastDeliveredWriteSequence else {
            Logger.state.info("Session write \(sequence, privacy: .public) outcome arrived after \(self.lastDeliveredWriteSequence, privacy: .public) — dropped")
            return
        }
        lastDeliveredWriteSequence = sequence
        if let failedChunk { onSessionWriteFailure?(failedChunk) } else { onSessionWriteSucceeded?() }
    }

    public init(
        config: Config,
        outputDirectory: URL,
        sessionState: SessionState,
        transcriber: any TranscriptionEngine,
        diarizer: (any DiarizationProvider)?,
        scratchDirectory: URL = FileManager.default.temporaryDirectory,
        folderReads: FolderReads = .shared,
        writeSeconds: Double = 30,
        micEchoCancel: MicEchoCancelSetup = .off,
        throttle: ProcessingThrottle = .shared
    ) {
        self.config = config
        self.throttle = throttle
        self.micEchoCancel = micEchoCancel
        self.outputDirectory = outputDirectory
        self.stateStore = StateStore(sessionState: sessionState, directory: outputDirectory, reads: folderReads, writeSeconds: writeSeconds)
        self.writeSeconds = writeSeconds
        self.sourceByIndex = Dictionary(
            sessionState.chunks.map { ($0.index, Self.sourceBaseName(ofFile: $0.audioPath)) },
            uniquingKeysWith: { first, _ in first }
        )
        self.transcriber = transcriber
        self.diarizer = diarizer
        // Speaker memory (#68): off, or with a diarizer that makes no speaker vectors, nothing is
        // embedded and there is nothing to keep.
        self.speakerPrints = config.speakerMemory == .on && diarizer is any SpeakerEmbedding
            ? SpeakerChunkPrints(session: SpeakerChunkPrints.key(sessionId: sessionState.sessionId, in: outputDirectory)) : nil
        self.scratchDirectory = scratchDirectory
    }

    /// Process a finalized chunk in the background (non-blocking). Its task's priority is the policy's at hand-over
    /// (`chunk_processing_qos`, utility at most while hot or in Low Power Mode) and stays so: a change of the conditions
    /// later reaches its off-pool steps (`workQoS`, read when each starts) and its slot, not the task. A Stop that awaits
    /// it raises it to the Stop's own priority (Swift's escalation), so the end of a recording is never held back.
    public func processChunk(_ chunk: ChunkRotator.FinalizedChunk) {
        schedule(chunk, priority: throttle.plan(for: .recordingChunk, configuredQoS: config.resolvedQos).taskPriority)
    }

    /// Process a chunk and return when it is done. Called once at end-of-recording for the final
    /// chunk, and once per orphan chunk during crash recovery (`ChunkedSessionRecovery`, which
    /// awaits each orphan in turn rather than firing them concurrently). The heavy work (ASR,
    /// diarization, AAC encoding) runs off the main actor. A duplicate of a chunk still being
    /// processed waits for the original instead of returning early. It runs at its caller's priority (a Stop's, a
    /// recovery's), not capped by the policy — the caller waits on it — but takes its slot like any other chunk.
    public nonisolated func processLastChunk(_ chunk: ChunkRotator.FinalizedChunk) async {
        let priority = Task.currentPriority
        let task = await schedule(chunk, priority: priority)
        await task?.value
    }

    /// Wait for all chunk processing to complete before merging — including any chunk scheduled
    /// while waiting (a rotation reply that lands late): the task set is re-read until it stops
    /// growing (B-I3). Tasks are never removed, so the count tells whether any were added.
    public func awaitAllProcessed() async {
        var awaited = 0
        while tasksByIndex.count + bookkeepingTasks.count > awaited {
            awaited = tasksByIndex.count + bookkeepingTasks.count
            for task in Array(tasksByIndex.values) + bookkeepingTasks {
                await task.value
            }
        }
    }

    /// Start processing `chunk`, or return the task already processing it. nil for a duplicate of a
    /// chunk that was settled before this processor existed (seeded) — nothing to wait for.
    @discardableResult
    private func schedule(_ chunk: ChunkRotator.FinalizedChunk, priority: TaskPriority) -> Task<Void, Never>? {
        let source = Self.sourceBaseName(ofFile: URL(fileURLWithPath: chunk.systemPath).lastPathComponent)
        var chunk = chunk
        var extraIssues: [ChunkIssue] = []
        // The same file again — under its own index, or under another one (a collided chunk that was
        // re-indexed, then re-ingested by a relaunch orphan scan) — is a duplicate.
        if let knownIndex = sourceByIndex.first(where: { $0.value == source })?.key {
            guard knownIndex != chunk.index else {
                Logger.transcription.info("Chunk \(chunk.index, privacy: .public) already processed or in flight — skipping the duplicate")
                return tasksByIndex[knownIndex]
            }
            // The same file under ANOTHER index means something upstream re-named it: skipped (the
            // audio is already in), but never quietly — logged and recorded on the session.
            Logger.transcription.error(
                "Chunk \(chunk.index, privacy: .public) is \(source, privacy: .private), already processed or in flight as chunk \(knownIndex, privacy: .public) — skipping the duplicate"
            )
            let issue = SessionIssue(chunk: knownIndex, issue: ChunkIssue(code: .duplicateSourceOtherIndex, track: nil, count: chunk.index))
            let original = tasksByIndex[knownIndex]
            let store = stateStore
            let noted = Task {
                await store.noteIssue(issue)
                await original?.value
            }
            bookkeepingTasks.append(noted)
            return noted
        }
        if let known = sourceByIndex[chunk.index] {
            // Never skip audio because its index is taken: that silently dropped every word
            // recorded after a resume. Process it under a fresh index and say so.
            let fresh = (sourceByIndex.keys.max() ?? chunk.index) + 1
            Logger.transcription.error(
                "Chunk index \(chunk.index, privacy: .public) is already held by \(known, privacy: .private); \(source, privacy: .private) is a different recording file — processing it as chunk \(fresh, privacy: .public)"
            )
            extraIssues.append(ChunkIssue(code: .chunkIndexCollision, track: nil, count: chunk.index))
            chunk = ChunkRotator.FinalizedChunk(
                index: fresh, systemPath: chunk.systemPath, micPath: chunk.micPath, startTime: chunk.startTime
            )
        }
        sourceByIndex[chunk.index] = source
        let scheduled = chunk
        let issues = extraIssues
        unfinishedStarts[chunk.index] = chunk.startTime
        let throttle = throttle, group = throttleGroup
        let task = Task(priority: priority) {
            // Hot or in Low Power Mode, one chunk at a time (`ProcessingPolicy`): a chunk waits here for the one
            // running, never skipped, and still counts in `unfinishedStarts`, which a Stop's bounded wait is scaled by.
            let slot = await throttle.acquire(.recordingChunk, group: group)
            await PerformanceSignposts.interval(PerformanceSignposts.Stage.chunk, count: scheduled.index) {
                await self.processChunkAsync(scheduled, extraIssues: issues)
            }
            slot.release()
            self.unfinishedStarts[scheduled.index] = nil
            // Nothing left in flight: the models go until the next chunk (between a call's chunks, or after its last).
            // A reload from the local cache costs under a second against minutes of idle model memory.
            if self.unfinishedStarts.isEmpty { await self.releaseModels(.pipelineIdle) }
        }
        tasksByIndex[chunk.index] = task
        return task
    }

    /// Let the models this processor runs on go — the engine's, the diarizer's and its own VAD — until the next chunk
    /// reloads them. Each holder waits for its own passes in flight (`ModelResidency`).
    public nonisolated func releaseModels(_ reason: ModelReleaseReason) async {
        await transcriber.releaseModels(reason)
        await diarizer?.releaseModels(reason)
        await vadSpeechMap.releaseModels(reason)
    }

    /// The recording file a chunk came from, as its base name: `meeting-0.wav`, `meeting-0.m4a` and
    /// `meeting-0_mic.wav` are all `meeting-0`.
    nonisolated static func sourceBaseName(ofFile name: String) -> String {
        var base = (URL(fileURLWithPath: name).lastPathComponent as NSString).deletingPathExtension
        if base.hasSuffix("_mic") { base.removeLast(4) }
        return base
    }

    /// Write session.json now, before any chunk (#294): from then on another session's quota pass sees this one in flight
    /// and keeps its archives — the first chunk's included, archived before its own write. Off the main actor, on the
    /// folder's queue within the write bound, like every write; `awaitAllProcessed` waits for it. A failure is only logged:
    /// no audio is at risk yet, and the first chunk's write — which raises the alarm — follows.
    public func writeInitialState() {
        let store = stateStore
        bookkeepingTasks.append(Task {
            if let error = await store.persist().error {
                Logger.state.error("session.json could not be written at the start (\(error, privacy: .private)) — it is written with the first chunk")
            }
        })
    }

    /// Actor-isolated access to current session state.
    public func getSessionState() async -> SessionState {
        await stateStore.getSessionState()
    }

    /// A period during which nothing was recorded (relaunch, sleep). Persisted with the session so a
    /// later relaunch and the final transcript both see it (§7.2 metadata.capture.gaps).
    public nonisolated func appendGap(_ gap: CaptureGap) async {
        await stateStore.appendGap(gap)
        // Same path as a chunk's write: a failure is recorded and reported (nil = session-level).
        _ = await persist(chunkIndex: nil, context: "after a capture gap")
    }

    /// Write session.json and tell the coordinator either way: `onSessionWriteSucceeded`, or
    /// `onSessionWriteFailure` with the failure recorded in the session's issues so the next
    /// successful write persists it — a session that cannot be saved is not recoverable.
    private nonisolated func persist(chunkIndex: Int?, context: String) async -> Bool {
        let (sequence, error) = await stateStore.persist()
        guard let error else {
            await MainActor.run { self.deliverWriteOutcome(sequence: sequence, failedChunk: nil) }
            return true
        }
        Logger.state.error("Failed to write session.json \(context, privacy: .public): \(error, privacy: .private)")
        await stateStore.noteSessionWriteFailure(chunkIndex: chunkIndex)
        await MainActor.run { self.deliverWriteOutcome(sequence: sequence, failedChunk: .some(chunkIndex)) }
        return false
    }

    // MARK: - Private

    private nonisolated func processChunkAsync(_ chunk: ChunkRotator.FinalizedChunk, extraIssues: [ChunkIssue] = []) async {
        let startTime = ContinuousClock.now
        Logger.transcription.info(
            "Chunk \(chunk.index, privacy: .public) processing started (qos: \(self.config.chunkProcessingQos, privacy: .public))"
        )

        // 0. A chunk whose WAVs are gone but whose .m4a exists — archived, then the process died
        //    before session.json got it (C-I4, in a build that deleted the WAVs first). The archive is
        //    the only copy: its words are recognised from scratch WAVs split out of it, and it stays
        //    the chunk's audio as-is (never re-encoded over itself).
        var systemURL = URL(fileURLWithPath: chunk.systemPath)
        var micURL = URL(fileURLWithPath: chunk.micPath)
        var existingArchive: URL?
        var scratch: URL?
        var archiveIssues: [ChunkIssue] = []
        if let archive = Self.archiveOnlyChunk(chunk) {
            existingArchive = archive
            if let split = await splitArchive(archive, chunkIndex: chunk.index,
                                              micWavLeft: FileManager.default.fileExists(atPath: chunk.micPath)) {
                archiveIssues.append(ChunkIssue(code: .transcribedFromArchive, track: nil, count: nil))
                if let truncated = split.truncated { archiveIssues.append(Self.archiveTruncatedIssue(truncated)) }
                scratch = split.directory
                systemURL = split.system
                micURL = split.mic ?? split.directory.appendingPathComponent("absent_mic.wav")
            }
        }
        defer { if let scratch { try? FileManager.default.removeItem(at: scratch) } }

        // 1. Transcribe + diarize system audio. Mic echo cancellation (#342) and the far-end lift (#374)
        //    run alongside it: they only read the two WAVs, and cancellation writes the copy of the mic
        //    that step 2 transcribes.
        let (echoMic, echoReference) = (micURL, systemURL)
        // A crash orphan's headers under-report by up to one sync interval, and cancellation and the
        // lift read both WAVs before `transcribeStream` would repair them: repair first, or the cleaned
        // mic ASR reads ends early and the user's last words are lost (council, #342). Idempotent; a
        // missing file is left alone.
        _ = WavFileWriter.repairHeader(path: micURL.path)
        _ = WavFileWriter.repairHeader(path: systemURL.path)
        async let echoAndLift = cancelMicEchoAndMeasureLift(chunkIndex: chunk.index, micURL: echoMic, systemURL: echoReference)
        let systemResult = await transcribeStream(
            audioPath: systemURL, source: "remote", audioSource: .system, label: "chunk-\(chunk.index)-system",
            echoReference: nil
        )
        let (echo, farEndLift) = await echoAndLift
        defer { if let cleaned = echo.cleanedMic { try? FileManager.default.removeItem(at: cleaned) } }

        // 2. Transcribe mic audio (skip if file missing or empty)
        // Dual-stream is a property of the CAPTURE, not of whether the user spoke. Deriving it from
        // `!micResult.segments.isEmpty` meant a chunk the user sat through in silence skipped source
        // prefixing while its siblings kept it — so the reconciler's `Remote Speaker N` keys matched
        // nothing there, its mapping fell back to the identity, and its chunk-local numbering was
        // laundered into the global namespace, swapping speakers for the rest of the meeting.
        let hasDualStream = FileManager.default.fileExists(atPath: micURL.path)
        let micResult: StreamResult
        if hasDualStream {
            // The echo-cancelled copy when there is one: ASR and diarization only. The raw mic is
            // still what is archived and what speaker samples are cut from.
            // The system stream's lines go with it: the mic's raw clusters are judged for echo
            // against them before minority absorption, so a small bleed cluster is not folded into
            // the user unjudged (#249).
            micResult = await transcribeStream(
                audioPath: echo.cleanedMic ?? micURL, source: "local", audioSource: .microphone, label: "chunk-\(chunk.index)-mic",
                echoReference: systemResult.segments
            )
        } else {
            micResult = StreamResult(segments: [], speakerDatabase: [:])
        }
        var issues = extraIssues + archiveIssues + systemResult.issues + echo.issues + micResult.issues
        if !hasDualStream { issues.append(ChunkIssue(code: .micStreamAbsent, track: "local", count: nil)) }

        // 3. Merge segments
        var allSegments = systemResult.segments + micResult.segments
        if hasDualStream && !allSegments.isEmpty {
            // Resolve within-source Unknowns to the single speaker of that channel BEFORE prefixing,
            // so a 1-party call / your own mic doesn't fragment into `Remote Speaker 1` + `Unknown` (#71).
            // The diarizer's per-channel speaker count (speakerDatabase.count) gates the collapse.
            SpeakerAssignment.resolveUnknownsWithinSource(&allSegments, sourceSpeakerCounts: [
                "local": micResult.speakerDatabase.count,
                "remote": systemResult.speakerDatabase.count,
            ])
            SpeakerAssignment.tagWithSourcePrefix(&allSegments)
        }
        allSegments.sort { $0.start < $1.start }

        // 3b. Flag echo segments (mic bleed of the remote side) and keep each local cluster's verdict.
        var echoFlagged = 0
        var echoClusters: [EchoDeduplicator.ClusterVerdict] = []
        if hasDualStream {
            let dedupResult = EchoDeduplicator.deduplicate(
                segments: allSegments,
                localSpeakerDatabase: micResult.speakerDatabase,
                remoteSpeakerDatabase: systemResult.speakerDatabase,
                temporalThreshold: config.echoTemporalThreshold,
                textThreshold: config.echoTextThreshold,
                localLeadMarginSeconds: config.resolvedEchoLocalLeadMarginSeconds,
                coupling: .chunk(lift: farEndLift)
            )
            allSegments = dedupResult.segments
            echoFlagged = dedupResult.flaggedCount
            echoClusters = dedupResult.clusters
            issues.append(contentsOf: dedupResult.issues)
        }

        // 3c. Speaker memory (#68): this chunk's speaker rows embedded now, from the files their
        // diarizer just read — the cleaned copy of the mic when there is one, before its `defer` above
        // deletes it. Lines as they stand after the echo check: an echo line, and a cluster judged the
        // other side's voice, give nothing. Held in memory until finalize pools them; never in
        // session.json. One embedding call per row, no diarization pass.
        if let speakerPrints, let embedder = diarizer as? any SpeakerEmbedding {
            var diarized: Set<String> = []
            if !systemResult.speakerDatabase.isEmpty { diarized.insert(SpeakerRow.remoteTrack) }
            if hasDualStream, !micResult.speakerDatabase.isEmpty { diarized.insert(SpeakerRow.localTrack) }
            let printsStarted = ContinuousClock.now
            let prints = await SpeakerPrintExtractor.embedChunk(
                segments: allSegments,
                echoLabels: Set(echoClusters.filter { $0.verdict == .echo }.map(\.label)),
                diarizedTracks: diarized,
                audio: [SpeakerRow.remoteTrack: systemURL, SpeakerRow.localTrack: echo.cleanedMic ?? micURL],
                embedder: embedder)
            if let prints { speakerPrints.add(prints, chunk: chunk.index) }
            let took = ContinuousClock.now - printsStarted
            let milliseconds = Int(took.components.seconds) * 1000 + Int(took.components.attoseconds / 1_000_000_000_000_000)
            // Counts only: no label, no score.
            Logger.transcription.info(
                "Chunk \(chunk.index, privacy: .public) speaker prints: \(prints?.rows.count ?? 0, privacy: .public) row(s), \(prints?.rows.values.reduce(0) { $0 + $1.count } ?? 0, privacy: .public) span(s) in \(milliseconds, privacy: .public) ms")
        }

        // 4. Convert to ProcessedChunk.Segment
        let chunkSegments = allSegments.map { seg in
            ProcessedChunk.Segment(
                start: seg.start,
                end: seg.end,
                text: seg.text,
                speaker: seg.speaker,
                source: seg.source,
                qualityScore: seg.confidence,
                filtered: seg.filtered,
                echo: seg.echo,
                duplicate: seg.duplicate
            )
        }

        // 5. Speaker databases from both streams (used for cross-chunk reconciliation, #64)
        let speakerDatabase = systemResult.speakerDatabase
        // Local stream: only present when diarization ran on the mic stream.
        let localSpeakerDatabase = hasDualStream ? micResult.speakerDatabase : [:]

        // 6. Archive WAV(s) → AAC (store filename only for session.json portability).
        //
        // WAV is only a transient crash-resiliency format: every chunk must flush to .m4a in the
        // success path so no lossless WAV is left behind wasting space — regardless of stream count
        // or chunk count (#59). The mic WAV is archived whenever it exists on disk (not gated on
        // hasDualStream, which is segment-based) so a mic file that produced no segments is still
        // consumed instead of orphaned. The ONLY time a WAV survives is a genuine archive failure:
        // deleting a WAV that has no .m4a replacement would be real data loss.
        //
        // The archiver never deletes here: the WAVs go only once session.json holds this chunk with
        // its .m4a (step 8, C-I4). Deleted first, a crash before the write lost the chunk.
        var audioPath = systemURL.lastPathComponent
        let micFileExists = FileManager.default.fileExists(atPath: micURL.path)
        // An ASR-failed chunk keeps its WAV(s) next to the .m4a so it can be re-transcribed (P3):
        // the AAC is lossy, and the words it failed to yield exist nowhere else.
        let preserveSourceWAV = (config.preserveSourceWAV ?? false) || issues.contains { $0.code == .asrFailed }
        var archivePath: URL?
        if let existingArchive {
            audioPath = existingArchive.lastPathComponent
            archivePath = existingArchive
        } else {
            do {
                let archiveSignpost = PerformanceSignposts.begin(PerformanceSignposts.Stage.archive, count: chunk.index)
                defer { PerformanceSignposts.end(PerformanceSignposts.Stage.archive, archiveSignpost) }
                let archiveResult: AudioArchiveResult
                if micFileExists {
                    archiveResult = try await AudioArchiver.archive(
                        systemAudio: systemURL,
                        micAudio: micURL,
                        outputDirectory: outputDirectory,
                        bitrateKbps: config.archiveBitrateKbps,
                        preserveSourceWAV: true
                    )
                } else {
                    archiveResult = try await AudioArchiver.archiveSystemOnly(
                        systemAudio: systemURL,
                        outputDirectory: outputDirectory,
                        bitrateKbps: config.archiveBitrateKbps,
                        preserveSourceWAV: true
                    )
                }
                audioPath = archiveResult.archivePath.lastPathComponent
                archivePath = archiveResult.archivePath
                Logger.files.info("Chunk \(chunk.index, privacy: .public) archived: \(archiveResult.archivePath.lastPathComponent, privacy: .sensitive)")
            } catch {
                // Archive failed — keep the WAV(s) as a last-resort fallback. Record whichever one
                // actually holds audio: on a speakerphone recording the system WAV is an empty header
                // and the mic WAV holds every word, and pointing the transcript at the empty one left
                // the real audio referenced nowhere (#183).
                audioPath = AudioArchiver.fallbackAudioName(
                    systemName: systemURL.lastPathComponent,
                    systemHasFrames: Self.hasAudioFrames(systemURL),
                    micName: micFileExists ? micURL.lastPathComponent : nil,
                    micHasFrames: micFileExists && Self.hasAudioFrames(micURL)
                )
                Logger.files.error("Chunk \(chunk.index, privacy: .public) archival failed, keeping WAV(s) — transcript will reference \(audioPath, privacy: .sensitive): \(error, privacy: .private)")
                issues.append(ChunkIssue(code: .archiveFailed, track: nil, count: nil))
            }
        }

        // Enforce the storage quota (P13). Outside the archive `catch`: a quota failure used to land
        // there and relabel an archived chunk as "archival failed", pointing the transcript at WAVs
        // that were already deleted. No archive, no quota pass. The scope stays the day folder (#224): what it deletes
        // there, the whole-tree pass at finalize would delete too (a day folder over the limit on its own means every
        // older day goes first), and a walk of every day folder per chunk would pin a pool thread on a slow share.
        if let archivePath {
            do {
                // Never this session's own audio (rounds 7-8 item 1): this chunk's archive, every chunk
                // archive already in the session, and EVERY archive of the session in the folder —
                // an orphan not ingested yet (for an archive-only one, the only copy), a chunk still
                // processing in parallel, a merged `<id>.m4a` an earlier finalize wrote.
                let state = await stateStore.getSessionState()
                let protected = [archivePath] + state.chunks.map { outputDirectory.appendingPathComponent($0.audioPath) }
                    + CrashRecoveryPlanner.sessionArchives(outputDirectory: outputDirectory, sessionId: state.sessionId)
                let report = try StorageManager.enforceQuotaReport(
                    in: outputDirectory,
                    limitHours: config.audioArchiveLimitHours,
                    bitrateKbps: config.archiveBitrateKbps,
                    protectedFiles: protected,
                    // Bounded, as the transcript's quota pass is (L review 251, #226): a walk a slow share drags out stops
                    // there — nothing deleted that it had not weighed — and the next chunk's pass takes over.
                    deadline: SuspendingClock.now + .milliseconds(Int64(writeSeconds * 1000))
                )
                if let overrun = report.overrunDescription { await stateStore.noteQuotaOverrun(overrun) }
                if !report.removedRecordings.isEmpty { await stateStore.noteQuotaRemovals(report.removedRecordings) }
            } catch {
                Logger.files.error("Chunk \(chunk.index, privacy: .public) quota enforcement failed: \(error, privacy: .private)")
            }
        }

        // 7. Create ProcessedChunk
        let processed = ProcessedChunk(
            index: chunk.index,
            startTime: chunk.startTime,
            audioPath: audioPath,
            segments: chunkSegments,
            speakerDatabase: speakerDatabase,
            localSpeakerDatabase: localSpeakerDatabase,
            echoSegmentsFlagged: echoFlagged,
            echoClusters: echoClusters,
            isDualStream: hasDualStream,
            issues: issues,
            micEchoCancel: echo.record,
            farEndLift: hasDualStream ? farEndLift : nil
        )

        // 8. Actor-isolated append + persist; only then may the source WAVs go (C-I4). A chunk that
        //    could not be persisted keeps them: they are what a relaunch's orphan scan finds.
        await stateStore.appendChunk(processed)
        let persisted = await persist(chunkIndex: chunk.index, context: "for chunk \(chunk.index)")
        if existingArchive == nil, archivePath != nil {
            if !persisted {
                Logger.files.error("Chunk \(chunk.index, privacy: .public) is not in session.json — keeping its WAV(s) so a relaunch can still recover it")
            } else if preserveSourceWAV {
                Logger.files.info("Chunk \(chunk.index, privacy: .public): keeping source WAV(s) next to the archive")
            } else {
                // Every success path of the archiver consumed both files (an empty header included).
                try? FileManager.default.removeItem(at: systemURL)
                if micFileExists { try? FileManager.default.removeItem(at: micURL) }
            }
        }
        // An archive-only chunk's leftover mic WAV (R2a M2): the archive holds that channel; it goes
        // under the same rule, once the chunk is persisted.
        if existingArchive != nil, persisted, !preserveSourceWAV, FileManager.default.fileExists(atPath: chunk.micPath) {
            try? FileManager.default.removeItem(atPath: chunk.micPath)
        }

        let elapsed = ContinuousClock.now - startTime
        Logger.transcription.info(
            "Chunk \(chunk.index, privacy: .public) processing complete — \(elapsed.components.seconds, privacy: .public)s, \(chunkSegments.count, privacy: .public) segments"
        )
    }

    /// Result from transcribing a single stream, including speaker database if diarized.
    private struct StreamResult {
        let segments: [LabeledSegment]
        let speakerDatabase: [String: [Float]]
        var issues: [ChunkIssue] = []
    }

    /// The chunk's `.m4a` when its system WAV is gone and the archive exists — whatever the mic WAV:
    /// the archiver deletes the system WAV first, so a mic WAV alone is a leftover of an archived chunk
    /// (R2a M2). A caller that names the archive itself as the system path gets it back too —
    /// archiving it again would remove the source as "stale output" before encoding it.
    nonisolated static func archiveOnlyChunk(_ chunk: ChunkRotator.FinalizedChunk) -> URL? {
        let system = URL(fileURLWithPath: chunk.systemPath)
        let fm = FileManager.default
        if system.pathExtension == "m4a" { return fm.fileExists(atPath: system.path) ? system : nil }
        guard !fm.fileExists(atPath: system.path) else { return nil }
        let archive = system.deletingPathExtension().appendingPathExtension("m4a")
        return fm.fileExists(atPath: archive.path) ? archive : nil
    }

    /// Echo cancellation, then the chunk's far-end lift (#374), measured per window from the raw mic's levels
    /// whether or not cancellation ran. The canceller's whole-chunk measure stands in only when the levels
    /// could not be read at all.
    private nonisolated func cancelMicEchoAndMeasureLift(chunkIndex: Int, micURL: URL, systemURL: URL) async
        -> (echo: (cleanedMic: URL?, record: MicEchoCancelRecord?, issues: [ChunkIssue]), lift: FarEndLiftRecord?) {
        let echo = await cancelMicEcho(chunkIndex: chunkIndex, micURL: micURL, systemURL: systemURL)
        let lift = await measureFarEndLift(chunkIndex: chunkIndex, micURL: micURL, systemURL: systemURL)
        return (echo, lift ?? echo.record.map(FarEndLiftRecord.init))
    }

    /// The far-end lift from levels alone (#374). nil without a mic and a far end that hold frames (nothing
    /// to measure), or when a read fails: unknown, so echo dedup judges as it did before #365.
    private nonisolated func measureFarEndLift(chunkIndex: Int, micURL: URL, systemURL: URL) async -> FarEndLiftRecord? {
        guard Self.hasAudioFrames(micURL), Self.hasAudioFrames(systemURL) else { return nil }
        let started = Date()
        do {
            let lift = try await Self.offThePool(qos: workQoS) {
                try PerformanceSignposts.interval(PerformanceSignposts.Stage.farEndLift) {
                    try FarEndLift.measure(micURL: micURL, systemURL: systemURL)
                }
            }
            let elapsed = Date().timeIntervalSince(started)
            let windows = lift.windows ?? []
            let uncoupled = windows.filter { ($0.farEndLiftDB ?? .infinity) < EchoDeduplicator.AcousticCoupling.uncoupledBelowLiftDB }.count
            let unmeasured = windows.filter { $0.farEndLiftDB == nil }.count
            Logger.transcription.info(
                "Chunk \(chunkIndex, privacy: .public): far end \(Self.decibels(lift.farEndLiftDB, unit: "dB"), privacy: .public) above the mic's floor over the chunk; \(windows.count, privacy: .public) windows: \(uncoupled, privacy: .public) uncoupled, \(unmeasured, privacy: .public) unmeasured (levels only, \(lift.seconds, format: .fixed(precision: 0), privacy: .public) s of audio in \(elapsed, format: .fixed(precision: 1), privacy: .public) s)"
            )
            return lift
        } catch {
            Logger.transcription.error("Chunk \(chunkIndex, privacy: .public): the far-end lift could not be measured, echo dedup treats it as unknown: \(Self.echoCancelFailureDetail(error), privacy: .private)")
            return nil
        }
    }

    /// Writes the chunk's echo-cancelled mic into the scratch folder (#342). Nothing to do with the
    /// setting off, without a mic WAV, or without a system WAV to use as the reference. Any failure
    /// leaves the raw mic in use and records `echo_cancel_failed`: never a missing local transcript.
    private nonisolated func cancelMicEcho(chunkIndex: Int, micURL: URL, systemURL: URL) async
        -> (cleanedMic: URL?, record: MicEchoCancelRecord?, issues: [ChunkIssue]) {
        let fm = FileManager.default
        if case .off = micEchoCancel { return (nil, nil, []) }
        // Both streams with audio past the header, or there is nothing to cancel: a header-only mic
        // (the mic delivered nothing) keeps its `stream_empty` path, a missing or empty system WAV
        // means no far end to cancel. Neither is a failure.
        func hasAudio(_ url: URL) -> Bool {
            ((try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0) > wavHeaderSize
        }
        guard hasAudio(micURL), hasAudio(systemURL) else { return (nil, nil, []) }
        switch micEchoCancel {
        case .off:
            return (nil, nil, [])
        case .unavailable(let reason):
            Logger.transcription.error("Chunk \(chunkIndex, privacy: .public): mic echo cancellation is on but cannot run: \(reason, privacy: .private)")
            return (nil, nil, [ChunkIssue(code: .echoCancelFailed, track: "local", count: nil, detail: reason)])
        case .on(let canceller):
            let output = scratchDirectory.appendingPathComponent("parley-mic-aec-\(chunkIndex)-\(UUID().uuidString).wav")
            let started = Date()
            do {
                let record = try await Self.offThePool(qos: workQoS) {
                    try PerformanceSignposts.interval(PerformanceSignposts.Stage.echoCancel) {
                        try canceller.cancelEcho(micURL: micURL, systemURL: systemURL, outputURL: output)
                    }
                }
                Logger.transcription.info(
                    "Chunk \(chunkIndex, privacy: .public): mic echo cancelled (\(record.seconds, format: .fixed(precision: 0), privacy: .public) s of audio in \(Date().timeIntervalSince(started), format: .fixed(precision: 1), privacy: .public) s, delay \(Self.decibels(record.delaySamples.map(Double.init), unit: "samples"), privacy: .public), \(Self.decibels(record.erleDB, unit: "dB"), privacy: .public) removed of an echo \(Self.decibels(record.farEndLiftDB, unit: "dB"), privacy: .public) above the mic's floor, \(record.framesReverted, privacy: .public) frames given back to the raw mic)"
                )
                var issues = record.framesReverted > 0
                    ? [ChunkIssue(code: .echoCancelReverted, track: "local", count: record.framesReverted)] : []
                if let figures = Self.echoCancelIneffectiveDetail(record) {  // numbers only
                    Logger.transcription.error("Chunk \(chunkIndex, privacy: .public): mic echo cancellation removed next to nothing (\(figures, privacy: .public))")
                    issues.append(ChunkIssue(code: .echoCancelIneffective, track: "local", count: nil, detail: figures))
                }
                return (output, record, issues)
            } catch {
                try? fm.removeItem(at: output)
                let detail = Self.echoCancelFailureDetail(error)
                Logger.transcription.error("Chunk \(chunkIndex, privacy: .public): mic echo cancellation failed, the raw mic is used: \(detail, privacy: .private)")
                return (nil, nil, [ChunkIssue(code: .echoCancelFailed, track: "local", count: nil, detail: detail)])
            }
        }
    }

    /// A measured figure for the log, "unmeasured" for nil (a headphone chunk has no echo to measure).
    nonisolated static func decibels(_ value: Double?, unit: String) -> String {
        value.map { String(format: unit == "samples" ? "%.0f %@" : "%.1f %@", $0, unit) } ?? "unmeasured"
    }

    /// `echo_cancel_ineffective`'s detail (#361): the reduction measured, the echo heard, and the delay used
    /// ("none" when no confident one was found); nil when the record does not count as ineffective.
    nonisolated static func echoCancelIneffectiveDetail(_ record: MicEchoCancelRecord) -> String? {
        guard record.isIneffective, let erle = record.erleDB, let lift = record.farEndLiftDB else { return nil }
        let delay = record.delaySamples.map { "\($0) samples" } ?? "none"
        return String(format: "%.1f dB removed of an echo %.1f dB above the mic's floor, delay ", erle, lift) + delay
    }

    /// Why cancellation failed, without paths or audio: the engine's own failure, or the error's domain and code.
    nonisolated static func echoCancelFailureDetail(_ error: Error) -> String {
        if let failure = error as? LocalVQEEchoCanceller.Failure { return "\(failure)" }
        if let failure = error as? LocalVQEMicEchoCanceller.Failure { return "\(failure)" }
        let ns = error as NSError
        return "\(ns.domain) \(ns.code)"
    }

    /// Runs CPU-bound synchronous work on a global queue instead of holding a cooperative thread.
    nonisolated static func offThePool<T: Sendable>(qos: DispatchQoS.QoSClass, _ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: qos).async {
                continuation.resume(with: Result { try work() })
            }
        }
    }

    /// Split an archived chunk (L = mic, R = system) into scratch WAVs outside the output folder.
    /// The mic side is kept only when this chunk was dual-stream: like the session's other chunks
    /// when it has any (so the reconciler's namespaces agree), else when the mic channel holds any
    /// non-zero sample. nil when the archive can't be read — the chunk is then recorded with its
    /// system stream missing, never dropped. A damaged archive gives what it holds up to the damage
    /// (`truncated` says how much): the only copy of the chunk is never thrown away whole for a bad
    /// stretch in it.
    private nonisolated func splitArchive(_ archive: URL, chunkIndex: Int, micWavLeft: Bool) async
        -> (directory: URL, system: URL, mic: URL?, truncated: AudioSourceResolver.Truncation?)? {
        let directory = scratchDirectory.appendingPathComponent("parley-archive-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let split = try await AudioSourceResolver.splitChannelsKeepingReadable(stereoAac: archive, outputDirectory: directory)
            if let truncated = split.truncated {
                Logger.transcription.error("Chunk \(chunkIndex, privacy: .public): its archive is damaged — \(Self.archiveTruncatedDetail(truncated), privacy: .public); the rest is missing")
            }
            let siblings = await stateStore.getSessionState().chunks
            // A mic WAV left behind is proof the chunk had a mic stream.
            let dual = micWavLeft || (siblings.isEmpty ? Self.hasSignal(split.local) : siblings.contains(where: \.isDualStream))
            if !dual { try? FileManager.default.removeItem(at: split.local) }
            Logger.transcription.error("Chunk \(chunkIndex, privacy: .public) has no WAVs, only its archive — transcribing it from \(archive.lastPathComponent, privacy: .sensitive)")
            return (directory, split.remote, dual ? split.local : nil, split.truncated)
        } catch {
            Logger.transcription.error("Chunk \(chunkIndex, privacy: .public): its archive could not be read: \(error, privacy: .private)")
            try? FileManager.default.removeItem(at: directory)
            return nil
        }
    }

    /// `archive_truncated`: `count` the whole seconds read, `detail` read against expected.
    nonisolated static func archiveTruncatedIssue(_ truncated: AudioSourceResolver.Truncation) -> ChunkIssue {
        ChunkIssue(code: .archiveTruncated, track: nil, count: Int(truncated.readableSeconds), detail: archiveTruncatedDetail(truncated))
    }

    /// "23.4 s of 60.0 s readable" (or "23.4 s readable" when the archive's length is unknown).
    nonisolated static func archiveTruncatedDetail(_ truncated: AudioSourceResolver.Truncation) -> String {
        let read = String(format: "%.1f s", truncated.readableSeconds)
        guard let expected = truncated.expectedSeconds else { return read + " readable" }
        return read + String(format: " of %.1f s readable", expected)
    }

    /// Whether a WAV holds any non-zero sample (stops at the first one).
    private nonisolated static func hasSignal(_ url: URL) -> Bool {
        guard let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 48_000)
        else { return false }
        while (try? file.read(into: buffer)) != nil, buffer.frameLength > 0 {
            guard let samples = buffer.int16ChannelData?[0] else { return false }
            if UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)).contains(where: { $0 != 0 }) { return true }
        }
        return false
    }

    /// Whether a WAV holds any audio at all. A capture that opened a file and never wrote a frame
    /// leaves a valid header with zero frames — readable, nominally 16 kHz, and completely empty.
    nonisolated static func hasAudioFrames(_ url: URL) -> Bool {
        guard let file = try? AVAudioFile(forReading: url) else { return false }
        return file.length > 0
    }

    /// Transcribe a single audio stream, with optional diarization + VAD.
    ///
    /// - Parameter echoReference: the other channel's lines, for the mic stream only: its raw
    ///   clusters are judged for echo against them before minority absorption (#249). nil for the
    ///   system stream.
    private nonisolated func transcribeStream(
        audioPath: URL,
        source: String,
        audioSource: AudioSourceType,
        label: String,
        echoReference: [LabeledSegment]?
    ) async -> StreamResult {
        // Recover crash-orphaned WAVs: a writer killed before finalize() leaves a
        // header that underreports the payload, so the file reads as empty/short.
        // Rebuild the size fields from the real length before reading the audio.
        WavFileWriter.repairHeader(path: audioPath.path)

        // A WAV that does not exist is not an idle side: something lost or never wrote it.
        guard FileManager.default.fileExists(atPath: audioPath.path) else {
            Logger.transcription.error("Missing \(label, privacy: .public) audio file: \(audioPath.lastPathComponent, privacy: .sensitive)")
            return StreamResult(segments: [], speakerDatabase: [:],
                                issues: [ChunkIssue(code: .streamMissing, track: source, count: nil)])
        }

        // Skip empty files (WAV header only)
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: audioPath.path)[.size] as? Int) ?? 0
        if fileSize <= wavHeaderSize {
            Logger.transcription.info("Skipping empty \(label, privacy: .public) audio (\(fileSize) bytes)")
            return StreamResult(segments: [], speakerDatabase: [:],
                                issues: [ChunkIssue(code: .streamEmpty, track: source, count: nil)])
        }

        Logger.transcription.info("Transcribing \(label, privacy: .public): \(audioPath.lastPathComponent, privacy: .sensitive) (\(fileSize) bytes)")

        var segments: [TranscriptSegment]
        do {
            segments = try await PerformanceSignposts.interval(PerformanceSignposts.Stage.transcribe) {
                try await transcriber.transcribe(audioPath: audioPath, language: nil, audioSource: audioSource)
            }
        } catch {
            Logger.transcription.error("Transcription failed for \(label, privacy: .public): \(error, privacy: .private)")
            return StreamResult(segments: [], speakerDatabase: [:],
                                issues: [ChunkIssue(code: .asrFailed, track: source, count: nil)])
        }

        var issues: [ChunkIssue] = []
        let dedup = SpeakerAssignment.deduplicate(segments)
        segments = dedup.segments
        if !dedup.duplicates.isEmpty {
            issues.append(ChunkIssue(code: .duplicatesFlagged, track: source, count: dedup.duplicates.count))
        }
        if dedup.zeroLength > 0 {
            issues.append(ChunkIssue(code: .zeroLengthDropped, track: source, count: dedup.zeroLength))
        }
        var labeled: [LabeledSegment]
        var speakerDatabase: [String: [Float]] = [:]
        // No words, nothing to label: the stream is not diarized. FluidAudio throws `noSpeechDetected` on audio it finds
        // no speech in, and a listen-only call must not be filed as a diarization failure.
        if let diarizer, !segments.isEmpty {
            do {
                // Run diarization + VAD concurrently
                async let diarizedResult = PerformanceSignposts.interval(PerformanceSignposts.Stage.diarize) {
                    try await diarizer.diarize(audioPath: audioPath, numSpeakers: nil)
                }
                async let speechMapResult = PerformanceSignposts.interval(PerformanceSignposts.Stage.vad) {
                    try await vadSpeechMap.analyze(audioPath: audioPath)
                }

                let diarizationResult = try await diarizedResult
                // No speech map either way means the quality gate ran without one. A model that is not
                // cached is informational; VAD throwing is a real failure and is filed as one.
                let speechMap: [SpeechRegion]?
                do {
                    speechMap = try await speechMapResult
                    if speechMap == nil {
                        issues.append(ChunkIssue(code: .vadUnavailable, track: source, count: nil))
                    }
                } catch {
                    Logger.transcription.error("VAD failed for \(label, privacy: .public): \(error, privacy: .private)")
                    speechMap = nil
                    issues.append(ChunkIssue(code: .vadFailed, track: source, count: nil))
                }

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
                let filteredCount = labeled.filter(\.filtered).count
                if filteredCount > 0 {
                    issues.append(ChunkIssue(code: .segmentsFiltered, track: source, count: filteredCount))
                }
                if result.absorbed > 0 {
                    issues.append(ChunkIssue(code: .clustersAbsorbed, track: source, count: result.absorbed))
                }
            } catch {
                // Too little speech to attribute (a few words in a short last chunk, #302) is not a failure: informational,
                // and the transcript stays diarized. Every other throw is a failure.
                if DiarizerThrow.isTooLittleSpeech(error) {
                    Logger.transcription.info("Too little speech to diarize \(label, privacy: .public): \(segments.count, privacy: .public) segment(s) left unattributed")
                    issues.append(ChunkIssue(code: .diarizationTooLittleSpeech, track: source, count: nil))
                } else {
                    Logger.transcription.error("Diarization failed for \(label, privacy: .public): \(error, privacy: .private)")
                    issues.append(ChunkIssue(code: .diarizationFailed, track: source, count: nil))
                }
                // Label "Unknown", never "Speaker 1". Asserting a specific identity we do not have
                // is worse than admitting we don't know: with an empty speakerDatabase the
                // reconciler skips this chunk entirely, so a fabricated "Speaker 1" fuses with the
                // seed chunk's real Speaker 1 and every voice in this chunk is attributed to that
                // person. "Unknown" is already handled downstream by tagWithSourcePrefix.
                labeled = StreamLabeling.singleSpeaker(segments, speaker: SpeakerAssignment.unknownSpeaker)
            }
        } else {
            labeled = StreamLabeling.singleSpeaker(segments, speaker: "Speaker 1")
        }
        // The repeats go back in flagged — kept in the record, hidden when read (P2).
        labeled = SpeakerAssignment.reattachDuplicates(dedup.duplicates, to: labeled)

        for i in labeled.indices {
            labeled[i].source = source
        }

        Logger.transcription.info("\(label.capitalized, privacy: .public) transcription: \(labeled.count) segments")
        return StreamResult(segments: labeled, speakerDatabase: speakerDatabase, issues: issues)
    }
}
