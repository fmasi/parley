import Foundation
import Testing
@testable import TranscriberCore

/// The rate-drift watchdog's state machine — extracted from SystemTapSession specifically so these
/// invariants have tests, because they broke THREE times while the logic lived inline (a two-lock
/// race, then a latch-reset race, then a first-callback off-by-one). Device validation caught none
/// of them; only reasoning about the state machine did, and reasoning is what a test pins down.
@Suite struct RateDriftMonitorTests {

    private let rate = 48000.0
    private var sr: UInt64 { UInt64(48000) }
    private func nanos(_ seconds: Double) -> UInt64 { UInt64(seconds * 1_000_000_000) }

    /// Healthy delivery: frames arrive at the declared rate → never fires, keeps sliding.
    @Test func healthyDeliveryNeverFires() {
        var m = RateDriftMonitor()
        var t = 0.0
        for _ in 0..<200 {
            t += 0.1
            let v = m.record(frames: 4800, declaredRate: rate, hostNanos: nanos(t))  // 4800/0.1s = 48k
            #expect(v != .drift(effectiveRate: 0, ratio: 0) || { if case .drift = v { return false }; return true }())
            if case .drift = v { Issue.record("healthy stream should never report drift") }
        }
    }

    /// The HFP case: device delivers half the declared rate → fires once the window fills.
    @Test func halfRateDeliveryFires() {
        var m = RateDriftMonitor()
        var fired = false
        var t = 0.0
        for _ in 0..<100 {
            t += 0.1
            // Declared 48k, but only 2400 frames per 0.1s arrive = 24k actual.
            if case .drift(_, let ratio) = m.record(frames: 2400, declaredRate: rate, hostNanos: nanos(t)) {
                fired = true
                #expect(abs(ratio - 0.5) < 0.02, "ratio should reflect ~half rate")
                break
            }
        }
        #expect(fired, "a sustained half-rate stream must be reported")
    }

    /// A 44.1/48 mismatch (ratio 0.919) must be caught — the original 0.9–1.1 band could not see it.
    @Test func fortyFourOneMismatchIsCaught() {
        var m = RateDriftMonitor()
        var fired = false
        var t = 0.0
        for _ in 0..<100 {
            t += 0.1
            // Declared 48k, actually delivering 44100: 4410 frames per 0.1s.
            if case .drift = m.record(frames: 4410, declaredRate: rate, hostNanos: nanos(t)) {
                fired = true
                break
            }
        }
        #expect(fired, "a 44.1/48 mismatch (ratio 0.919) must be inside the band")
    }

    /// It does not judge before the window fills — startup jitter must not false-fire.
    @Test func doesNotFireBeforeWindow() {
        var m = RateDriftMonitor(windowSeconds: 5)
        // Feed 2s of catastrophically wrong rate; still too early to judge.
        var t = 0.0
        for _ in 0..<20 {
            t += 0.1
            let v = m.record(frames: 100, declaredRate: rate, hostNanos: nanos(t))
            if case .drift = v { Issue.record("must not judge before the window fills") }
        }
    }

    /// Reports only ONCE — it's a persistent condition, not a per-callback event.
    @Test func reportsOnce() {
        var m = RateDriftMonitor()
        var fireCount = 0
        var t = 0.0
        for _ in 0..<200 {
            t += 0.1
            if case .drift = m.record(frames: 2400, declaredRate: rate, hostNanos: nanos(t)) {
                fireCount += 1
            }
        }
        #expect(fireCount == 1, "drift must latch and report exactly once, not every callback")
    }

    /// THE INVARIANT THAT BROKE THREE TIMES, part 1: a rebuild's dead window must not false-fire.
    /// Fill most of a window healthily, `reset()` (as a device rebuild does), then a gap in host
    /// time (frames stopped during the rebuild) must NOT be read as a deficit against old frames.
    @Test func resetPreventsRebuildFalseAlarm() {
        var m = RateDriftMonitor()
        var t = 0.0
        // Healthy for 4s.
        for _ in 0..<40 { t += 0.1; _ = m.record(frames: 4800, declaredRate: rate, hostNanos: nanos(t)) }

        m.reset()   // device rebuild

        // 0.8s dead window (no frames delivered), then healthy delivery resumes.
        t += 0.8
        var falseAlarm = false
        for _ in 0..<60 {
            t += 0.1
            if case .drift = m.record(frames: 4800, declaredRate: rate, hostNanos: nanos(t)) {
                falseAlarm = true
            }
        }
        #expect(!falseAlarm, "a reset generation must not be judged on the dead rebuild window")
    }

