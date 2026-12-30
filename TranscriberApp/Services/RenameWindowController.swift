import AppKit
import SwiftUI
import os
import TranscriberCore
import UserNotifications

/// Opens the RenameDialog as a standalone NSPanel.
/// MenuBarExtra with `.menu` style cannot present sheets, so we use a panel instead.
@MainActor
final class RenameWindowController: NSObject, NSWindowDelegate {
    static let shared = RenameWindowController()
    private var panel: NSPanel?
    /// Called with the transcript's path as the panel closes — its NEW path when the session was renamed (#357), so the
    /// auto-summary that follows reads and writes under the new name.
    private var onDismissCallback: ((URL) -> Void)?
    /// The transcript the panel on screen edits: where it opened, until a session rename moves it (#357).
    private var presentedPath: URL?
    /// Whether a session is still being recorded, finished or summarized, so its files must not be renamed (#357):
    /// `RecordingCoordinator.isSessionInFlight`, set by the app. Unset (the CLI's `rename-gui`, a process of its own):
    /// whether the app is still finishing or summarizing the session cannot be known, so the dialog offers no session
    /// rename at all.
    var isSessionInFlight: ((URL) -> Bool)?
    /// Whether Parley is idle (not recording, not finishing a recording), set by the app: a past recording opens only
    /// then (#29 review). Unset (the CLI's `rename-gui`): idle.
    var isIdle: (() -> Bool)?
    /// Why a Re-detect can't run now (`RedetectAvailability`), nil when it can: read live by the dialog, so a recording
    /// that starts while it is open disables Re-detect and stops one running. Unset (the CLI's `rename-gui`, a process
    /// of its own that cannot see the app's recording): never blocked.
    var redetectBlockedReason: (() -> String?)?
    /// A session was renamed (#357): the app's "last transcript" follows it (`RecordingCoordinator.transcriptRenamed`).
    var onSessionRenamed: ((_ old: URL, _ new: URL) -> Void)?
    /// A name chosen while the recording ran that its finish could not apply (#358,
    /// `RecordingCoordinator.unappliedSessionName`): the dialog's name field starts from it. Unset in the CLI.
    var unappliedSessionName: ((URL) -> String?)?
    /// Who the calendar invite of the recording's meeting lists (#408, `CalendarService.roster`): asked when the panel
    /// opens, for the count the other side's re-detect starts from and the names the cards offer. Unset in the CLI's
    /// `rename-gui` (a process of its own, with no calendar access of its own): no roster.
    var rosterLookup: ((DateInterval, String?) async -> MeetingRoster?)?
    /// The in-flight parse+present task. A second `show()` cancels the first, so two rapid calls
    /// cannot both reach `present()` and leave an orphaned panel on screen.
    private var showTask: Task<Void, Never>?
    /// The current `show()` until its panel is up (or it ended without one): parsing happens before any
    /// window exists, and a crash-protection hand-over must not exit in that gap (L round 5).
    private var preparingRequest: UUID?
    var isPreparing: Bool { preparingRequest != nil }
    /// Names in the panel's fields a close would lose (#359), those on a channel a re-detect rewrote. Closing the
    /// window asks first. Reported by the dialog.
    private var unsavedNames: [String] = []
    /// An answer to a refused voice is being written (#407 follow-up): the close button waits for it.
    private var answeringCandidate = false

    /// The app's rename panels, one at a time (L review 90): a recovery pass that salvages several recordings
    /// presents each transcript in turn, and a rename asked for from the menu waits for the one on screen —
    /// never a panel superseding another (whose auto-summary would then never run).
    ///
    /// A past recording's pick (#29) is decided HERE, right before its panel shows, not when it was made: it can wait
    /// behind another panel while a recording starts or its own auto-summary begins (#29 review).
    private lazy var queue = OneAtATimeQueue<(jsonPath: URL, onDismiss: ((URL) -> Void)?, pastPick: Bool)> { [weak self] item, done in
        guard let self else { return done() }
        if item.pastPick, case .refuse(let title, let message) = PastRecordings.openDecision(
            isIdle: self.isIdle?() ?? true, isSessionInFlight: self.isSessionInFlight?(item.jsonPath) == true) {
            Logger.files.info("Rename: a past recording was not opened — Parley or the recording is not done")
            // On the next main-actor turn: this runs inside the previous panel's close, never a modal loop there.
            Task { @MainActor in
                Self.inform(title: title, message: message)
                done()
            }
            return
        }
        self.show(jsonPath: item.jsonPath, pastPick: item.pastPick) { finalPath in
            item.onDismiss?(finalPath)
            done()
        }
    }

