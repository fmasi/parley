import Foundation
import Observation
import TranscriberCore
import os

/// The two ways a recording starts, reachable from anywhere in the app (menu, island, banner) — hoisted
/// out of `MenuView` (#118). Owns the remembered mic pick; the coordinator owns the lifecycle.
@MainActor
@Observable
final class RecordingLauncher {
    /// The user's pick for this session, if they have made one. Two levels on purpose: `.none` = no
    /// in-session pick, `.some(nil)` = they picked the system default.
    private var userPick: String??
    /// The mic the next recording uses (nil = system default). Observable: the menu's mic label reads
    /// it. An in-session pick wins; with none, the answer is whatever Settings last saved — without
    /// that fallback this would be seeded once per process, and a mic changed in Settings → Save would
    /// not reach the menu until the app relaunched (the regression the #118 hoist introduced, since
    /// `MenuView.init` used to re-seed on every panel re-creation).
    var selectedMicId: String? {
        get {
            if case .some(let picked) = userPick { return picked }
            return configManager.config.lastMicrophoneDeviceId
        }
        set { userPick = .some(newValue) }
    }
    private let coordinator: RecordingCoordinator
    private let configManager: ConfigManager
    private let calendarService: CalendarService

    init(coordinator: RecordingCoordinator, configManager: ConfigManager, calendarService: CalendarService) {
        self.coordinator = coordinator
        self.configManager = configManager
        self.calendarService = calendarService
    }

    /// The naming panel flow. The panel opens at once and its name field fills in when the calendar
    /// lookup resolves (#197).
    ///
    /// `suggestedName` is a title the caller already holds — meeting sensing warms the lookup when the
    /// offer appears, so "Name it first…" reuses that answer instead of querying EventKit again.
    func promptAndStart(suggestedName: String? = nil) async {
        // No surprise prompts: a capture permission never asked for would be prompted by the capture itself, at
        // the start. The repair window asks first, and the naming panel opens once it is granted.
        if await PermissionRepairWindowController.shared.holdStartIfItWouldPrompt(start: { [weak self] in
            await self?.promptAndStart(suggestedName: suggestedName)
        }) { return }
        let lookaheadMinutes = configManager.config.calendarLookaheadMinutes
        let calendarService = calendarService
        SessionNameWindowController.shared.show(
            lastMicrophoneDeviceId: selectedMicId,
            calendarLookup: {
                if let suggestedName { return suggestedName }
                return await calendarService.currentEventTitle(lookaheadMinutes: lookaheadMinutes)
            }
        ) { [weak self] sessionName, micDeviceId in
            guard let self else { return }
            self.selectedMicId = micDeviceId
            // Captured locally so the task doesn't retain the launcher for the length of a start.
            let coordinator = self.coordinator
            // In flight from THIS turn, before the Task: a crash-protection hand-over must never see the
            // gap between the dialog closing and the start (L round 7). `startRecording` takes it over.
            coordinator.announceStart()
            Task {
                await coordinator.startRecording(sessionName: sessionName, microphoneDeviceId: micDeviceId)
                // After the recording is up (never gating it): a missing permission is fixed at the start
                // of the meeting, not after it (#220).
                await PermissionRepairWindowController.shared.verify(trigger: .recordStart)
            }
        }
    }

    /// One click from "call started" to "recording": no panel. Name = the calendar title when the
    /// presenter already found one, else "<App> call" — shown on the island and in the menu, and editable while it
    /// records (#358); mic = last used (the helper falls back to the
    /// default device if it is gone — `MicCaptureSession.buildAndStart`). Returns whether the coordinator started (false = not idle / start in flight).
    func quickStart(app: MeetingApp, calendarTitle: String?) async -> Bool {
        let name = calendarTitle ?? "\(app.displayName) call"
        // As in `promptAndStart`: never a system prompt at the start. Held, the recording starts once granted.
        if await PermissionRepairWindowController.shared.holdStartIfItWouldPrompt(start: { [weak self] in
            _ = await self?.quickStart(app: app, calendarTitle: calendarTitle)
        }) {
            Logger.state.info("Quick start held until a permission is granted")
            return false
        }
        // Logged after the outcome so a refusal can never leave a "Quick start" line with no counter-entry.
        // The app name is `.private`, like every other bundle ID this feature logs: "which meeting app
        // this user is on" is exactly what an airgapped product must not write into the unified log in
        // the clear (gotcha #56). `started` stays public — it is what triage needs.
        let started = await coordinator.startRecording(sessionName: name, microphoneDeviceId: selectedMicId)
        // After the recording is up (never gating it), as on the naming-panel path: a missing permission is
        // fixed at the start of the meeting, not after it (#220). Matters most here — sensing is active
        // even while a permission is still missing.
        if started { await PermissionRepairWindowController.shared.verify(trigger: .recordStart) }
        Logger.state.info("""
            Quick start from meeting sensing — \(app.displayName, privacy: .private), \
            started: \(started, privacy: .public)
            """)
        return started
    }
}