    /// Part 2: after a rebuild, a genuine drift in the NEW generation must still fire — reset must
    /// not permanently disarm the watchdog (the latch-reset race).
    @Test func rearmsAfterReset() {
        var m = RateDriftMonitor()
        var t = 0.0
        // First generation drifts and fires.
        for _ in 0..<100 { t += 0.1; _ = m.record(frames: 2400, declaredRate: rate, hostNanos: nanos(t)) }

        m.reset()   // new aggregate generation

        var firedAgain = false
        for _ in 0..<100 {
            t += 0.1
            if case .drift = m.record(frames: 2400, declaredRate: rate, hostNanos: nanos(t)) {
                firedAgain = true
                break
            }
        }
        #expect(firedAgain, "reset must re-arm the watchdog for the new generation, not disarm it")
    }

    /// First callback's frames are counted (the off-by-one that under-counted the rate by one buffer).
    /// Anchors at t=10s (NOT 0 — 0 collided with the old unset sentinel and made this test vacuous),
    /// judges at t=11s. If the first callback's 48000 frames were dropped, the window would see only
    /// 48000 frames over 1s = 48k... so to make the assertion bite, the first callback carries the
    /// frames and the second carries NONE: 48000 frames over 1s is healthy ONLY if the first is counted.
    @Test func firstCallbackFramesAreCounted() {
        var m = RateDriftMonitor(windowSeconds: 1)
        _ = m.record(frames: 48000, declaredRate: rate, hostNanos: nanos(10))  // anchor + 48000 frames
        let v = m.record(frames: 0, declaredRate: rate, hostNanos: nanos(11))   // 1s later, no new frames
        // 48000 frames / 1s = 48k = healthy — but ONLY because the first callback's frames counted.
        // If they were dropped, 0 frames / 1s = 0 Hz would fire drift.
        if case .drift = v { Issue.record("first callback's frames must count — this stream is healthy") }
        if case .notYet = v { Issue.record("window should have been judged at t=11s") }
    }

    /// A host time of 0 is a legitimate timestamp and must anchor the window like any other — the
    /// old `== 0` sentinel silently swallowed it, which is how the test above went vacuous.
    @Test func zeroHostTimeStillAnchors() {
        var m = RateDriftMonitor(windowSeconds: 1)
        _ = m.record(frames: 48000, declaredRate: rate, hostNanos: 0)            // anchor at 0
        let v = m.record(frames: 24000, declaredRate: rate, hostNanos: nanos(1)) // half rate over 1s
        // 72000 frames / 1s? No — window judges frames since anchor: 48000+24000 over 1s... but the
        // point is it JUDGED (not .notYet), proving hostNanos 0 anchored.
        #expect(v != .notYet, "hostNanos 0 must anchor the window, not be swallowed as 'unset'")
    }

    @Test func zeroDeclaredRateIsIgnored() {
        var m = RateDriftMonitor()
        #expect(m.record(frames: 4800, declaredRate: 0, hostNanos: nanos(1)) == .notYet)
    }

    // MARK: - Pauses are not drift (the IOProc stops while nothing plays, gotchas 66 / 73 / 78)

    /// Feeds `seconds` of callbacks the way the HAL stamps them: `frames` per buffer, each buffer's host time
    /// `frames / deliveredRate` after the last (the device's own cadence). Returns the verdicts and the time after.
    private func deliver(
        _ m: inout RateDriftMonitor, from start: Double, seconds: Double, deliveredRate: Double,
        frames: Int = 512, declaredRate: Double = 48000
    ) -> (verdicts: [RateDriftMonitor.Verdict], end: Double) {
        var t = start
        var verdicts: [RateDriftMonitor.Verdict] = []
        let step = Double(frames) / deliveredRate
        while t < start + seconds {
            verdicts.append(m.record(frames: frames, declaredRate: declaredRate, hostNanos: nanos(t)))
            t += step
        }
        return (verdicts, t)
    }

    private func pausedSeconds(_ v: RateDriftMonitor.Verdict) -> Double? {
        if case .paused(let seconds) = v { return seconds } else { return nil }
    }

    private func drifted(_ verdicts: [RateDriftMonitor.Verdict]) -> Bool {
        verdicts.contains { if case .drift = $0 { return true } else { return false } }
    }

