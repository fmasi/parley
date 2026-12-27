import AppKit
import Foundation
import Observation
import TranscriberCore
import os

/// Re-runs `read` whenever an `@Observable` property it touched changes, then hands the value to
/// `apply` **outside** the tracking scope. Two reasons for the split: `onChange` fires before the new
/// value lands, so the re-read is deferred one main-actor hop and sees it; and the effects must not be
/// tracked — `MeetingIslandController.show` reads the island's model, so running effects inside the
/// tracking block would register a dependency on the island and make every subtitle update re-enter
/// the loop. A presenter that has been released reads nothing observable, so the loop stops re-arming
/// on its own.
@MainActor
private func keepObserving<T>(
    _ read: @escaping @MainActor () -> T,
    apply: @escaping @MainActor (T) -> Void
) {
    let value = withObservationTracking { read() } onChange: {
        Task { @MainActor in keepObserving(read, apply: apply) }
    }
    apply(value)
}

/// Turns engine actions into UI (island, menu-bar icon, banner) and routes the user's answers back
/// (#118). Owns the engine state, the sensor and the island; runs the two observation loops
/// (`AppState.phase`, `Config.meetingSensing`, `Config.meetingSensingIgnoredApps`). Never starts or stops a recording on its own — every
/// `quickStart`/`stopRecording` below is the direct result of a click.
@MainActor
final class MeetingPromptPresenter {
    private let appState: AppState
    private let configManager: ConfigManager
    private let coordinator: RecordingCoordinator
    private let launcher: RecordingLauncher
    private let calendarService: CalendarService
    private let island = MeetingIslandController()
    /// Implicitly unwrapped, not a `let`, and it has to be: the sensor is built from a closure that
    /// captures `self` (weakly, but capture is capture), and Swift will not let an initializer hand
    /// `self` to a closure while a stored property is still uninitialized — "variable 'self.sensor'
    /// used before being initialized". Tried during the PR #199 review; the only ways out restructure
    /// `MeetingSensor` to take its callback after construction, which buys less than it costs. Assigned
    /// in `init` and never reassigned, so the runtime guarantee is the same.
    private var sensor: MeetingSensor!
    private var state = MeetingSenseState()
    private var mode: MeetingSenseMode = .off
    /// The meeting apps holding the mic now, for the screenshot target's second rule (#209); nil while sensing is off.
    var micHolders: Set<String>? { mode == .off ? nil : state.lastSnapshot }
    private var isActive = false
    /// The user chose Record while transcribing; fires when the phase becomes idle, only if the app is
    /// still capturing then.
    private var queuedStart: MeetingApp?
    private var calendarTitle: String?
    /// What the island shows and which content may replace or bring back which (#358): decided by
    /// `MeetingIslandReducer` (Core, tested); this presenter builds the offers and carries out its effects.
    private var islandState = MeetingIslandState()

    init(appState: AppState, configManager: ConfigManager, coordinator: RecordingCoordinator,
         launcher: RecordingLauncher, calendarService: CalendarService) {
        self.appState = appState
        self.configManager = configManager
        self.coordinator = coordinator
        self.launcher = launcher
        self.calendarService = calendarService
        // `onSnapshot` arrives on the sensor's private queue — hop to the main actor, which is the only
        // place the engine state is ever touched.
        sensor = MeetingSensor { [weak self] snapshot in
            Task { @MainActor in self?.feed(.snapshot(snapshot)) }
        }
    }

