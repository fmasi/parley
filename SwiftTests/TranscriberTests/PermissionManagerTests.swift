import Testing
import Foundation
@testable import TranscriberCore

struct PermissionManagerTests {

    // MARK: - PermissionStatus

    @Test func authorizedIsGranted() {
        #expect(PermissionStatus.authorized.isGranted == true)
    }

    @Test func notDeterminedIsNotGranted() {
        #expect(PermissionStatus.notDetermined.isGranted == false)
    }

    @Test func deniedIsNotGranted() {
        #expect(PermissionStatus.denied.isGranted == false)
    }

    // MARK: - allRequiredGranted
    // These tests are async because screenRecording and notifications
    // require async checks — init leaves them as .notDetermined.

    @Test func allRequiredGrantedWhenBothAuthorized() async {
        let checker = MockPermissionChecker(
            microphone: .authorized,
            screenRecording: .authorized,
            calendar: .notDetermined,
            notifications: .notDetermined
        )
        let manager = PermissionManager(checker: checker)
        await manager.checkAll()
        #expect(manager.allRequiredGranted == true)
    }

    @Test func allRequiredNotGrantedWhenMicMissing() async {
        let checker = MockPermissionChecker(
            microphone: .notDetermined,
            screenRecording: .authorized,
            calendar: .authorized,
            notifications: .authorized
        )
        let manager = PermissionManager(checker: checker)
        await manager.checkAll()
        #expect(manager.allRequiredGranted == false)
    }

    @Test func allRequiredNotGrantedWhenScreenRecordingMissing() async {
        let checker = MockPermissionChecker(
            microphone: .authorized,
            screenRecording: .denied,
            calendar: .authorized,
            notifications: .authorized
        )
        let manager = PermissionManager(checker: checker)
        await manager.checkAll()
        #expect(manager.allRequiredGranted == false)
    }

    @Test func allRequiredNotGrantedWhenBothMissing() async {
        let checker = MockPermissionChecker(
            microphone: .notDetermined,
            screenRecording: .notDetermined,
            calendar: .notDetermined,
            notifications: .notDetermined
        )
        let manager = PermissionManager(checker: checker)
        await manager.checkAll()
        #expect(manager.allRequiredGranted == false)
    }

    // MARK: - checkAll

    @Test func checkAllUpdatesAllStatuses() async {
        let checker = MockPermissionChecker(
            microphone: .authorized,
            screenRecording: .authorized,
            calendar: .denied,
            notifications: .authorized
        )
        let manager = PermissionManager(checker: checker)
        await manager.checkAll()

        #expect(manager.microphone == .authorized)
        #expect(manager.screenRecording == .authorized)
        #expect(manager.calendar == .denied)
        #expect(manager.notifications == .authorized)
    }

    @Test func checkAllWithNothingGranted() async {
        let checker = MockPermissionChecker(
            microphone: .notDetermined,
            screenRecording: .notDetermined,
            calendar: .notDetermined,
            notifications: .notDetermined
        )
        let manager = PermissionManager(checker: checker)
        await manager.checkAll()

        #expect(manager.microphone == .notDetermined)
        #expect(manager.screenRecording == .notDetermined)
        #expect(manager.calendar == .notDetermined)
        #expect(manager.notifications == .notDetermined)
        #expect(manager.allRequiredGranted == false)
    }

    // MARK: - #220: requirements follow the system-audio source

    @Test func tapSourceRequiresSystemAudioNotScreenRecording() async {
        let checker = SourceAwareMockChecker(
            microphone: .authorized, screenRecording: .authorized, systemAudio: .notDetermined
        )
        let manager = PermissionManager(checker: checker)
        manager.systemAudioSource = .coreAudioTap
        await manager.checkAll()
        #expect(manager.systemAudioRecording == .notDetermined)
        #expect(manager.missingRequired == [.systemAudioRecording])
        #expect(manager.allRequiredGranted == false)
    }

    @Test func tapSourceIsReadyWithoutScreenRecording() async {
        let checker = SourceAwareMockChecker(
            microphone: .authorized, screenRecording: .notDetermined, systemAudio: .authorized
        )
        let manager = PermissionManager(checker: checker)
        manager.systemAudioSource = .coreAudioTap
        await manager.checkAll()
        #expect(manager.allRequiredGranted == true)
    }

