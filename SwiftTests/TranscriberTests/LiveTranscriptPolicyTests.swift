import Testing
import Foundation
@testable import TranscriberCore

/// Live transcript M1 (#406, docs/specs/live-transcript.md §7, §8.4): the `live_transcript` key, the Mac's memory class,
/// the profile's tier and the preview's one decision. Pure; nothing reads them yet.
@Suite struct LiveTranscriptPolicyTests {

    private func decode(_ extra: String) throws -> Config {
        let json = """
        {"recording_directory": "/tmp/r", "silence_timeout_minutes": 5, "silence_detection_enabled": true,
         "output_format": "txt", "launch_on_startup": true, "suppress_capture_warning": false\(extra)}
        """
        return try JSONDecoder().decode(Config.self, from: Data(json.utf8))
    }

    private static let gib: UInt64 = 1 << 30

    // MARK: - The key

    @Test func itIsOffByDefault() throws {
        #expect(Config.default.liveTranscript == .off)
        #expect(Config().liveTranscript == .off)
        #expect(try decode("").liveTranscript == .off)
    }

    @Test func onTurnsItOn() throws {
        #expect(try decode(#", "live_transcript": "on""#).liveTranscript == .on)
        #expect(try decode(#", "live_transcript": "off""#).liveTranscript == .off)
    }

