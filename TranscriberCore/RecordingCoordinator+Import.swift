import Foundation
import os

/// One import in flight: its stop switch, its plan once made, how far it got, and whether it still owns the phase.
@MainActor
final class ImportJob {
    enum Stage { case preparing, transcribing, finishing }
    let source: URL
    let token = ImportToken()
    var plan: ImportPlan?
    var stage: Stage = .preparing
    /// False once a Record or a Quit took the phase from it: from then on it never touches the phase, and never opens the
    /// rename dialog.
    var ownsPhase = true
    var task: Task<URL?, Never>?

    init(source: URL) { self.source = source }
}

/// "Transcribe a File…": an existing audio or video file becomes a normal Parley recording (see `ImportPlan`), through
/// the same phases, notice, rename dialog and auto-summary as a recording's finish.
///
/// A meeting comes first. A Record (or a Quit) during an import stops it: while its audio is being prepared it stops at its
/// next decoded buffer and its files are removed; once its transcription has started — one engine call that cannot be
/// interrupted — the import gives the phase up at once, so the recording starts now, and finishes in the background: its
/// transcript is kept (transcripts are never deleted) and announced without the rename dialog. Queueing the import behind
/// the recording was rejected: the file can be imported again unchanged, the meeting cannot be recorded again.
extension RecordingCoordinator {

    /// Why a file can't be imported now (one line for the menu), nil when it can.
    public var importBlockedReason: String? {
        // One import at a time: one finishing in the background behind a recording counts as a transcription.
        ImportAvailability.blockedReason(isRecording: appState.isRecording, isTranscribing: appState.isTranscribing || importJob != nil,
                                         startInFlight: isStartInFlight, recoveryRunning: recoveryGateHeld,
                                         namingRecording: isNamingRecording())
    }

    /// An import holds the phase: Record is offered (and stops it), the menu shows its progress.
    public var isImporting: Bool { ownsPhaseForImport }

    /// Work an exit would cut short that the phase does not show (`TranscriberApp.isBusy`): a recording start in flight
    /// (the phase is `.idle` while the helper starts), and an import — one finishing in the background behind a
    /// recording included.
    public var holdsWorkThePhaseDoesNotShow: Bool { isStartInFlight || importJob != nil }

    /// Whether `transcript` is the one an import in flight is writing (`isSessionInFlight`): its files are still being
    /// made, so its session is not renamed now.
    func isImportWriting(transcript: URL) -> Bool {
        guard let plan = importJob?.plan else { return false }
        return plan.transcript.standardized.path == transcript.standardized.path
    }

    /// The completion notice's extra line for an import that finished behind a recording: no rename dialog opened and no
    /// summary was made (the auto-summary runs from the rename dialog's close).
    static let backgroundImportNote = "It finished while you were recording, so no summary was made and no rename dialog opened."

    var ownsPhaseForImport: Bool { importJob?.ownsPhase == true }

    /// Imports `source`: probes it, writes its audio into today's day folder, transcribes it, archives it, stamps where
    /// it came from, then presents it as a finished recording. Only from idle; the phase is `.transcribing` until it ends
    /// or a Record takes it. A failure is said (notification + the menu's error row) and leaves only what a recording's
    /// failure would: never the user's file touched, never a work file without a transcript naming it. Returns the
    /// transcript, nil when refused, failed or stopped.
    @discardableResult
    public func importRecording(from source: URL, now: Date = Date()) async -> URL? {
        if let reason = importBlockedReason {
            notify(Self.importFailureTitle, ImportError.busy(reason).localizedDescription)
            return nil
        }
        // Before any await: nothing else may start from idle now. Never the file's name here — the phase is logged public.
        appState.phase = .transcribing(progress: "Reading the file…")
        appState.errorMessage = nil
        let job = ImportJob(source: source)
        importJob = job
        let task = Task { await self.runImport(job, now: now) }
        job.task = task
        let transcript = await task.value
        if importJob === job { importJob = nil }
        return transcript
    }

    static let importFailureTitle = "Couldn’t Transcribe the File"