    /// Present the rename panel for `jsonPath` once the one on screen (if any) is dismissed. `onDismiss` gets the
    /// transcript's path when the panel closes: a new one if its session was renamed (#357).
    func enqueue(jsonPath: URL, onDismiss: ((URL) -> Void)? = nil) {
        queue.enqueue((jsonPath, onDismiss, false))
    }

    /// Open a past recording chosen in the menu's picker (#29), any recording, not only the latest. Refused, when its turn
    /// comes, while Parley is not idle or the recording is still being finished or summarized (the queue decides). Nothing
    /// runs when its panel closes: no auto-summary, and the menu's last transcript is not touched — only the newest
    /// recording's own flow (`presentTranscript`) does either. The transcript on screen comes forward instead of opening
    /// twice; a pick that has to wait says so.
    func openPastRecording(_ jsonPath: URL) {
        switch PastRecordings.placement(of: jsonPath, onScreen: panel == nil ? nil : presentedPath, queueBusy: queue.isBusy) {
        case .bringToFront:
            panel?.makeKeyAndOrderFront(nil)
            NSApp.activate()
        case .openNow:
            queue.enqueue((jsonPath, nil, true))
        case .opensNext:
            queue.enqueue((jsonPath, nil, true))
            // On the panel, as a sheet: never in front of one still preparing. A panel not up yet gets it once it is.
            if let panel { Self.informInUse(on: panel) } else { inUseNoticePending = true }
        }
    }

    /// Whether a rename panel shows, prepares or will show `transcript` (by its standardized path): the Meetings window's
    /// Summarize is refused for it meanwhile — a recording's auto-summary runs only when its panel closes, and a re-detect
    /// or a session rename in the panel rewrites it.
    func holds(_ transcript: URL) -> Bool {
        let path = transcript.standardizedFileURL.path
        if presentedPath?.standardizedFileURL.path == path { return true }
        return queue.contains { $0.jsonPath.standardizedFileURL.path == path }
    }

    /// A pick waits for a panel still preparing: told once that panel is up (`present`).
    private var inUseNoticePending = false

    private static func informInUse(on window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = "The rename window is in use"
        alert.informativeText = PastRecordings.opensNextNotice
        alert.alertStyle = .informational
        alert.beginSheetModal(for: window)
    }

    private static func inform(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .informational
        NSApp.activate()
        alert.runModal()
    }

