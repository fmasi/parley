import Foundation

/// Which streams a recording opens, decided from the permissions at its start (no surprise prompts).
///
/// A recording never waits for a permission: it starts at once with every stream whose permission is granted. A
/// stream whose permission is not granted, never asked for or denied, is NOT opened, because opening it is what makes
/// macOS prompt (the mic's `AVCaptureDeviceInput`, the tap's TCC check, ScreenCaptureKit's content query). The side
/// left out raises its sticky alarm for the whole recording, and the record says it was not captured and why
/// (`CaptureEventKind.streamNotOpened`, `CaptureProvenance.notOpened`). ScreenCaptureKit's preflight cannot tell
/// denied from never asked, so anything but granted leaves it out too.
///
/// The plan holds for the whole recording: a Grant during it does not open the stream mid-call, the next recording
/// has it (docs/permissions.md). Travels to the helper inside `CaptureOptions`.
public struct CaptureStreamPlan: Codable, Equatable, Sendable {

    /// A stream left out, with the permission it lacks and that permission's state then.
    public struct Withheld: Codable, Equatable, Sendable {
        public let track: CaptureTrack
        public let permission: String
        /// `notDetermined` (never asked) or `denied`: the wire words of `SystemAudioRecordingPermission.wireValue`.
        public let status: String

        public init(track: CaptureTrack, permission: CapturePermission, status: PermissionStatus) {
            self.track = track
            self.permission = permission.rawValue
            self.status = SystemAudioRecordingPermission.wireValue(status)
        }

        /// As read back from a `streamNotOpened` event's detail.
        public init(track: CaptureTrack, permission: String, status: String) {
            self.track = track
            self.permission = permission
            self.status = status
        }

        public var capturePermission: CapturePermission? { CapturePermission(rawValue: permission) }

        /// The alarm this side raises while it is left out: the existing sticky one for its track.
        public var alarm: AlarmKind { track == .mic ? .micNotDelivering : .remotePermissionDenied }

        /// "System Audio Recording was never granted" / "Microphone access is denied".
        public var reason: String {
            let name = capturePermission?.displayName ?? permission
            // ScreenCaptureKit's preflight cannot tell denied from never asked: say only what is known.
            if capturePermission == .screenRecording { return "\(name) is not granted" }
            return status == "denied" ? "\(name) is turned off" : "\(name) was never granted"
        }

        /// The alarm's sentence: what is not recorded, why, and that this recording goes on without it.
        public var message: String {
            switch track {
            case .mic:
                return "Your microphone is not being recorded: \(reason). The other side of the call is. "
                    + "Grant it in the permission window; your next recording will include your microphone."
            case .system:
                return "The other side of the call is not being recorded: \(reason). Your microphone is. "
                    + "Grant it in the permission window; your next recording will include the other side."
            }
        }

        /// The detail of the `streamNotOpened` event.
        public var eventDetail: [String: String] { ["track": track.rawValue, "permission": permission, "status": status] }
    }

    public var openMicrophone: Bool
    public var openSystemAudio: Bool
    /// In track order: the mic first.
    public var withheld: [Withheld]

    public init(openMicrophone: Bool = true, openSystemAudio: Bool = true, withheld: [Withheld] = []) {
        self.openMicrophone = openMicrophone
        self.openSystemAudio = openSystemAudio
        self.withheld = withheld
    }

    /// Both streams: what a helper does when told nothing (an older app's options).
    public static let openAll = CaptureStreamPlan()

    /// Nothing can be recorded: the start is refused with `nothingGrantedReply`, never a recording of two empty files.
    public var opensNothing: Bool { !openMicrophone && !openSystemAudio }

    public static let nothingGrantedReply =
        "Parley has no permission to record: grant Microphone and the other side’s permission in the permission window"

    /// The plan for a start with this source. `status` is read only, never requested.
    public static func decide(source: SystemAudioSource, status: (CapturePermission) -> PermissionStatus) -> CaptureStreamPlan {
        var withheld: [Withheld] = []
        let mic = status(.microphone)
        if !mic.isGranted { withheld.append(Withheld(track: .mic, permission: .microphone, status: mic)) }
        let remote = CaptureReadiness.remotePermission(for: source)
        let system = status(remote)
        if !system.isGranted { withheld.append(Withheld(track: .system, permission: remote, status: system)) }
        return CaptureStreamPlan(openMicrophone: mic.isGranted, openSystemAudio: system.isGranted, withheld: withheld)
    }

