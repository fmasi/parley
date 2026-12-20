import Testing
@testable import TranscriberCore

/// The mechanism-independent backstop.
///
/// On 2026-08-04 the tap delivered ~24738 fps against a declared 48000, so `timelineSilencePad`
/// inserted a small catch-up pad before EVERY buffer to hold the wall clock. Measured on the real
/// file: 61.1% of the stream was zero-runs across 56,737 discrete runs averaging 15.6 ms — while the
/// healthy mic track was 0.1%. The pads were computed, logged 57,000 times at info level, and never
/// counted. Nothing anywhere compared them to the total.
///
/// Padding is legitimate (start skew, restart gaps) but it only ever happens when delivered frames
/// fall behind wall clock — it measures DELIVERY DEFICIT, not quiet audio. A quiet remote still
/// delivers buffers of zeros and pads nothing. That is what makes the ratio a near-false-positive-free
/// signal, and why it catches any future clock lie regardless of mechanism.
@Suite struct PadRatioMonitorTests {

    private static func rate() -> Double { 48000 }

    // MARK: - The incident

    /// ~50% deficit sustained. This is the shape that must never pass silently again.
    @Test func halfRateDeliveryIsFlagged() {
        var monitor = PadRatioMonitor()
        // 60s of audio where every second needs ~0.5s of catch-up padding. The verdict latches once,
        // so keep the FIRST non-quiet answer rather than the last call's.
        var fired: PadRatioMonitor.Verdict?
        for _ in 0..<60 {
            let v = monitor.record(padFrames: 24_000, dataFrames: 24_000, rate: Self.rate())
            if case .excessive = v, fired == nil { fired = v }
        }
        guard case .excessive(let ratio, _, _) = fired else {
            Issue.record("expected .excessive, got \(String(describing: fired))")
            return
        }
        #expect(ratio > 0.45 && ratio < 0.55)
    }

    /// Reports ONCE — this is a persistent condition, and 57,000 notifications is how the original
    /// signal got lost in the first place.
    @Test func reportsOnlyOnce() {
        var monitor = PadRatioMonitor()
        for _ in 0..<60 { _ = monitor.record(padFrames: 24_000, dataFrames: 24_000, rate: Self.rate()) }
        let after = monitor.record(padFrames: 24_000, dataFrames: 24_000, rate: Self.rate())
        #expect(after == .notYet)
    }

    // MARK: - Legitimate padding must stay quiet

    /// One second of start skew across a 24-minute meeting is ~0.07%. Nowhere near the threshold.
    @Test func startSkewIsNotFlagged() {
        var monitor = PadRatioMonitor()
        var verdict = monitor.record(padFrames: 48_000, dataFrames: 0, rate: Self.rate())   // 1s skew
        for _ in 0..<(24 * 60) {
            verdict = monitor.record(padFrames: 0, dataFrames: 48_000, rate: Self.rate())
        }
        #expect(verdict == .healthy)
    }

    /// A couple of multi-second restart gaps in a long meeting are expected and must not cry wolf.
    @Test func restartGapsAreNotFlagged() {
        var monitor = PadRatioMonitor()
        var verdict = PadRatioMonitor.Verdict.notYet
        for minute in 0..<24 {
            // 3s of gap at two points in the meeting.
            let pad: Int64 = (minute == 5 || minute == 17) ? 48_000 * 3 : 0
            verdict = monitor.record(padFrames: pad, dataFrames: 48_000 * 60, rate: Self.rate())
        }
        #expect(verdict == .healthy)
    }

    // MARK: - The early window (council finding)

    /// A ratio alone fires far too easily near the start: a single gap of G seconds evaluated at
    /// t=30s reads G/30, so a 4-second gap is 13% and trips. Real 4-second gaps at the start of a
    /// healthy recording are ORDINARY — a Bluetooth mic taking seconds to negotiate HFP, or one #86
    /// restart whose first liveness probe misses. Crying wolf on the start of a normal meeting would
    /// make the whole signal worthless within a week. An absolute floor is what separates them.
    @Test func bluetoothMicBringUpAtStartDoesNotFire() {
        var monitor = PadRatioMonitor()
        var fired: PadRatioMonitor.Verdict?
        // 3.5s of leading pad while the headset negotiates, then a clean minute of audio.
        var v = monitor.record(padFrames: 48_000 * 7 / 2, dataFrames: 0, rate: Self.rate())
        if case .excessive = v { fired = v }
        for _ in 0..<60 {
            v = monitor.record(padFrames: 0, dataFrames: 48_000, rate: Self.rate())
            if case .excessive = v, fired == nil { fired = v }
        }
        #expect(fired == nil, "a 3.5s start gap must not be called corruption")
    }