    /// `pastPick`: opened from the picker (#29) — a Cancel then leaves its text files alone unless a re-detect rewrote it.
    func show(jsonPath: URL, pastPick: Bool = false, onDismiss: ((URL) -> Void)? = nil) {
        // Supersede any in-flight show: cancel its task and close its panel, so two rapid calls
        // cannot both reach present() and orphan a window.
        showTask?.cancel()
        panel?.close()
        let request = UUID()
        preparingRequest = request

        // parseSpeakers opens an AVAudioFile per chunk to measure durations — O(N) file opens, which
        // visibly stalls the menu bar before the window appears (worst on a network-mounted or cold
        // recordings folder). Do it off the main actor, then present.
        //
        // channelNames is read here too (once, off-main) rather than by the dialog re-reading the
        // transcript on every "Re-detect" press — the file open+parse that used to happen
        // synchronously on the main actor for the "this will clear your names" warning (#207). What the
        // echo check recorded comes from the same parse (#244).
        //
        // The parse is bounded (L review 134): a recordings folder that does not answer skips this panel with a note —
        // never a rename queue wedged behind it. On the rename's OWN reader (L review 175), never the coordinator's: a
        // slow parse never keeps a recovery read of the same folder waiting. A superseded show still ends its item, so the
        // queue moves on.
        showTask = Task { @MainActor in
            defer { self.endPreparing(request) }
            // Whether its audio is still there comes from the same read (#29): an old recording's may have been removed by
            // the storage limit, and Play and Re-detect need it.
            let parsed = await RenameReads.shared.read(transcript: jsonPath) { Self.parseForPanel(from: $0) }
            guard !Task.isCancelled else {
                onDismiss?(jsonPath)
                return
            }
            guard let (speakers, channelNames, echo, audio, candidates, rosterWindow, memory) = parsed else {
                Logger.files.error("Rename: the transcript could not be read in time — its panel is skipped")
                let alert = NSAlert()
                alert.messageText = "Speaker names can be set later"
                alert.informativeText =
                    "Parley couldn’t read \(jsonPath.lastPathComponent) in time — its folder didn’t answer. "
                    + "Rename its speakers later with “Rename Speakers…” in the menu."
                alert.alertStyle = .informational
                alert.runModal()
                onDismiss?(jsonPath)
                return
            }
            guard !speakers.isEmpty else {
                Logger.files.error("Rename: no speakers found in \(jsonPath.lastPathComponent, privacy: .sensitive)")
                let alert = NSAlert()
                alert.messageText = "No speakers to rename"
                alert.informativeText =
                    "Couldn't read any speakers from this file. Make sure it's a Parley transcript "
                    + "(a .json produced alongside a recording), not session.json or another file."
                alert.alertStyle = .informational
                alert.runModal()
                onDismiss?(jsonPath)
                return
            }
            self.present(jsonPath: jsonPath, speakers: speakers, channelNames: channelNames, echo: echo, audio: audio,
                         candidates: candidates, rosterWindow: rosterWindow, memory: memory, pastPick: pastPick,
                         onDismiss: onDismiss)
        }
    }

    /// Only the current request's end counts; a superseded one leaves the flag to its successor.
    private func endPreparing(_ request: UUID) {
        guard preparingRequest == request else { return }
        preparingRequest = nil
        // No panel came of it (skipped, superseded): the pick that waited is next now, nothing to say.
        if panel == nil { inUseNoticePending = false }
        NotificationCenter.default.post(name: .parleyActivityEnded, object: nil)
    }

