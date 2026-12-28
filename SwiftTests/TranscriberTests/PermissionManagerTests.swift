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

    @Test func aClickWhileIdleRequests() async {
        let checker = CountingRequestChecker()
        let manager = PermissionManager(checker: checker)
        #expect(await manager.request(.calendar, origin: .onboarding))
        #expect(checker.requests.value == 1)
        #expect(manager.status(for: .calendar) == .authorized)
    }

    @Test("the synchronous answer counts a start in flight as busy, as the async one does")
    func synchronousAnswerFollowsTheActivity() {
        let manager = PermissionManager(checker: CountingRequestChecker())
        #expect(manager.mayRequest(.calendar, origin: .settings, activity: PermissionActivity.of(isIdle: true, startInFlight: false)))
        #expect(!manager.mayRequest(.calendar, origin: .settings, activity: PermissionActivity.of(isIdle: true, startInFlight: true)))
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

    /// Screen Recording's grant brings macOS's Quit & Reopen, which would stop the call: never asked while busy.
    @Test func screenRecordingIsNotAskedWhileRecording() async {
        let checker = CountingRequestChecker()
        let manager = PermissionManager(checker: checker)
        manager.systemAudioSource = .screenCaptureKit
        manager.activity = { .busy }
        #expect(await manager.request(.screenRecording, origin: .repairWindow) == false)
        #expect(checker.requests.value == 0)
        manager.activity = { .idle }
        #expect(await manager.request(.screenRecording, origin: .repairWindow))
    }

    /// The helper's preflight is cached per process (gotcha 70): after a grant this process saw, its stale
    /// "never asked" reads granted. A denial is real and wins.
    @Test func aGrantSeenHereOutlivesAStaleCheck() async {
        let checker = StaleCheckChecker()
        let manager = PermissionManager(checker: checker)
        manager.systemAudioSource = .coreAudioTap
        manager.activity = { .idle }
        await manager.refresh([.systemAudioRecording])
        #expect(manager.systemAudioRecording == .notDetermined)
        await manager.request(.systemAudioRecording, origin: .onboarding)
        await manager.refresh([.systemAudioRecording, .microphone])
        #expect(manager.systemAudioRecording == .authorized)
        #expect(manager.microphone == .notDetermined, "only what was granted here")
        checker.checked.set(.denied)
        await manager.refresh([.systemAudioRecording])
        #expect(manager.systemAudioRecording == .denied)
    }

    @Test func launchReportReadsTheSkips() async {
        let manager = PermissionManager(checker: MockPermissionChecker(
            microphone: .authorized, screenRecording: .notDetermined, calendar: .notDetermined, notifications: .authorized))
        manager.systemAudioSource = .coreAudioTap
        await manager.checkAll()
        manager.skipped = [.calendar]
        let report = manager.launchReport()
        #expect(report.missingMandatory.isEmpty)
        #expect(report.missingOptional.isEmpty)
        #expect(report.skippedOptional == [.calendar])
    }
}

/// Counts every system request it is asked to make; every check answers granted.
struct CountingRequestChecker: PermissionChecking {
    let requests = Counter()

    func checkMicrophone() -> PermissionStatus { .authorized }
    func checkScreenRecording() async -> PermissionStatus { .authorized }
    func checkCalendar() -> PermissionStatus { .authorized }
    func checkNotifications() async -> PermissionStatus { .authorized }
    func checkSystemAudioRecording() async -> PermissionStatus { .authorized }

    func requestMicrophone() async -> PermissionStatus { requests.increment(); return .authorized }
    func requestScreenRecording() async -> PermissionStatus { requests.increment(); return .authorized }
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

final class StatusBox: @unchecked Sendable {
    private let lock = NSLock()
    private var v: PermissionStatus
    init(_ v: PermissionStatus) { self.v = v }
    var value: PermissionStatus { lock.lock(); defer { lock.unlock() }; return v }
    func set(_ new: PermissionStatus) { lock.lock(); v = new; lock.unlock() }
}

/// Checks answer from a stale cache (never asked); a request is answered with a grant.
struct StaleCheckChecker: PermissionChecking {
    let checked = StatusBox(.notDetermined)
    func checkMicrophone() -> PermissionStatus { .notDetermined }
    func checkScreenRecording() async -> PermissionStatus { checked.value }
    func checkCalendar() -> PermissionStatus { .notDetermined }
    func checkNotifications() async -> PermissionStatus { .notDetermined }
    func checkSystemAudioRecording() async -> PermissionStatus { checked.value }
    func requestMicrophone() async -> PermissionStatus { .authorized }
    func requestScreenRecording() async -> PermissionStatus { .authorized }
    func requestCalendar() async -> PermissionStatus { .notDetermined }
    func requestNotifications() async -> PermissionStatus { .notDetermined }
    func requestSystemAudioRecording() async -> PermissionStatus { .authorized }
}