    /// Call once, after launch-time crash recovery AND the launch gate have both completed — so a
    /// relaunch mid-recording never shows the engine an `.idle` phase with a call in progress.
    func activate() {
        guard !isActive else { return }
        isActive = true
        // Mode first, deliberately: each loop's `apply` runs synchronously here, so registering the
        // mode loop second would feed the engine its first `.phaseChanged` while `mode` is still the
        // initial `.off`. That happens to be harmless today (the engine stores the phase whatever the
        // mode), but this order depends on no such detail. The sensor cannot get ahead either: its
        // snapshots reach the engine through a main-actor hop, which cannot run until `activate()`
        // returns.
        keepObserving({ [weak self] in self?.configManager.config.meetingSensing }) { [weak self] mode in
            guard let self, let mode else { return }
            self.modeChanged(mode)
        }
        // The ignored list is read here only to be tracked: `feed` reads it again at the moment it runs, so a change takes
        // effect on whatever the engine is showing right now (an offer for an app just ignored goes, an app just removed
        // while it holds the mic is offered). Registered after the mode loop for the same reason that one comes first.
        keepObserving({ [weak self] in self?.configManager.config.meetingSensingIgnoredApps }) { [weak self] ids in
            guard let self, ids != nil else { return }
            self.feed(.ignoredChanged)
        }
        keepObserving({ [weak self] in self?.appState.phase }) { [weak self] phase in
            guard let self, let phase else { return }
            self.feed(.phaseChanged(Self.sensePhase(of: phase)))
            self.fireQueuedStartIfIdle()
            if !self.appState.isRecording { self.recordingEnded() }
        }
    }

    // MARK: - User answers (island menu / banner buttons)

    func record(_ app: MeetingApp) {
        // An import holds the phase but never a meeting: the start stops it (the coordinator says so).
        if appState.isTranscribing && !coordinator.isImporting {
            islandEvent(.offerAnswered)
            queuedStart = app
            appState.detectedMeeting = DetectedMeeting(app: app, kind: .queued)
            return
        }
        // Decide before tearing the island down: a start the coordinator would refuse must leave the
        // offer standing rather than hide the island and leave a banner button that does nothing.
        // Main's own Record control is disabled while a start is in flight (a relaunch probe or a pending
        // retry settling the helper counts); the island and the banner follow the same rule.
        guard appState.isIdle || coordinator.isImporting, !coordinator.isStartInFlight else {
            Logger.state.info("Record chosen while neither idle nor transcribing, or a start is in flight — ignoring")
            return
        }
        islandEvent(.offerAnswered)
        let title = calendarTitle
        // In flight from THIS turn: a crash-protection hand-over must never see the gap before the Task runs
        // (L round 7). `startRecording` takes it over.
        coordinator.announceStart()
        Task { [weak self, launcher] in
            let started = await launcher.quickStart(app: app, calendarTitle: title)
            // The only refusal left is the narrow window where a start is in flight with the phase
            // still idle; the phase flip that immediately follows withdraws this offer anyway.
            if !started { Logger.state.warning("Quick start refused (not idle / start in flight)") }
            if started { self?.startedFromIsland(calendarTitle: title) }
        }
    }

    func nameFirst() {
        islandEvent(.offerAnswered)   // the banner stays until the recording starts
        // The warmed title, read here exactly as the Record path reads it above: the naming dialog has
        // to be seeded with the title the island was showing, not with whatever a second lookup
        // returns. nil (the warm call found nothing, or has not landed yet) falls through to the
        // launcher's own bounded lookup — the behaviour this path had before.
        let title = calendarTitle
        Task { [launcher] in await launcher.promptAndStart(suggestedName: title) }
    }

    func notNow() { feed(.notNow) }

    /// "Never ask for <App>": the app joins the ignored list, which withdraws this offer and every later one for it. Undone
    /// from Settings. The engine is told now rather than through the observation loop's next hop, so the island is gone
    /// before the click returns; the loop's own call after it changes nothing.
    func neverAsk(_ app: MeetingApp) {
        configManager.update { $0.meetingSensingIgnoredApps = MeetingIgnoredApps.adding(app.id, to: $0.meetingSensingIgnoredApps) }
        feed(.ignoredChanged)
        Logger.state.info("Meeting sensing: never ask for an app (\(self.configManager.config.meetingSensingIgnoredApps.count, privacy: .public) ignored)")
    }

    func openSettings() {
        NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        NSApp.activate()
    }