    /// Build and show the panel. Main actor; assumes `speakers` is non-empty.
    private func present(
        jsonPath: URL, speakers: [SpeakerEntry], channelNames: [String: [String: String]],
        echo: EchoNotice.Findings, audio: RecordingAudioAvailability, candidates: [String: [RedetectCandidates.Offer]],
        rosterWindow: DateInterval?, memory: SpeakerRecognizer.Recording, pastPick: Bool, onDismiss: ((URL) -> Void)?
    ) {

        self.onDismissCallback = onDismiss
        self.presentedPath = jsonPath
        self.unsavedNames = []
        self.answeringCandidate = false
        // Speaker memory's back-fill never loads a second model stack beside this dialog's diarizer (#68).
        SpeakerModelsInUse.renameDialog.begin()
        modelsHeld = true

        let closePanel = { [weak self] in
            Logger.state.debug("Panel closed: RenameSpeakers")
            self?.panel?.close()
            self?.panel = nil
            self?.dismissed()
        }

        let dialog = RenameDialog(
            jsonPath: jsonPath,
            allowsSessionRename: isSessionInFlight != nil,
            initialSessionName: isSessionInFlight != nil ? unappliedSessionName?(jsonPath) : nil,
            speakers: speakers,
            initialChannelNames: channelNames,
            initialEcho: echo,
            initialCandidates: candidates,
            audio: audio,
            // The panel shows at once; the invite's names and count arrive when the calendar answers (#408). An import, a
            // transcript with no start time or the CLI asks nothing.
            loadRoster: rosterWindow.flatMap { window in
                rosterLookup.map { lookup in
                    { await lookup(window, SessionRenamer.sessionName(ofTranscript: jsonPath)) }
                }
            },
            memory: memory,
            redetectBlockedReason: { [weak self] in self?.redetectBlockedReason?() },
            onSave: { [weak self] mapping, sessionName, path, voices in
                // Speaker memory's opt-in (#68, spec §2.1): asked once, the first time a real name is saved.
                Self.askToRememberVoicesIfNeeded(savedNames: mapping.values)
                // The session's files first (#357): a refusal leaves everything as it was, the panel open.
                var path = path
                if let sessionName, let self {
                    guard let renamed = await self.renameSession(at: path, to: sessionName) else {
                        return .notSaved(jsonPath: path)
                    }
                    path = renamed
                }
                guard TranscriptRenamer.applyRenames(mapping, jsonPath: path) else {
                    // Keep the panel open: the names are still in the fields, so the user can
                    // retry rather than discovering later that nothing was saved. On the transcript's
                    // path now, which a session rename just above may have changed.
                    let alert = NSAlert()
                    alert.messageText = "Couldn't save speaker names"
                    alert.informativeText =
                        "The transcript could not be written. Check that the recordings folder is "
                        + "available and has free space, then try again."
                    alert.alertStyle = .warning
                    alert.runModal()
                    return .notSaved(jsonPath: path)
                }
                Task.detached { Self.generateFormatFile(jsonPath: path) }
                // The names are in the transcript: the voices are learned after the panel goes, off the main actor.
                Self.learnVoices(voices, transcript: path)
                closePanel()
                return .saved
            },
            onCancel: { [weak self] rewritten in
                let path = self?.presentedPath ?? jsonPath
                // A past recording's text files are rewritten only when a re-detect changed its transcript (#29 review).
                if PastRecordings.rewritesFormatsOnCancel(pastPick: pastPick, transcriptRewritten: rewritten) {
                    Task.detached { Self.generateFormatFile(jsonPath: path) }
                }
                closePanel()
            },
            onUnsavedNamesChange: { [weak self] names in self?.unsavedNames = names },
            onAnsweringChange: { [weak self] answering in self?.answeringCandidate = answering }
        )

        let hostingView = NSHostingView(rootView: dialog)
        hostingView.translatesAutoresizingMaskIntoConstraints = false

        let newPanel = NSPanel(
            contentRect: .zero,
            styleMask: [.titled, .closable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        newPanel.title = "Rename Speakers"
        newPanel.backgroundColor = .clear
        newPanel.isOpaque = false
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = .clear
        newPanel.contentView = hostingView
        newPanel.delegate = self
        newPanel.isFloatingPanel = true
        newPanel.hidesOnDeactivate = false
        newPanel.becomesKeyOnlyIfNeeded = false
        newPanel.center()
        newPanel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        self.panel = newPanel
        Logger.state.debug("Panel shown: RenameSpeakers")
        if inUseNoticePending {
            inUseNoticePending = false
            Self.informInUse(on: newPanel)
        }
    }

    /// The panel is gone: its dismissal runs once, with the transcript's current path.
    /// No path, no callback: the two are set together in `present` and cleared together here, so a panel that has
    /// already been dismissed has neither.
    private func dismissed() {
        releaseModelsInUse()
        let path = presentedPath, callback = onDismissCallback
        onDismissCallback = nil
        presentedPath = nil
        if let path { callback?(path) }
    }

    // MARK: - Session rename (#357)

    /// Rename the session of the transcript at `path` to `name`: the new transcript path, `path` itself when the name
    /// gives the same id, nil when it was refused or failed (said in an alert; nothing changed, or — a rollback that
    /// failed — said so). The files are renamed off the main actor: the folder can be a slow share.
    private func renameSession(at path: URL, to name: String) async -> URL? {
        guard let oldId = SessionRenamer.sessionId(ofTranscript: path),
              SessionRenamer.newSessionId(oldId: oldId, name: name) != oldId
        else { return path }
        guard isSessionInFlight?(path) != true else {
            sessionRenameAlert(SessionRenamer.RenameError.inProgress.errorDescription ?? "")
            return nil
        }
        // The panel stays up until the files are renamed: closed mid-rename, its dismissal would start the auto-summary
        // on the old path while the files move (the dialog's own Cancel and Save are disabled meanwhile).
        // And a Quit waits for it, as for the auto-summary (`TranscriberApp.isBusy`): cut short, the session would be
        // left split across two names.
        let closeButton = panel?.standardWindowButton(.closeButton)
        closeButton?.isEnabled = false
        PostRecordingWork.begin()
        let result = await Task.detached(priority: .userInitiated) {
            Result { try SessionRenamer.rename(transcript: path, toName: name) }
        }.value
        PostRecordingWork.end()
        closeButton?.isEnabled = true
        switch result {
        case .success(let renamed):
            if renamed != path {
                presentedPath = renamed
                onSessionRenamed?(path, renamed)
            }
            return renamed
        case .failure(let error):
            Logger.files.error("Session rename failed: \(error, privacy: .private)")
            // Only our own messages verbatim: they name no path (the dialog can be on a shared screen).
            sessionRenameAlert((error as? SessionRenamer.RenameError)?.errorDescription
                               ?? "The recording could not be renamed. Nothing was changed.")
            return nil
        }
    }

    private func sessionRenameAlert(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Couldn't rename the recording"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }

    // MARK: - Speaker memory (#68)

    /// Whether this panel holds `SpeakerModelsInUse.renameDialog` (released once, when it goes).
    private var modelsHeld = false

    private func releaseModelsInUse() {
        guard modelsHeld else { return }
        modelsHeld = false
        SpeakerModelsInUse.renameDialog.end()
    }

    /// The opt-in sheet, once ever (spec §2.1): "Remember Voices" turns the setting on (the Save that follows learns this
    /// recording's names from its audio); "Not Now" is never asked again. Not Now is the default button: the Return that
    /// pressed Save never opts in by accident.
    private static func askToRememberVoicesIfNeeded(savedNames: some Sequence<String>) {
        let defaults = UserDefaults.standard
        guard SpeakerMemoryConsent.shouldAsk(mode: ConfigManager.shared.config.speakerMemory, savedNames: savedNames, store: defaults)
        else { return }
        SpeakerMemoryConsent.markAsked(store: defaults)
        let alert = NSAlert()
        alert.messageText = SpeakerMemoryNotice.consentTitle
        alert.informativeText = SpeakerMemoryNotice.consentMessage()
        alert.alertStyle = .informational
        alert.addButton(withTitle: SpeakerMemoryNotice.consentDecline)
        alert.addButton(withTitle: SpeakerMemoryNotice.consentAccept)
        guard alert.runModal() == .alertSecondButtonReturn else {
            Logger.config.info("Speaker memory: the opt-in was declined")
            return
        }
        ConfigManager.shared.update { $0.speakerMemory = .on }
        Logger.config.info("Speaker memory: turned on from the opt-in")
    }

    /// A Save's learning (`SpeakerEnrolment.learn`), detached: the store is an actor over an encrypted file and the
    /// Keychain, and a named row without a pipeline print is read from the archive on the dialog's own diarizer, never
    /// beside a recording (the library index's gate). Off: nothing. A failure is one notification (spec §5).
    private static func learnVoices(_ voices: RenameVoicesSave?, transcript: URL) {
        let config = ConfigManager.shared.config
        guard let voices, config.speakerMemory == .on, !voices.plan.isEmpty else { return }
        let store = VoiceprintStore.atDefaultLocation(for: config)
        // The CLI's rename-gui cannot see the app's recording: no archive read there.
        let gate: any SpeakerBackfillGating = LibraryIndexService.built?.gate ?? LibraryIndexGate(idle: false)
        let embedder = voices.embedder
        // The dialog's diarizer stays in use until the learning ends, and a hand-over (an exit) waits for
        // it. A Quit does not: the names are written, the store change is atomic, and a later Save redoes it.
        SpeakerModelsInUse.renameDialog.begin()
        PostRecordingWork.begin()
        Task.detached(priority: .utility) {
            let outcome = await SpeakerEnrolment.learn(
                transcript: transcript, plan: voices.plan, policy: voices.policy, mode: config.speakerMemory,
                store: store, embedder: embedder, gate: gate)
            await embedder.releaseModels(.voicesLearned)
            await MainActor.run {
                SpeakerModelsInUse.renameDialog.end()
                PostRecordingWork.end()
            }
            switch outcome {
            case .storeFailed, .transcriptUnreadable:
                await Self.notify(title: SpeakerMemoryNotice.learningFailedTitle, body: SpeakerMemoryNotice.learningFailedBody)
            case .saved(_, _, let notRead) where notRead > 0:
                await Self.notify(title: SpeakerMemoryNotice.notReadTitle, body: SpeakerMemoryNotice.notReadBody(notRead))
            case .off, .nothingToLearn, .saved: break
            }
        }
    }

    private nonisolated static func notify(title: String, body: String) async {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.interruptionLevel = .active
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "speaker-memory-save", content: content, trigger: nil))
    }

    // MARK: - NSWindowDelegate

    /// The window's close button: kept names not yet saved are asked about first (#359). Save and
    /// Cancel close the panel with `close()`, which does not come through here.
    nonisolated func windowShouldClose(_ sender: NSWindow) -> Bool {
        MainActor.assumeIsolated { !answeringCandidate && RenameDialog.confirmDiscard(names: unsavedNames) }
    }

    nonisolated func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated {
            Logger.state.debug("Panel closed via window button: RenameSpeakers")
            panel = nil
            dismissed()
        }
    }

