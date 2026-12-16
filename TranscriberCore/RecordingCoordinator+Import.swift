import Foundation
import os

/// "Transcribe a File…": an existing audio or video file becomes a normal Parley recording (see `ImportPlan`), through
/// the same phases, notice, rename dialog and auto-summary as a recording's finish.
extension RecordingCoordinator {

    /// Why a file can't be imported now (one line for the menu), nil when it can.
    public var importBlockedReason: String? {
        ImportAvailability.blockedReason(isRecording: appState.isRecording, isTranscribing: appState.isTranscribing,
                                         startInFlight: isStartInFlight, recoveryRunning: recoveryGateHeld)
    }

    /// Imports `source`: probes it, writes its audio into today's day folder, transcribes it, archives it, stamps where
    /// it came from, then presents it as a finished recording. Only from idle; the phase is `.transcribing` throughout,
    /// so no recording starts meanwhile. A failure is said (notification + the menu's error row) and leaves only what a
    /// recording's failure would: never the user's file touched, never a work file without a transcript naming it.
    /// Returns the transcript, nil when refused or failed.
    @discardableResult
    public func importRecording(from source: URL, now: Date = Date()) async -> URL? {
        let failureTitle = "Couldn’t Transcribe the File"
        if let reason = importBlockedReason {
            notify(failureTitle, ImportError.busy(reason).localizedDescription)
            return nil
        }
        // Before any await: nothing else may start from idle now. Never the file's name here — the phase is logged public.
        appState.phase = .transcribing(progress: "Reading the file…")
        let config = configManager.config
        let root = URL(fileURLWithPath: config.recordingDirectory, isDirectory: true)
        var plan: ImportPlan?
        do {
            let probe = try await Task.detached { try await ImportedRecording.probe(source) }.value
            let mode = ImportMode.decide(fileName: source.lastPathComponent, channelCount: probe.channelCount, isAAC: probe.isAAC)
            let day = root.appendingPathComponent(ImportPlan.dayAndTime(now).day, isDirectory: true)
            guard let existing = await folderReads.read("import: day folder", folder: root.path, seconds: Self.seconds(folderReadDeadline), {
                (try? FileManager.default.contentsOfDirectory(atPath: day.path)) ?? []
            }) else { throw FolderNotAnswering() }
            let made = ImportPlan.make(source: source, recordingRoot: root, now: now, mode: mode, existingNames: existing)
            plan = made
            Logger.files.info("Import: \(mode.rawValue, privacy: .public) into \(made.baseName, privacy: .sensitive)")

            appState.phase = .transcribing(progress: "Preparing the audio…")
            let streams = try await Task.detached { try await ImportedRecording.writeStreams(for: made) }.value

            appState.phase = .transcribing(progress: "Transcribing…")
            useFolderReadsForTheTranscript()
            let result = try await transcriptionRunner.run(systemAudio: streams.system, micAudio: streams.mic,
                                                           outputDirectory: made.dayFolder, config: config)

            appState.phase = .transcribing(progress: "Finishing…")
            if made.mode == .singleStream {
                _ = await Task.detached { await ImportedRecording.archiveSingleStream(made, config: config) }.value
            }
            let stamped = await Task.detached {
                ImportedRecording.stamp(result.jsonPath, plan: made, probe: probe, importedAt: now)
            }.value
            if !stamped { Logger.files.error("Import: the transcript's import stamp could not be written") }

            await presentCompletedTranscription(result)
            if case .transcribing = appState.phase { appState.phase = .idle }
            return result.jsonPath
        } catch {
            if let plan {
                // The work files go only while no transcript names them: a write that landed past its bound keeps its audio.
                let made = plan
                await Task.detached {
                    if !FileManager.default.fileExists(atPath: made.transcript.path) { ImportedRecording.removeWorkFiles(of: made) }
                }.value
            }
            let message = (error as? ImportError)?.localizedDescription
                ?? "“\(source.lastPathComponent)” could not be transcribed: \(error.localizedDescription)"
            Logger.transcription.error("Import failed: \(error.localizedDescription, privacy: .private)")
            if case .transcribing = appState.phase { appState.phase = .idle }
            appState.errorMessage = message
            notify(failureTitle, message)
            return nil
        }
    }
}