    func stop() {
        // Guard BEFORE hiding, so a rejected stop leaves the offer on screen instead of dismissing it.
        // The mirror of the coordinator's start guard. `isStartInFlight` is public, but a start
        // in flight has not reached `.recording` yet (the phase flips only once the helper is up), so
        // requiring `.recording` here is that same guard seen from outside: this stop can never race a
        // start, and a click on a stale offer after the recording ended does nothing.
        guard appState.isRecording else {
            Logger.state.info("Stop offer answered while not recording — ignoring")
            return
        }
        islandEvent(.offerAnswered)
        Task { [coordinator] in await coordinator.stopRecording() }
    }

    func keepRecording() { feed(.keepRecording) }

    // MARK: - Engine plumbing

    private func feed(_ input: MeetingSenseInput) {
        let result = MeetingSenseEngine.step(
            state, input: input, mode: mode, ignored: Set(configManager.config.meetingSensingIgnoredApps), now: Date())
        state = result.state
        result.actions.forEach(apply)
    }

    private func modeChanged(_ newMode: MeetingSenseMode) {
        guard newMode != mode else { return }
        mode = newMode
        if newMode == .prompt {
            sensor.start()
        } else {
            // Teardown is the presenter's job here, never an engine action: with the mode off while
            // recording the engine emits no `.watch` at all, so the per-process listeners must be
            // cleared from this side — and cleared as the sensor's standing instruction, so a later
            // restart cannot re-arm them from stale bundle IDs.
            sensor.setWatched(bundleIDs: [])
            sensor.stop()
            // The recording island belongs to sensing too: off means no island at all (#358).
            islandEvent(.sensingTurnedOff)
            // An empty snapshot, so the engine forgets what was capturing and (via its `mode == .off`
            // tail) withdraws whatever is on screen.
            feed(.snapshot(CaptureSnapshot(capturingBundleIDs: [])))
        }
        Logger.state.info("Meeting sensing mode: \(newMode.rawValue, privacy: .public)")
    }

    private func apply(_ action: MeetingSenseAction) {
        switch action {
        case .offerStart(let app, let expand):
            showStartOffer(app, expand: expand)
        case .withdrawStart:
            islandEvent(.startOfferWithdrawn)
            appState.detectedMeeting = nil
            queuedStart = nil
            calendarTitle = nil
        case .offerStop(let app):
            presentStopOffer(app)
        case .withdrawStop:
            appState.detectedMeeting = nil
            // Nothing comes back after it: the recording island it may have replaced is gone for good (#358).
            islandEvent(.stopOfferWithdrawn)
        case .watch(let bundleIDs):
            sensor.setWatched(bundleIDs: bundleIDs)
        case .scheduleScan(let after):
            sensor.scheduleScan(after: after)
        }
    }

    private func showStartOffer(_ app: MeetingApp, expand: Bool) {
        // Claimed once, ever; the rule and its store live in Core so "exactly once" has a test.
        let firstEver = MeetingDisclosure.consumeFirstShowing(store: UserDefaults.standard)
        island.show(MeetingIslandOffer(
            title: MeetingOfferText.startTitle,
            subtitle: MeetingOfferText.startSubtitle(app: app, firstEver: firstEver),
            primaryTitle: "Record",
            primary: { [weak self] in self?.record(app) },
            menu: [
                ("Name it first…", { [weak self] in self?.nameFirst() }),
                ("Not now", { [weak self] in self?.notNow() }),
                (MeetingOfferText.neverAskTitle(app: app), { [weak self] in self?.neverAsk(app) }),
                ("Turn off meeting detection…", { [weak self] in self?.openSettings() }),
            ],
            compactLabel: app.displayName
        ), expanded: expand)
        islandEvent(.startOfferShown)
        appState.detectedMeeting = DetectedMeeting(app: app, kind: .start)
        warmCalendar(for: app, decorateSubtitle: !firstEver)
    }