    @Test func sckSourceIgnoresSystemAudioRecording() async {
        let checker = SourceAwareMockChecker(
            microphone: .authorized, screenRecording: .authorized, systemAudio: .denied
        )
        let manager = PermissionManager(checker: checker)
        await manager.checkAll()   // default source is SCK
        #expect(manager.missingRequired.isEmpty)
    }

    /// The SCK path never needs the helper round-trip for System Audio Recording.
    @Test func sckSourceDoesNotQuerySystemAudio() async {
        let checker = SourceAwareMockChecker(
            microphone: .authorized, screenRecording: .authorized, systemAudio: .denied
        )
        let manager = PermissionManager(checker: checker)
        await manager.checkAll()
        #expect(checker.systemAudioQueries.value == 0)
    }

    // MARK: - PR #222 review: refresh what a window lists, without touching the configured source

    @Test func refreshingSpecificPermissionsChecksOnlyThose() async {
        let checker = SourceAwareMockChecker(
            microphone: .authorized, screenRecording: .authorized, systemAudio: .denied
        )
        let manager = PermissionManager(checker: checker)
        await manager.refresh([.systemAudioRecording])
        #expect(manager.systemAudioRecording == .denied)
        #expect(checker.systemAudioQueries.value == 1)
        #expect(manager.screenRecording == .notDetermined)   // not asked, so untouched
    }

    /// A repair window for the running tap must not repoint the Settings/Setup rows at the tap.
    @Test func refreshingDoesNotChangeTheConfiguredSource() async {
        let checker = SourceAwareMockChecker(
            microphone: .authorized, screenRecording: .authorized, systemAudio: .authorized
        )
        let manager = PermissionManager(checker: checker)
        manager.systemAudioSource = .screenCaptureKit
        await manager.refresh([.microphone, .systemAudioRecording])
        #expect(manager.systemAudioSource == .screenCaptureKit)
        #expect(manager.status(of: .systemAudioRecording) == .authorized)
    }

    @Test func requestSystemAudioUpdatesStatus() async {
        let checker = SourceAwareMockChecker(
            microphone: .authorized, screenRecording: .authorized, systemAudio: .authorized
        )
        let manager = PermissionManager(checker: checker)
        manager.systemAudioSource = .coreAudioTap
        await manager.request(.systemAudioRecording, origin: .onboarding)
        #expect(manager.systemAudioRecording == .authorized)
    }

    // MARK: - No surprise prompts (permission sweep)

    @Test("nothing requests a permission while Parley records, starts or transcribes")
    func noRequestWhileBusy() async {
        let checker = CountingRequestChecker()
        let manager = PermissionManager(checker: checker)
        manager.systemAudioSource = .coreAudioTap
        manager.activity = { .busy }
        for kind in PermissionKind.allCases {
            for origin in [PermissionRequestOrigin.onboarding, .settings, .menuBanner, .automatic] {
                let asked = await manager.request(kind, origin: origin)
                #expect(!asked, "\(kind) was requested from \(origin) while busy")
            }
        }
        #expect(checker.requests.value == 0)
    }

    @Test("no request without a click, idle or not")
    func automaticNeverRequests() async {
        let checker = CountingRequestChecker()
        let manager = PermissionManager(checker: checker)
        for kind in PermissionKind.allCases {
            #expect(await manager.request(kind, origin: .automatic) == false)
        }
        #expect(checker.requests.value == 0)
    }

    @Test func aClickWhileIdleRequestsAndTheScreenshotPurposeAsksScreenRecording() async {
        let checker = CountingRequestChecker()
        let manager = PermissionManager(checker: checker)
        #expect(await manager.request(.screenshotScreenRecording, origin: .onboarding))
        #expect(checker.screenRequests.value == 1)
        #expect(manager.status(for: .screenshotScreenRecording) == .authorized)
        #expect(manager.status(for: .screenRecording) == .authorized)
    }