    private func runImport(_ job: ImportJob, now: Date) async -> URL? {
        let source = job.source, name = source.lastPathComponent, token = job.token
        let config = configManager.config
        let root = URL(fileURLWithPath: config.recordingDirectory, isDirectory: true)
        do {
            let probe: ImportedRecording.Probe
            do {
                let read = importProbe
                probe = try await withDeadline(seconds: Self.seconds(importProbeBound), label: "import: probe") { try await read(source) }
            } catch DeadlineError.timedOut {
                throw ImportError.notAnswering(name)
            }
            try Self.checkStopped(token)
            let mode = ImportMode.decide(fileName: name, channelCount: probe.channelCount, isAAC: probe.isAAC,
                                         audioTrackCount: probe.audioTrackCount)
            let day = root.appendingPathComponent(ImportPlan.dayAndTime(now).day, isDirectory: true)
            let freeBytesProvider = self.freeBytesProvider, probeFS = folderProbe
            guard let (existing, free) = await folderReads.read("import: day folder", folder: root.path, seconds: Self.seconds(folderReadDeadline), {
                ((try? FileManager.default.contentsOfDirectory(atPath: day.path)) ?? [],
                 freeBytesProvider(Self.nearestExistingDirectory(day, probe: probeFS)))
            }) else { throw FolderNotAnswering() }
            try Self.checkStopped(token)
            if let refusal = ImportLimits.refusal(fileName: name, seconds: probe.durationSeconds, mode: mode,
                                                  sourceRate: probe.sampleRate, freeBytes: free) {
                throw refusal
            }
            let made = ImportPlan.make(source: source, recordingRoot: root, now: now, mode: mode, existingNames: existing)
            job.plan = made
            Logger.files.info("Import: \(mode.rawValue, privacy: .public), \(probe.audioTrackCount, privacy: .public) audio tracks, into \(made.baseName, privacy: .sensitive)")
            // What the next launch sweeps if this process ends before the import does.
            await writeImportRecord(ImportRecord(plan: made))

            if job.ownsPhase { appState.phase = .transcribing(progress: "Preparing the audio…") }
            let streams = try await ImportedRecording.watched(name, token: token, stallSeconds: Self.seconds(importStallBound)) {
                try await ImportedRecording.writeStreams(for: made, token: token)
            }
            try Self.checkStopped(token)

            job.stage = .transcribing
            if job.ownsPhase { appState.phase = .transcribing(progress: "Transcribing…") }
            useFolderReadsForTheTranscript()
            var result = try await transcriptionRunner.run(systemAudio: streams.system, micAudio: streams.mic,
                                                           outputDirectory: made.dayFolder, config: config)

            // The transcript exists: from here the import is finished, stopped or not — a transcript is never deleted.
            job.stage = .finishing
            if job.ownsPhase { appState.phase = .transcribing(progress: "Finishing…") }
            if made.mode == .singleStream {
                // Bounded generously (AAC encoding is far faster than real time): one that does not answer keeps the WAV,
                // which the transcript names; its own task still reconciles the paths if it lands.
                let bound = max(60, (probe.durationSeconds ?? 0) * 0.05)
                let archive = try? await withDeadline(seconds: bound, label: "import: archive") {
                    await ImportedRecording.archiveSingleStream(made, config: config)
                }
                if let archive = archive ?? nil { result.quotaPass = startImportQuotaPass(made, archive: archive, config: config) }
            }
            let transcript = result.jsonPath
            let stamped = await folderReads.read("import: stamp", folder: made.dayFolder.path, seconds: Self.seconds(folderWriteDeadline)) {
                ImportedRecording.stamp(transcript, plan: made, probe: probe, importedAt: now)
            }
            if stamped != true { Logger.files.error("Import: the transcript's import stamp could not be written") }
            await deleteImportRecord()

            if job.ownsPhase {
                await presentCompletedTranscription(result)
                if case .transcribing = appState.phase, job.ownsPhase { appState.phase = .idle }
            } else {
                // A recording took the phase meanwhile: said, never a dialog over it — nor its summary, which follows the dialog.
                await presentCompletedTranscription(result, ours: false, note: Self.backgroundImportNote)
            }
            return result.jsonPath
        } catch {
            if let made = job.plan {
                // The work files go only while no transcript names them: a write that landed past its bound keeps its audio.
                _ = await folderReads.read("import: clean up", folder: made.dayFolder.path, seconds: Self.seconds(folderWriteDeadline)) {
                    if !FileManager.default.fileExists(atPath: made.transcript.path) { ImportedRecording.removeWorkFiles(of: made) }
                }
                await deleteImportRecord()
            }
            // Stopped on purpose: whoever stopped it says so (a Record, a Quit), never as a failure.
            if error is ImportCancelled || (token.isCancelled && !job.ownsPhase) {
                Logger.files.info("Import stopped before its transcript")
                return nil
            }
            let message = (error as? ImportError)?.localizedDescription
                ?? "“\(name)” could not be transcribed: \(error.localizedDescription)"
            Logger.transcription.error("Import failed: \(error.localizedDescription, privacy: .private)")
            if job.ownsPhase, case .transcribing = appState.phase { appState.phase = .idle }
            if job.ownsPhase { appState.errorMessage = message }
            notify(Self.importFailureTitle, message)
            return nil
        }
    }

    private static func checkStopped(_ token: ImportToken) throws {
        if token.isCancelled { throw ImportCancelled() }
    }

