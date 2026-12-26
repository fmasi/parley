import Foundation

/// Every macOS permission Parley asks for, by purpose (docs/permissions.md). The owner's rule: no
/// surprise prompts. Each one is set up at onboarding (mandatory ones required, optional ones offered
/// and skippable), checked at every launch, and never asked for in the middle of a flow — a call, a
/// recording's start, a re-detect, a summary, an export, an agent's read.
public enum PermissionKind: String, CaseIterable, Sendable {
    case microphone
    /// `kTCCServiceAudioCapture`, the Core Audio tap's (#220).
    case systemAudioRecording
    /// Screen Recording for the legacy ScreenCaptureKit audio path (#221).
    case screenRecording
    /// Screen Recording for screenshots during a meeting (docs/specs/meeting-screenshots.md §3.3): the
    /// same TCC item as `screenRecording`, another purpose, always optional.
    case screenshotScreenRecording
    case calendar
    case notifications

    /// The one system permission behind this purpose.
    public var item: PermissionItem {
        switch self {
        case .microphone: return .microphone
        case .systemAudioRecording: return .systemAudioRecording
        case .screenRecording, .screenshotScreenRecording: return .screenRecording
        case .calendar: return .calendar
        case .notifications: return .notifications
        }
    }

    public var displayName: String {
        switch self {
        case .microphone: return "Microphone"
        case .systemAudioRecording: return "System Audio Recording"
        case .screenRecording: return "Screen Recording"
        case .screenshotScreenRecording: return "Screenshots"
        case .calendar: return "Calendar"
        case .notifications: return "Notifications"
        }
    }

    /// The one line of why, as onboarding and Settings show it.
    public var why: String {
        switch self {
        case .microphone: return "Record your voice during meetings"
        case .systemAudioRecording: return "Capture the other side of calls and meetings"
        case .screenRecording: return "Capture system audio from meeting apps"
        case .screenshotScreenRecording: return "Lets your screenshot shortcut save the call window. Skip if you don't need it."
        case .calendar: return "Suggest recording name from current meeting"
        case .notifications: return "Alert you when transcription finishes"
        }
    }

    /// The recording permission this is, when it is one.
    public var capturePermission: CapturePermission? {
        switch self {
        case .microphone: return .microphone
        case .systemAudioRecording: return .systemAudioRecording
        case .screenRecording: return .screenRecording
        case .screenshotScreenRecording, .calendar, .notifications: return nil
        }
    }
}

/// A TCC item as System Settings lists it. Two purposes can share one (Screen Recording).
public enum PermissionItem: String, CaseIterable, Sendable {
    case microphone, systemAudioRecording, screenRecording, calendar, notifications
}

extension CapturePermission {
    public var kind: PermissionKind {
        switch self {
        case .microphone: return .microphone
        case .systemAudioRecording: return .systemAudioRecording
        case .screenRecording: return .screenRecording
        }
    }
}

public enum PermissionTier: String, Sendable {
    /// Recording needs it: onboarding's Continue waits for it, the launch check repairs it.
    case mandatory
    /// Offered once at onboarding with a Skip, never gating anything; the launch check reports it without a window.
    case optional
}

public struct PermissionPlanRow: Equatable, Sendable {
    public let kind: PermissionKind
    public let tier: PermissionTier
    public init(kind: PermissionKind, tier: PermissionTier) { self.kind = kind; self.tier = tier }
}

/// Whether the screenshot feature has shipped (docs/specs/meeting-screenshots.md). Until it has, onboarding does
/// not ask for Screen Recording on its behalf: a grant for a feature that does not exist yet is a surprise of its
/// own. The screenshot builder turns this on (or replaces it with the `screenshots` config key).
public enum ScreenshotPermission {
    public static let featureShipped = false
}

public enum PermissionPlan {

    /// The rows onboarding shows, mandatory first. One TCC item appears once, in the strictest tier that applies
    /// (spec §3.3: Screen Recording is mandatory on ScreenCaptureKit and optional for screenshots).
    public static func onboardingRows(source: SystemAudioSource, screenshots: Bool) -> [PermissionPlanRow] {
        var rows = CaptureReadiness.required(for: source).map { PermissionPlanRow(kind: $0.kind, tier: .mandatory) }
        var optional: [PermissionKind] = [.calendar, .notifications]
        if screenshots, !rows.contains(where: { $0.kind.item == .screenRecording }) {
            optional.append(.screenshotScreenRecording)
        }
        rows += optional.map { PermissionPlanRow(kind: $0, tier: .optional) }
        return rows
    }

    /// What the launch check found: the mandatory gaps (the repair window's) and the optional ones (no window;
    /// the menu and Settings read them), skipped ones apart.
    public struct LaunchReport: Equatable, Sendable {
        public let missingMandatory: [CapturePermission]
        public let missingOptional: [PermissionKind]
        public let skippedOptional: [PermissionKind]
    }

    public static func launchReport(
        rows: [PermissionPlanRow],
        status: (PermissionKind) -> PermissionStatus,
        skipped: Set<PermissionKind>
    ) -> LaunchReport {
        let missing = rows.filter { !status($0.kind).isGranted }
        return LaunchReport(
            missingMandatory: missing.filter { $0.tier == .mandatory }.compactMap(\.kind.capturePermission),
            missingOptional: missing.filter { $0.tier == .optional && !skipped.contains($0.kind) }.map(\.kind),
            skippedOptional: missing.filter { $0.tier == .optional && skipped.contains($0.kind) }.map(\.kind)
        )
    }