    /// The helper's plan for a start nobody configured (`configureCapture` not received or not understood): decided
    /// from the helper's own read-only status, never "open both" (which is what would prompt). A status the helper
    /// cannot read (nil: the private SPI missing) counts as granted, as the app's check does.
    public static func helperDefault(source: SystemAudioSource, microphone: PermissionStatus,
                                     systemAudioRecording: PermissionStatus?, screenRecording: Bool) -> CaptureStreamPlan {
        decide(source: source) { permission in
            switch permission {
            case .microphone: return microphone
            case .systemAudioRecording: return systemAudioRecording ?? .authorized
            case .screenRecording: return screenRecording ? .authorized : .notDetermined
            }
        }
    }

    /// Whether the app may start the capture when the helper did not acknowledge this plan. Only a plan that opens
    /// both: a helper that did not take it decides alone, and a plan that leaves a side out must not be second-guessed.
    public var mayStartUnacknowledged: Bool { withheld.isEmpty }

    public static let notAcknowledgedReply =
        "The capture helper did not take this recording's permissions, so it was not started (no prompt can appear). Try again; if it keeps failing, quit and reopen Parley"

    private enum CodingKeys: String, CodingKey { case openMicrophone, openSystemAudio, withheld }

    /// Strict: every key is required, so a half-understood plan is never read as "open everything".
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        openMicrophone = try c.decode(Bool.self, forKey: .openMicrophone)
        openSystemAudio = try c.decode(Bool.self, forKey: .openSystemAudio)
        withheld = try c.decode([Withheld].self, forKey: .withheld)
    }
}

/// What the helper does for each track of a session, from its plan (no surprise prompts): a side left out is never
/// opened, healed or reopened, its liveness verdicts and write checks are dropped (its alarm is up from the start), and
/// a mic switch is refused. Pure, so the helper's rules are tested here; `AudioCaptureService` only asks.
public struct CaptureStreamSession: Equatable, Sendable {
    public let plan: CaptureStreamPlan

    public init(plan: CaptureStreamPlan) { self.plan = plan }

    public enum StartDecision: Equatable, Sendable {
        case proceed
        /// Nothing would be opened: refused with this reply, nothing created.
        case refuse(String)
    }

    public var startDecision: StartDecision { plan.opensNothing ? .refuse(CaptureStreamPlan.nothingGrantedReply) : .proceed }

    public func opens(_ track: CaptureTrack) -> Bool {
        track == .mic ? plan.openMicrophone : plan.openSystemAudio
    }

    /// Liveness verdicts, heals (a mic reopen, the tap's ladder, an SCK restart) and write-progress checks: only for a
    /// track that was opened. A wake re-arms both monitors, so verdicts for the other one still arrive and are dropped.
    public func handlesLiveness(of track: CaptureTrack) -> Bool { opens(track) }
    public func checksWriteProgress(of track: CaptureTrack) -> Bool { opens(track) }
    public func mayHeal(_ track: CaptureTrack) -> Bool { opens(track) }

    /// The tap's permission guard timer runs only for a tap that was opened.
    public func startsTapGuard(source: SystemAudioSource) -> Bool { source == .coreAudioTap && plan.openSystemAudio }

    public enum MicSwitch: Equatable, Sendable {
        case allowed
        /// The mic was left out: opening one now would prompt mid-call.
        case refused(String)
    }

    public var micSwitch: MicSwitch { plan.openMicrophone ? .allowed : .refused(CaptureReplies.microphoneNotGranted) }

    /// The alarms raised at the start, one per side left out, with their sentences.
    public var startAlarms: [(AlarmKind, String)] { plan.withheld.map { ($0.alarm, $0.message) } }

    public static func == (lhs: CaptureStreamSession, rhs: CaptureStreamSession) -> Bool { lhs.plan == rhs.plan }
}