    /// The storage limit's pass for a single-stream import's archive, as a recording's finish runs it (`run` only does so
    /// for the dual-stream archives it makes itself): fire-and-forget on the folder's queue, its own archive protected.
    private func startImportQuotaPass(_ plan: ImportPlan, archive: URL, config: Config) -> QuotaOutcome {
        let pass = QuotaOutcome()
        let limitHours = config.audioArchiveLimitHours, bitrate = config.archiveBitrateKbps, root = config.recordingDirectory
        let seconds = Self.seconds(folderWriteDeadline)
        folderReads.enqueue("import: quota", folder: plan.dayFolder.path) {
            _ = TranscriptionRunner.quota(in: plan.dayFolder, recordingRoot: root, sessionId: plan.baseName, limitHours: limitHours,
                                          bitrateKbps: bitrate, protectedFiles: [archive],
                                          deadline: SuspendingClock.now + .milliseconds(Int64(seconds * 1000)),
                                          delivered: { pass.deliver(removedRecordings: $0) })
        }
        return pass
    }

    // MARK: Stopping an import

    /// A Record during an import (from `performStart`): the import gives up the phase at once and is stopped. Before its
    /// transcription it stops at its next buffer, removes its files (waited for within `importStopBound`) and the user is
    /// told to import the file again; once transcribing, it finishes in the background and is announced when done.
    func stopImportForRecording(_ job: ImportJob) async {
        let finishing = await stopImport(job)
        let name = job.source.lastPathComponent
        notify(finishing ? "Still Transcribing the File" : "File Transcription Stopped",
               finishing ? "“\(name)” is still being transcribed in the background while you record; Parley will say when it’s done."
                         : "“\(name)” was not transcribed: a recording started. The file is untouched — transcribe it again when you’re done.")
    }

    /// Stops `job`: the phase is released now, the token cancelled; an import still preparing its audio is awaited within
    /// `importStopBound` (it removes its files). Returns true when it was already transcribing (it then finishes on its own).
    @discardableResult
    func stopImport(_ job: ImportJob) async -> Bool {
        let finishing = job.stage != .preparing
        if !finishing { job.token.cancel() }
        let owned = job.ownsPhase
        job.ownsPhase = false
        if owned, case .transcribing = appState.phase { appState.phase = .idle }
        guard !finishing, let task = job.task else { return finishing }
        _ = try? await withDeadline(seconds: Self.seconds(importStopBound), label: "import: stop") { await task.value }
        return false
    }

    /// The Quit's stop (`prepareForQuit`): an import is stopped, whatever its stage; one already transcribing cannot be
    /// interrupted and ends with the process — its record stays, and the next launch removes its files.
    func stopImportForExit() async {
        guard let job = importJob else { return }
        job.token.cancel()
        await stopImport(job)
    }

    // MARK: The record of an import in flight (launch sweep)

    private func writeImportRecord(_ record: ImportRecord) async {
        let directory = sentinelDirectory
        let wrote = await sentinelIO.run("import: record", seconds: Self.seconds(sentinelDeadline)) {
            (try? ImportRecord.write(record, directory: directory)) != nil
        }
        if wrote != true { Logger.state.error("The import's record could not be written — a crash now would leave its work files") }
    }

    private func deleteImportRecord() async {
        let directory = sentinelDirectory
        _ = await sentinelIO.run("import: record delete", seconds: Self.seconds(sentinelDeadline)) {
            ImportRecord.delete(directory: directory)
        }
    }

    /// At launch (`recoverAtLaunch`): an import the last run left in flight — quit or crashed — has its work files removed,
    /// unless a transcript names them, and its record deleted. The record is read on the recovery file's queue, the day
    /// folder on its own reader, both bounded; a folder that does not answer keeps the record for the next launch.
    func sweepImportLeftAtLaunch() async {
        // A recovery file queue already stuck is left to the recovery: this look would only wait out its bound.
        guard !sentinelIO.isStalled else { return }
        let directory = sentinelDirectory
        guard let found = await sentinelIO.run("launch: import record", seconds: Self.seconds(sentinelDeadline), {
            ImportRecord.read(directory: directory)
        }), let record = found else { return }
        let swept = await folderReads.read("launch: import sweep", folder: record.dayFolder, seconds: Self.seconds(folderWriteDeadline)) {
            record.sweep()
        }
        guard let swept else {
            Logger.files.error("The folder of an import left unfinished did not answer — its work files are swept next launch")
            return
        }
        Logger.files.info("An import left unfinished by the last run: \(swept == .removeWorkFiles ? "work files removed" : "its transcript kept", privacy: .public)")
        await deleteImportRecord()
    }
}
