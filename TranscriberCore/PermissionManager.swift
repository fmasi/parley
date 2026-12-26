import Foundation
import Observation
import os

public enum PermissionStatus: Sendable {
    case authorized
    case notDetermined
    case denied

    public var isGranted: Bool { self == .authorized }
}

/// The ongoing "notifications are disabled" signal (#150).
///
/// Notification permission is optional — it never gates recording. But when it is off,
/// every notification the app relies on ("Transcription Complete", "Recording Failed",
/// "Recording Resumed", "Summary Failed") silently vanishes, and macOS never tells the
/// user. This maps the raw authorization status to the warning the UI should surface,
/// kept out of the views so the decision is unit-testable without a real
/// UNUserNotificationCenter.
public enum NotificationWarning: Equatable, Sendable {
    /// Notifications are authorized — no signal needed.
    case none
    /// Never asked, or reset by a reinstall — the system permission prompt can still
    /// be shown, so the corrective action is a direct authorization request.
    case canRequest
    /// Denied, or turned off later in System Settings — macOS will not re-prompt, so
    /// the only corrective action is deep-linking the Notifications settings pane.
    case openSettings

    public init(status: PermissionStatus) {
        switch status {
        case .authorized: self = .none
        case .notDetermined: self = .canRequest
        case .denied: self = .openSettings
        }
    }

    public var shouldWarn: Bool { self != .none }

    /// User-facing one-liner for the menu panel; nil when no warning is due.
    public var message: String? {
        shouldWarn
            ? "Notifications are off — you won't be alerted if a recording or summary fails."
            : nil
    }

    /// Title for the corrective action: request the permission while a system prompt
    /// is still possible; send the user to System Settings once it isn't.
    public var actionTitle: String? {
        switch self {
        case .none: return nil
        case .canRequest: return "Turn On"
        case .openSettings: return "Open Settings"
        }
    }
}

public protocol PermissionChecking: Sendable {
    func checkMicrophone() -> PermissionStatus
    func checkScreenRecording() async -> PermissionStatus
    func checkCalendar() -> PermissionStatus
    func checkNotifications() async -> PermissionStatus

    func requestMicrophone() async -> PermissionStatus
    func requestScreenRecording() async -> PermissionStatus
    func requestCalendar() async -> PermissionStatus
    func requestNotifications() async -> PermissionStatus

    /// System Audio Recording (`kTCCServiceAudioCapture`), which the Core Audio tap needs (#220).
    func checkSystemAudioRecording() async -> PermissionStatus
    /// Show the system prompt if never asked; otherwise return the stored answer.
    func requestSystemAudioRecording() async -> PermissionStatus
}

extension PermissionChecking {
    /// Default for checkers that predate the tap permission (and for tests that don't exercise it):
    /// report granted, so they keep behaving as they did.
    public func checkSystemAudioRecording() async -> PermissionStatus { .authorized }
    public func requestSystemAudioRecording() async -> PermissionStatus { .authorized }
}

@Observable
public final class PermissionManager {
    public var microphone: PermissionStatus = .notDetermined
    public var screenRecording: PermissionStatus = .notDetermined
    public var calendar: PermissionStatus = .notDetermined
    public var notifications: PermissionStatus = .notDetermined
    /// System Audio Recording, checked only while the tap is the configured source (#220).
    public var systemAudioRecording: PermissionStatus = .notDetermined

    /// Which system-audio capture method the requirements follow. Kept in sync with the config by the
    /// app; the tap needs System Audio Recording, ScreenCaptureKit needs Screen Recording.
    public var systemAudioSource: SystemAudioSource = .screenCaptureKit

    /// The optional rows the user skipped at onboarding (persisted by the app); a skipped row is not asked again.
    public var skipped: Set<PermissionKind> = []

    /// What Parley is doing, for `PermissionPromptPolicy`. The app wires the phase and a start in flight; idle by
    /// default (tests, the CLI).
    @ObservationIgnored public var activity: @Sendable () async -> PermissionActivity = { .idle }

    private let checker: PermissionChecking

    public init(checker: PermissionChecking) {
        self.checker = checker
        self.microphone = checker.checkMicrophone()
        self.screenRecording = .notDetermined
        self.calendar = checker.checkCalendar()
        self.notifications = .notDetermined
    }

    public func status(of permission: CapturePermission) -> PermissionStatus {
        switch permission {
        case .microphone: return microphone
        case .screenRecording: return screenRecording
        case .systemAudioRecording: return systemAudioRecording
        }
    }

    /// The permissions the configured source needs that are not granted.
    public var missingRequired: [CapturePermission] {
        CaptureReadiness.missing(for: systemAudioSource) { status(of: $0) }
    }

    public var allRequiredGranted: Bool { missingRequired.isEmpty }

    /// Re-check just the permissions a recording needs: cheap enough for record start and for the
    /// repair window's refresh while it is open.
    public func refreshRequired() async {
        await refresh(CaptureReadiness.required(for: systemAudioSource))
    }

    /// Re-check exactly these permissions, leaving `systemAudioSource` alone. The repair window
    /// refreshes what IT lists, so it never has to repoint the source that drives the Settings and
    /// Setup rows (PR #222 review).
    /// The capture permissions a request THIS process made was answered with a grant. A check can be staler than
    /// that answer: the helper's System Audio Recording preflight is cached per process (gotcha 70), and so can be
    /// `CGPreflightScreenCaptureAccess`. Without this, a first recording right after Setup's Grant would leave a
    /// granted side out (`CaptureStreamPlan`).
    @ObservationIgnored public private(set) var grantedHere: Set<CapturePermission> = []

