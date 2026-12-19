import Foundation

/// Watches whether an audio device is delivering frames at the rate it *claims* to.
///
/// Bluetooth A2DP → HFP is not a device change, so no output-switch listener fires; the IOProc keeps
/// converting against a stale format, half the frames arrive, the writer pads silence to hold the
/// wall clock, and the remote audio comes out too fast with gaps — correct duration, corrupt content.
/// This compares frames actually delivered against elapsed host time and reports a sustained shortfall.
///
/// This is the pure state machine, extracted from `SystemTapSession` so it can be unit-tested. The
/// invariant it exists to protect broke THREE times when it lived inline: the accumulate/judge/latch
/// steps must advance ATOMICALLY (the caller holds one lock across `record`), and a device rebuild
/// must `reset()` so the next aggregate generation is never judged on the previous generation's frames
/// across a dead rebuild window. Both failure modes are asserted in the tests.
///
/// A PAUSE is not a drift. The tap's IOProc legitimately stops while no process holds the output (gotchas 66
/// and 78: `tap_auto_start`), and the HAL can pause an aggregate's IO (gotcha 73). A device that delivers slowly
/// keeps calling back, each buffer a little later than its frames account for; a paused one stops calling back
/// and then resumes. So each callback measures the host time since the end of what was delivered so far (at the
/// declared rate) that no delivered frame accounts for. More than `gapThresholdSeconds` of it is a pause: the
/// window starts again at that callback, as at a new generation. Less is part of the measurement, so a device that
/// is short all the time, in small pieces, is still a drift. Before this, one 0.4 s pause in a 5 s window read
/// as ~44 kHz delivered (#308's 44042 Hz is not a rate any device runs at) and a 51-minute pause as `actual=0`
/// (#220): a false `rateDrift` in the record, an aggregate rebuild just as audio resumed, and one of the
/// session's two remediations spent.
public struct RateDriftMonitor {

    /// What the caller should do after feeding a callback in.
    public enum Verdict: Equatable {
        /// Not enough evidence yet (still filling the window, or already reported).
        case notYet
        /// Delivered rate is within tolerance of declared; the window has been slid forward.
        case healthy
        /// Sustained mismatch. Reports ONCE — this is a persistent condition, not a glitch, and the
        /// recording is already compromised by the time we can tell.
        case drift(effectiveRate: Double, ratio: Double)
    }

    /// Minimum window before judging, so startup jitter and drift compensation settle out.
    public let windowSeconds: Double
    /// Ratio band. Must be tight enough to see a 44.1/48 kHz mismatch (ratio 0.919) — the original
    /// 0.9–1.1 window structurally could not.
    public let lowerRatio: Double
    public let upperRatio: Double

    /// A pause is more than this many buffer durations (the previous callback's frames at the declared rate) of host
    /// time no delivered frame accounts for. A device delivering at a fraction `r` of its declared rate leaves
    /// `(1/r - 1)` buffer durations uncovered per callback, so 8 keeps every rate down to 1/9 of the declaration
    /// (8 kHz hands-free under 48 kHz is 1/6) a drift, not a stream of pauses.
    public static let gapBufferMultiple = 8.0
    /// The threshold's floor: a callback with very few frames (or a host stamp taken late, `SystemTapSession`'s
    /// "now" fallback) never reads as a pause.
    public static let minimumGapSeconds = 0.05

    private var firstHostNanos: UInt64?
    private var frames: Int = 0
    private var reported = false
    /// Host time up to which the frames delivered so far in this generation account for, at the declared rate.
    private var coveredUntilNanos: UInt64?
    /// The previous callback's frame count: the buffer size the gap threshold is derived from.
    private var lastFrames = 0
    /// The length of the last window judged healthy in this generation; nil before the first one.
    private var priorWindowSeconds: Double?

    /// Set with a `.drift` verdict (#308): how many seconds before that verdict the drift can have begun, at the
    /// earliest. The judged window, plus the part of the window before it that could have drifted and still averaged
    /// within the band: at most `tolerance / |1 - ratio|` of it (the ratio measured over the judged window, which
    /// includes any healthy start, so the post-onset rate is at least as far off and the bound stays conservative).
    /// A drift present from the generation's first callback has only the judged window. nil until a drift is reported.
    public private(set) var onsetWithinSeconds: Double?