    @Test("the repair window may still ask for what the running recording needs")
    func repairWindowMayAskWhileRecording() async {
        let checker = CountingRequestChecker()
        let manager = PermissionManager(checker: checker)
        manager.systemAudioSource = .coreAudioTap
        manager.activity = { .busy }
        #expect(await manager.request(.systemAudioRecording, origin: .repairWindow))
        #expect(await manager.request(.calendar, origin: .repairWindow) == false)
        #expect(checker.requests.value == 1)
    }

    @Test("the capture's own refusal outranks a cached preflight")
    func captureDeclinedMarksTheItemOff() async {
        let manager = PermissionManager(checker: CountingRequestChecker())
        await manager.checkAll()
        #expect(manager.status(for: .screenshotScreenRecording) == .authorized)
        manager.noteCaptureDeclined(.screenRecording)
        #expect(manager.status(for: .screenshotScreenRecording) == .denied)
    }

    @Test func launchReportReadsTheSkips() async {
        let manager = PermissionManager(checker: MockPermissionChecker(
            microphone: .authorized, screenRecording: .notDetermined, calendar: .notDetermined, notifications: .authorized))
        manager.systemAudioSource = .coreAudioTap
        await manager.checkAll()
        manager.skipped = [.calendar]
        let report = manager.launchReport(screenshots: true)
        #expect(report.missingMandatory.isEmpty)
        #expect(report.missingOptional == [.screenshotScreenRecording])
        #expect(report.skippedOptional == [.calendar])
    }
}

/// Counts every system request it is asked to make; every check answers granted.
struct CountingRequestChecker: PermissionChecking {
    let requests = Counter()
    let screenRequests = Counter()

    func checkMicrophone() -> PermissionStatus { .authorized }
    func checkScreenRecording() async -> PermissionStatus { .authorized }
    func checkCalendar() -> PermissionStatus { .authorized }
    func checkNotifications() async -> PermissionStatus { .authorized }
    func checkSystemAudioRecording() async -> PermissionStatus { .authorized }

    func requestMicrophone() async -> PermissionStatus { requests.increment(); return .authorized }
    func requestScreenRecording() async -> PermissionStatus { requests.increment(); screenRequests.increment(); return .authorized }
    func requestCalendar() async -> PermissionStatus { requests.increment(); return .authorized }
    func requestNotifications() async -> PermissionStatus { requests.increment(); return .authorized }
    func requestSystemAudioRecording() async -> PermissionStatus { requests.increment(); return .authorized }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    func increment() { lock.lock(); n += 1; lock.unlock() }
}

struct SourceAwareMockChecker: PermissionChecking {
    var microphone: PermissionStatus
    var screenRecording: PermissionStatus
    var systemAudio: PermissionStatus
    let systemAudioQueries = Counter()

    func checkMicrophone() -> PermissionStatus { microphone }
    func checkScreenRecording() async -> PermissionStatus { screenRecording }
    func checkCalendar() -> PermissionStatus { .notDetermined }
    func checkNotifications() async -> PermissionStatus { .notDetermined }
    func checkSystemAudioRecording() async -> PermissionStatus {
        systemAudioQueries.increment()
        return systemAudio
    }

    func requestMicrophone() async -> PermissionStatus { microphone }
    func requestScreenRecording() async -> PermissionStatus { screenRecording }
    func requestCalendar() async -> PermissionStatus { .notDetermined }
    func requestNotifications() async -> PermissionStatus { .notDetermined }
    func requestSystemAudioRecording() async -> PermissionStatus { systemAudio }
}

// MARK: - Mock

struct MockPermissionChecker: PermissionChecking {
    var microphone: PermissionStatus
    var screenRecording: PermissionStatus
    var calendar: PermissionStatus
    var notifications: PermissionStatus

    func checkMicrophone() -> PermissionStatus { microphone }
    func checkScreenRecording() async -> PermissionStatus { screenRecording }
    func checkCalendar() -> PermissionStatus { calendar }
    func checkNotifications() async -> PermissionStatus { notifications }

    func requestMicrophone() async -> PermissionStatus { microphone }
    func requestScreenRecording() async -> PermissionStatus { screenRecording }
    func requestCalendar() async -> PermissionStatus { calendar }
    func requestNotifications() async -> PermissionStatus { notifications }
}