    // MARK: - JSON Parsing

    /// Up to 3 samples per speaker; speakers under 5 segments are usually diarization artifacts.
    /// Collection itself lives in `TranscriptRenamer` (TranscriberCore), shared with the CLI.
    /// - Parameter minSegments: speakers with fewer segments are dropped as diarization noise.
    ///   After an explicit **Re-detect** the user has asserted how many people are on the channel,
    ///   so dropping one of them for being quiet contradicts the answer they just gave — and leaves
    ///   them unable to name a speaker they can see in the transcript. Pass 1 there.
    nonisolated static func parseSpeakers(from jsonPath: URL, minSegments: Int = 5) -> [SpeakerEntry] {
        do {
            let collected = try TranscriptRenamer.collectSpeakerSamples(
                from: jsonPath, maxSamplesPerSpeaker: 3, minSegmentsPerSpeaker: minSegments
            )
            return collected.map { SpeakerEntry(id: $0.id, displayName: $0.id, samples: $0.samples) }
        } catch TranscriptRenamer.RenameError.cannotRead {
            Logger.files.error("Rename: cannot read \(jsonPath.lastPathComponent, privacy: .sensitive)")
            return []
        } catch {
            Logger.files.error("Rename: \(jsonPath.lastPathComponent, privacy: .sensitive) is not a readable transcript")
            return []
        }
    }

