import SwiftUI
import AppKit
import SettingsAccess
import TranscriberCore
import UserNotifications
import Sparkle
import os

/// The one Quit (this view's row, and `SetupRequiredPanel` in TranscriberApp.swift), routed through the
/// coordinator whenever there is one (L10 review 58): the setup panel can be up during a Flow A re-attach or a
/// resume. While recording — or while a start is in flight — it asks first; on "Stop and Quit" the recording
/// is stopped (bounded, ≤ 30 s) BEFORE the LaunchAgent is uninstalled and the app terminates, so the 5 s
/// safety-net terminate starts only then (§8.10).
@MainActor
func quitParley() {
    Task {
        guard await RecordingCoordinator.quitGate(TranscriberApp.busyCoordinator,
                                                  confirm: { MenuView.confirmQuitWhileRecording() },
                                                  confirmImport: { MenuView.confirmQuitWhileImporting() }) else { return }
        terminateAfterUninstallingLaunchAgent()
    }
}

/// The end of the one Quit: `launchctl unload`'s subprocess wait (`LaunchAgentManager.runLaunchctl`) has no
/// timeout, so a safety-net Task races the graceful uninstall-then-terminate path and terminates
/// unconditionally after a bound generous past any real unload. `applicationShouldTerminate`
/// (`AppTerminationDelegate`, L10 review 53) answers this Quit at once — it is marked as the user's, whose
/// recording `quitGate` already stopped — so a second `terminate(nil)` never lands on a pending
/// `.terminateLater`, and racing it in is safe.
@MainActor
private func terminateAfterUninstallingLaunchAgent() {
    AppTerminationDelegate.userQuitRequested = true
    // L3 (C2 final): without the single-instance lock another live instance may be launchd's job —
    // possibly recording — and `uninstall()`'s bootout would SIGTERM it. Just quit.
    guard LaunchAgentHealth.shouldUninstallOnQuit(holdsInstanceLock: TranscriberApp.holdsInstanceLock) else {
        Logger.state.info("Quit without the single-instance lock — leaving the LaunchAgent in place")
        NSApplication.shared.terminate(nil)
        return
    }
    // The Quit left a recording held — the capture helper would not stop it (L review 223): the LaunchAgent stays, so the
    // next launch finishes it.
    if TranscriberApp.busyCoordinator?.keepsLaunchAgentOnQuit == true {
        Logger.state.info("Quit with a recording still being stopped — leaving the LaunchAgent in place")
        NSApplication.shared.terminate(nil)
        return
    }
    // Async (#197): `launchctl unload` is a subprocess wait; off main so Quit never blocks on it.
    // (On a launchd-spawned instance, `unload` SIGTERMs this process before these lines finish —
    // expected, see LaunchAgentManager.)
    Task {
        await LaunchAgentManager.uninstall()
        // No MainActor.run needed: this function is @MainActor, so the Task already runs there.
        NSApplication.shared.terminate(nil)
    }
    Task {
        try? await Task.sleep(for: .seconds(5))
        NSApplication.shared.terminate(nil)
    }
}

extension Notification.Name {
    /// Something a crash-protection hand-over (an exit) waits for has ended — post-recording work, a
    /// panel still preparing — so the hand-over's idle watch looks again (L3 fix round 1, L round 5).
    static let parleyActivityEnded = Notification.Name("eu.fmasi.parley.activityEnded")
}

/// Post-recording work a crash-protection hand-over (an exit) must not cut short — today, the
/// auto-summary, which runs detached after the rename dialog (L3 fix round 1).
@MainActor
enum PostRecordingWork {
    private(set) static var inFlight = 0

    static func begin() { inFlight += 1 }

    static func end() {
        inFlight = max(0, inFlight - 1)
        if inFlight == 0 { NotificationCenter.default.post(name: .parleyActivityEnded, object: nil) }
    }
}

