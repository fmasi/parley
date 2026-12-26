import Foundation
import Testing
@testable import TranscriberCore

/// No surprise prompts, without ever holding a start: a recording starts at once with every stream whose permission
/// is granted; a stream whose permission is not granted (never asked, or denied) is not opened, because opening it is
/// what makes macOS prompt. The side left out alarms, and the record says it was not captured and why.
struct CaptureStreamPlanTests {

    private static func status(_ table: [CapturePermission: PermissionStatus]) -> (CapturePermission) -> PermissionStatus {
        { table[$0] ?? .authorized }
    }

    @Test func everythingGrantedOpensBothAndWithholdsNothing() {
        for source in [SystemAudioSource.coreAudioTap, .screenCaptureKit] {
            let plan = CaptureStreamPlan.decide(source: source) { _ in .authorized }
            #expect(plan == .openAll)
            #expect(!plan.opensNothing)
        }
    }

    /// The tap: System Audio Recording never asked. Creating the tap is what would prompt, so it is not created.
    @Test func theTapIsNotOpenedWithoutSystemAudioRecording() {
        let plan = CaptureStreamPlan.decide(source: .coreAudioTap, status: Self.status([.systemAudioRecording: .notDetermined]))
        #expect(plan.openMicrophone)
        #expect(!plan.openSystemAudio)
        #expect(plan.withheld == [.init(track: .system, permission: .systemAudioRecording, status: .notDetermined)])
        #expect(plan.withheld.first?.alarm == .remotePermissionDenied)
        // Screen Recording means nothing to the tap (#220): granted or not, it does not decide.
        let screenOff = CaptureStreamPlan.decide(source: .coreAudioTap, status: Self.status([.screenRecording: .denied]))
        #expect(screenOff == .openAll)
    }

    /// ScreenCaptureKit: its preflight cannot tell denied from never asked, so anything but granted is left out.
    @Test func screenCaptureKitIsNotOpenedWithoutScreenRecording() {
        for status in [PermissionStatus.notDetermined, .denied] {
            let plan = CaptureStreamPlan.decide(source: .screenCaptureKit, status: Self.status([.screenRecording: status]))
            #expect(plan.openMicrophone && !plan.openSystemAudio)
            #expect(plan.withheld.map(\.permission) == ["screenRecording"])
        }
        let tapOff = CaptureStreamPlan.decide(source: .screenCaptureKit, status: Self.status([.systemAudioRecording: .denied]))
        #expect(tapOff == .openAll, "SCK does not need System Audio Recording")
    }

    /// The mic: never asked. Building its `AVCaptureDeviceInput` would prompt, so the recording has the other side only.
    @Test func theMicIsNotOpenedWithoutMicrophoneAccess() {
        let plan = CaptureStreamPlan.decide(source: .coreAudioTap, status: Self.status([.microphone: .notDetermined]))
        #expect(!plan.openMicrophone && plan.openSystemAudio)
        #expect(plan.withheld.first?.track == .mic)
        #expect(plan.withheld.first?.alarm == .micNotDelivering)
        #expect(plan.withheld.first?.message.contains("Your microphone is not being recorded") == true)
    }

    /// "Don't Allow" at onboarding (or later in System Settings): denied raises no prompt, but a side that cannot be
    /// captured is still not opened, never a normal-looking recording of zeros.
    @Test func dontAllowIsLeftOutAndSaysTurnedOff() {
        let plan = CaptureStreamPlan.decide(source: .coreAudioTap, status: Self.status([.systemAudioRecording: .denied]))
        #expect(!plan.openSystemAudio)
        #expect(plan.withheld.first?.status == "denied")
        #expect(plan.withheld.first?.reason == "System Audio Recording is turned off")
        let micOff = CaptureStreamPlan.decide(source: .coreAudioTap, status: Self.status([.microphone: .denied]))
        #expect(!micOff.openMicrophone && micOff.openSystemAudio)
        #expect(micOff.withheld == [.init(track: .mic, permission: .microphone, status: .denied)])
    }

    /// A TCC reset after onboarding (`tccutil reset`, a new macOS): every permission is back to never asked. Nothing
    /// can be recorded without a prompt, so nothing is opened and the start is refused with what to grant.
    @Test func aTCCResetAfterOnboardingOpensNothing() {
        let plan = CaptureStreamPlan.decide(source: .coreAudioTap) { _ in .notDetermined }
        #expect(plan.opensNothing)
        #expect(plan.withheld.map(\.track) == [.mic, .system])
        #expect(plan.withheld.allSatisfy { $0.reason.hasSuffix("was never granted") })
    }

    @Test func thePlanRoundTripsAndDecodesStrictly() throws {
        let plan = CaptureStreamPlan.decide(source: .screenCaptureKit) { $0 == .microphone ? .denied : .authorized }
        let data = try JSONEncoder().encode(plan)
        #expect(try JSONDecoder().decode(CaptureStreamPlan.self, from: data) == plan)
        #expect((try? JSONDecoder().decode(CaptureStreamPlan.self, from: Data(#"{"openMicrophone":true}"#.utf8))) == nil)
    }
}

/// The record of a side left out: `capture_provenance.not_opened`, the side's status, the completion notice.
struct CaptureStreamNotOpenedRecordTests {

