import AppKit
import Foundation
import Observation
import TranscriberCore
import os

/// Meeting screenshots in the app (#209, §9): the shortcut, the menu row and the Apple Event all come here; the press's
/// clock reading is taken at once on the main actor, everything after it (pick, capture, encode, write, journal) runs
/// in `ScreenshotTaker`, off the main actor. Nothing here makes a sound or opens a window during a recording; Screen
/// Recording is requested only while Parley is idle (Settings' Grant…, the one after-call offer).
@MainActor
@Observable
final class ScreenshotController {
    private(set) static var shared: ScreenshotController?

    let indicator = ScreenshotIndicator()
    private let coordinator: RecordingCoordinator
    private let appState: AppState
    private let configManager: ConfigManager
    private let permissions: PermissionManager
    private let micHolders: @MainActor () -> Set<String>?
    @ObservationIgnored private let taker: ScreenshotTaker
    @ObservationIgnored private var hotkey: ScreenshotHotkey?
    @ObservationIgnored private var wasRecording = false
    /// A press in this recording was refused for want of the grant: the after-call offer may follow.
    @ObservationIgnored private var pressedWithoutGrant = false
    /// Whether the shortcut is held by another app (Settings says so).
    private(set) var shortcutUnavailable = false

    init(coordinator: RecordingCoordinator, appState: AppState, configManager: ConfigManager, permissions: PermissionManager,
         micHolders: @escaping @MainActor () -> Set<String>? = { nil }) {
        self.coordinator = coordinator
        self.appState = appState
        self.configManager = configManager
        self.permissions = permissions
        self.micHolders = micHolders
        taker = ScreenshotTaker(capturing: ScreenCaptureKitScreenshots(), onNotPermitted: { [weak permissions] in
            Task { @MainActor in permissions?.noteScreenRecordingDeclinedByCapture() }
        })
        Self.shared = self
        hotkey = ScreenshotHotkey { [weak self] in self?.press(trigger: .hotkey) }
        observePhase()
    }

    var shortcut: ScreenshotShortcut { ScreenshotShortcut.resolved(configString: configManager.config.screenshotShortcut) }
    var featureOn: Bool { configManager.config.screenshots == .on }
    var granted: Bool { permissions.screenRecordingForScreenshots.isGranted }

    // MARK: - The recording's start and end

    private func observePhase() {
        withObservationTracking {
            _ = appState.phase
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.phaseChanged()
                self.observePhase()
            }
        }
    }

    private func phaseChanged() {
        let recording = appState.isRecording
        defer { wasRecording = recording }
        if recording, !wasRecording, let session = coordinator.screenshotSession {
            let trigger = coordinator.takeStartTrigger()
            pressedWithoutGrant = false
            let taker = taker
            Task { @MainActor in
                await taker.begin(session, startTrigger: trigger)
                let counts = await taker.counts
                indicator.reset(taken: counts.shots, marks: counts.marks)
            }
            if featureOn {
                hotkey?.register(shortcut)
                shortcutUnavailable = hotkey?.registrationFailed ?? false
            }
        } else if !recording, wasRecording {
            hotkey?.unregister()
            let taker = taker
            Task { await taker.end() }
        }
    }

    /// Settings saved a new shortcut or turned the feature off: applied at once while recording.
    func settingsChanged() {
        guard appState.isRecording else { return }
        if featureOn {
            hotkey?.register(shortcut)
            shortcutUnavailable = hotkey?.registrationFailed ?? false
        } else {
            hotkey?.unregister()
        }
    }

    // MARK: - Presses

    /// One press. Returns the outcome (the Apple Event answers it); the indicator shows it either way.
    @discardableResult
    func press(trigger: ScreenshotTrigger) -> Task<ScreenshotPressOutcome, Never> {
        let now = Date()
        // The place first, before any await: the press's moment, not the capture's.
        let reading = coordinator.screenshotReading()
            ?? ScreenshotClockReading(chunk: 0, chunkOffsetSeconds: 0, capturedAt: now)
        let mouse = NSEvent.mouseLocation
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let press = ScreenshotPress(
            trigger: trigger, reading: reading, activity: coordinator.activity,
            pointer: ScreenGeometry.quartzPoint(cocoa: mouse, primaryHeight: primaryHeight),
            micHolders: micHolders(), permission: granted ? .granted : .notGranted, now: now,
            session: coordinator.screenshotSession)
        let settings = ScreenshotTaker.Settings(config: configManager.config)
        let taker = taker
        return Task { @MainActor in
            let outcome = await taker.press(press, settings: settings)
            indicator.record(outcome)
            if outcome == .refused(.screenRecordingNotGranted) { pressedWithoutGrant = true }
            return outcome
        }
    }

    func mark(trigger: ScreenshotTrigger) -> Task<ParleyScriptResult, Never> {
        let now = Date()
        let reading = coordinator.screenshotReading()
            ?? ScreenshotClockReading(chunk: 0, chunkOffsetSeconds: 0, capturedAt: now)
        let activity = coordinator.activity
        let session = coordinator.screenshotSession
        let taker = taker
        return Task { @MainActor in
            let result = await taker.mark(trigger: trigger, reading: reading, activity: activity, now: now, session: session)
            indicator.recordMark(result)
            return result
        }
    }

    var counts: (shots: Int, marks: Int) { (indicator.taken, indicator.marks) }

    // MARK: - The one after-call offer (§3.3)

    /// After the rename dialog of a recording in which a press was refused for the grant: once ever, only while idle.
    func afterCall() {
        let offer = ScreenshotPermissionFallback.shouldOffer(.init(
            activity: coordinator.activity, pressedWithoutGrant: pressedWithoutGrant, granted: granted,
            offeredBefore: configManager.config.screenshotPermissionOffered, startInFlight: coordinator.isStartInFlight))
        pressedWithoutGrant = false
        guard offer else { return }
        configManager.update { $0.screenshotPermissionOffered = true }
        // On a later main-queue turn, never inside the caller (the rename dialog's dismissal, which starts the summary):
        // whatever the caller was doing has run by the time the question is asked.
        DispatchQueue.main.async { [weak self] in
            let alert = NSAlert()
            alert.messageText = ScreenshotPermissionFallback.offerTitle
            alert.informativeText = ScreenshotPermissionFallback.offerMessage
            alert.addButton(withTitle: ScreenshotPermissionFallback.allowButton)
            alert.addButton(withTitle: ScreenshotPermissionFallback.notNowButton)
            NSApp.activate()
            if alert.runModal() == .alertFirstButtonReturn { self?.requestGrant() }
        }
    }

    /// Settings' Grant… and the offer's Allow: only while idle (never during a recording, a start or a transcription).
    func requestGrant() {
        guard ScreenshotPermissionFallback.mayRequest(activity: coordinator.activity, startInFlight: coordinator.isStartInFlight)
        else { return }
        let permissions = permissions
        Task { await permissions.request(.screenRecording, origin: .settings) }
    }

    var mayRequestGrant: Bool {
        ScreenshotPermissionFallback.mayRequest(activity: coordinator.activity, startInFlight: coordinator.isStartInFlight)
    }
}