    /// #220's log: `rateDrift actual=0` after a 51-minute stretch with no callbacks. The window had just slid
    /// (healthy); the first buffer after the pause was judged over 51 minutes of host time. A pause in the IO is
    /// not a device delivering slowly: nothing was playing, so nothing could be delivered.
    @Test func longPauseThenNormalDeliveryIsNotDrift() {
        var m = RateDriftMonitor()
        let before = deliver(&m, from: 100, seconds: 12, deliveredRate: 48000)
        #expect(!drifted(before.verdicts))
        let after = deliver(&m, from: before.end + 51 * 60, seconds: 12, deliveredRate: 48000)
        #expect(!drifted(after.verdicts), "a 51-minute pause in the IO is not a rate drift")
        #expect(after.verdicts.contains(.healthy), "the window restarts at the pause and judges the audio after it")
    }

    /// The hang-up shape (#308 / #333, gotcha 93): a sub-second pause inside a 5 s window. With 0.4 s missing from a
    /// 5.4 s window the old monitor read ~44.4 kHz delivered and fired. 44042 Hz is not a rate any device runs at.
    @Test func subSecondPauseMidWindowIsNotDrift() {
        var m = RateDriftMonitor()
        let first = deliver(&m, from: 50, seconds: 3, deliveredRate: 48000)
        let second = deliver(&m, from: first.end + 0.4, seconds: 8, deliveredRate: 48000)
        #expect(!drifted(first.verdicts + second.verdicts), "a 0.4 s pause mid-window is not a rate drift")
    }