    public init(windowSeconds: Double = 5, lowerRatio: Double = 0.95, upperRatio: Double = 1.05) {
        self.windowSeconds = windowSeconds
        self.lowerRatio = lowerRatio
        self.upperRatio = upperRatio
    }

    /// The threshold's ceiling: half of what one pause can take from a window before the band reads the window as a
    /// drift ((1 - 0.95) × 5 s = 0.25 s, so 0.125 s). Every pause long enough to fire on its own starts the window
    /// again, with room for a second one in the same window. With large IO buffers (over ~1,500 frames at 48 kHz)
    /// the ceiling wins over `gapBufferMultiple`, and only drifts down to about a third of the declared rate are
    /// still told from pauses; the pad-ratio backstop (`PadRatioMonitor`) sees the rest.
    public var maximumGapSeconds: Double { (1 - lowerRatio) * windowSeconds / 2 }

    /// How much uncovered host time ends the window as a pause, after a callback of `previousFrames`:
    /// `gapBufferMultiple` buffer durations, held between `minimumGapSeconds` and `maximumGapSeconds`.
    public func gapThresholdSeconds(previousFrames: Int, declaredRate: Double) -> Double {
        let buffer = declaredRate > 0 ? Double(max(0, previousFrames)) / declaredRate : 0
        return min(maximumGapSeconds, max(Self.minimumGapSeconds, Self.gapBufferMultiple * buffer))
    }

    /// Feed one IOProc callback. `mutating` and single-pass by design: the caller advances the whole
    /// state machine under one lock so a teardown cannot land between accumulate and latch.
    public mutating func record(frames newFrames: Int, declaredRate: Double, hostNanos: UInt64) -> Verdict {
        guard declaredRate > 0, !reported else { return .notYet }

        // A pause (the IO stopped, then resumed): start the window again here, as a new generation does. The
        // audio before it was judged healthy or is a partial window; nothing is judged across the pause, and a
        // drift found later is bounded to the audio after it (`priorWindowSeconds` forgotten).
        if let covered = coveredUntilNanos, hostNanos > covered,
           Double(hostNanos - covered) / 1_000_000_000
               > gapThresholdSeconds(previousFrames: lastFrames, declaredRate: declaredRate) {
            firstHostNanos = nil
            frames = 0
            priorWindowSeconds = nil
            coveredUntilNanos = nil
        }
        let delivered = UInt64((Double(max(0, newFrames)) / declaredRate * 1_000_000_000).rounded())
        coveredUntilNanos = max(coveredUntilNanos ?? 0, hostNanos &+ delivered)
        lastFrames = newFrames

        // Count the first callback's frames too: measuring elapsed from callback 0 while counting
        // frames from callback 1 would under-count the rate by one buffer.
        frames += newFrames
        guard let anchor = firstHostNanos else {
            firstHostNanos = hostNanos
            return .notYet
        }

        // Host time before the window's start (a late "now" stamp followed by a device stamp) is no evidence:
        // `&-` would wrap it to centuries and read as a drift to 0 Hz.
        guard hostNanos >= anchor else { return .notYet }
        let elapsed = Double(hostNanos - anchor) / 1_000_000_000
        guard elapsed >= windowSeconds else { return .notYet }

        let effectiveRate = Double(frames) / elapsed
        let ratio = effectiveRate / declaredRate
        if ratio < lowerRatio || ratio > upperRatio {
            reported = true
            let share = ratio < lowerRatio ? (1 - lowerRatio) / (1 - ratio) : (upperRatio - 1) / (ratio - 1)
            onsetWithinSeconds = elapsed + (priorWindowSeconds ?? 0) * min(1, share)
            return .drift(effectiveRate: effectiveRate, ratio: ratio)
        }

        // Healthy: slide the window forward so a rate change LATER in the meeting is still caught,
        // rather than latching an early verdict.
        priorWindowSeconds = elapsed
        firstHostNanos = hostNanos
        frames = 0
        return .healthy
    }

    /// Reset for a new aggregate generation (a device rebuild). Without this, the next generation is
    /// judged on the previous one's accumulated frames across the dead rebuild window — a spurious
    /// alarm — and a stale `reported` latch would permanently disarm the new generation.
    public mutating func reset() {
        firstHostNanos = nil
        frames = 0
        reported = false
        priorWindowSeconds = nil
        onsetWithinSeconds = nil
        coveredUntilNanos = nil
        lastFrames = 0
    }
}