    /// Look the calendar title up as soon as the offer appears, not when Record is clicked: the click
    /// must start a recording immediately, and the name is baked into the filenames at start. Off main
    /// and unbounded: nothing waits on it, and a late answer is dropped if the offer is gone. The title only decorates the subtitle when it is not carrying the disclosure.
    private func warmCalendar(for app: MeetingApp, decorateSubtitle: Bool) {
        calendarTitle = nil   // never name this meeting after the last one
        Task { [weak self] in
            guard let self else { return }
            let title = await self.calendarService.currentEventTitle(
                lookaheadMinutes: self.configManager.config.calendarLookaheadMinutes, purpose: .islandOffer
            )
            // The offer may have been answered or withdrawn while the query ran. A Record clicked before this landed
            // named the recording "<App> call": its own lookup after the start covers it (#358).
            guard let title, !title.isEmpty, self.state.pendingStart == app else { return }
            self.calendarTitle = title
            if decorateSubtitle, self.islandState.showing == .startOffer {
                self.island.update(subtitle: MeetingOfferText.startSubtitle(calendarTitle: title, app: app))
            }
        }
    }

    /// The stop offer's subtitle names the recording, and that name lives in the sentinel on disk — so
    /// it is read *before* the island is built, off the main actor, the same shape as `warmCalendar`
    /// and for the same reason (PR #199 review). The file is tiny and the read is normally sub-millisecond,
    /// but "normally" on a disk busy with transcription is not a promise, and this lands at exactly the
    /// moment the stop island appears. Nothing is waiting on it: the offer arrives 30 s after the call
    /// ended, so one hop costs nothing.
    private func presentStopOffer(_ app: MeetingApp) {
        Task { [weak self] in
            let name = await Task.detached(priority: .userInitiated) {
                RecordingSentinel.read()?.sessionName
            }.value
            // The offer may have been withdrawn while the read ran — the call came back, or the
            // recording ended. `stopOffered` is the engine's own record of an offer still standing.
            guard let self, self.state.stopOffered else { return }
            self.showStopOffer(app, sessionName: name)
        }
    }

    private func showStopOffer(_ app: MeetingApp, sessionName: String?) {
        // The name the recording will carry — one chosen while it records included (#358) — else the recovery file's.
        let session = coordinator.recordingSessionName.map { MeetingOfferText.recordingLabel(name: $0) }
            ?? sessionName ?? "this recording"
        island.show(MeetingIslandOffer(
            title: MeetingOfferText.stopTitle,
            subtitle: MeetingOfferText.stopSubtitle(app: app, sessionName: session),
            primaryTitle: "Stop",
            primary: { [weak self] in self?.stop() },
            menu: [("Keep recording", { [weak self] in self?.keepRecording() })],
            compactLabel: app.displayName
        ), expanded: true)
        islandEvent(.stopOfferShown)
        appState.detectedMeeting = DetectedMeeting(app: app, kind: .stop)
    }

    /// The other half of the queued start (`record` while transcribing). Runs on every phase change;
    /// the rule itself is `MeetingQueuedStart`, so "never start a recording for a call that already
    /// ended" is pinned by tests rather than by this wiring.
    private func fireQueuedStartIfIdle() {
        guard !coordinator.isStartInFlight else { return }   // a later phase flip looks again
        switch MeetingQueuedStart.decide(
            queued: queuedStart, isIdle: appState.isIdle, capturing: Set(state.capturing.keys)
        ) {
        case .wait:
            return
        case .drop:
            queuedStart = nil
            appState.detectedMeeting = nil
            Logger.state.info("Queued start dropped — the call ended before the previous recording finished")
        case .start(let app):
            queuedStart = nil
            let title = calendarTitle
            coordinator.announceStart()
            Task { [weak self, launcher, appState] in
                let started = await launcher.quickStart(app: app, calendarTitle: title)
                guard !started else {
                    self?.startedFromIsland(calendarTitle: title)
                    return
                }
                Logger.state.warning("Queued start refused (not idle / start in flight)")
                // Nothing else would clear it: no phase flip follows a refusal, so the engine emits no
                // withdrawal and the `.queued` banner would sit there with a dead button until the call
                // app released the mic.
                appState.detectedMeeting = nil
            }
        }
    }