    /// The worst realistic benign case: an SCK restart at the start costing ~8s (rebuild + a missed
    /// 4s liveness probe + backoff), inside the first 30 seconds.
    @Test func earlyRestartGapDoesNotFire() {
        var monitor = PadRatioMonitor()
        var fired: PadRatioMonitor.Verdict?
        var v = monitor.record(padFrames: 48_000 * 8, dataFrames: 0, rate: Self.rate())
        if case .excessive = v { fired = v }
        for _ in 0..<120 {
            v = monitor.record(padFrames: 0, dataFrames: 48_000, rate: Self.rate())
            if case .excessive = v, fired == nil { fired = v }
        }
        #expect(fired == nil, "an 8s early restart gap must not be called corruption")
    }

    /// The floor must not blunt real detection: a ~50% deficit accrues the absolute floor within
    /// seconds, so the incident is still caught almost as fast as before.
    @Test func realDeficitStillFiresPromptly() {
        var monitor = PadRatioMonitor()
        var firedAtSecond: Int?
        for second in 1...120 {
            let v = monitor.record(padFrames: 24_000, dataFrames: 24_000, rate: Self.rate())
            if case .excessive = v, firedAtSecond == nil { firedAtSecond = second }
        }
        guard let firedAtSecond else {
            Issue.record("half-rate delivery must still fire")
            return
        }
        #expect(firedAtSecond <= 45, "detection should stay prompt, fired at \(firedAtSecond)s")
    }

    // MARK: - THE 2026-08-11 FALSE POSITIVE (device-observed)

    /// The first real-world firing of this detector was WRONG, and the recording was healthy.
    ///
    /// A call recorded on speaker: capture started at 11:59:44, the call audio began ~60s later.
    /// Measured zero-sample ratio on the system track — 97.6% in 0-30s, 2.8% from 60-300s, 4.2%
    /// overall. Nothing was wrong with it. But the monitor judged at exactly t=30s and saw 27s of
    /// padding in 30s (ratio 0.911), clearing both the ratio threshold and the 15s absolute floor.
    ///
    /// The cause is a property of the Core Audio tap that SCK does not share: the tap delivers no
    /// buffers at all while the output device is idle. Before the call connects there is genuinely
    /// nothing to capture, so the padder fills wall clock and every one of those frames counts as
    /// "fabricated". Starting a recording before joining the call is the single most common way to
    /// use this app, so this fires on the ordinary case.
    ///
    /// The distinction that matters: padding BEFORE a track has ever delivered data is a start
    /// offset, not a deficit. Only once frames are flowing does missing frames mean something.
    @Test func leadingSilenceBeforeTheCallStartsIsNotCorruption() {
        var monitor = PadRatioMonitor()
        var fired: PadRatioMonitor.Verdict?
        // 60s of pure padding — the tap delivers nothing while the output device is idle.
        for _ in 0..<60 {
            let v = monitor.record(padFrames: 48_000, dataFrames: 0, rate: Self.rate())
            if case .excessive = v, fired == nil { fired = v }
        }
        // Then the call connects and audio flows normally for 5 minutes.
        for _ in 0..<300 {
            let v = monitor.record(padFrames: 0, dataFrames: 48_000, rate: Self.rate())
            if case .excessive = v, fired == nil { fired = v }
        }
        #expect(fired == nil, "a recording started before the call must not be called corrupted")
    }