    private func provenance(withheld: CaptureStreamPlan.Withheld?, remoteDelivered: Double = 0) -> CaptureProvenance {
        var remote = TrackAccounting(); remote.expectedSeconds = 0; remote.deliveredSeconds = remoteDelivered
        var local = TrackAccounting(); local.expectedSeconds = 600; local.deliveredSeconds = 600
        var d = CaptureDiagnostics()
        if let withheld {
            d.record(CaptureEvent(timestamp: Date(timeIntervalSince1970: 0), origin: .helper, kind: .streamNotOpened,
                                  severity: .anomaly, detail: withheld.eventDetail))
        }
        d.record(CaptureEvent(timestamp: Date(timeIntervalSince1970: 600), origin: .helper, kind: .captureStop, severity: .info,
                              detail: remote.asDetail(prefix: "remote").merging(local.asDetail(prefix: "local")) { $1 }
                                .merging(["helper_session": "1000-0"]) { $1 }))
        return d.makeProvenance(engine: "e", systemFormat: nil, micFormat: nil, micDevice: nil)
    }

    /// A tap never opened while nothing played: the counters alone read `idle` (nothing expected, nothing missing).
    /// It was not captured, and the record says so, with why.
    @Test func aSideLeftOutIsNotCapturedInTheRecord() throws {
        let side = CaptureStreamPlan.Withheld(track: .system, permission: .systemAudioRecording, status: .notDetermined)
        let p = provenance(withheld: side)
        #expect(p.remoteStatus == TrackAccounting.Status.neverDelivered.rawValue)
        #expect(p.localStatus == TrackAccounting.Status.healthy.rawValue)
        #expect(p.notOpened == [side])
        #expect(p.qualityAnomalyCount >= 1)
        let d = p.asMetadataDictionary()
        let notOpened = try #require(d["not_opened"] as? [[String: Any]])
        #expect(notOpened.first?["permission"] as? String == "systemAudioRecording")
        #expect(notOpened.first?["status"] as? String == "notDetermined")

        let transcript: [String: Any] = ["segments": [["text": "hi", "start": 0.0, "end": 1.0]],
                                         "metadata": ["capture_provenance": d]]
        let facts = CaptureQualityNotice.Facts(json: transcript)
        #expect(facts.title == "Transcription Complete — the other side was not captured")
        let line = try #require(facts.qualityLine)
        #expect(line.contains("Remote audio not captured: System Audio Recording was never granted"))
        #expect(facts.body(fileName: "x.json").contains("remote audio not captured: System Audio Recording was never granted"))
    }

    /// Without the event, the same counters are an idle tap: the override is the event's, nothing else.
    @Test func withoutTheEventTheSameCountersAreIdle() {
        let p = provenance(withheld: nil)
        #expect(p.remoteStatus == TrackAccounting.Status.idle.rawValue)
        #expect(p.notOpened == nil)
        #expect(p.asMetadataDictionary()["not_opened"] == nil)
    }

    /// A relaunch's resume, after a Grant, opened the side: it captured part of the call, so it is partly captured.
    @Test func aSideOpenedByALaterStartIsPartlyCaptured() {
        let side = CaptureStreamPlan.Withheld(track: .system, permission: .systemAudioRecording, status: .denied)
        let p = provenance(withheld: side, remoteDelivered: 300)
        #expect(p.remoteStatus == TrackAccounting.Status.compromised.rawValue)
    }

    @Test func provenanceWithItRoundTrips() throws {
        let side = CaptureStreamPlan.Withheld(track: .mic, permission: .microphone, status: .denied)
        let p = provenance(withheld: side)
        let decoded = try JSONDecoder().decode(CaptureProvenance.self, from: JSONEncoder().encode(p))
        #expect(decoded.notOpened == [side])
    }
}

/// The start itself: never held. A one-click start from the meeting island is `startRecording` with the app's name,
/// as the naming panel's is; both go out at once with the plan.
@MainActor
@Suite(.serialized) struct RecordingCoordinatorStreamPlanTests {

    @Test func aOneClickStartGoesOutAtOnceWithTheSideLeftOut() async throws {
        let h = try Harness()
        defer { roundFTearDown(h) }
        var asked: [SystemAudioSource] = []
        h.coordinator.decideCaptureStreams = { source in
            asked.append(source)
            return CaptureStreamPlan.decide(source: source) { $0 == .microphone ? .authorized : .notDetermined }
        }

        let started = await h.coordinator.startRecording(sessionName: "Zoom call", microphoneDeviceId: nil)

        #expect(started)
        #expect(h.appState.isRecording, "never held for a permission")
        #expect(asked.count == 1)
        let streams = try #require(h.client.startCalls.first?.options.streams)
        #expect(streams.openMicrophone && !streams.openSystemAudio)
        #expect(h.coordinator.recordingStreamPlan == streams)
        await h.coordinator.stopRecording()
    }

    @Test func everythingGrantedOpensBoth() async throws {
        let h = try Harness()
        defer { roundFTearDown(h) }
        h.coordinator.decideCaptureStreams = { source in CaptureStreamPlan.decide(source: source) { _ in .authorized } }
        await h.coordinator.startRecording(sessionName: "Test", microphoneDeviceId: nil)
        #expect(h.client.startCalls.first?.options.streams == .openAll)
        await h.coordinator.stopRecording()
    }

    /// A restart within the recording keeps its start's plan: a Grant during the call opens nothing mid-call.
    @Test func aRestartKeepsTheStartsPlan() async throws {
        let h = try Harness()
        defer { roundFTearDown(h) }
        var micGranted = false
        h.coordinator.decideCaptureStreams = { source in
            CaptureStreamPlan.decide(source: source) { $0 == .microphone && !micGranted ? .notDetermined : .authorized }
        }
        await h.coordinator.startRecording(sessionName: "Test", microphoneDeviceId: nil)
        let atStart = try #require(h.coordinator.recordingStreamPlan)
        #expect(!atStart.openMicrophone)
        micGranted = true
        #expect(await h.coordinator.restartStreams(.coreAudioTap) == atStart)
        await h.coordinator.stopRecording()
    }
}