    // MARK: - The recording's name (#358)

    /// Change the name of the recording in progress: the menu's name row and the island's "Rename…". A small panel, never
    /// a field on the island (`RecordingNameWindowController` says why). The files take the name when it finishes.
    func editRecordingName() {
        guard let current = coordinator.recordingSessionName else { return }
        RecordingNameWindowController.shared.show(currentName: current) { [weak self] name in
            guard let self, self.coordinator.renameRecordingInProgress(to: name) else { return }
            self.islandEvent(.renamedByUser)
        }
    }

    /// A one-click start is up: the island turns into the recording's name, so a wrong one can be fixed during the call.
    /// Named "<App> call" (no calendar title had landed): one more lookup, now — the offer's may have lost the race with
    /// the click, or found nothing because the offer appeared before the meeting's lookahead window opened.
    private func startedFromIsland(calendarTitle: String?) {
        guard let key = coordinator.recordingSessionKey else { return }
        islandEvent(.recordingStarted(sessionKey: key, fromCalendar: calendarTitle != nil))
        guard calendarTitle == nil else { return }
        Task { [weak self] in
            guard let self else { return }
            let title = await self.calendarService.currentEventTitle(
                lookaheadMinutes: self.configManager.config.calendarLookaheadMinutes, purpose: .afterQuickStart
            )
            guard let title, self.coordinator.adoptLateCalendarTitle(title, forSession: key) else { return }
            self.islandEvent(.calendarTitleAdopted(sessionKey: key))
        }
    }

    /// Feed the island's reducer and carry out what it decides.
    private func islandEvent(_ event: MeetingIslandEvent) {
        let result = MeetingIslandReducer.reduce(islandState, event, recordingSessionKey: coordinator.recordingSessionKey,
                                                 sensingOn: mode == .prompt)
        islandState = result.state
        for effect in result.effects {
            switch effect {
            case .hide: island.hide()
            case .showRecording: showRecordingIsland()
            case .updateRecordingSubtitle: if let line = recordingIslandSubtitle() { island.update(subtitle: line) }
            }
        }
    }

    /// The recording island, for its ~20 s after a one-click start: the island view's own collapse delay
    /// (`MeetingIslandCollapse`, held while the pointer rests on it) then withdraws it for good — the menu's name row
    /// carries the name for the rest of the call (owner decision).
    private func showRecordingIsland() {
        guard let subtitle = recordingIslandSubtitle(), let name = coordinator.recordingSessionName else { return }
        island.show(MeetingIslandOffer(
            title: MeetingOfferText.recordingTitle,
            subtitle: subtitle,
            primaryTitle: "Rename…",
            primary: { [weak self] in self?.editRecordingName() },
            menu: [("Hide", { [weak self] in self?.islandEvent(.hideChosen) })],
            compactLabel: MeetingOfferText.recordingLabel(name: name),
            primaryIsProminent: false,
            onCollapse: { [weak self] in self?.islandEvent(.recordingIslandExpired) }
        ), expanded: true)
    }

    private func recordingIslandSubtitle() -> String? {
        guard let recording = islandState.recording, let name = coordinator.recordingSessionName else { return nil }
        return MeetingOfferText.recordingSubtitle(
            name: name, fromCalendar: recording.fromCalendar, pending: coordinator.recordingSessionNameIsPending)
    }

    /// The recording is over (stopped, or failed): its island and its name panel go — the rename dialog that follows
    /// is where the name is changed now.
    private func recordingEnded() {
        RecordingNameWindowController.shared.close()   // opened from the menu too
        islandEvent(.recordingEnded)
    }

    private static func sensePhase(of phase: AppState.Phase) -> MeetingSensePhase {
        switch phase {
        case .idle: return .idle
        case .recording: return .recording
        case .transcribing: return .transcribing
        }
    }
}