struct MenuView: View {
    @Bindable var appState: AppState
    /// Owns the recording lifecycle + crash recovery (moved out of this view, #139 PR-6); owned by
    /// `TranscriberApp` since the #118 hoist, so it has one lifetime for the whole app.
    let coordinator: RecordingCoordinator
    /// The one way anything starts a recording (#118). Owns the remembered mic pick.
    let launcher: RecordingLauncher
    /// Meeting sensing (#118): the banner's Record/Stop answer the standing offer through it.
    let presenter: MeetingPromptPresenter
    let configManager: ConfigManager
    let updater: SPUUpdater
    /// Read for the ongoing notifications-off signal (#150); refreshed on panel open.
    let permissionManager: PermissionManager
    /// Closes the window-style MenuBarExtra panel (macOS 14+ honors dismiss here).
    @Environment(\.dismiss) private var dismissPanel

    init(
        appState: AppState,
        coordinator: RecordingCoordinator,
        launcher: RecordingLauncher,
        presenter: MeetingPromptPresenter,
        configManager: ConfigManager,
        updater: SPUUpdater,
        permissionManager: PermissionManager
    ) {
        self.appState = appState
        self.coordinator = coordinator
        self.launcher = launcher
        self.presenter = presenter
        self.configManager = configManager
        self.updater = updater
        self.permissionManager = permissionManager
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            statusHeader

            if appState.hasMenuAlerts {
                alertBanners
            }

            if let detected = appState.detectedMeeting {
                meetingBanner(detected)
            }

            if let notice = appState.processingNotice {
                processingNoticeRow(notice)
            }

            if permissionManager.notificationWarning.shouldWarn {
                notificationWarningRow
            }

            recordButton

            // The recording's name while it records (#358): seen, and changed, before the files are named at the finish.
            if let name = coordinator.recordingSessionName {
                MenuActionRow(
                    icon: "pencil",
                    title: MeetingOfferText.recordingLabel(name: name),
                    subtitle: coordinator.recordingSessionNameIsPending
                        ? "Recording name · applied when it finishes" : "Recording name"
                ) {
                    dismissPanel()
                    presenter.editRecordingName()
                }
            }

            MenuActionRow(icon: "mic", title: activeMicName, subtitle: "Microphone") {
                dismissPanel()
                openMicPicker()
            }

            // Screenshots and marked moments while it records (#209): the panel closes first, so the shot is of the call.
            if appState.isRecording, let shots = ScreenshotController.shared {
                if shots.featureOn {
                    MenuActionRow(icon: "camera.viewfinder",
                                  title: shots.indicator.menuTitle(shortcut: shots.shortcut.displayString, granted: shots.granted),
                                  subtitle: shots.shortcutUnavailable ? "The shortcut is taken by another app" : nil) {
                        dismissPanel()
                        shots.press(trigger: .menu)
                    }
                    if let refused = shots.indicator.refusalLine {
                        SettingsLink {
                            MenuRowLabel(icon: "exclamationmark.circle", title: refused, subtitle: "Settings → Screenshots")
                        } preAction: {
                            dismissPanel()
                        } postAction: {
                            NSApp.activate(ignoringOtherApps: true)
                        }
                        .buttonStyle(.plain)
                    }
                }
                MenuActionRow(icon: "bookmark", title: "Mark Moment",
                              subtitle: shots.indicator.marks > 0 ? "\(shots.indicator.marks) marked" : nil) {
                    dismissPanel()
                    _ = shots.mark(trigger: .menu)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 2) {
                // The meetings library (#152): opens while recording too — it shows the last index and says it is paused.
                MenuActionRow(icon: LibraryWindowText.menuIcon, title: LibraryWindowText.menuTitle) {
                    dismissPanel()
                    LibraryWindowController.shared.show(
                        root: URL(fileURLWithPath: configManager.config.recordingDirectory, isDirectory: true),
                        appState: appState,
                        recording: coordinator
                    )
                }

                MenuActionRow(icon: "folder", title: "Open Recordings Folder") {
                    dismissPanel()
                    let dir = URL(fileURLWithPath: configManager.config.recordingDirectory)
                    NSWorkspace.shared.open(dir)
                }

                MenuActionRow(
                    icon: "person.2",
                    title: "Rename Speakers…",
                    // Only gated on being idle. It used to also require `lastJsonPath`, which is set
                    // only by a transcription in THIS app session — so after any quit or crash the
                    // item was permanently greyed out and a recording could never be renamed again.
                    // Speaker labels are the thing users most need to correct; there must always be
                    // a way in. Any recording, not only the latest (#29): the picker lists the recent
                    // ones, newest first and selected, and offers Choose File… for the rest.
                    isDisabled: !appState.isIdle
                ) {
                    dismissPanel()
                    RecordingPickerWindowController.shared.show(
                        root: URL(fileURLWithPath: configManager.config.recordingDirectory, isDirectory: true),
                        latest: appState.lastJsonPath.map { URL(fileURLWithPath: $0, isDirectory: false) },
                        appState: appState
                    ) { RenameWindowController.shared.openPastRecording($0) }
                }

                // An existing audio or video file, transcribed as a recording (import). Only from idle; the reason otherwise.
                MenuActionRow(
                    icon: "waveform.badge.plus",
                    title: "Transcribe a File…",
                    subtitle: coordinator.importBlockedReason,
                    isDisabled: coordinator.importBlockedReason != nil
                ) {
                    dismissPanel()
                    ImportFileController.chooseAndImport(coordinator: coordinator)
                }

                SettingsLink {
                    MenuRowLabel(icon: "gearshape", title: "Settings…")
                } preAction: {
                    dismissPanel()
                } postAction: {
                    NSApp.activate(ignoringOtherApps: true)
                }
                .buttonStyle(.plain)

                CheckForUpdatesView(updater: updater)
            }

            Divider()

            VStack(alignment: .leading, spacing: 2) {
                MenuActionRow(icon: "info.circle", title: "About Parley") {
                    dismissPanel()
                    NSApp.activate(ignoringOtherApps: true)
                    NSApp.orderFrontStandardAboutPanel(options: [
                        .version: AppVersion.displayString,
                        .applicationVersion: "",
                        .credits: aboutCredits,
                    ])
                }

                MenuActionRow(icon: "power", title: "Quit Parley") {
                    quitParley()
                }
                .keyboardShortcut("q")
            }
        }
        .padding(12)
        .frame(width: 320)
        // A file dropped on the panel is transcribed as "Transcribe a File…" would: one file, only from idle.
        .dropDestination(for: URL.self) { urls, _ in
            guard urls.count == 1, let url = urls.first, url.isFileURL, coordinator.importBlockedReason == nil else { return false }
            dismissPanel()
            ImportFileController.importFile(url, coordinator: coordinator)
            return true
        }
        // Re-check on every panel open so the warning tracks System Settings changes
        // made mid-session (#150). Notifications only — the full checkAll() would also
        // hit screen-recording/calendar APIs on every open for no benefit here.
        .task { await permissionManager.refreshNotifications() }
        // Likewise rescan mics on every open — in the background, so `activeMicName` stays current
        // without `body` ever touching a device (#192).
        .onAppear {
            AudioDeviceCatalog.shared.refresh()
            // Opening the menu is looking at it: a refused screenshot's dot goes (#209, §3.5).
            ScreenshotController.shared?.indicator.menuOpened()
        }
    }

