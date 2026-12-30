import SwiftUI
import AppKit
import ServiceManagement
import TranscriberCore
import os

private enum DownloadState: Equatable {
    case idle
    case downloading(Double)
    case done
    case failed(String)
}

/// Settings, tabbed like a first-party app: General / Audio / Transcription /
/// Summary / Permissions. Apply semantics are unchanged — edits are local
/// @State until Save writes the config (instant-apply is a separate, careful
/// pass; see docs/design/ui-audit-0.8.x.md).
struct SettingsView: View {
    let configManager: ConfigManager
    @Bindable var permissionManager: PermissionManager
    /// Read for `isIdle` only: no download (a re-download, #349, or a first one, #351) runs during a recording or its
    /// transcription.
    let appState: AppState
    @State private var config: Config
    /// The config `config` was last brought up to date with: what tells the user's edits from a stale copy (`SettingsDraft`).
    @State private var openedConfig: Config
    /// What `RecordingsFolderSync` found for the folder as chosen now (saved or not): nil when not synced.
    @State private var syncFinding: RecordingsFolderSync.Finding?
    @State private var saveStatus: String?
    @State private var isPreflighting = false
    @State private var statusClearTask: Task<Void, Never>?
    @State private var downloadState: DownloadState = .idle
    @State private var downloadTask: Task<Void, Never>?
    /// nil while the recursive archive scan (#197) is still running — shown as "Calculating…".
    @State private var archiveUsageBytes: Int?
    @State private var updateCheckInFlight = false
    @State private var lastUpdateStatus: String?
    /// The last check found something a re-download would fix (#349).
    @State private var updateOffersRedownload = false
    /// Re-download chosen; it runs on Save, like the first download (models download only on Save or in Setup).
    @State private var redownloadRequested = false
    private let manifestHealth = ManifestHealthStore.shared
    @State private var summaryEnabled: Bool = false
    @State private var summaryProvider: SummaryProviderType = .openai
    @State private var summaryEndpoint: String = ""
    /// A Save while busy left the Local Network check for the next launch (`LocalNetworkProbe`).
    @State private var localNetworkProbeDeferred = false
    @State private var summaryApiKey: String = ""
    // #48: true once the async Keychain load in the body-level `.task` has actually returned.
    // `summaryApiKey` starts `""` and is only meaningfully "empty" once this is true — before
    // that, `""` just means "haven't checked the Keychain yet". Gates every
    // `SummaryAPIKeyStore.save()` call in `save()` so a Save pressed before the load resolves
    // (slow first-unlock, iCloud Keychain sync, or an ad-hoc-signing Keychain access failure)
    // can't be mistaken for "user cleared the key" and delete a real stored key.
    @State private var apiKeyLoaded = false
    // #48: true if the load itself threw rather than cleanly returning "nothing stored". A
    // transient read failure would otherwise look exactly like "user cleared the field" once
    // `apiKeyLoaded` flips true with `summaryApiKey` still "" — this keeps Save from treating an
    // unreadable Keychain as permission to delete whatever's actually stored there.
    @State private var apiKeyLoadFailed = false
    @State private var summaryModel: String = "gpt-4o-mini"
    @State private var summaryContextLength: String = ""
    @State private var summaryContextOverheadPercent: String = ""
    @State private var summaryMaxOutputTokens: String = ""
    @State private var settingsMicId: String?
    /// Turning agent access on asks first (#152): what an agent reads goes to its model.
    @State private var confirmingAgentAccess = false
    /// The access log's last read, for the Agents tab (#152); read off the main thread when the tab appears.
    @State private var lastAgentRead: AgentAccessStamp.LoggedRead?
    /// Meetings the log says an agent read whose transcript does not say so yet (`AgentAccessStamp.owed`).
    @State private var agentReadsOwed = 0

    init(configManager: ConfigManager, permissionManager: PermissionManager, appState: AppState) {
        self.configManager = configManager
        self.permissionManager = permissionManager
        self.appState = appState
        self._config = State(initialValue: configManager.config)
        self._openedConfig = State(initialValue: configManager.config)
        let s = configManager.config.summary
        self._summaryEnabled = State(initialValue: s?.enabled ?? false)
        self._summaryProvider = State(initialValue: s?.provider ?? .openai)
        self._summaryEndpoint = State(initialValue: s?.endpoint ?? "")
        // #48: the key lives in the Keychain, not on `SummaryConfig` — load it separately, and
        // not synchronously here: `SecItemCopyMatching` can block (iCloud Keychain sync,
        // first-unlock state, lock contention), and this initializer runs on whatever thread
        // SwiftUI constructs the view on. Deferred to the body-level `.task` below instead, so
        // opening Settings is never gated on a Keychain round-trip.
        self._summaryApiKey = State(initialValue: "")
        self._summaryModel = State(initialValue: s?.model ?? "gpt-4o-mini")
        self._summaryContextLength = State(initialValue: s?.contextLength.map(String.init) ?? "")
        self._summaryContextOverheadPercent = State(initialValue: s?.contextOverheadPercent.map(String.init) ?? "")
        self._summaryMaxOutputTokens = State(initialValue: s?.maxOutputTokens.map(String.init) ?? "")
        self._settingsMicId = State(initialValue: configManager.config.lastMicrophoneDeviceId)
    }

    private var isDownloading: Bool {
        if case .downloading = downloadState { return true }
        return false
    }

