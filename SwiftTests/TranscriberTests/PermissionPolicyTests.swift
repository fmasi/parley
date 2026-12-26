import Foundation
import Testing
@testable import TranscriberCore

/// The permission sweep (docs/permissions.md): every permission set up at onboarding, checked at launch, and never
/// prompted mid-flow.
struct PermissionPlanTests {

    @Test func tapOnboardingAsksMicAndSystemAudioAndOffersTheOptionalOnes() {
        let rows = PermissionPlan.onboardingRows(source: .coreAudioTap, screenshots: false)
        #expect(rows == [
            PermissionPlanRow(kind: .microphone, tier: .mandatory),
            PermissionPlanRow(kind: .systemAudioRecording, tier: .mandatory),
            PermissionPlanRow(kind: .calendar, tier: .optional),
            PermissionPlanRow(kind: .notifications, tier: .optional),
        ])
    }

    @Test func screenshotsAddAnOptionalScreenRecordingRowForATapUser() {
        let rows = PermissionPlan.onboardingRows(source: .coreAudioTap, screenshots: true)
        #expect(rows.last == PermissionPlanRow(kind: .screenshotScreenRecording, tier: .optional))
        #expect(!rows.contains { $0.kind == .screenRecording }, "Screen Recording is never mandatory for the tap")
    }

    @Test func screenCaptureKitShowsScreenRecordingOnceInItsStrictestTier() {
        let rows = PermissionPlan.onboardingRows(source: .screenCaptureKit, screenshots: true)
        let screen = rows.filter { $0.kind.item == .screenRecording }
        #expect(screen == [PermissionPlanRow(kind: .screenRecording, tier: .mandatory)])
    }

    @Test func theTapNeverRequiresScreenRecording() {
        #expect(!CaptureReadiness.required(for: .coreAudioTap).contains(.screenRecording))
    }

    @Test func everyPurposeMapsToOneSystemItem() {
        #expect(PermissionKind.screenshotScreenRecording.item == .screenRecording)
        #expect(PermissionKind.screenRecording.item == .screenRecording)
        #expect(PermissionKind.screenshotScreenRecording.capturePermission == nil)
        for capture in CapturePermission.allCases { #expect(capture.kind.capturePermission == capture) }
        for kind in PermissionKind.allCases { #expect(!kind.why.isEmpty) }
    }

    @Test func launchReportSplitsMandatoryOptionalAndSkipped() {
        let rows = PermissionPlan.onboardingRows(source: .coreAudioTap, screenshots: true)
        let status: (PermissionKind) -> PermissionStatus = { kind in
            switch kind {
            case .microphone: return .authorized
            case .systemAudioRecording: return .notDetermined
            case .calendar: return .denied
            case .notifications: return .authorized
            case .screenRecording, .screenshotScreenRecording: return .notDetermined
            }
        }
        let report = PermissionPlan.launchReport(rows: rows, status: status, skipped: [.screenshotScreenRecording])
        #expect(report.missingMandatory == [.systemAudioRecording])
        #expect(report.missingOptional == [.calendar])
        #expect(report.skippedOptional == [.screenshotScreenRecording])
    }

    @Test func storedSkipsAreReadTolerantly() {
        #expect(PermissionPlan.skipped(fromStored: ["calendar", "bogus", "screenshotScreenRecording"])
                == [.calendar, .screenshotScreenRecording])
        #expect(PermissionPlan.skipped(fromStored: []).isEmpty)
    }
}

struct PermissionPromptPolicyTests {