    @Test(arguments: [#""ON""#, #""streaming""#, #"" on""#, #""""#, "true", "1", "null", #"["on"]"#, #"{"mode": "on"}"#])
    func anythingElseIsOffAndTheRestStillLoads(_ value: String) throws {
        let config = try decode(#", "live_transcript": "# + value + #", "meeting_sensing": "off""#)
        #expect(config.liveTranscript == .off)
        #expect(config.meetingSensing == .off, "the keys around it are still read")
        #expect(config.recordingDirectory == "/tmp/r")
    }

    @Test func itRoundTripsUnderItsSnakeCaseKey() throws {
        var config = Config.default
        config.liveTranscript = .on
        let data = try JSONEncoder().encode(config)
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(root["live_transcript"] as? String == "on")
        #expect(try JSONDecoder().decode(Config.self, from: data).liveTranscript == .on)
    }

    // MARK: - Machine class and profile

    @Test func memoryClassEdges() {
        #expect(MachineClass(ramBytes: 0) == .constrained, "an unreadable value is the cautious class")
        #expect(MachineClass(ramBytes: 8 * Self.gib) == .constrained)
        #expect(MachineClass(ramBytes: 8 * Self.gib + 1) == .standard)
        #expect(MachineClass(ramBytes: 16 * Self.gib) == .standard)
        #expect(MachineClass(ramBytes: 16 * Self.gib + 1) == .roomy)
        #expect(MachineClass(ramBytes: 24 * Self.gib) == .roomy)
        #expect(MachineClass(ramBytes: .max) == .roomy)
    }

    @Test func anEightGigabyteMacGetsFinishedPartsOnly() {
        #expect(SettingsProfile(ramBytes: 8 * Self.gib).liveTranscriptTier == .finishedParts)
        #expect(SettingsProfile(ramBytes: 16 * Self.gib).liveTranscriptTier == .streaming)
        #expect(SettingsProfile(ramBytes: 64 * Self.gib).liveTranscriptTier == .streaming)
        #expect(SettingsProfile(ramBytes: 16 * Self.gib).machineClass == .standard)
    }

    // MARK: - The decision

    private let streamingMac = SettingsProfile(machineClass: .roomy)
    private let smallMac = SettingsProfile(machineClass: .constrained)

    private func decide(_ mode: LiveTranscriptMode = .on, _ profile: SettingsProfile? = nil,
                        _ activity: LiveRecordingActivity = .recording,
                        _ conditions: LiveTranscriptConditions = .nominal) -> LiveTranscriptDecision {
        LiveTranscriptPolicy.decide(mode: mode, profile: profile ?? streamingMac, activity: activity, conditions: conditions)
    }

    @Test func offShowsNothingWhateverElseHolds() {
        for activity in [LiveRecordingActivity.idle, .recording, .finishing] {
            for profile in [streamingMac, smallMac] {
                #expect(decide(.off, profile, activity) == .off)
            }
        }
    }

    @Test func nothingIsShownWithoutARecording() {
        #expect(decide(.on, streamingMac, .idle) == .off)
        #expect(decide(.on, smallMac, .idle) == .off)
    }

    @Test func aRecordingStreamsWhereTheProfileAllowsIt() {
        #expect(decide(.on, streamingMac, .recording) == .streaming)
        #expect(decide(.on, smallMac, .recording) == .finishedParts)
    }

    @Test func finishingKeepsTheFinishedPartsAndStreamsNoMore() {
        #expect(decide(.on, streamingMac, .finishing) == .finishedParts)
        #expect(decide(.on, smallMac, .finishing) == .finishedParts)
        #expect(decide(.on, streamingMac, .finishing, .init(memoryPressure: true)) == .finishedParts)
    }

    @Test func heatPausesStreamingOnlyFromSerious() {
        #expect(decide(.on, nil, .recording, .init(thermal: .fair)) == .streaming)
        #expect(decide(.on, nil, .recording, .init(thermal: .serious)) == .streamingPaused(.thermal))
        #expect(decide(.on, nil, .recording, .init(thermal: .critical)) == .streamingPaused(.thermal))
    }

    @Test func lowPowerModeAndMemoryPressurePauseStreaming() {
        #expect(decide(.on, nil, .recording, .init(lowPowerMode: true)) == .streamingPaused(.lowPowerMode))
        #expect(decide(.on, nil, .recording, .init(memoryPressure: true)) == .streamingPaused(.memoryPressure))
    }

    @Test func memoryPressureWinsThenHeatThenLowPower() {
        let all = LiveTranscriptConditions(thermal: .critical, lowPowerMode: true, memoryPressure: true)
        #expect(decide(.on, nil, .recording, all) == .streamingPaused(.memoryPressure))
        let hotAndLowPower = LiveTranscriptConditions(thermal: .serious, lowPowerMode: true)
        #expect(decide(.on, nil, .recording, hotAndLowPower) == .streamingPaused(.thermal))
    }

    @Test func finishedPartsNeverPause() {
        let all = LiveTranscriptConditions(thermal: .critical, lowPowerMode: true, memoryPressure: true)
        #expect(decide(.on, smallMac, .recording, all) == .finishedParts)
    }

    // MARK: - The minimum pause

    @Test func streamingResumesOnlyAfterSixtyClearSeconds() {
        var hold = LiveTranscriptPauseHold()
        #expect(hold.apply(.streaming, now: 0) == .streaming, "nothing held: streams at once")
        #expect(hold.apply(.streamingPaused(.thermal), now: 10) == .streamingPaused(.thermal))
        #expect(hold.apply(.streaming, now: 20) == .streamingPaused(.thermal), "clear, the wait starts")
        #expect(hold.apply(.streaming, now: 79) == .streamingPaused(.thermal))
        #expect(hold.apply(.streaming, now: 80) == .streaming, "60 s clear")
        #expect(hold.held == nil)
        #expect(hold.apply(.streaming, now: 81) == .streaming)
    }

    @Test func aConditionThatReturnsRestartsTheWait() {
        var hold = LiveTranscriptPauseHold()
        _ = hold.apply(.streamingPaused(.memoryPressure), now: 0)
        #expect(hold.apply(.streaming, now: 10) == .streamingPaused(.memoryPressure))
        #expect(hold.apply(.streamingPaused(.lowPowerMode), now: 50) == .streamingPaused(.lowPowerMode))
        #expect(hold.apply(.streaming, now: 60) == .streamingPaused(.lowPowerMode), "the latest reason is held")
        #expect(hold.apply(.streaming, now: 100) == .streamingPaused(.lowPowerMode), "the wait restarted at 60")
        #expect(hold.apply(.streaming, now: 120) == .streaming)
    }

    @Test func offAndFinishedPartsClearTheHold() {
        for clearing in [LiveTranscriptDecision.off, .finishedParts] {
            var hold = LiveTranscriptPauseHold()
            _ = hold.apply(.streamingPaused(.thermal), now: 0)
            #expect(hold.apply(clearing, now: 1) == clearing)
            #expect(hold.held == nil && hold.clearSince == nil)
            #expect(hold.apply(.streaming, now: 2) == .streaming, "a new stream is not held back by an old pause")
        }
    }

    @Test func theMinimumPauseIsSixtySeconds() {
        #expect(LiveTranscriptPauseHold.minimumPause == 60)
    }
}