    /// `parseSpeakers`, from an already-parsed transcript — see `parseSpeakersAndChannelNames`.
    nonisolated static func parseSpeakers(json: [String: Any], minSegments: Int = 5) -> [SpeakerEntry] {
        let collected = TranscriptRenamer.collectSpeakerSamples(
            json: json, maxSamplesPerSpeaker: 3, minSegmentsPerSpeaker: minSegments)
        return collected.map { SpeakerEntry(id: $0.id, displayName: $0.id, samples: $0.samples) }
    }

    /// The `speaker_names` already saved for each channel, keyed "local"/"remote" (#207).
    ///
    /// Read ONCE (here, off-main, alongside `parseSpeakers`) instead of by the dialog re-reading
    /// and re-parsing the transcript on every "Re-detect" press just to decide whether a warning
    /// is needed. A single parse covers both channels since `TranscriptRediarizer.channelNames(in:
    /// source:)` takes already-parsed metadata and does no I/O of its own.
    nonisolated static func loadChannelNames(from jsonPath: URL) -> [String: [String: String]] {
        guard let data = try? Data(contentsOf: jsonPath),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return loadChannelNames(json: json)
    }

    /// `loadChannelNames`, from an already-parsed transcript — see `parseSpeakersAndChannelNames`.
    nonisolated static func loadChannelNames(json: [String: Any]) -> [String: [String: String]] {
        guard let metadata = json["metadata"] as? [String: Any] else { return [:] }
        return [
            "local": TranscriptRediarizer.channelNames(in: metadata, source: "local"),
            "remote": TranscriptRediarizer.channelNames(in: metadata, source: "remote"),
        ]
    }