    /// The corollary that must still hold: once a track HAS delivered data, a sustained deficit is
    /// real and must fire. This is the 2026-08-04 shape — the tap was delivering (a call was
    /// connected) at roughly half the declared rate.
    @Test func deficitAfterDataStartsStillFires() {
        var monitor = PadRatioMonitor()
        var fired: PadRatioMonitor.Verdict?
        // Leading silence first — must be ignored, not merely diluted.
        for _ in 0..<60 {
            _ = monitor.record(padFrames: 48_000, dataFrames: 0, rate: Self.rate())
        }
        // Now frames flow, but only half of what the declared rate implies.
        for _ in 0..<60 {
            let v = monitor.record(padFrames: 24_000, dataFrames: 24_000, rate: Self.rate())
            if case .excessive = v, fired == nil { fired = v }
        }
        guard case .excessive(let ratio, _, _) = fired else {
            Issue.record("a real deficit after data starts must still fire, got \(String(describing: fired))")
            return
        }
        // The leading silence must not inflate the ratio either — this is ~0.5, not ~0.8.
        #expect(ratio > 0.45 && ratio < 0.55, "leading silence must be excluded from the ratio, got \(ratio)")
    }

    // MARK: - Warm-up

    /// Leading silence dominates the ratio before any real audio arrives, so a verdict must wait for
    /// enough material to judge — otherwise every recording trips on its own first second.
    @Test func staysSilentUntilEnoughAudio() {
        var monitor = PadRatioMonitor()
        let verdict = monitor.record(padFrames: 48_000, dataFrames: 0, rate: Self.rate())
        #expect(verdict == .notYet)
    }

    @Test func thresholdBoundaryIsRespected() {
        var monitor = PadRatioMonitor(threshold: 0.10, minimumSeconds: 30)
        var verdict = PadRatioMonitor.Verdict.notYet
        // Exactly 5% padding sustained over well past the warm-up — under the bar, stays quiet.
        for _ in 0..<120 {
            verdict = monitor.record(padFrames: 2_400, dataFrames: 45_600, rate: Self.rate())
        }
        #expect(verdict == .healthy)
    }

    // MARK: - Hygiene

    @Test func resetClearsStateAndRearms() {
        var monitor = PadRatioMonitor()
        for _ in 0..<60 { _ = monitor.record(padFrames: 24_000, dataFrames: 24_000, rate: Self.rate()) }
        monitor.reset()
        var fired: PadRatioMonitor.Verdict?
        for _ in 0..<60 {
            let v = monitor.record(padFrames: 24_000, dataFrames: 24_000, rate: Self.rate())
            if case .excessive = v, fired == nil { fired = v }
        }
        // Re-armed: the same condition is reported again for the new generation.
        guard case .excessive = fired else {
            Issue.record("expected .excessive after reset, got \(String(describing: fired))")
            return
        }
    }

    @Test func zeroRateIsSafe() {
        var monitor = PadRatioMonitor()
        #expect(monitor.record(padFrames: 100, dataFrames: 100, rate: 0) == .notYet)
    }

    // MARK: - Padding over a stretch with nothing to capture (the tap is idle while nothing plays)

    /// The tap's real shape (gotchas 66 / 78): it delivers NOTHING while the output is idle, so the leading pad
    /// never arrives on its own. It comes in the same append as the first delivered buffer: up to 60 s of pad
    /// beside 512 frames. That pad is before the first delivered frame, a start offset (gotcha 66), and must not
    /// count. The test above feeds the pad alone, which the tap path never does.
    @Test func leadingPadDeliveredWithTheFirstBufferIsNotCorruption() {
        var monitor = PadRatioMonitor()
        var fired: PadRatioMonitor.Verdict?
        var v = monitor.record(padFrames: 48_000 * 60, dataFrames: 512, rate: Self.rate())
        if case .excessive = v { fired = v }
        for _ in 0..<300 {
            v = monitor.record(padFrames: 0, dataFrames: 48_000, rate: Self.rate())
            if case .excessive = v, fired == nil { fired = v }
        }
        #expect(fired == nil, "a call that starts a minute after the recording is not a corrupted recording")
    }

