import Foundation

/// The narrow permission seam meeting screenshots need (#209, spec §3.3). The app-wide permission sweep (onboarding's
/// optional tier, the launch check, the remembered Skip) is another branch's work; this is what screenshots read from it,
/// and where the two meet when they merge:
///
/// - `PermissionTier` / `OptionalPermissions.tier`: one TCC item (Screen Recording), two purposes — mandatory for
///   `system_audio_source: sck`, optional for screenshots. Onboarding shows it once, in the strictest tier that applies.
/// - `ScreenshotPermissionReading`: a status the screenshot controller reads at a press WITHOUT prompting, and a way to
///   feed it the capture's own `userDeclined` error, so a stale cached answer is corrected (gotcha 70).
///
/// Nothing here requests a permission. Screenshots request Screen Recording only through `ScreenshotPermissionFallback`
/// (`mayRequest`: idle only).
public enum PermissionTier: String, Equatable, Sendable {
    /// Gates onboarding's Continue; missing at launch, the repair window opens.
    case mandatory
    /// Never gates Continue; a Skip is remembered; missing at launch, no window — the menu and Settings say so.
    case optional
}

/// The permissions that are optional for some purpose.
public enum OptionalPermissions: Sendable {
    /// Screen Recording, for screenshots.
    case screenshotScreenRecording

    /// The TCC permission it is.
    public var permission: CapturePermission {
        switch self {
        case .screenshotScreenRecording: return .screenRecording
        }
    }

    /// The tier this permission has with this configuration: mandatory when the recording itself needs it (the legacy
    /// ScreenCaptureKit source), optional when only screenshots do, nil when nothing needs it.
    public func tier(source: SystemAudioSource, screenshotsOn: Bool) -> PermissionTier? {
        switch self {
        case .screenshotScreenRecording:
            if CaptureReadiness.required(for: source).contains(.screenRecording) { return .mandatory }
            return screenshotsOn ? .optional : nil
        }
    }
}

/// What the screenshot controller reads of Screen Recording, and tells back.
@MainActor
public protocol ScreenshotPermissionReading: AnyObject {
    /// The last known status; never prompts, never blocks.
    var screenRecordingForScreenshots: PermissionStatus { get }
    /// A capture failed with `SCStreamError.userDeclined`: the grant is not there, whatever a cached preflight said.
    func noteScreenRecordingDeclinedByCapture()
}

extension PermissionManager: ScreenshotPermissionReading {
    public var screenRecordingForScreenshots: PermissionStatus { screenRecording }

    public func noteScreenRecordingDeclinedByCapture() {
        screenRecording = .denied
    }
}