    /// `parseSpeakers`, `loadChannelNames` and what the echo check recorded (`EchoNotice.Findings`,
    /// #244) behind a SINGLE `Data(contentsOf:)` + JSON parse of the transcript, instead of each
    /// independently re-reading the same file.
    ///
    /// Both `show()` here and `RenameDialog`'s post-re-detect refresh need all of them from the
    /// same transcript at the same moment — a stale-out-of-sync pair between two separate reads
    /// is unlikely but not impossible if something rewrites the file between them. More
    /// concretely, a recording directory can be iCloud-mounted, where `Data(contentsOf:)` blocks
    /// on the network per call — halving the round trips halves that latency.
    ///
    /// The voices a re-detect could not tell apart for sure, offered under their channel's row
    /// (`RedetectCandidates`, #407 follow-up), come from the same read.
    ///
    /// An unreadable/unparseable transcript degrades to `([], [:], .none, [:])`, matching what the two
    /// individual URL-based helpers above would have returned on the same failure.
    nonisolated static func parseSpeakersAndChannelNames(
        from jsonPath: URL, minSegments: Int = 5
    ) -> (speakers: [SpeakerEntry], channelNames: [String: [String: String]], echo: EchoNotice.Findings,
          candidates: [String: [RedetectCandidates.Offer]]) {
        guard let json = readTranscript(jsonPath) else { return ([], [:], .none, [:]) }
        return (parseSpeakers(json: json, minSegments: minSegments), loadChannelNames(json: json),
                EchoNotice.Findings(json: json), RedetectCandidates.offers(json: json))
    }

    /// What the panel opens with: `parseSpeakersAndChannelNames`, and whether the recording's audio is still on disk for
    /// Play and Re-detect (#29), from the same single read. Off the main thread: it looks for every audio file.
    ///
    /// And the span it recorded (`MeetingRoster.recordingWindow`, #408), and what speaker memory needs of it (#68).
    nonisolated static func parseForPanel(from jsonPath: URL) -> (
        speakers: [SpeakerEntry], channelNames: [String: [String: String]], echo: EchoNotice.Findings,
        audio: RecordingAudioAvailability, candidates: [String: [RedetectCandidates.Offer]], rosterWindow: DateInterval?,
        memory: SpeakerRecognizer.Recording
    ) {
        guard let json = readTranscript(jsonPath) else {
            return ([], [:], .none, RecordingAudioAvailability(status: .notListed, redetectable: []), [:], nil, .none)
        }
        return (parseSpeakers(json: json), loadChannelNames(json: json), EchoNotice.Findings(json: json),
                RecordingAudioAvailability.of(json: json), RedetectCandidates.offers(json: json),
                MeetingRoster.recordingWindow(json: json), SpeakerRecognizer.Recording(json: json))
    }

    /// What speaker memory needs of the transcript after a re-detect rewrote it (#68). Off the main thread.
    nonisolated static func readMemoryRecording(_ jsonPath: URL) -> SpeakerRecognizer.Recording {
        readTranscript(jsonPath).map(SpeakerRecognizer.Recording.init(json:)) ?? .none
    }

    private nonisolated static func readTranscript(_ jsonPath: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: jsonPath),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            Logger.files.error("Rename: cannot read \(jsonPath.lastPathComponent, privacy: .sensitive)")
            return nil
        }
        return json
    }

    // MARK: - Generate Format File

    /// `writeFormatFile` reads `output_format` itself and no-ops for json/unknown, so no
    /// pre-read guard is needed here.
    nonisolated static func generateFormatFile(jsonPath: URL) {
        do {
            try TranscriptWriter.writeFormatFile(fromJSON: jsonPath)
        } catch {
            Logger.files.error("Failed to write format file: \(error, privacy: .private)")
        }
    }
}