    // MARK: - Panel sections

    /// App name + live state. The one animated element: a pulsing dot and a
    /// ticking timer while recording; a small spinner while transcribing.
    private var statusHeader: some View {
        HStack(spacing: 10) {
            StatusDot(color: statusColor, pulsing: appState.isRecording)
            VStack(alignment: .leading, spacing: 1) {
                Text("Parley")
                    .font(.headline)
                Text(statusText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if case .recording(let since) = appState.phase {
                TimelineView(.periodic(from: since, by: 1)) { context in
                    Text(recordingTimerString(from: since, to: context.date))
                        .font(.title3.monospacedDigit())
                        .fontDesign(.rounded)
                        .foregroundStyle(.red)
                }
            } else if appState.isTranscribing {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
    }

    private var statusColor: Color {
        if appState.criticalError != nil { return .red }
        switch appState.phase {
        case .idle: return .green
        case .recording: return .red
        case .transcribing: return .orange
        }
    }

    private var statusText: String {
        // Must guard on criticalError for the same reason statusColor does:
        // after a crash the phase falls back to .idle, which would otherwise
        // pair a red dot with "Ready to record". The banner carries the detail.
        if appState.criticalError != nil { return "Error" }
        // A long user Quit says so while it saves the recording (L10 review 60).
        if coordinator.isQuitting { return "Quitting — saving the recording…" }
        switch appState.phase {
        case .idle: return "Ready to record"
        case .recording: return appState.interruptionWarning == nil ? "Recording" : "Recording — interrupted"
        case .transcribing(let progress): return progress
        }
    }

    @ViewBuilder
    private var alertBanners: some View {
        // Sticky alarm rows (§6.3, #220): one per active alarm, never dismissible here — they clear only
        // when the condition does (past events are acknowledged in the alarm window).
        ForEach(appState.alarms.sorted, id: \.kind) { alarm in
            MenuActionRow(icon: alarm.kind.symbolName, title: alarm.kind.headline, subtitle: alarm.message) {
                dismissPanel()
                if alarm.kind.track == .system {
                    // Nothing missing app-side (#220's refusal although granted, "can't confirm"), or a
                    // window that doesn't cover it: the alarm window explains instead (L round 6).
                    Task {
                        if await !PermissionRepairWindowController.shared.verify(trigger: .userRequest) {
                            CaptureAlarmWindowController.shared.present(
                                appState.alarms.sorted, newlyRaised: [], appState: appState, userRequest: true)
                        }
                    }
                } else {
                    CaptureAlarmWindowController.shared.present(
                        appState.alarms.sorted, newlyRaised: [], appState: appState, userRequest: true)
                }
            }
        }
        if let warning = appState.recordingsFolderSyncWarning {
            SyncedFolderBanner(
                warning: warning,
                onChoose: {
                    dismissPanel()
                    RecordingsFolderSyncCheck.chooseAnother(appState: appState, configManager: ConfigManager.shared)
                },
                onKeep: { RecordingsFolderSyncCheck.keep(appState: appState, configManager: ConfigManager.shared) })
        }
        if let critical = appState.criticalError {
            AlertBanner(severity: .critical, message: critical) {
                appState.criticalError = nil
            }
        }
        if let warning = appState.interruptionWarning {
            AlertBanner(severity: .warning, message: warning) {
                appState.interruptionWarning = nil
            }
        }
        if let errorText = appState.truncatedErrorMessage {
            AlertBanner(severity: .warning, message: errorText) {
                Logger.state.debug("User dismissed error")
                appState.errorMessage = nil
            }
        }
    }

    /// Persistent, quiet "notifications are off" signal (#150). Deliberately NOT
    /// dismissible: the disabled state is ongoing, so the row simply stays until
    /// notifications are back on — a dismissed banner would recreate the silent
    /// failure this exists to prevent. Kept calmer than AlertBanner (secondary text,
    /// bell icon) because it is advisory, not an incident.
    private var notificationWarningRow: some View {
        let warning = permissionManager.notificationWarning
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "bell.slash.fill")
                .foregroundStyle(.orange)
                .font(.footnote)
            Text(warning.message ?? "")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            // "Turn On" raises the system prompt: never while Parley records, starts or transcribes (no surprise prompts).
            let busy = PermissionActivity.of(isIdle: appState.isIdle, startInFlight: coordinator.isStartInFlight) != .idle
            Button(warning.actionTitle ?? "") {
                handleNotificationWarningAction(warning)
            }
            .controlSize(.small)
            .disabled(warning == .canRequest && busy)
            .help(warning == .canRequest && busy ? "Available when Parley isn't recording or transcribing." : "")
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.quinary)
        )
    }

    private func handleNotificationWarningAction(_ warning: NotificationWarning) {
        switch warning {
        case .none:
            break
        case .canRequest:
            // Never denied — the system prompt can still be shown directly.
            Task { await grantPermission(PermissionKind.notifications, using: permissionManager, origin: .menuBanner) }
        case .openSettings:
            // Once denied, macOS won't re-prompt: the only path is System Settings.
            dismissPanel()
            PrivacyPane.notifications.open()
        }
    }

    /// Work Parley holds back while the Mac is hot or in Low Power Mode (`ProcessingNotice`): quiet, not dismissible, gone
    /// once the work starts. Nothing is lost while it shows: the work waits its turn.
    private func processingNoticeRow(_ notice: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "thermometer.medium").foregroundStyle(.secondary).font(.footnote)
            Text(notice)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.quinary))
    }

    /// Backup surface for a standing meeting-sensing offer (#118): the island may have been collapsed,
    /// or left unanswered. Same one-click Record/Stop as the island. Quiet style, like
    /// `notificationWarningRow` — the island is the attention-grabbing surface, this is the fallback.
    private func meetingBanner(_ detected: DetectedMeeting) -> some View {
        // Red is reserved for the actionable rows (recordButton's rule); a queued start is an
        // informational wait, so it gets the same quiet treatment as notificationWarningRow.
        let (message, action, icon, tint): (String, String?, String, Color) = {
            switch detected.kind {
            case .start: return ("\(detected.app.displayName) call in progress", "Record", "waveform.badge.mic", .red)
            case .queued: return ("Will start when the previous recording finishes processing", nil, "clock", .secondary)
            case .stop: return ("\(detected.app.displayName) released the microphone", "Stop", "stop.circle", .red)
            }
        }()
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint).font(.footnote)
            Text(message)
                .foregroundStyle(detected.kind == .queued ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let action {
                Button(action) {
                    dismissPanel()
                    switch detected.kind {
                    case .start: presenter.record(detected.app)
                    case .stop: presenter.stop()
                    case .queued: break
                    }
                }
                .controlSize(.small)
                .tint(.red)
                .disabled(coordinator.isStartInFlight)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.quinary))
    }

    /// The primary action. Red is reserved for exactly this (and criticals).
    private var recordButton: some View {
        Button {
            // Starting opens the session-name panel — close this one first so
            // they don't stack. Stopping keeps the panel up: the header flips
            // to "Transcribing…" as live feedback.
            if appState.isIdle || coordinator.isImporting { dismissPanel() }
            Task { await toggleRecording() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: appState.isRecording ? "stop.fill" : "record.circle")
                Text(recordButtonTitle)
                    .fontWeight(.medium)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 2)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .tint(.red)
        // A start in flight (the phase is still `.idle` while the helper starts) must not offer a second Start.
        // An import is no obstacle: a start stops it (the coordinator says so).
        .disabled((appState.isTranscribing && !coordinator.isImporting) || coordinator.isStartInFlight)
    }

    private var recordButtonTitle: String {
        switch appState.phase {
        case .idle: return "Start Recording"
        case .recording: return "Stop Recording"
        case .transcribing: return coordinator.isImporting ? "Start Recording" : "Transcribing…"
        }
    }

    /// Author + attribution shown in the standard macOS About panel.
    private var aboutCredits: NSAttributedString {
        let center = NSMutableParagraphStyle()
        center.alignment = .center

        func text(_ string: String, size: CGFloat, color: NSColor, bold: Bool = false) -> NSAttributedString {
            NSAttributedString(string: string, attributes: [
                .font: bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size),
                .foregroundColor: color,
                .paragraphStyle: center,
            ])
        }
        func link(_ label: String, _ url: String) -> NSAttributedString {
            NSAttributedString(string: label, attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .link: URL(string: url)!,
                .paragraphStyle: center,
            ])
        }

        let credits = NSMutableAttributedString()
        credits.append(text("Built by Frédéric Masi\n", size: 12, color: .labelColor, bold: true))
        credits.append(text("Private, on-device meeting transcription.\n\n", size: 11, color: .secondaryLabelColor))
        credits.append(link("LinkedIn", "https://www.linkedin.com/in/fmasi/"))
        credits.append(text("    ·    ", size: 11, color: .secondaryLabelColor))
        credits.append(link("GitHub", "https://github.com/fmasi/parley"))
        credits.append(text("\n\n© 2026 Frédéric Masi · AGPL-3.0", size: 10, color: .tertiaryLabelColor))
        return credits
    }

    /// Quit while recording: stop it first, or stay.
    /// Quit while a file is being transcribed: stop it (the file itself is untouched), or stay.
    static func confirmQuitWhileImporting() -> Bool {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Stop transcribing the file and quit?"
        alert.informativeText = "The file itself is untouched; transcribe it again after Parley restarts."
        alert.addButton(withTitle: "Stop and Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    static func confirmQuitWhileRecording() -> Bool {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Stop the recording and quit?"
        alert.informativeText = "Parley stops the recording and keeps what was captured before it quits."
        alert.addButton(withTitle: "Stop and Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func toggleRecording() async {
        if appState.isRecording {
            await coordinator.stopRecording()
        } else if appState.isIdle || coordinator.isImporting {
            await launcher.promptAndStart()
        }
    }

    // startRecording / stopRecording / handleXPCCrash / finalizeAbandonedSession moved to
    // TranscriberCore/RecordingCoordinator.swift (#139 PR-6) so the recording lifecycle and
    // crash-recovery state machines are unit-testable outside this SwiftUI view.

    private var activeMicName: String {
        // Prefer the helper-reported device (post auto-switch) over the user's configured preference.
        // `helperMicKnown` is false until the helper reports back; when true, `helperMicId` wins
        // (nil = system default, non-nil = specific device). The coordinator owns both flags now.
        let id: String? = coordinator.helperMicKnown ? coordinator.helperMicId : launcher.selectedMicId
        // The cached list: this runs in `body`, and a device scan here froze the app (#192).
        return AudioDeviceCatalog.shared.devices
            .first(where: { $0.id == id })?.name
            ?? "System Default"
    }

    private func openMicPicker() {
        // Mid-recording the switch is applied to the live capture; when idle it only updates the
        // remembered selection. The coordinator decides which AT THE CLICK — a recording can end while
        // the dialog is open — and a no-op when idle.
        MicSwitchWindowController.shared.show(
            currentDeviceId: launcher.selectedMicId,
            buttonLabel: "Switch"
        ) { newDeviceId in
            try await coordinator.switchMicrophone(to: newDeviceId)
            await MainActor.run {
                launcher.selectedMicId = newDeviceId
            }
        }
    }

    /// Run the auto-summary off the main actor and, if it fails, surface the reason as a
    /// notification instead of failing silently (#134). Static + self-free so it is safe to
    /// fire from a rename-dialog completion without capturing the view.
    static func autoSummarize(jsonPath: URL, config: Config) {
        PostRecordingWork.begin()
        // A session rename waits for it (#357): renamed under it, the summary would land under the old name.
        TranscriptsInUse.shared.begin(jsonPath)
        Task.detached(priority: .utility) {
            defer { TranscriptsInUse.shared.end(jsonPath) }
            if case .failed(let message) = await MeetingSummarizer.summarizeIfConfigured(
                transcriptPath: jsonPath, config: config) {
                postNotification(title: "Summary Failed", body: message)
            }
            await MainActor.run {
                // Written or failed, the summary and the disclosure stamp are on disk now: the library reads the day (#152).
                LibraryIndexService.built?.fileChanged(jsonPath)
                PostRecordingWork.end()
            }
        }
    }

    /// Post a user notification (time-sensitive by default; criticals pass their own sound and
    /// interruption level). `nonisolated` + self-free so it is safe to call from a detached
    /// (`@Sendable`) task off the main actor — e.g. reporting a failed background auto-summary
    /// (#134). `UNUserNotificationCenter` is thread-safe, so no main-actor hop is needed.
    /// `identifier`: pass a stable one to REPLACE the previous notification of that kind rather than stack.
    nonisolated static func postNotification(
        title: String,
        body: String,
        sound: UNNotificationSound = .default,
        interruptionLevel: UNNotificationInterruptionLevel = .timeSensitive,
        identifier: String? = nil
    ) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        Logger.state.debug("Sending notification: \(title, privacy: .public)")
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = sound
        content.interruptionLevel = interruptionLevel
        let request = UNNotificationRequest(
            identifier: identifier ?? UUID().uuidString, content: content, trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                Logger.state.error("Notification failed: \(error, privacy: .private)")
            }
        }
    }

    static func sendCriticalNotification(title: String, body: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        Logger.state.error("CRITICAL: \(title, privacy: .public) — \(body, privacy: .private)")

        // Floating panel — impossible to miss, no entitlement needed
        CriticalAlertController.shared.show(title: title, message: body) {
            // onDismiss syncs with menu bar icon acknowledgment
        }

        // Also send notification for the record (may land in Notification Center) — same body as
        // postNotification, just with the critical sound + interruption level.
        postNotification(title: title, body: body, sound: .defaultCritical, interruptionLevel: .critical)
    }
}
