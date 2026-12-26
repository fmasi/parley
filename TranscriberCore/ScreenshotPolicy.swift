import Foundation

/// What Parley is doing, as the screenshot policy and the Apple Events commands (§3.7) see it. The app derives it from
/// `AppState.phase`, `RecordingCoordinator.isStartInFlight`, a stop in progress, an import and the naming panel.
public enum ParleyActivity: Equatable, Sendable, CaseIterable {
    case idle
    /// The naming panel is up, before a recording starts.
    case naming
    /// A start is in flight: the capture has not started yet.
    case starting
    case recording
    /// A Stop was accepted; the capture is being torn down.
    case stopping
    case transcribing
    /// "Transcribe a File…" is running (phase transcribing, no recording).
    case importing
}

/// May a press take a screenshot now (§3.2, §5.4), pure. The policy decides before anything is captured or listed; a
/// refused press captures nothing.
public struct ScreenshotPolicy: Sendable {
    /// One shot per second: a held key repeats once, a stuck key or a mouse macro must not fill the disk.
    public static let debounceSeconds: TimeInterval = 1
    /// `screenshot_max_per_recording`'s default.
    public static let defaultMaxPerRecording = 500

    public enum PermissionState: Equatable, Sendable {
        case granted
        /// Not granted, or never asked: the press is refused and nothing is requested (never mid-flow, §3.3).
        case notGranted
    }

    public struct Inputs: Equatable, Sendable {
        public var activity: ParleyActivity
        public var featureOn: Bool
        public var permission: PermissionState
        /// When the last press that was not itself `too_soon` happened (the debounce counts from it).
        public var lastPressAt: Date?
        public var now: Date
        /// Shots already taken in this recording.
        public var taken: Int
        public var maxPerRecording: Int
        /// Free bytes on the recordings volume; nil when unknown (never blocks).
        public var freeBytes: Int?
        public var chunkMinutes: Int

        public init(activity: ParleyActivity, featureOn: Bool, permission: PermissionState, lastPressAt: Date?, now: Date,
                    taken: Int, maxPerRecording: Int, freeBytes: Int?, chunkMinutes: Int) {
            self.activity = activity
            self.featureOn = featureOn
            self.permission = permission
            self.lastPressAt = lastPressAt
            self.now = now
            self.taken = taken
            self.maxPerRecording = maxPerRecording
            self.freeBytes = freeBytes
            self.chunkMinutes = chunkMinutes
        }
    }

    public enum Decision: Equatable, Sendable {
        case take
        case refuse(ScreenshotRefusalReason)
    }

    /// The decision, checks in this order: the feature, the activity, the debounce, the cap, the disk, the permission.
    /// The permission is last so a press that would be refused anyway never counts as "pressed without the grant" for the
    /// after-call offer.
    public static func decide(_ inputs: Inputs) -> Decision {
        guard inputs.featureOn else { return .refuse(.featureOff) }
        switch inputs.activity {
        case .recording: break
        case .idle, .naming, .importing: return .refuse(.notRecording)
        case .starting: return .refuse(.starting)
        case .stopping: return .refuse(.stopping)
        case .transcribing: return .refuse(.transcribing)
        }
        if let last = inputs.lastPressAt, inputs.now.timeIntervalSince(last) < debounceSeconds,
           inputs.now.timeIntervalSince(last) >= 0 {
            return .refuse(.tooSoon)
        }
        if inputs.taken >= max(1, inputs.maxPerRecording) { return .refuse(.atCap) }
        if let free = inputs.freeBytes,
           DiskSpaceCheck.rotationVerdict(freeBytes: free, chunkMinutes: inputs.chunkMinutes, currentlyLow: false) == .low {
            return .refuse(.diskLow)
        }
        guard inputs.permission == .granted else { return .refuse(.screenRecordingNotGranted) }
        return .take
    }
}

/// The one screenshot-specific permission decision (§3.3): whether to show the after-call offer to a user who skipped
/// Screen Recording at onboarding and then pressed the shortcut. Once ever, only while Parley is idle, never during a
/// recording. Pure.
public enum ScreenshotPermissionFallback {
    public struct Inputs: Equatable, Sendable {
        public var activity: ParleyActivity
        /// A press in the recording that just ended was refused for the missing grant.
        public var pressedWithoutGrant: Bool
        /// Screen Recording is granted now (nothing to offer).
        public var granted: Bool
        /// `screenshot_permission_offered`.
        public var offeredBefore: Bool
        /// A start is in flight (counts as not idle).
        public var startInFlight: Bool

        public init(activity: ParleyActivity, pressedWithoutGrant: Bool, granted: Bool, offeredBefore: Bool,
                    startInFlight: Bool) {
            self.activity = activity
            self.pressedWithoutGrant = pressedWithoutGrant
            self.granted = granted
            self.offeredBefore = offeredBefore
            self.startInFlight = startInFlight
        }
    }

    public static func shouldOffer(_ inputs: Inputs) -> Bool {
        inputs.activity == .idle && !inputs.startInFlight && inputs.pressedWithoutGrant && !inputs.granted
            && !inputs.offeredBefore
    }

    /// May Screen Recording be requested (`CGRequestScreenCaptureAccess`) for screenshots now: only while idle and no start
    /// is in flight. The Settings Grant… button and the after-call offer both ask this first.
    public static func mayRequest(activity: ParleyActivity, startInFlight: Bool) -> Bool {
        activity == .idle && !startInFlight
    }

    public static let offerTitle = "Allow Screen Recording for screenshots?"
    public static let offerMessage = "You pressed the screenshot shortcut, but Screen Recording is off. Allow it now?"
    public static let allowButton = "Allow"
    public static let notNowButton = "Not now"
}