    /// A pause in the middle of a window: the measurement restarts after it, and the device is still judged.
    @Test func gapMidWindowRestartsTheWindow() {
        var m = RateDriftMonitor()
        let first = deliver(&m, from: 0, seconds: 2, deliveredRate: 48000)
        let second = deliver(&m, from: first.end + 3, seconds: 4.9, deliveredRate: 48000)
        // 4.9 s after the pause: the restarted window has not filled yet, so nothing is judged.
        #expect(second.verdicts.first.flatMap(pausedSeconds).map { abs($0 - 3) < 0.001 } == true,
                "the callback that ends the pause reports it")
        #expect(second.verdicts.dropFirst().allSatisfy { $0 == .notYet }, "the window restarts at the pause")
        let third = deliver(&m, from: second.end, seconds: 1, deliveredRate: 48000)
        #expect(third.verdicts.contains(.healthy))
    }

    /// Many pauses, each well under a window: no single one may count against the window it falls in.
    @Test func manyPausesAreNotDrift() {
        var m = RateDriftMonitor()
        var t = 0.0
        var verdicts: [RateDriftMonitor.Verdict] = []
        for _ in 0..<40 {
            let run = deliver(&m, from: t, seconds: 1.5, deliveredRate: 48000)
            verdicts += run.verdicts
            t = run.end + 0.6   // the IO stops for 0.6 s (a notification sound ending, a route settling)
        }
        #expect(!drifted(verdicts), "pauses between runs of normal delivery are not a rate drift")
    }

    /// The other side of the line: a device that delivers slowly WITHOUT stopping must still be caught, whatever
    /// the hands-free rate, at the cadence the HAL really delivers it (each buffer later than its frames account for).
    @Test(arguments: [44100.0, 32000, 24000, 16000, 8000])
    func continuousSlowDeliveryStillFires(deliveredRate: Double) {
        var m = RateDriftMonitor()
        let run = deliver(&m, from: 10, seconds: 12, deliveredRate: deliveredRate)
        #expect(drifted(run.verdicts), "a device delivering \(Int(deliveredRate)) Hz under a 48 kHz declaration is a drift")
    }

    /// Larger IO buffers (1024 frames) stretch the time each buffer's frames leave uncovered; HFP rates must still fire.
    @Test(arguments: [24000.0, 16000, 8000])
    func continuousSlowDeliveryWithLargerBuffersStillFires(deliveredRate: Double) {
        var m = RateDriftMonitor()
        let run = deliver(&m, from: 10, seconds: 12, deliveredRate: deliveredRate, frames: 1024)
        #expect(drifted(run.verdicts))
    }

    /// Fewer frames per buffer at the declared cadence (the other way a slow device can look): still a drift.
    @Test func shortBuffersAtFullCadenceStillFire() {
        var m = RateDriftMonitor()
        var t = 0.0
        var verdicts: [RateDriftMonitor.Verdict] = []
        while t < 12 {
            verdicts.append(m.record(frames: 256, declaredRate: rate, hostNanos: nanos(t)))   // half of 512
            t += 512.0 / 48000
        }
        #expect(drifted(verdicts))
    }

    /// Drift that begins after a pause: the restarted window catches it.
    @Test func driftAfterAPauseIsCaught() {
        var m = RateDriftMonitor()
        let healthy = deliver(&m, from: 0, seconds: 8, deliveredRate: 48000)
        let slow = deliver(&m, from: healthy.end + 30, seconds: 8, deliveredRate: 24000)
        #expect(!drifted(healthy.verdicts))
        #expect(drifted(slow.verdicts))
    }

    /// A drift found after a pause is bounded to the audio after the pause: the healthy window before the pause is
    /// not the "prior" window the bound may reach into (44.1 kHz: close to the band, so that share would be large).
    @Test func onsetBoundAfterAPauseStartsAtThePause() throws {
        var m = RateDriftMonitor()
        let healthy = deliver(&m, from: 0, seconds: 11, deliveredRate: 48000)   // two healthy windows
        let slow = deliver(&m, from: healthy.end + 30, seconds: 8, deliveredRate: 44100)
        #expect(drifted(slow.verdicts))
        let onset = try #require(m.onsetWithinSeconds)
        #expect(onset < 6, "the onset bound must not reach back across the pause (was \(onset) s)")
    }

    /// Short dropouts, each under the gap threshold, that add up to a real shortfall are what a drift looks like on
    /// the wire: frames missing all the time. They must still fire.
    @Test func frequentShortDropoutsAreStillDrift() {
        var m = RateDriftMonitor()
        var t = 0.0
        var verdicts: [RateDriftMonitor.Verdict] = []
        var n = 0
        while t < 15 {
            verdicts.append(m.record(frames: 512, declaredRate: rate, hostNanos: nanos(t)))
            t += 512.0 / 48000
            n += 1
            if n % 10 == 0 { t += 0.03 }   // 30 ms missing every ~107 ms of audio: about 22 % short
        }
        #expect(drifted(verdicts), "continuous short dropouts are a delivery shortfall, not pauses")
    }

    /// The gap threshold follows the buffer: 8 buffer durations, never under 50 ms, never over half of what one
    /// pause could take from a window before the band reads it as drift ((1 - 0.95) × 5 s / 2 = 0.125 s).
    @Test func gapThresholdFollowsTheBuffer() {
        let m = RateDriftMonitor()
        #expect(abs(m.gapThresholdSeconds(previousFrames: 512, declaredRate: 48000) - 8 * 512 / 48000) < 1e-9)
        #expect(m.gapThresholdSeconds(previousFrames: 64, declaredRate: 48000) == 0.05)
        #expect(abs(m.gapThresholdSeconds(previousFrames: 4096, declaredRate: 48000) - 0.125) < 1e-9)
        #expect(m.gapThresholdSeconds(previousFrames: 0, declaredRate: 48000) == 0.05)
    }

    /// Host time that runs backwards (a fallback "now" stamp beside device stamps) is no pause.
    @Test func hostTimeGoingBackIsNotAPause() {
        var m = RateDriftMonitor(windowSeconds: 1)
        _ = m.record(frames: 48000, declaredRate: rate, hostNanos: nanos(10))
        _ = m.record(frames: 0, declaredRate: rate, hostNanos: nanos(9.99))
        let v = m.record(frames: 0, declaredRate: rate, hostNanos: nanos(11))
        #expect(v == .healthy)
    }

    // MARK: - A pause is reported, never dropped (no silent loss)

    /// The callback that ends a pause says so, with the host time no delivered frame accounts for: the helper counts
    /// it in the record and raises the ones nothing explains (`TapIOPauses`). A HAL stall during a call (gotcha 73) is
    /// remote audio lost; before pauses were told apart it read as a drift, and it must not now read as nothing.
    @Test(arguments: [0.13, 0.4, 1.0, 1.5, 3.0])
    func aPauseIsReportedOnTheCallbackThatEndsIt(pause: Double) {
        var m = RateDriftMonitor()
        let before = deliver(&m, from: 0, seconds: 2, deliveredRate: 48000)
        let after = deliver(&m, from: before.end + pause, seconds: 1, deliveredRate: 48000)
        guard case .paused(let seconds) = after.verdicts.first else {
            Issue.record("a \(pause) s pause must be reported, got \(String(describing: after.verdicts.first))")
            return
        }
        #expect(abs(seconds - pause) < 0.001)
        #expect(!after.verdicts.dropFirst().contains { if case .paused = $0 { return true } else { return false } })
    }

    /// A drift is reported once, but the pauses after it still are: once the session's remediations are spent nothing
    /// resets the monitor, and a stall then must still reach the record.
    @Test func pausesAfterAReportedDriftAreStillReported() {
        var m = RateDriftMonitor()
        let slow = deliver(&m, from: 0, seconds: 8, deliveredRate: 24000)
        #expect(drifted(slow.verdicts))
        let after = deliver(&m, from: slow.end + 2, seconds: 1, deliveredRate: 24000)
        let paused = after.verdicts.first.flatMap(pausedSeconds)
        #expect(paused.map { abs($0 - 2.011) < 0.01 } == true, "2 s plus the last slow buffer's uncovered 10.7 ms")
    }

    /// A gap under the threshold is part of the measurement (a slow device), never a pause.
    @Test func aGapUnderTheThresholdIsNoPause() {
        var m = RateDriftMonitor()
        let before = deliver(&m, from: 0, seconds: 2, deliveredRate: 48000)
        let after = deliver(&m, from: before.end + 0.03, seconds: 1, deliveredRate: 48000)
        #expect(!after.verdicts.contains { if case .paused = $0 { return true } else { return false } })
    }
}

