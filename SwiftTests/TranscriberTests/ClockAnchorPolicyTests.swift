import Testing
@testable import TranscriberCore

/// Which device should CLOCK the capture aggregate.
///
/// Regression cover for the 2026-08-04 recording: AirPods connected mid-meeting, the output-change
/// rebuild read their rate as 48 kHz (still A2DP), so the aggregate was clocked off the AirPods —
/// and macOS flipped them to 24 kHz HFP moments later, because our own mic capture opened on the
/// same device. A2DP → HFP is not a device change, so nothing rebuilt: 22 minutes of remote audio
/// were written at half rate under a 48 kHz header (chipmunk), silence-padded to hold the wall clock.
@Suite struct ClockAnchorPolicyTests {

    // MARK: - Healthy outputs must be left alone

    @Test func healthyWiredOutputKeepsItsOwnClock() {
        #expect(ClockAnchorPolicy.decide(outputRate: 48000, isBluetooth: false, isVirtual: false, hasInputStreams: false, forcedByDrift: false)
                == .keepOutput)
    }

    /// 44.1 kHz is a perfectly healthy rate. Substituting the clock for a device that is fine is a
    /// risk with no upside — this guard is deliberate, not an oversight.
    @Test func fortyFourOneIsHealthyNotDegraded() {
        #expect(ClockAnchorPolicy.decide(outputRate: 44100, isBluetooth: false, isVirtual: false, hasInputStreams: false, forcedByDrift: false)
                == .keepOutput)
    }

    // MARK: - Already-degraded output

    @Test func handsFreeRateReanchors() {
        for rate in [8000, 16000, 24000, 32000] {
            #expect(ClockAnchorPolicy.decide(outputRate: rate, isBluetooth: false, isVirtual: false, hasInputStreams: false, forcedByDrift: false)
                    == .reanchor(.degradedRate),
                    "rate \(rate) should re-anchor")
        }
    }

    // MARK: - THE 2026-08-04 REGRESSION

    /// The bug. A Bluetooth output that currently reports a healthy 48 kHz is NOT safe to clock off:
    /// it can drop to HFP *after* the aggregate is built, and that transition fires no device-change
    /// notification. Its rate at build time predicts nothing, so it must never be trusted as a clock.
    @Test func bluetoothReportingFullRateStillReanchors() {
        #expect(ClockAnchorPolicy.decide(outputRate: 48000, isBluetooth: true, isVirtual: false, hasInputStreams: false, forcedByDrift: false)
                == .reanchor(.bluetoothVolatileRate))
    }

    @Test func bluetoothAlreadyInHandsFreeReanchors() {
        // Degraded-rate is the more specific, more actionable reason — it wins over the generic
        // "bluetooth is volatile".
        #expect(ClockAnchorPolicy.decide(outputRate: 24000, isBluetooth: true, isVirtual: false, hasInputStreams: false, forcedByDrift: false)
                == .reanchor(.degradedRate))
    }

    // MARK: - Virtual / aggregate outputs

    /// A user-created Multi-Output Device (speakers + AirPods) has transport `Aggregate` and reports
    /// a healthy 48 kHz, so a transport check that only asks "is this Bluetooth?" says yes-it's-fine
    /// — while its clock master may be the Bluetooth member, which drops to HFP with no notification.
    /// That reopens the exact 2026-08-04 failure one level of indirection down.
    @Test func virtualOrAggregateOutputReanchorsEvenAtFullRate() {
        #expect(ClockAnchorPolicy.decide(outputRate: 48000, isBluetooth: false, isVirtual: true, hasInputStreams: false,
                                         forcedByDrift: false)
                == .reanchor(.virtualVolatileClock))
    }

    /// A plain wired device is not virtual and not Bluetooth — still the one case we leave alone.
    @Test func nonVirtualNonBluetoothFullRateStillKept() {
        #expect(ClockAnchorPolicy.decide(outputRate: 48000, isBluetooth: false, isVirtual: false, hasInputStreams: false,
                                         forcedByDrift: false)
                == .keepOutput)
    }

    // MARK: - Drift remediation

    /// The watchdog measured a real shortfall. Whatever the device claims about itself, it is lying:
    /// force the re-anchor.
    @Test func measuredDriftForcesReanchorEvenWhenOutputLooksHealthy() {
        #expect(ClockAnchorPolicy.decide(outputRate: 48000, isBluetooth: false, isVirtual: false, hasInputStreams: false, forcedByDrift: true)
                == .reanchor(.driftRemediation))
    }

    // MARK: - An output with a microphone never clocks the aggregate (the tap's input must be the only input)

    /// A USB headset, speakerphone, dock or audio interface is ONE device with input and output streams. As the
    /// aggregate's sub-device it brings its microphone in beside the tap, and nothing tells the two apart
    /// (`TapInputLayout`). Clock off a device without inputs instead: the tap captures the system mix whatever
    /// device clocks it, as it already does for Bluetooth.
    @Test func outputWithAMicrophoneReanchors() {
        #expect(ClockAnchorPolicy.decide(outputRate: 48000, isBluetooth: false, isVirtual: false, hasInputStreams: true,
                                         forcedByDrift: false)
                == .reanchor(.outputHasInputs))
    }

    /// The more specific reasons keep their words: AirPods have a microphone too, and the log says Bluetooth.
    @Test func otherReasonsWinOverInputs() {
        #expect(ClockAnchorPolicy.decide(outputRate: 48000, isBluetooth: true, isVirtual: false, hasInputStreams: true,
                                         forcedByDrift: false) == .reanchor(.bluetoothVolatileRate))
        #expect(ClockAnchorPolicy.decide(outputRate: 24000, isBluetooth: false, isVirtual: false, hasInputStreams: true,
                                         forcedByDrift: false) == .reanchor(.degradedRate))
        #expect(ClockAnchorPolicy.decide(outputRate: 48000, isBluetooth: false, isVirtual: true, hasInputStreams: true,
                                         forcedByDrift: false) == .reanchor(.virtualVolatileClock))
        #expect(ClockAnchorPolicy.decide(outputRate: 48000, isBluetooth: false, isVirtual: false, hasInputStreams: true,
                                         forcedByDrift: true) == .reanchor(.driftRemediation))
    }

    // MARK: - Which device takes over the clock

    private func candidate(
        builtIn: Bool = false, output: Bool = true, inputs: Int? = 0, rate: Double = 48000,
        virtual: Bool = false, bluetooth: Bool = false
    ) -> ClockAnchorPolicy.AnchorCandidate {
        .init(isBuiltIn: builtIn, hasOutputStreams: output, inputStreams: inputs, nominalRate: rate,
              isVirtual: virtual, isBluetooth: bluetooth)
    }

    /// The Mac's own speakers first: they cannot be unplugged, and they have no microphone.
    @Test func builtInSpeakersFirst() {
        let list = [candidate(), candidate(builtIn: true), candidate()]
        #expect(ClockAnchorPolicy.fullRateAnchor(among: list, minimum: 44100) == 1)
    }

    /// Never a device with a microphone, built in or not: it would put its input beside the tap's.
    @Test func neverADeviceWithInputs() {
        let headsetOnly = [candidate(inputs: 1), candidate(builtIn: true, inputs: 1)]
        #expect(ClockAnchorPolicy.fullRateAnchor(among: headsetOnly, minimum: 44100) == nil)
        let withDisplay = [candidate(inputs: 1), candidate(builtIn: true, inputs: 2), candidate(inputs: 0)]
        #expect(ClockAnchorPolicy.fullRateAnchor(among: withDisplay, minimum: 44100) == 2)
    }

    /// A device whose input streams could not be read is not known to have none.
    @Test func unreadableInputsAreNotEligible() {
        #expect(ClockAnchorPolicy.fullRateAnchor(among: [candidate(builtIn: true, inputs: nil)], minimum: 44100) == nil)
        #expect(ClockAnchorPolicy.fullRateAnchor(among: [candidate(inputs: nil)], minimum: 44100) == nil)
    }

    /// The rules the helper always had: an output, at full rate, and outside the built-in pass never virtual or
    /// Bluetooth.
    @Test func existingRulesStillHold() {
        #expect(ClockAnchorPolicy.fullRateAnchor(among: [candidate(builtIn: true, output: false)], minimum: 44100) == nil)
        #expect(ClockAnchorPolicy.fullRateAnchor(among: [candidate(builtIn: true, rate: 24000)], minimum: 44100) == nil)
        #expect(ClockAnchorPolicy.fullRateAnchor(among: [candidate(virtual: true)], minimum: 44100) == nil)
        #expect(ClockAnchorPolicy.fullRateAnchor(among: [candidate(bluetooth: true)], minimum: 44100) == nil)
        #expect(ClockAnchorPolicy.fullRateAnchor(among: [candidate(rate: 44100)], minimum: 44100) == 0)
        #expect(ClockAnchorPolicy.fullRateAnchor(among: [], minimum: 44100) == nil)
    }

    // MARK: - Remediation must be bounded

    /// Rebuilding resets the drift monitor, so a device that keeps drifting would rebuild forever,
    /// tearing a hole in the recording each time. Bound it.
    @Test func remediationIsBounded() {
        #expect(ClockAnchorPolicy.shouldRemediate(attemptsSoFar: 0))
        #expect(ClockAnchorPolicy.shouldRemediate(attemptsSoFar: ClockAnchorPolicy.maxDriftRemediations - 1))
        #expect(!ClockAnchorPolicy.shouldRemediate(attemptsSoFar: ClockAnchorPolicy.maxDriftRemediations))
        #expect(!ClockAnchorPolicy.shouldRemediate(attemptsSoFar: ClockAnchorPolicy.maxDriftRemediations + 5))
    }

    // MARK: - The build's whole decision (`plan`): what clocks the aggregate, what it says, whether it is refused

    private func plan(output: ClockAnchorPolicy.AnchorCandidate, at outputIndex: Int?,
                      among candidates: [ClockAnchorPolicy.AnchorCandidate],
                      drift: Bool = false) -> ClockAnchorPolicy.AnchorPlan {
        ClockAnchorPolicy.plan(output: output, outputIndex: outputIndex, candidates: candidates, forcedByDrift: drift)
    }

    /// The case the layout rule exists for: sound through a USB headset on a Mac with speakers. The speakers clock the
    /// aggregate, so its only input is the tap's; the user still hears the headset.
    @Test func usbHeadsetAndBuiltInSpeakersClockOffTheSpeakers() {
        let headset = candidate(inputs: 1)
        let list = [headset, candidate(builtIn: true)]
        let p = plan(output: headset, at: 0, among: list)
        #expect(p.decision == .reanchor(.outputHasInputs))
        #expect(p.anchor == .candidate(1) && p.anchorInputStreams == 0)
        #expect(p.refusal == nil && p.note == nil)
    }

    /// Nothing without a microphone to move to: refused, never a Bluetooth device as the fallback clock.
    @Test func nothingEligibleIsRefusedNeverBluetooth() {
        let headset = candidate(inputs: 1)
        let airPods = candidate(inputs: 0, bluetooth: true)
        let p = plan(output: headset, at: 0, among: [headset, airPods])
        #expect(p.anchor == .output && p.refusal == .anchorHasInputs)
        let unreadable = candidate(inputs: nil)
        let q = plan(output: unreadable, at: 0, among: [unreadable, airPods])
        #expect(q.decision == .reanchor(.outputHasInputs))
        #expect(q.anchor == .output && q.refusal == .anchorInputsUnreadable)
    }

    /// An output that is fine is kept, and nothing is said.
    @Test func aCleanOutputIsKept() {
        let speakers = candidate(builtIn: true)
        let p = plan(output: speakers, at: 0, among: [speakers])
        #expect(p == ClockAnchorPolicy.AnchorPlan(decision: .keepOutput, anchor: .output, anchorInputStreams: 0, note: nil, refusal: nil))
    }

    /// AirPods (with their microphone) and speakers: the speakers clock it, as before.
    @Test func bluetoothOutputClocksOffTheSpeakers() {
        let airPods = candidate(inputs: 1, bluetooth: true)
        let p = plan(output: airPods, at: 1, among: [candidate(builtIn: true), airPods])
        #expect(p.decision == .reanchor(.bluetoothVolatileRate) && p.anchor == .candidate(0) && p.refusal == nil)
    }

    /// Bluetooth with no other output: kept with no safety net (a warning), and refused for its microphone. The
    /// refusal is the build's answer; the note is what the log says about the clock.
    @Test func bluetoothAloneIsWarnedAndRefusedForItsMicrophone() {
        let airPods = candidate(inputs: 1, bluetooth: true)
        let p = plan(output: airPods, at: 0, among: [airPods])
        #expect(p.anchor == .output && p.note == .noSafetyNet(.bluetoothVolatileRate) && p.refusal == .anchorHasInputs)
        let headphones = candidate(inputs: 0, bluetooth: true)
        let q = plan(output: headphones, at: 0, among: [headphones])
        #expect(q.note == .noSafetyNet(.bluetoothVolatileRate) && q.refusal == nil)
    }

    /// Degraded now with nothing better: the anomaly at build. When the best full-rate device IS the output, it says so.
    @Test func degradedWithNothingBetterSaysWhich() {
        let slow = candidate(rate: 24000)
        let p = plan(output: slow, at: 0, among: [slow])
        #expect(p.note == .noFullRateAnchor(.degradedRate, alreadyBest: false) && p.anchor == .output)
        let speakers = candidate(builtIn: true)
        let q = plan(output: speakers, at: 0, among: [speakers], drift: true)
        #expect(q.decision == .reanchor(.driftRemediation))
        #expect(q.note == .noFullRateAnchor(.driftRemediation, alreadyBest: true) && q.anchor == .output && q.refusal == nil)
    }

    /// The default output missing from the device list (a race): the plan still moves to an eligible device.
    @Test func anOutputNotInTheListStillMoves() {
        let headset = candidate(inputs: 2)
        let p = plan(output: headset, at: nil, among: [candidate(builtIn: true)])
        #expect(p.anchor == .candidate(0) && p.refusal == nil)
    }
}