    /// The Summary tab grows with what it actually shows: one section when
    /// summaries are off (the common case), plus Provider, plus LM Studio's
    /// Context fields. A fixed tall frame left ~500pt of empty Form under the
    /// single toggle every new user sees first.
    private var summaryTabHeight: CGFloat {
        guard summaryEnabled else { return 260 }
        return summaryProvider == .lmstudio ? 620 : 460
    }

    var body: some View {
        TabView {
            // 420 before Meeting Detection: the new section's toggle plus its
            // disclosure caption need roughly 60pt more, or the one control that turns
            // the feature off sits below the fold. ESTIMATED by counting rows, not
            // measured on screen — confirm at the next device check and adjust.
            tabPage(height: 480) { generalSections }
                .tabItem { Label("General", systemImage: "gearshape") }
            tabPage(height: 560) { audioSections }
                .tabItem { Label("Audio", systemImage: "waveform") }
            // 440 before Voices (#68): its toggle, two captions, a few people and the back-fill need roughly 280pt more.
            // ESTIMATED by counting rows, not measured on screen; the form scrolls past it.
            tabPage(height: 720) { transcriptionSections }
                .tabItem { Label("Transcription", systemImage: "text.quote") }
            tabPage(height: summaryTabHeight) { summarySections }
                .tabItem { Label("Summary", systemImage: "doc.text") }
            tabPage(height: 400) { permissionsSections }
                .tabItem { Label("Permissions", systemImage: "lock.shield") }
            tabPage(height: 560) { screenshotSections }
                .tabItem { Label(ScreenshotSettingsText.tabTitle, systemImage: "camera.viewfinder") }
            tabPage(height: config.agentAccess == .read ? 680 : 380) { agentsSections }
                .tabItem { Label("Agents", systemImage: "sparkles") }
                .alert(AgentAccessSetup.confirmTitle, isPresented: $confirmingAgentAccess) {
                    Button(AgentAccessSetup.confirmButton) { config.agentAccess = .read }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(AgentAccessSetup.confirmMessage)
                }
        }
        .frame(width: 500)
        // Enumerate eagerly, not on the Audio tab's onAppear: with a TabView
        // that would only fire once the user visits Audio, leaving the mic
        // picker empty until then.
        // Load eagerly, not from the Audio/Storage sections' own lifecycle:
        // under a TabView those only fire on first visit, so the archive
        // figure would read a false "0 MiB" and the mic list would be empty
        // until the user happened onto the Audio tab.
        .onAppear {
            AudioDeviceCatalog.shared.refresh()   // background scan, never on main (#192)
            rebaseDraft()   // the scene's @State survives a close: this copy may be days old
        }
        // Changed outside the form while Settings is open, whichever tab shows: the form follows.
        .onChange(of: configManager.config) { _, _ in rebaseDraft() }
        .task {
            // #48: load the summary API key here, not in `init`, so a slow Keychain read never
            // blocks view construction. `.task` alone isn't enough on its own — it inherits this
            // view's @MainActor isolation, so a synchronous SecItemCopyMatching call would still
            // run on the main thread here. Hop to a detached task for the actual Keychain read;
            // only the state assignment needs to be back on the main actor.
            //
            // `tryLoad`, not `load`: `load()` collapses "nothing stored" and "the read failed" to
            // the same `""`, which is exactly the ambiguity `save()` can't afford below — an
            // unreadable Keychain must not look like "user cleared the field".
            do {
                let loadedApiKey = try await Task.detached(priority: .userInitiated) {
                    try SummaryAPIKeyStore.tryLoad()
                }.value
                // On a slow load (first-unlock, iCloud Keychain sync) the user may have already
                // started typing a key by the time this returns — don't stomp it with the
                // Keychain's (possibly stale, possibly empty) value.
                if summaryApiKey.isEmpty {
                    summaryApiKey = loadedApiKey ?? ""
                }
            } catch is CancellationError {
                // The view was dismissed before the Keychain read finished (this `.task` is
                // cancelled on disappear) — not a Keychain failure, and there's no view left to
                // update state on. Stay on `Task.detached` rather than a structured `Task { }`
                // here: a structured task would inherit this `.task`'s @MainActor isolation and
                // put `SecItemCopyMatching` back on the main thread, reintroducing the exact
                // blocking problem the detached hop exists to avoid.
                return
            } catch {
                apiKeyLoadFailed = true
                Logger.config.warning("Settings couldn't read the summary API key from the Keychain: \(String(describing: error), privacy: .private)")
            }
            apiKeyLoaded = true

            // Recursive, per-file resource-value walk of the whole recordings root (#197): can take
            // seconds on a large archive, or hang until an SMB/network timeout on a non-local
            // directory. Runs detached so Settings opens and the Audio tab renders immediately,
            // with "Calculating…" shown until it resolves.
            // withCheckedContinuation + DispatchQueue, not Task.detached: the recursive walk below
            // is synchronous and can run long on a large or network-mounted archive, and Task.detached
            // would tie up one of Swift's limited cooperative thread-pool threads for the duration
            // (same reasoning as CalendarService.currentEventTitle).
            // Reset to nil first: the Settings scene's @State survives window hide/show, so without
            // this a reopen would show the PREVIOUS open's figure (stale, possibly for a since-changed
            // recordingDirectory) instead of "Calculating…" while this recomputes.
            archiveUsageBytes = nil
            let directory = URL(fileURLWithPath: config.recordingDirectory)
            archiveUsageBytes = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: StorageManager.currentUsageBytes(in: directory))
                }
            }
            // withCheckedContinuation isn't cancellation-aware, so a Settings window closed while
            // the scan above is still running would otherwise fall through to refreshing
            // notification status against a view context that's already gone. Harmless (no crash),
            // but skip the extra work.
            guard !Task.isCancelled else { return }
            // #150: refresh notification status on open so the Permissions tab (and
            // its notifications-off hint) reflects System Settings changes made after
            // launch, not the state captured at the last checkAll().
            await permissionManager.refreshNotifications()
        }
    }

    /// A tab's page: its form sections above the shared Save bar. Every tab
    /// carries the bar so pending edits can be saved from wherever they were
    /// made.
    private func tabPage<Content: View>(
        height: CGFloat,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(spacing: 0) {
            Form { content() }
                .formStyle(.grouped)
            Divider()
            saveBar
        }
        .frame(height: height)
    }

    private var saveBar: some View {
        HStack(spacing: 12) {
            if let status = saveStatus {
                Text(status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            }
            Spacer()
            Button("Save") { save() }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(isDownloading || isPreflighting)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    // MARK: - General

    @ViewBuilder
    private var generalSections: some View {
        Section("Startup") {
            Toggle("Launch at Login", isOn: $config.launchOnStartup)
                .onChange(of: config.launchOnStartup) { _, enabled in
                    do {
                        if enabled {
                            try SMAppService.mainApp.register()
                        } else {
                            try SMAppService.mainApp.unregister()
                        }
                    } catch {
                        // Revert on failure
                        config.launchOnStartup = !enabled
                    }
                }
        }

        // Default ON (spec D6), so the opt-out is one plainly-labelled toggle and the
        // caption states exactly what the detector reads: process bundle IDs from the
        // local Core Audio HAL, never audio. The app list is derived from
        // MeetingApps.supportedDisplayNames, never hand-copied — a caption that is the
        // feature's honesty must not be able to drift from the table it describes.
        Section("Meeting Detection") {
            Toggle("Offer to record when a meeting starts, and to stop when it ends", isOn: Binding(
                // A switch, not `== .prompt`: a third mode added later must fail to
                // compile here rather than display as "off" and be silently written
                // back as `.off` the first time the user touches the toggle.
                get: {
                    switch config.meetingSensing {
                    case .prompt: return true
                    case .off: return false
                    }
                },
                set: { config.meetingSensing = $0 ? .prompt : .off }
            ))
            // No scoping word before the browsers ("calls in Chrome…"): `MeetingApp.Kind`
            // is not consumed by the engine, so a browser raises the same offer as Zoom —
            // dictation and voice search included. The copy must describe what ships.
            Text("Parley checks which app is using the microphone — on this Mac only; it never listens. Works with \(MeetingApps.supportedDisplayNames.formatted(.list(type: .and))). When it offers, it also looks up the meeting's name if you've granted Calendar access.")
                .font(.caption)
                .foregroundStyle(.secondary)
            ignoredMeetingAppsRows
        }

        Section("Recordings") {
            LabeledContent {
                Button("Choose…") {
                    if let path = chooseFolderPath(message: "Choose where to save recordings") {
                        config.recordingDirectory = path
                    }
                }
                .controlSize(.small)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Recording Folder")
                    Text(abbreviatedDisplayPath(config.recordingDirectory))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            if let warning = syncWarning {
                SyncedFolderBanner(
                    warning: warning,
                    onChoose: {
                        if let path = chooseFolderPath(message: "Choose where to save recordings — a folder that no cloud service syncs") {
                            config.recordingDirectory = path
                        }
                    },
                    onKeep: config.acceptedSyncedRecordingsFolder == config.recordingDirectory
                        ? nil : { config.acceptedSyncedRecordingsFolder = config.recordingDirectory })
            }
            Picker("Transcript Format", selection: $config.outputFormat) {
                Text("Plain Text (.txt)").tag("txt")
                Text("Subtitles (.srt)").tag("srt")
                Text("JSON (.json)").tag("json")
            }
        }
        // The folder as chosen now, saved or not: a folder a cloud service syncs uploads the meetings off the Mac.
        .task(id: config.recordingDirectory) {
            syncFinding = await RecordingsFolderSync.check(folderAt: config.recordingDirectory)
        }

        Section("About") {
            LabeledContent("Version", value: AppVersion.displayString)
            LabeledContent("Build", value: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "–")
        }
    }

    /// The apps the user chose "Never ask for…" on the island. Read from and written to the ConfigManager directly, not the
    /// form's copy: like the remembered microphones, this list is changed from outside Settings too (the island's menu),
    /// and a Remove takes effect at once — the presenter watches the list — rather than waiting for Save (`commitSave`
    /// carries the live list over, so an older copy of the form never brings a removed app back).
    @ViewBuilder
    private var ignoredMeetingAppsRows: some View {
        let ignored = MeetingIgnoredApps.listed(configManager.config.meetingSensingIgnoredApps)
        if ignored.isEmpty {
            Text(MeetingOfferText.ignoredAppsEmpty)
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            ForEach(ignored, id: \.id) { app in
                LabeledContent("Never ask for \(app.displayName)") {
                    Button("Remove") {
                        configManager.update {
                            $0.meetingSensingIgnoredApps = MeetingIgnoredApps.removing(app.id, from: $0.meetingSensingIgnoredApps)
                        }
                    }
                    .controlSize(.small)
                }
            }
            Text(MeetingOfferText.ignoredAppsCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Audio

    @ViewBuilder
    private var audioSections: some View {
        Section("Microphone") {
            MicrophonePicker(
                selectedDeviceId: $settingsMicId
            )
            Text("Sessions will start with this microphone unless changed.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Section("System Audio") {
            Picker("Capture Method", selection: $config.systemAudioSource) {
                Text("Core Audio Tap (default — captures calls)").tag(SystemAudioSource.coreAudioTap)
                Text("Screen Recording (legacy, until #221)").tag(SystemAudioSource.screenCaptureKit)
            }
            if config.systemAudioSource == .coreAudioTap {
                Text("Captures Continuity/phone & VoIP call audio that Screen Recording misses. Needs System Audio Recording permission — Parley asks for it when you save. Applies to the next recording.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        // Silence detection has no consumer in the codebase (dead config key),
        // so it gets no UI. If the pipeline ever implements it, add the
        // section back here.

        Section("Audio Archive") {
            Picker("Archive Quality", selection: $config.archiveBitrateKbps) {
                Text("Compact (48 kbps)").tag(48)
                Text("Balanced (64 kbps)").tag(64)
                Text("High (96 kbps)").tag(96)
                Text("Maximum (128 kbps)").tag(128)
            }

            Stepper(
                "Keep last \(config.audioArchiveLimitHours) hours",
                value: $config.audioArchiveLimitHours,
                in: 1...999
            )

            let estimatedMiB = config.audioArchiveLimitHours * config.archiveBitrateKbps * 1000 / 8 * 3600 / 1_048_576
            if let archiveUsageBytes {
                let usageMiB = archiveUsageBytes / 1_048_576
                let usageHours = config.archiveBitrateKbps > 0
                    ? archiveUsageBytes * 8 / (config.archiveBitrateKbps * 1000) / 3600
                    : 0
                Text("≈ \(estimatedMiB) MiB at this quality. Currently using \(usageMiB) MiB (≈ \(usageHours) hours).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("≈ \(estimatedMiB) MiB at this quality. Calculating current usage…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text("The limit covers every day in the recordings folder. When over it, the oldest audio is deleted first. Transcripts are never deleted.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Transcription

    @ViewBuilder
    private var transcriptionSections: some View {
        Section("Engine") {
            Picker("Engine", selection: $config.engine) {
                ForEach(EngineID.availableEngines) { engine in
                    Text(engine.descriptor.displayName)
                        .tag(engine)
                }
            }
            .onChange(of: config.engine) { _, _ in
                downloadTask?.cancel()
                downloadTask = nil
                downloadState = .idle
                redownloadRequested = false
            }

            if config.engine.descriptor.requiresModelDownload {
                engineModelStatus
            }
        }

        Section("Model Updates") {
            if let problem = manifestHealth.problemMessage {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Toggle("Check for Model Updates Online", isOn: $config.modelUpdateCheckEnabled)
            Text("Check Now asks Hugging Face whether the Parakeet files Parley uses have changed. Nothing is downloaded unless you choose Re-download Model and save. Leave off for fully offline use.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if config.modelUpdateCheckEnabled {
                Button("Check Now") {
                    Task { await runUpdateCheck() }
                }
                .disabled(updateCheckInFlight)
                if let status = lastUpdateStatus {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if config.engine == .fluidAudio
                && (redownloadRequested || manifestHealth.problemMessage != nil || updateOffersRedownload) {
                redownloadRow
            }
        }

        // Speaker memory (#68): off by default; the toggle is applied by Save, Forget acts at once.
        VoicesSettingsSection(mode: $config.speakerMemory, configManager: configManager, appState: appState)
    }

    @ViewBuilder
    private var redownloadRow: some View {
        if redownloadRequested {
            HStack {
                Text("The model will re-download (~\(config.engine.descriptor.approximateSizeMB) MB) when you save. The current one stays until the download is complete.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { redownloadRequested = false }
            }
        } else {
            Button("Re-download Model") { redownloadRequested = true }
                .disabled(isDownloading || !appState.isIdle)
            if !appState.isIdle {
                Text("Available once the recording is stopped and transcribed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Summary

    @ViewBuilder
    private var summarySections: some View {
        Section("Meeting Summary") {
            Toggle("Summarize After Transcription", isOn: $summaryEnabled)
            Text("Sends the finished transcript to a language model you choose — point it at a local server to keep everything on this Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        if summaryEnabled {
            Section("Provider") {
                Picker("Provider", selection: $summaryProvider) {
                    Text("OpenAI Compatible").tag(SummaryProviderType.openai)
                    Text("LM Studio").tag(SummaryProviderType.lmstudio)
                }
                TextField("Endpoint URL", text: $summaryEndpoint, prompt: Text(
                    summaryProvider == .lmstudio
                        ? "http://127.0.0.1:1234"
                        : "https://api.openai.com/v1"
                ))
                if summaryEndpointMissing {
                    // Recoverable, so orange — see the reserved-red policy.
                    Label("An endpoint is required, or summaries stay off.", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if localNetworkProbeDeferred {
                    Text("Parley is recording or transcribing, so it did not reach this address now: it does at its next launch (macOS may ask then to let Parley use your local network), or Save again once it is idle.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if LocalNetworkEndpoint.needsPermission(trimmedSummaryEndpoint) {
                    // macOS 15+ asks before an app reaches the local network: asked on Save, not after a meeting.
                    Text("This address is on your local network. On Save, macOS asks once to let Parley reach it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                SecureField("API Key", text: $summaryApiKey)
                Text("Leave the key empty for local providers.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Model", text: $summaryModel)
            }

            if summaryProvider == .lmstudio {
                Section("Context") {
                    TextField("Context Window (Tokens)", text: $summaryContextLength, prompt: Text("Model default"))
                    TextField("Reserved Overhead (%)", text: $summaryContextOverheadPercent, prompt: Text("Default"))
                    TextField("Max Summary (Tokens)", text: $summaryMaxOutputTokens, prompt: Text("Model default"))
                    Text("How much of the model's context window the transcript may fill, and how long the summary may run. Empty fields use sensible defaults.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Permissions

    /// What Parley is doing, for the Grant buttons: a start in flight counts as busy (`PermissionPromptPolicy`).
    private var permissionActivity: PermissionActivity {
        PermissionActivity.of(isIdle: appState.isIdle, startInFlight: TranscriberApp.busyCoordinator?.isStartInFlight ?? false)
    }

    private func grantAllowed(_ kind: PermissionKind) -> Bool {
        permissionManager.mayRequest(kind, origin: .settings, activity: permissionActivity)
    }

    @ViewBuilder
    private var permissionsSections: some View {
        Section("Required to Record") {
            PermissionSettingsRow(
                name: "Microphone",
                detail: "Record your voice during meetings",
                status: permissionManager.microphone,
                pane: .microphone,
                grantEnabled: grantAllowed(.microphone),
                onGrant: { Task { await grantPermission(PermissionKind.microphone, using: permissionManager, origin: .settings) } }
            )
            // The system-audio permission that matters depends on the capture method (#220).
            let systemAudio: CapturePermission = permissionManager.systemAudioSource == .coreAudioTap
                ? .systemAudioRecording : .screenRecording
            PermissionSettingsRow(
                name: systemAudio.displayName,
                detail: systemAudio.detail,
                status: permissionManager.status(of: systemAudio),
                pane: systemAudio.pane,
                grantEnabled: grantAllowed(systemAudio.kind),
                onGrant: { Task { await grantPermission(systemAudio, using: permissionManager, origin: .settings) } }
            )
        }
        Section("Optional") {
            PermissionSettingsRow(
                name: "Calendar",
                detail: "Suggest recording name from current meeting",
                status: permissionManager.calendar,
                pane: .calendar,
                grantEnabled: grantAllowed(.calendar),
                onGrant: { Task { await grantPermission(PermissionKind.calendar, using: permissionManager, origin: .settings) } }
            )
            PermissionSettingsRow(
                name: "Notifications",
                detail: "Alert you when transcription finishes",
                status: permissionManager.notifications,
                pane: .notifications,
                grantEnabled: grantAllowed(.notifications),
                onGrant: { Task { await grantPermission(PermissionKind.notifications, using: permissionManager, origin: .settings) } }
            )
            if permissionActivity != .idle {
                // No surprise prompts: a system prompt can sit over a shared screen mid-call.
                Text("Grant is available when Parley isn't recording or transcribing.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if permissionManager.notificationWarning.shouldWarn {
                // #150: notifications off means every "Recording Failed" / "Summary
                // Failed" alert silently vanishes — say so where the row lives.
                // Recoverable, so orange — see the reserved-red policy.
                Label(
                    "Alerts like \u{201C}Recording Failed\u{201D} and \u{201C}Summary Failed\u{201D} won't be delivered while notifications are off.",
                    systemImage: "bell.slash.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }
        }
    }

    // MARK: - Agents

    /// Settings → Agents (#152): whether AI agents on this Mac may read the meetings through `Parley mcp`, and how to
    /// connect one. Off by default; turning it on asks first; Save applies it like every other tab, and a running server
    /// sees it on its next request.
    @ViewBuilder
    private var agentsSections: some View {
        agentsSectionsBody
    }

    /// Settings → Screenshots (#209): the toggle, the shortcut, the permission (Grant… only while idle), the mouse steps.
    @ViewBuilder
    private var screenshotSections: some View {
        Section(ScreenshotSettingsText.tabTitle) {
            Toggle(ScreenshotSettingsText.toggle, isOn: Binding(
                get: { config.screenshots == .on },
                set: { config.screenshots = $0 ? .on : .off }))
            Text(ScreenshotSettingsText.privacy).font(.caption).foregroundStyle(.secondary)
            Text(ScreenshotSettingsText.stays).font(.caption).foregroundStyle(.secondary)
        }
        Section(ScreenshotSettingsText.shortcutLabel) {
            TextField(ScreenshotSettingsText.shortcutLabel, text: $config.screenshotShortcut)
            if let problem = ScreenshotSettingsText.problem(config.screenshotShortcut) {
                Text(problem).font(.caption).foregroundStyle(.orange)
            } else {
                Text("\(config.resolvedScreenshotShortcut.displayString) · \(ScreenshotSettingsText.shortcutCaption)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if ScreenshotController.shared?.shortcutUnavailable == true {
                Text(ScreenshotSettingsText.shortcutTaken).font(.caption).foregroundStyle(.orange)
            }
        }
        Section("Screen Recording") {
            if permissionManager.screenRecordingForScreenshots.isGranted {
                Text(ScreenshotSettingsText.granted).font(.caption)
            } else {
                Text(ScreenshotSettingsText.notGranted).font(.caption)
                if ScreenshotController.shared?.mayRequestGrant == true {
                    Button(ScreenshotSettingsText.grantButton) { ScreenshotController.shared?.requestGrant() }
                } else {
                    Text(ScreenshotSettingsText.grantOnlyWhenIdle).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        Section(ScreenshotSettingsText.mouseTitle) {
            ForEach(Array(ScreenshotSettingsText.mouseSteps(shortcut: config.resolvedScreenshotShortcut.displayString)
                .enumerated()), id: \.offset) { step in
                Text("\(step.offset + 1). \(step.element)").font(.caption)
            }
        }
    }

    @ViewBuilder
    private var agentsSectionsBody: some View {
        Section("AI Agents") {
            Toggle(AgentAccessSetup.toggleTitle, isOn: Binding(
                // A switch, not `== .read`: a third mode added later must fail to compile here.
                get: {
                    switch config.agentAccess {
                    case .read: return true
                    case .off: return false
                    }
                },
                set: { on in
                    if on { confirmingAgentAccess = true } else { config.agentAccess = .off }
                }
            ))
            Text(config.agentAccess == .read ? AgentAccessSetup.onCaption : AgentAccessSetup.offCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
            if config.agentAccess != configManager.config.agentAccess {
                Text(AgentAccessSetup.savePrompt)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }

        if config.agentAccess == .read {
            Section("Connect an Agent") {
                switch AgentAccessSetup.snippets(executablePath: Bundle.main.executablePath, home: NSHomeDirectory()) {
                case .ready(let snippets):
                    agentSnippet("Claude Desktop: add to claude_desktop_config.json", snippets.claudeDesktop)
                    agentSnippet("Claude Code: run in Terminal", snippets.claudeCode)
                    agentSnippet(AgentAccessSetup.otherClients, snippets.command)
                case .needsMove:
                    // Recoverable, so orange — see the reserved-red policy.
                    Label(AgentAccessSetup.moveFirst, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        }

        Section("Access Log") {
            LabeledContent {
                Button("Show Access Log") { revealAgentAccessLog() }
                    .controlSize(.small)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    // Who read last, when, and how many meetings (the log's last line).
                    Text(AgentAccessSetup.lastRead(lastAgentRead, now: Date()))
                    Text(AgentAccessSetup.accessLogCaption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let owed = AgentAccessSetup.owed(agentReadsOwed) {
                        Text(owed)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .task {
            // A small local file, but never read on the main thread.
            let log = AgentAccessLog.file(in: AppPaths.dataDirectory)
            lastAgentRead = await Task.detached(priority: .userInitiated) { AgentAccessLog.lastRead(in: log) }.value
            let stamps = AgentAccessStamp.stateFile(in: AppPaths.dataDirectory)
            agentReadsOwed = await Task.detached(priority: .userInitiated) { AgentAccessStamp.owed(in: stamps) }.value
        }
    }

    /// A copyable snippet: its label, the text in monospace (selectable), and Copy.
    private func agentSnippet(_ label: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                .controlSize(.small)
            }
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Reveals the access log in Finder, or Parley's data folder before any agent has read anything.
    private func revealAgentAccessLog() {
        let log = AgentAccessLog.file(in: AppPaths.dataDirectory)
        if FileManager.default.fileExists(atPath: log.path) {
            NSWorkspace.shared.activateFileViewerSelecting([log])
        } else {
            NSWorkspace.shared.open(AppPaths.dataDirectory)
        }
    }

    // MARK: - Save

    /// True when the user has asked for summaries but given nowhere to send
    /// the transcript. The config can't be persisted in that state, so the UI
    /// must say so rather than report "Saved" over a discarded setting.
    private var summaryEndpointMissing: Bool {
        summaryEnabled && trimmedSummaryEndpoint.isEmpty
    }

    private var trimmedSummaryEndpoint: String {
        summaryEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func summaryConfig(enabled: Bool) -> SummaryConfig {
        SummaryConfig(
            enabled: enabled,
            provider: summaryProvider,
            endpoint: trimmedSummaryEndpoint,
            model: summaryModel,
            contextLength: Int(summaryContextLength),
            contextOverheadPercent: Int(summaryContextOverheadPercent),
            maxOutputTokens: Int(summaryMaxOutputTokens),
            // Carried through from the loaded config, NOT rebuilt from a field — there is no
            // Settings control for it. Rebuilding this struct from the UI alone silently reset any
            // hand-edited `request_timeout_seconds` to nil the first time the user pressed Save,
            // destroying a value they had deliberately set. Any future config-only key needs the
            // same treatment.
            requestTimeoutSeconds: ConfigManager.shared.config.summary?.requestTimeoutSeconds
        )
    }

    // #48: only safe to touch the Keychain once the async load in `.task` has resolved, and its
    // result is unambiguous. Before `apiKeyLoaded`, `summaryApiKey == ""` just means "haven't
    // checked yet". After a failed load, `""` is still ambiguous (could be "nothing stored" or
    // "couldn't tell") — UNLESS the user has since typed a real value, which is unambiguous
    // regardless of what the load did. A single source of truth here (rather than duplicating
    // this condition at each of the three `save()` call sites) means a future change to the
    // condition can't land in only some of them and silently reopen the key-deletion bug this
    // guard exists to close.
    private var shouldSaveApiKey: Bool {
        apiKeyLoaded && (!apiKeyLoadFailed || !summaryApiKey.isEmpty)
    }

    private var syncWarning: RecordingsFolderSync.Warning? {
        syncFinding.map(RecordingsFolderSync.warning(for:))
    }

    private func save() {
        // Decided once, up front, from the form state as it stands right now — NOT re-read inside
        // commitSave(), which can run a moment later (after the async preflight resolves) by which
        // point the user may have kept typing. Only `config.summary` (in-memory @State, not yet
        // persisted anywhere) is computed here; the one actual persistent side effect below it
        // (the Keychain write) is deferred to commitSave(), so a failed preflight leaves the
        // Keychain — like config.json — untouched (review fix 1, item 2).
        let apiKeyToPersist: String? = shouldSaveApiKey ? summaryApiKey : nil
        if summaryEnabled && !trimmedSummaryEndpoint.isEmpty {
            config.summary = summaryConfig(enabled: true)
        } else if summaryEndpointMissing {
            // The user wants summaries but hasn't supplied an endpoint. Persist
            // their typed provider/model/key with enabled:false rather than
            // discarding them — the summarizer double-gates on enabled AND a
            // non-empty endpoint (MeetingSummarizer), so it stays off, but the
            // work they did survives the round-trip instead of vanishing.
            config.summary = summaryConfig(enabled: false)
        } else {
            // Summaries genuinely off: clear the config block. The Keychain entry, unlike the old
            // plaintext-in-config.json key, has no recovery path if deleted — so unlike the prior
            // behavior (which dropped the whole SummaryConfig, key included), only delete it when
            // the user actually cleared the field. Leaving a matching key in place means flipping
            // summaries back on later doesn't require re-typing it.
            config.summary = nil
        }
        // §11.2: the chosen engine is preflighted (one synthetic second transcribed) before the
        // config is committed, so a broken engine never gets saved silently — Save stays disabled
        // (isPreflighting) until this resolves. A model that is not downloaded yet has nothing to
        // preflight: the settings are committed, and commitSave() starts the download.
        // A model chosen for re-download (#349) is never preflighted, idle or not: commitSave() runs the staged
        // re-download once Parley is idle.
        let step = EnginePreflight.saveStep(
            for: config.engine, modelCached: FluidAudioEngine.isModelCached(), redownloadChosen: redownloadRequested
        )
        guard step == .preflightThenCommit else {
            commitSave(apiKeyToPersist: apiKeyToPersist)
            return
        }
        isPreflighting = true
        Task {
            do {
                let (engine, _) = try TranscriptionRunner().prepareEngine(config: config)
                try await EnginePreflight.run(engine: engine)
                await MainActor.run {
                    isPreflighting = false
                    commitSave(apiKeyToPersist: apiKeyToPersist)
                }
            } catch {
                await MainActor.run {
                    isPreflighting = false
                    saveStatus = "Not saved — this engine cannot transcribe on this Mac: \(error)"
                }
            }
        }
    }

    /// Brings the form's copy up to date with the live config, keeping the user's edits.
    private func rebaseDraft() {
        let live = configManager.config
        config = SettingsDraft.rebased(config, opened: openedConfig, live: live)
        openedConfig = live
    }

    /// The remainder of Save once the chosen engine has been preflighted successfully: persists
    /// the Keychain-only API key (review fix 1, item 2 — the last persistent side effect that used
    /// to run before the preflight gate), commits `config` to disk, and everything that follows.
    private func commitSave(apiKeyToPersist: String?) {
        if let apiKeyToPersist {
            // #48: the key never goes into `config`/config.json — Keychain only.
            SummaryAPIKeyStore.save(apiKeyToPersist)
        }
        // No surprise prompts: an endpoint on the local network raises macOS's Local Network prompt at the first
        // connection. Reach it now, from the Save the user just clicked, so it is not asked after a meeting.
        // Every endpoint but loopback: whether a NAME is on the local network is known only once it resolves.
        let savedEndpoint = config.summary?.enabled == true ? config.summary?.endpoint : nil
        let endpointChanged = savedEndpoint != configManager.config.summary?.endpoint || configManager.config.summary?.enabled != true
        localNetworkProbeDeferred = LocalNetworkProbe.afterSave(
            endpoint: savedEndpoint, changed: endpointChanged,
            activity: PermissionActivity.of(isIdle: appState.isIdle,
                                            startInFlight: TranscriberApp.busyCoordinator?.isStartInFlight ?? false))
        config.lastMicrophoneDeviceId = settingsMicId
<<<<<<< HEAD
        // Remembered by recordings since Settings opened (#315): never rolled back by this older copy.
        config.recentMicrophoneDeviceIds = configManager.config.recentMicrophoneDeviceIds
        // Changed outside the form (the island's "Never ask for…", Settings' own Remove): never rolled back by this copy.
        config.meetingSensingIgnoredApps = configManager.config.meetingSensingIgnoredApps
        // Written by the after-call offer (#209), never rolled back by this copy.
        config.screenshotPermissionOffered = configManager.config.screenshotPermissionOffered
        let sourceChanged = configManager.config.systemAudioSource != config.systemAudioSource
        configManager.update { $0 = config }
        ScreenshotController.shared?.settingsChanged()
=======
        // Changed outside the form since this copy was made: never rolled back by it.
        rebaseDraft()
        let sourceChanged = configManager.config.systemAudioSource != config.systemAudioSource
        configManager.update { $0 = config }
        openedConfig = config
>>>>>>> ccd8ff4f
        Task { await RecordingsFolderSyncCheck.refresh(appState: appState, configManager: configManager) }
        permissionManager.systemAudioSource = config.systemAudioSource
        if sourceChanged {
            // A new capture method can need a permission the old one didn't (the tap needs System
            // Audio Recording). Ask now, not at the next meeting (#220).
            Task { await PermissionRepairWindowController.shared.verify(trigger: .settingsChange) }
        }
        // Don't claim "Saved" for a summary config that was just dropped on
        // the floor: the toggle would silently be off again on next open.
        saveStatus = summaryEndpointMissing
            ? "Saved — summaries need an endpoint"
            : "Saved"
        // Restart the 2s window on each save. Cancelling the prior task keeps a
        // rapid second save from having the first one's timer clear the toast
        // early. The task isn't tied to the view's lifetime, so a late fire
        // after Settings closes is harmless — it clears @State nothing observes.
        statusClearTask?.cancel()
        statusClearTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            saveStatus = nil
        }
        runDownloadStep()
        // The engine may be ready now (another one chosen, its model already there): recordings kept waiting for it are
        // transcribed (L review 178).
        Task { await TranscriberApp.busyCoordinator?.transcriptionEngineMayBeReady() }
    }

    @ViewBuilder
    private var engineModelStatus: some View {
        switch downloadState {
        case .idle:
            if FluidAudioEngine.isModelCached() && FluidAudioDiarizer.isFullyReady() {
                Label("Model ready", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if !appState.isIdle {
                Text("Model will download ~\(config.engine.descriptor.approximateSizeMB) MB when you save, once the recording is stopped and transcribed")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Model will download ~\(config.engine.descriptor.approximateSizeMB) MB when you save")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .downloading(let fraction):
            HStack(spacing: 8) {
                ProgressView(value: fraction)
                    .frame(maxWidth: 160)
                Text("\(Int(fraction * 100))%")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        case .done:
            Label("Model downloaded", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    private func runUpdateCheck() async {
        updateCheckInFlight = true
        defer { updateCheckInFlight = false }
        let result = await ModelManifestService.shared.checkForUpdate(
            repo: FluidAudioEngine.parakeetRepoSlug,
            loadedEntries: FluidAudioEngine.loadedModelEntries
        )
        lastUpdateStatus = ModelUpdateNotice.message(for: result)
        updateOffersRedownload = ModelUpdateNotice.offersRedownload(for: result)
    }

    private var redownloadWillRun: Bool {
        redownloadRequested && config.engine == .fluidAudio && appState.isIdle
    }

    /// Save's download step: a re-download the user chose (#349), else the first download if the model is missing.
    /// A re-download chosen before a recording started stays chosen, for a Save once Parley is idle again.
    private func runDownloadStep() {
        guard redownloadWillRun else {
            triggerDownloadIfNeeded()
            return
        }
        redownloadRequested = false
        downloadState = .downloading(0)
        downloadTask = Task {
            var swapped = false
            do {
                try await FluidAudioEngine.redownloadModel { fraction in
                    Task { @MainActor in
                        guard !Task.isCancelled else { return }
                        downloadState = .downloading(fraction * 0.98)
                    }
                }
                swapped = true
                guard !Task.isCancelled else { return }
                await MainActor.run { downloadState = .downloading(0.98) }
                try await FluidAudioDiarizer.preDownloadModels()
                let verification = await FluidAudioEngine.verifyManifest()
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    ManifestHealthStore.shared.update(verification)
                    updateOffersRedownload = false
                    lastUpdateStatus = nil
                    downloadState = .done
                }
                Task { await TranscriberApp.busyCoordinator?.transcriptionEngineMayBeReady() }
            } catch {
                guard !Task.isCancelled else { return }
                let message = ModelUpdateNotice.redownloadFailed(error, afterSwap: swapped)
                await MainActor.run { downloadState = .failed(message) }
            }
        }
    }

    private func triggerDownloadIfNeeded() {
        guard config.engine == .fluidAudio else { return }
        let allCached = FluidAudioEngine.isModelCached() && FluidAudioDiarizer.isFullyReady()
        guard !allCached else { return }
        // A download turns FluidAudio online for the whole process; a model load in a transcription running meanwhile
        // could then delete and re-download its model (#351). Recordings wait for the engine; a Save once idle downloads.
        guard appState.isIdle else { return }
        downloadState = .downloading(0)
        downloadTask = Task {
            do {
                try await FluidAudioEngine.preDownloadModel { fraction in
                    Task { @MainActor in
                        guard !Task.isCancelled else { return }
                        downloadState = .downloading(fraction * 0.98)
                    }
                }
                guard !Task.isCancelled else { return }
                await MainActor.run { downloadState = .downloading(0.98) }
                try await FluidAudioDiarizer.preDownloadModels()
                guard !Task.isCancelled else { return }
                await MainActor.run { downloadState = .done }
                // Recordings kept waiting for the engine are transcribed now (L review 178) — in their own task (L review
                // 233): the retry is never cancelled with this download task.
                Task { await TranscriberApp.busyCoordinator?.transcriptionEngineMayBeReady() }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    downloadState = .failed("Download failed — check your connection")
                }
            }
        }
    }
}

private struct PermissionSettingsRow: View {
    let name: String
    let detail: String
    let status: PermissionStatus
    let pane: PrivacyPane
    /// False while Parley records or transcribes: no prompt is raised then (`PermissionPromptPolicy`).
    var grantEnabled = true
    let onGrant: () -> Void

    var body: some View {
        LabeledContent {
            statusBadge
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch status {
        case .authorized:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .notDetermined:
            Button("Grant") { onGrant() }
                .controlSize(.small)
                .disabled(!grantEnabled)
        case .denied:
            // A fresh request can't re-prompt once denied — send the user to
            // the only place it can actually be changed.
            Button("Open Settings") { pane.open() }
                .controlSize(.small)
        }
    }
}