    /// A check's answer against a grant this process saw: "never asked" after a grant here is the stale cache, and
    /// reads granted. A denial is real (revoked in System Settings since) and wins.
    public static func merged(_ checked: PermissionStatus, grantedHere: Bool) -> PermissionStatus {
        grantedHere && checked == .notDetermined ? .authorized : checked
    }

    public func refresh(_ permissions: [CapturePermission]) async {
        for permission in permissions {
            switch permission {
            case .microphone: microphone = Self.merged(checker.checkMicrophone(), grantedHere: grantedHere.contains(.microphone))
            case .screenRecording:
                screenRecording = Self.merged(await checker.checkScreenRecording(), grantedHere: grantedHere.contains(.screenRecording))
            case .systemAudioRecording:
                systemAudioRecording = Self.merged(await checker.checkSystemAudioRecording(),
                                                   grantedHere: grantedHere.contains(.systemAudioRecording))
            }
        }
    }

    /// The status of a permission by purpose, never prompting.
    public func status(for kind: PermissionKind) -> PermissionStatus {
        switch kind.item {
        case .microphone: return microphone
        case .systemAudioRecording: return systemAudioRecording
        case .screenRecording: return screenRecording
        case .calendar: return calendar
        case .notifications: return notifications
        }
    }

    /// Whether a click from `origin` may raise `kind`'s system prompt now (`PermissionPromptPolicy`).
    public func mayRequest(_ kind: PermissionKind, origin: PermissionRequestOrigin) async -> Bool {
        PermissionPromptPolicy.mayRequest(kind, origin: origin, activity: await activity(), source: systemAudioSource)
    }

    /// The same answer for a view that already knows what Parley is doing (a Grant button's enabled state).
    public func mayRequest(_ kind: PermissionKind, origin: PermissionRequestOrigin, activity: PermissionActivity) -> Bool {
        PermissionPromptPolicy.mayRequest(kind, origin: origin, activity: activity, source: systemAudioSource)
    }

    /// Raise `kind`'s system prompt — only when `PermissionPromptPolicy` allows it (no surprise prompts). Every request
    /// in the app goes through here. Returns whether the prompt was asked for.
    @discardableResult
    public func request(_ kind: PermissionKind, origin: PermissionRequestOrigin) async -> Bool {
        guard await mayRequest(kind, origin: origin) else {
            Logger.permissions.notice("Permission prompt for \(kind.rawValue, privacy: .public) not raised (\(origin.rawValue, privacy: .public), Parley busy or no click)")
            return false
        }
        switch kind.item {
        case .microphone: await requestMicrophone()
        case .screenRecording: await requestScreenRecording()
        case .systemAudioRecording: await requestSystemAudioRecording()
        case .calendar: await requestCalendar()
        case .notifications: await requestNotifications()
        }
        return true
    }

    /// The launch check's findings for these rows, with the remembered skips.
    public func launchReport() -> PermissionPlan.LaunchReport {
        PermissionPlan.launchReport(
            rows: PermissionPlan.onboardingRows(source: systemAudioSource),
            status: { status(for: $0) },
            skipped: skipped
        )
    }

    /// The ongoing notifications-disabled signal derived from the current status (#150).
    /// Observable: any view reading this re-renders when `notifications` changes.
    public var notificationWarning: NotificationWarning {
        NotificationWarning(status: notifications)
    }

    /// Re-checks only the notification status — cheap enough to run every time the
    /// menu panel opens, so the warning tracks changes the user makes in System
    /// Settings mid-session (the state #150 shipped blind to).
    public func refreshNotifications() async {
        notifications = await checker.checkNotifications()
    }

    public func checkAll() async {
        microphone = Self.merged(checker.checkMicrophone(), grantedHere: grantedHere.contains(.microphone))
        screenRecording = Self.merged(await checker.checkScreenRecording(), grantedHere: grantedHere.contains(.screenRecording))
        calendar = checker.checkCalendar()
        notifications = await checker.checkNotifications()
        // Only the tap needs it, and checking means an XPC round-trip to the capture helper.
        if systemAudioSource == .coreAudioTap {
            systemAudioRecording = Self.merged(await checker.checkSystemAudioRecording(),
                                               grantedHere: grantedHere.contains(.systemAudioRecording))
        }
        Logger.permissions.info("Permissions — mic: \(String(describing: self.microphone), privacy: .public), screen: \(String(describing: self.screenRecording), privacy: .public), system audio: \(String(describing: self.systemAudioRecording), privacy: .public) (source \(self.systemAudioSource.rawValue, privacy: .public)), calendar: \(String(describing: self.calendar), privacy: .public), notifications: \(String(describing: self.notifications), privacy: .public)")
    }

    private func requestMicrophone() async {
        microphone = await checker.requestMicrophone()
        if microphone == .authorized { grantedHere.insert(.microphone) }
        Logger.permissions.debug("Microphone permission: \(String(describing: self.microphone), privacy: .public)")
    }

    private func requestScreenRecording() async {
        screenRecording = await checker.requestScreenRecording()
        if screenRecording == .authorized { grantedHere.insert(.screenRecording) }
        Logger.permissions.debug("Screen recording permission: \(String(describing: self.screenRecording), privacy: .public)")
    }

    private func requestSystemAudioRecording() async {
        systemAudioRecording = await checker.requestSystemAudioRecording()
        if systemAudioRecording == .authorized { grantedHere.insert(.systemAudioRecording) }
        Logger.permissions.info("System Audio Recording permission: \(String(describing: self.systemAudioRecording), privacy: .public)")
    }

    private func requestCalendar() async {
        calendar = await checker.requestCalendar()
        Logger.permissions.debug("Calendar permission: \(String(describing: self.calendar), privacy: .public)")
    }

    private func requestNotifications() async {
        notifications = await checker.requestNotifications()
        Logger.permissions.debug("Notifications permission: \(String(describing: self.notifications), privacy: .public)")
    }
}