    @Test("no prompt is ever raised without a click: launch, record start and helper reports included")
    func automaticNeverPrompts() {
        for kind in PermissionKind.allCases {
            for activity in [PermissionActivity.idle, .busy] {
                for source in [SystemAudioSource.coreAudioTap, .screenCaptureKit] {
                    #expect(!PermissionPromptPolicy.mayRequest(kind, origin: .automatic, activity: activity, source: source),
                            "\(kind) prompted with no click (\(activity), \(source))")
                }
            }
        }
    }

    @Test func everyClickMayPromptWhileIdle() {
        for kind in PermissionKind.allCases {
            for origin in [PermissionRequestOrigin.onboarding, .settings, .repairWindow, .menuBanner] {
                #expect(PermissionPromptPolicy.mayRequest(kind, origin: origin, activity: .idle, source: .coreAudioTap))
            }
        }
    }

    @Test("while busy, only the repair window, and only for what the recording needs")
    func busyAllowsOnlyTheRecordingsOwnRepair() {
        for kind in PermissionKind.allCases {
            for origin in [PermissionRequestOrigin.onboarding, .settings, .menuBanner] {
                #expect(!PermissionPromptPolicy.mayRequest(kind, origin: origin, activity: .busy, source: .coreAudioTap))
            }
        }
        #expect(PermissionPromptPolicy.mayRequest(.microphone, origin: .repairWindow, activity: .busy, source: .coreAudioTap))
        #expect(PermissionPromptPolicy.mayRequest(.systemAudioRecording, origin: .repairWindow, activity: .busy, source: .coreAudioTap))
        #expect(!PermissionPromptPolicy.mayRequest(.screenRecording, origin: .repairWindow, activity: .busy, source: .coreAudioTap))
        #expect(PermissionPromptPolicy.mayRequest(.screenRecording, origin: .repairWindow, activity: .busy, source: .screenCaptureKit))
        for optional in [PermissionKind.calendar, .notifications, .screenshotScreenRecording] {
            #expect(!PermissionPromptPolicy.mayRequest(optional, origin: .repairWindow, activity: .busy, source: .screenCaptureKit))
        }
    }

    @Test func activityIsBusyWhileAStartIsInFlight() {
        #expect(PermissionActivity.of(isIdle: true, startInFlight: false) == .idle)
        #expect(PermissionActivity.of(isIdle: true, startInFlight: true) == .busy)
        #expect(PermissionActivity.of(isIdle: false, startInFlight: false) == .busy)
    }

    @Test func theLaunchLeavesTheRecordingsFolderAloneBeforeOnboarding() {
        #expect(!PermissionPromptPolicy.mayTouchRecordingsFolderAtLaunch(onboarded: false))
        #expect(PermissionPromptPolicy.mayTouchRecordingsFolderAtLaunch(onboarded: true))
    }
}

struct CaptureStartGateTests {

    @Test("a required permission never asked for holds the start: the capture would prompt")
    func unaskedHoldsTheStart() {
        let gate = CaptureReadiness.startGate(source: .coreAudioTap) { $0 == .microphone ? .authorized : .notDetermined }
        #expect(gate == .grantFirst([.systemAudioRecording]))
        let both = CaptureReadiness.startGate(source: .screenCaptureKit) { _ in .notDetermined }
        #expect(both == .grantFirst([.microphone, .screenRecording]))
    }

    @Test("a denied permission raises no prompt: the start goes ahead and the repair window says what is off")
    func deniedDoesNotHold() {
        #expect(CaptureReadiness.startGate(source: .coreAudioTap) { _ in .denied } == .proceed)
        #expect(CaptureReadiness.startGate(source: .coreAudioTap) { _ in .authorized } == .proceed)
    }

    @Test("Screen Recording never asked for does not hold a tap start")
    func screenRecordingIsNotTheTapsBusiness() {
        let gate = CaptureReadiness.startGate(source: .coreAudioTap) { $0 == .screenRecording ? .notDetermined : .authorized }
        #expect(gate == .proceed)
    }
}

struct LocalNetworkEndpointTests {

    @Test(arguments: [
        "http://192.168.1.20:1234", "192.168.1.20:1234", "http://10.0.0.5/v1", "http://172.16.0.1",
        "http://172.31.255.255:8080", "http://169.254.10.10", "http://studio.local:1234", "http://mybox:1234",
        "http://[fe80::1]:1234", "http://[fd12:3456::1]/v1",
    ])
    func localNetworkAddressesNeedThePermission(_ endpoint: String) {
        #expect(LocalNetworkEndpoint.needsPermission(endpoint))
    }

    @Test(arguments: [
        "http://127.0.0.1:1234", "http://localhost:1234", "localhost:1234", "http://[::1]:1234",
        "https://api.openai.com/v1", "http://172.32.0.1", "http://8.8.8.8", "", "   ", "not a url ::",
    ])
    func loopbackAndInternetDoNot(_ endpoint: String) {
        #expect(!LocalNetworkEndpoint.needsPermission(endpoint))
    }
}