    /// The skip list as stored (raw values), tolerant: an unknown name is dropped, never an error.
    public static func skipped(fromStored stored: [String]) -> Set<PermissionKind> {
        Set(stored.compactMap(PermissionKind.init(rawValue:)))
    }
}

/// Who wants a system prompt raised.
public enum PermissionRequestOrigin: String, Sendable {
    /// A click on Grant in the Setup window.
    case onboarding
    /// A click on Grant in Settings → Permissions.
    case settings
    /// A click on Grant in the repair window, which lists only what a recording needs.
    case repairWindow
    /// A click on the menu's "Turn On" for notifications.
    case menuBanner
    /// Anything no click asked for: a check at launch, at a recording's start, on a helper's report.
    case automatic
}

/// What Parley is doing when a prompt would be raised.
public enum PermissionActivity: Equatable, Sendable {
    case idle
    /// Recording, starting one, or transcribing.
    case busy

    public static func of(isIdle: Bool, startInFlight: Bool) -> PermissionActivity {
        isIdle && !startInFlight ? .idle : .busy
    }
}

/// The one rule every system prompt goes through (no surprise prompts).
public enum PermissionPromptPolicy {

    /// Whether a system prompt for `kind` may be raised now.
    ///
    /// - Never without a click: no check, launch or capture report raises one by itself (it opens the repair
    ///   window, whose Grant is the click).
    /// - Never while Parley records, starts or transcribes, from anywhere but the repair window, and from there only
    ///   for a permission the recording needs right now: that window is the user fixing their recording on purpose.
    ///   Calendar, notifications and screenshots wait for idle (spec §3.3: a prompt can sit over a shared screen,
    ///   and System Settings' "Quit & Reopen" would stop the recording).
    public static func mayRequest(
        _ kind: PermissionKind,
        origin: PermissionRequestOrigin,
        activity: PermissionActivity,
        source: SystemAudioSource
    ) -> Bool {
        if origin == .automatic { return false }
        if activity == .idle { return true }
        guard origin == .repairWindow, let capture = kind.capturePermission else { return false }
        return CaptureReadiness.required(for: source).contains(capture)
    }

    /// Whether the launch may touch the recordings folder before onboarding. It may not: on a fresh install the
    /// Documents folder's prompt would appear before Setup has shown which folder it is for (Setup's Continue
    /// asks, with the folder on screen).
    public static func mayTouchRecordingsFolderAtLaunch(onboarded: Bool) -> Bool { onboarded }
}

extension CaptureReadiness {

    public enum StartGate: Equatable, Sendable {
        case proceed
        /// Capture would raise these permissions' system prompts at the start: the repair window asks first,
        /// and the recording starts once they are granted.
        case grantFirst([CapturePermission])
    }

    /// Whether a recording may start now without a system prompt appearing at its start. A permission never asked
    /// for is prompted by the capture itself (the mic's `AVCaptureDeviceInput`, the tap's TCC check, ScreenCaptureKit's
    /// content query), so it is asked first, on a click. A denied one raises no prompt: the recording starts and the
    /// repair window says what is off, as before (#220).
    public static func startGate(
        source: SystemAudioSource,
        status: (CapturePermission) -> PermissionStatus
    ) -> StartGate {
        let unasked = required(for: source).filter { status($0) == .notDetermined }
        return unasked.isEmpty ? .proceed : .grantFirst(unasked)
    }
}

/// Whether a summary endpoint is on the local network, where macOS 15+ asks the user before Parley may connect
/// (Local Network privacy). Loopback never asks. Such an endpoint is reached once on Settings' Save, so the prompt
/// appears there and not after a meeting, when its summary runs.
public enum LocalNetworkEndpoint {

    public static func needsPermission(_ endpoint: String) -> Bool {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let withScheme = trimmed.contains("://") ? trimmed : "http://" + trimmed
        guard let host = URLComponents(string: withScheme)?.host?.lowercased(), !host.isEmpty else { return false }
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        if bare == "localhost" || bare.hasSuffix(".localhost") { return false }
        if let v4 = ipv4(bare) { return isLocalIPv4(v4) }
        if bare.contains(":") { return isLocalIPv6(bare) }
        // A name: `.local` is mDNS (local network); a single label resolves on the LAN, never the internet.
        if bare.hasSuffix(".local") { return true }
        return !bare.contains(".")
    }

    private static func ipv4(_ host: String) -> [Int]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let octets = parts.compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else { return nil }
        return octets
    }

    private static func isLocalIPv4(_ o: [Int]) -> Bool {
        switch (o[0], o[1]) {
        case (127, _): return false              // loopback
        case (10, _): return true
        case (172, 16...31): return true
        case (192, 168): return true
        case (169, 254): return true             // link-local
        default: return false
        }
    }

    private static func isLocalIPv6(_ host: String) -> Bool {
        if host == "::1" { return false }
        let first = host.split(separator: ":", omittingEmptySubsequences: true).first.map(String.init) ?? ""
        guard let value = UInt16(first, radix: 16), host.first != ":" else { return false }
        if value & 0xFFC0 == 0xFE80 { return true }   // fe80::/10 link-local
        if value & 0xFE00 == 0xFC00 { return true }   // fc00::/7 unique local
        return false
    }
}
