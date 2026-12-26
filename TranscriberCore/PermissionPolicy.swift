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
    case calendar
    case notifications

    /// The one system permission behind this purpose.
    public var item: PermissionItem {
        switch self {
        case .microphone: return .microphone
        case .systemAudioRecording: return .systemAudioRecording
        case .screenRecording: return .screenRecording
        case .calendar: return .calendar
        case .notifications: return .notifications
        }
    }

    public var displayName: String {
        switch self {
        case .microphone: return "Microphone"
        case .systemAudioRecording: return "System Audio Recording"
        case .screenRecording: return "Screen Recording"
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
        case .calendar, .notifications: return nil
        }
    }
}

/// A TCC item as System Settings lists it. Two purposes may share one later (the screenshot feature's Screen
/// Recording, docs/specs/meeting-screenshots.md §3.3, lands with that feature).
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

public enum PermissionPlan {

    /// The rows onboarding shows, mandatory first: what the capture method needs, then the optional ones.
    public static func onboardingRows(source: SystemAudioSource) -> [PermissionPlanRow] {
        CaptureReadiness.required(for: source).map { PermissionPlanRow(kind: $0.kind, tier: .mandatory) }
            + [PermissionKind.calendar, .notifications].map { PermissionPlanRow(kind: $0, tier: .optional) }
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
    ///   Calendar and notifications wait for idle (a prompt can sit over a shared screen, and System Settings'
    ///   "Quit & Reopen" would stop the recording).
    public static func mayRequest(
        _ kind: PermissionKind,
        origin: PermissionRequestOrigin,
        activity: PermissionActivity,
        source: SystemAudioSource
    ) -> Bool {
        if origin == .automatic { return false }
        if activity == .idle { return true }
        // Screen Recording's grant makes macOS offer "Quit & Reopen", which would stop the recording: after it.
        if kind.item == .screenRecording { return false }
        guard origin == .repairWindow, let capture = kind.capturePermission else { return false }
        return CaptureReadiness.required(for: source).contains(capture)
    }

    /// Whether the launch may touch the recordings folder before onboarding. It may not: on a fresh install the
    /// Documents folder's prompt would appear before Setup has shown which folder it is for (Setup's Continue
    /// asks, with the folder on screen).
    public static func mayTouchRecordingsFolderAtLaunch(onboarded: Bool) -> Bool { onboarded }
}

/// A summary endpoint and macOS 15+'s Local Network privacy: macOS asks before Parley's first connection to an
/// address on the local network (loopback never asks). Whether a NAME is on the local network is known only once it
/// resolves (`nas.lan`, `*.home.arpa`, a public name with a private address), so every endpoint that is not loopback
/// is reached once on Settings' Save — while Parley is idle — and the prompt, if any, appears there, not after a
/// meeting when its summary runs.
public enum LocalNetworkEndpoint {

    public enum Probe: Equatable, Sendable {
        /// Loopback, or nothing to reach: no prompt can come.
        case none
        /// Reach it now (Parley is idle).
        case now
        /// Parley records, starts or transcribes: reach it at the next return to idle, never mid-call.
        case whenIdle
    }

    public static func probe(endpoint: String, activity: PermissionActivity) -> Probe {
        guard host(of: endpoint) != nil, !isLoopback(endpoint) else { return .none }
        return activity == .idle ? .now : .whenIdle
    }

    /// What a Save does about the check. `endpoint` is the saved endpoint while summaries are on (nil when they are
    /// off), `changed` whether the Save changed it or turned summaries on. A probe owed by an earlier busy Save is
    /// cleared by any Save that leaves nothing to reach, and replaced by one that owes another.
    public enum SaveAction: Equatable, Sendable {
        case nothing
        case clearOwed
        /// Reach it now (clears anything owed).
        case reachNow
        /// Parley is busy: owed to the next launch, never fired at a return to idle (that is when the rename dialog
        /// and the summary come up).
        case owe(String)
    }

    public static func onSave(endpoint: String?, changed: Bool, activity: PermissionActivity) -> SaveAction {
        guard let endpoint else { return .clearOwed }
        guard changed else { return .nothing }
        switch probe(endpoint: endpoint, activity: activity) {
        case .none: return .clearOwed
        case .now: return .reachNow
        case .whenIdle: return .owe(endpoint)
        }
    }

    public enum LaunchAction: Equatable, Sendable { case nothing, clearOwed, reach }

    /// The launch's check of a probe owed: reached only after onboarding, while Parley is idle, and only for the
    /// endpoint still configured (summaries on); an owed probe for anything else is dropped.
    public static func atLaunch(owed: String?, current: String?, activity: PermissionActivity, onboarded: Bool) -> LaunchAction {
        guard let owed else { return .nothing }
        guard owed == current, probe(endpoint: owed, activity: .idle) != .none else { return .clearOwed }
        return onboarded && activity == .idle ? .reach : .nothing
    }

    /// Whether the address is certainly on the local network (the field's caption). A name that resolves to a
    /// private address is not seen here; the probe on Save covers it.
    public static func needsPermission(_ endpoint: String) -> Bool {
        guard let bare = host(of: endpoint), !isLoopback(endpoint) else { return false }
        if let v4 = ipv4(bare) { return isLocalIPv4(v4) }
        if bare.contains(":") { return isLocalIPv6(bare) }
        if localSuffixes.contains(where: { bare.hasSuffix($0) }) { return true }
        // A single label resolves on the LAN (search domains), never the internet.
        return !bare.contains(".")
    }

    /// Names reserved or conventional for private networks (RFC 6762 `.local`, RFC 8375 `.home.arpa`, ICANN's
    /// `.internal`, and the common router defaults).
    static let localSuffixes = [".local", ".home.arpa", ".internal", ".lan", ".home", ".localdomain", ".corp", ".intranet"]

    public static func isLoopback(_ endpoint: String) -> Bool {
        guard let bare = host(of: endpoint) else { return false }
        if bare == "localhost" || bare.hasSuffix(".localhost") || bare == "::1" { return true }
        if let v4 = ipv4(bare) { return v4[0] == 127 }
        return false
    }

    /// The endpoint's host, lowercased and without IPv6 brackets; nil when there is none.
    static func host(of endpoint: String) -> String? {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "http://" + trimmed
        guard let host = URLComponents(string: withScheme)?.host?.lowercased(), !host.isEmpty else { return nil }
        return host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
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
        case (10, _): return true
        case (172, 16...31): return true
        case (192, 168): return true
        case (169, 254): return true             // link-local
        default: return false
        }
    }

    private static func isLocalIPv6(_ host: String) -> Bool {
        let first = host.split(separator: ":", omittingEmptySubsequences: true).first.map(String.init) ?? ""
        guard let value = UInt16(first, radix: 16), host.first != ":" else { return false }
        if value & 0xFFC0 == 0xFE80 { return true }   // fe80::/10 link-local
        if value & 0xFE00 == 0xFC00 { return true }   // fc00::/7 unique local
        return false
    }
}