/// The tap's pauses for the record (`TrackAccounting.ioPauseCount` / `ioPauseSeconds`), and the ones nothing explains
/// raised as `tapIOPause`: a second or more with no tick seeing nothing playing and no sleep.
@Suite struct TapIOPausesTests {

    @Test func everyPauseIsCountedAndOnlyAnUnexplainedSecondIsRaised() {
        var p = TapIOPauses()
        let r1 = p.note(seconds: 0.2, during: OutputIdleLatch.Reading())
        #expect(!r1, "under a second: counted, not raised")
        let r2 = p.note(seconds: 1.5, during: OutputIdleLatch.Reading())
        #expect(r2, "a second and a half while something played")
        #expect(p.count == 2)
        #expect(abs(p.seconds - 1.7) < 1e-9)
    }

    /// What the ticks saw explains that much of a pause: 3 s with two closed ticks (at most 3.3 s idle) is explained;
    /// 5 s with one (at most 2.2 s) leaves 2.8 s nothing explains.
    @Test func theIdleTheTicksSawExplainsThatMuch() {
        var p = TapIOPauses()
        let r3 = p.note(seconds: 3, during: OutputIdleLatch.Reading(idleTicks: 2))
        #expect(!r3)
        let r4 = p.note(seconds: 5, during: OutputIdleLatch.Reading(idleTicks: 1))
        #expect(r4)
        #expect(p.count == 2)
    }

    @Test func aSleepExplainsAPause() {
        var p = TapIOPauses()
        let r5 = p.note(seconds: 600, during: OutputIdleLatch.Reading(slept: true))
        #expect(!r5)
        #expect(p.count == 1 && p.seconds == 600)
    }

    /// A stuttering device: every pause counted, at most `maxEvents` raised a session.
    @Test func eventsAreBoundedCountsAreNot() {
        var p = TapIOPauses()
        let raised = (0..<(TapIOPauses.maxEvents + 5)).filter { _ in p.note(seconds: 2, during: OutputIdleLatch.Reading()) }
        #expect(raised.count == TapIOPauses.maxEvents)
        #expect(p.count == TapIOPauses.maxEvents + 5)
    }

    @Test func nonsenseIsIgnored() {
        var p = TapIOPauses()
        let r6 = p.note(seconds: .nan, during: OutputIdleLatch.Reading())
        #expect(!r6)
        let r7 = p.note(seconds: -1, during: OutputIdleLatch.Reading())
        #expect(!r7)
        let r8 = p.note(seconds: .infinity, during: OutputIdleLatch.Reading())
        #expect(!r8)
        #expect(p.count == 0 && p.seconds == 0)
    }

    /// The other side was not captured for that long: the quality notice says so; what was captured is right.
    @Test func anUnexplainedPauseIsAQualityEventNotAContentOne() {
        #expect(CaptureEventKind.qualityCompromising.contains(.tapIOPause))
        #expect(!CaptureEventKind.contentCompromising.contains(.tapIOPause))
    }
}