    /// A start offset longer than the padder's 60 s cap (`TimelinePad`): the first delivered append pads 60 s and the
    /// next one pads the rest. All of it was before the first delivered frame, so none of it counts: the forgiven
    /// budget is the whole gap the padder measured, not the one append's capped pad.
    @Test func leadInLongerThanThePadCapIsNotCorruption() {
        var tap = TapTimeline()
        tap.position += 90 * 48_000   // no tick saw the output idle: the start offset is forgiven on its own
        tap.playing(seconds: 120)
        #expect(tap.fired == nil, "a call that starts 90 s after the recording is not a corrupted recording")
        #expect(tap.padFrames == 90 * 48_000, "the padder caught the whole lead-in up (control)")
    }

    /// Mid-chunk, through the real sequence: a video played, then nothing for two minutes (the watchdog's ticks see
    /// nothing playing; the tap delivers nothing, gotcha 78), then the call. The padder catches the track up over two
    /// appends (60 s, then 60 s); the second takes no idle reading, the budget the first left covers it.
    @Test func twoMinutesWithNothingPlayingIsNotCorruption() {
        var tap = TapTimeline()
        tap.playing(seconds: 20)
        tap.nothingPlays(seconds: 120)
        tap.playing(seconds: 120)
        #expect(tap.fired == nil, "two minutes with nothing playing is not a delivery deficit")
        #expect(tap.padFrames >= 120 * 48_000, "the gap was padded in full, over more than one append (control)")
    }

    /// Control for the above: the same two minutes with the output playing all along (a stalled device) is a deficit.
    @Test func theSameStallWithTheOutputPlayingIsADeficit() {
        var tap = TapTimeline()
        tap.playing(seconds: 20)
        tap.stalls(seconds: 120)
        tap.playing(seconds: 120)
        #expect(tap.fired != nil)
    }

    /// The budget is what the ticks saw, not the whole pad: one closed tick in a 30 s stall forgives at most
    /// (1 + 1) × 1.1 s, and the other ~28 s still count.
    @Test func oneClosedTickForgivesNoMoreThanTheIdle() {
        var tap = TapTimeline()
        tap.playing(seconds: 20)
        tap.stalls(seconds: 30, closedTicks: 1)
        tap.playing(seconds: 120)
        guard case .excessive(_, let padded, _) = tap.fired else {
            Issue.record("a 30 s stall with one closed tick must still count as a deficit")
            return
        }
        #expect(padded >= 27 && padded < 28.5, "forgiven: at most 2.2 s of the 30 (was \(30 - padded) s)")
    }

    /// An idle budget ends with the catch-up: 100 closed ticks bound the idle under 111.1 s, but only the 100 s gap
    /// is forgiven, and nothing is left over for a stall later on.
    @Test func anIdleBudgetEndsWithTheCatchUp() {
        var tap = TapTimeline()
        tap.playing(seconds: 20)
        tap.nothingPlays(seconds: 100)
        tap.playing(seconds: 10)
        tap.stalls(seconds: 30)
        tap.playing(seconds: 60)
        guard case .excessive(_, let padded, _) = tap.fired else {
            Issue.record("a 30 s stall while something plays is a deficit")
            return
        }
        #expect(padded >= 29.5, "the whole stall counts, none of the idle's slack (was \(padded) s)")
    }

    /// The incident's shape stays caught: a device delivering half while something plays, with the probe reading
    /// "nothing plays" now and then. Each closed tick forgives at most the pad of the append that takes it.
    @Test func halfRateWithIdleBlipsStillFires() {
        var tap = TapTimeline()
        for second in 0..<120 {
            tap.latch.tick(gateOpen: second % 10 != 5)
            tap.append(frames: 24_000, spanning: 48_000)
        }
        #expect(tap.fired != nil)
    }

    /// A rotation drops what is left of a budget: the next chunk's anchor is new, and the old gap is never padded there.
    @Test func aRotationDropsWhatIsLeftOfTheBudget() {
        var monitor = PadRatioMonitor()
        _ = monitor.record(padFrames: 48_000 * 60, dataFrames: 512, rate: Self.rate(), gapFrames: 48_000 * 90)
        monitor.reset()
        var fired: PadRatioMonitor.Verdict?
        let v = monitor.record(padFrames: 48_000 * 30, dataFrames: 512, rate: Self.rate(), gapFrames: 48_000 * 30)
        if case .excessive = v { fired = v }
        for _ in 0..<100 {
            let w = monitor.record(padFrames: 0, dataFrames: 48_000, rate: Self.rate())
            if case .excessive = w, fired == nil { fired = w }
        }
        #expect(fired != nil, "a 30 s gap in a new chunk, with nothing idle seen, is a deficit")
    }

    /// The padder's cap: at most 60 s an append, and the gap it measured before capping, for the budget.
    @Test func timelinePadCapsAnAppendAndReportsTheGap() {
        let r = Self.rate()
        let capped = TimelinePad.plan(targetFrames: 90 * 48_000, framesWritten: 0, rate: r)
        #expect(capped.pad == 60 * 48_000 && capped.gap == 90 * 48_000)
        let small = TimelinePad.plan(targetFrames: 1_000, framesWritten: 400, rate: r)
        #expect(small.pad == 600 && small.gap == 600)
        let ahead = TimelinePad.plan(targetFrames: 400, framesWritten: 1_000, rate: r)
        #expect(ahead.pad == 0 && ahead.gap == 0, "never trims")
    }

    /// The watchdog's side: closed ticks are counted until an append takes them, with a sleep mark beside them.
    @Test func outputIdleLatch() {
        var latch = OutputIdleLatch()
        let fresh = latch.take()
        #expect(fresh == OutputIdleLatch.Reading() && fresh.idleSecondsAtMost == 0)
        latch.tick(gateOpen: true)
        let afterOpen = latch.take()
        #expect(afterOpen.idleTicks == 0 && afterOpen.idleSecondsAtMost == 0)
        latch.tick(gateOpen: false)
        latch.tick(gateOpen: true)
        latch.tick(gateOpen: false)
        let marked = latch.take()
        #expect(marked.idleTicks == 2, "every closed tick since the last append counts, even if the gate opened between")
        #expect(abs(marked.idleSecondsAtMost - 3.3) < 1e-9, "k closed 1 Hz readings (100 ms leeway) fit in < (k + 1) × 1.1 s")
        let again = latch.take()
        #expect(again.idleTicks == 0, "taken once")
        latch.noteSleep()
        let slept = latch.take()
        #expect(slept.slept && slept.idleTicks == 0)
        latch.tick(gateOpen: false)
        latch.noteSleep()
        latch.reset()
        let afterReset = latch.take()
        #expect(afterReset == OutputIdleLatch.Reading())
    }
}

/// The tap's append path as `AudioOutputHandler` runs it: the padder (`TimelinePad`, at most 60 s an append) catches
/// the track up to each buffer's place on the timeline, and each append takes the watchdog's idle reading
/// (`OutputIdleLatch`), ticked once a second. One second of playing is one tick and one buffer.
private struct TapTimeline {
    var monitor = PadRatioMonitor()
    var latch = OutputIdleLatch()
    let rate = 48_000.0
    /// Frames written to the track, padding included.
    var written: Int64 = 0
    /// The next buffer's place on the timeline, in frames from the anchor.
    var position: Int64 = 0
    var padFrames: Int64 = 0
    var fired: PadRatioMonitor.Verdict?

    mutating func append(frames: Int64, spanning span: Int64) {
        let plan = TimelinePad.plan(targetFrames: position, framesWritten: written, rate: rate)
        written += plan.pad + frames
        padFrames += plan.pad
        let v = monitor.record(padFrames: plan.pad, dataFrames: frames, rate: rate, gapFrames: plan.gap,
                               idleSeconds: latch.take().idleSecondsAtMost)
        if case .excessive = v, fired == nil { fired = v }
        position += span
    }

    mutating func playing(seconds: Int) {
        for _ in 0..<seconds {
            latch.tick(gateOpen: true)
            append(frames: 48_000, spanning: 48_000)
        }
    }

    /// Nothing plays: the ticks see it, and the tap delivers nothing.
    mutating func nothingPlays(seconds: Int) {
        for _ in 0..<seconds {
            latch.tick(gateOpen: false)
            position += 48_000
        }
    }

    /// Something plays but nothing is delivered (a stalled device); the first `closedTicks` ticks misread it as idle.
    mutating func stalls(seconds: Int, closedTicks: Int = 0) {
        for i in 0..<seconds {
            latch.tick(gateOpen: i >= closedTicks)
            position += 48_000
        }
    }
}
