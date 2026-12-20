import Foundation

/// Watches how much of a written track is silence we FABRICATED rather than captured.
///
/// The timeline padder inserts silence so a track's next sample lands at its true wall-clock
/// position. That is correct behaviour — it is how mic and system stay aligned across start skew and
/// restart gaps — but it has a dangerous side effect: when a device delivers fewer frames than its
/// declared rate implies, the padder quietly makes up the difference, and a detectably-short file
/// becomes an undetectably-corrupt one of exactly the right length. That is what turned the
/// 2026-08-04 rate drift from an obvious failure into 22 minutes nobody noticed.
///
/// The saving grace is that padding only ever fires on DELIVERY DEFICIT, never on quiet audio: a
/// silent remote still delivers buffers full of zeros and needs no padding at all. So the pad ratio
/// separates cleanly — measured 61.1% on the corrupted track versus 0.1% on the healthy mic in the
/// same recording — and it does so without knowing anything about *why* frames went missing. That
/// makes it the one guard that catches this bug class in mechanisms nobody has thought of yet.
public struct PadRatioMonitor {

    public enum Verdict: Equatable {
        /// Not enough audio yet to judge, or already reported.
        case notYet
        /// Padding is within the expected band.
        case healthy
        /// Sustained fabrication. Reports ONCE — a persistent condition, and the original failure was
        /// lost precisely because its per-buffer log fired ~57,000 times.
        case excessive(ratio: Double, paddedSeconds: Double, totalSeconds: Double)
    }

    /// Fraction of the track that may be fabricated before we call it broken. Legitimate padding in a
    /// real meeting lands around 0.1-3% (start skew plus any restart windows); the incident was ~50%.
    /// 10% sits more than an order of magnitude clear of both.
    public let threshold: Double
    /// Leading silence dominates the ratio before real audio arrives, so hold off judging until the
    /// track has enough material that the number means something.
    public let minimumSeconds: Double
    /// Absolute floor, and the reason this detector is usable at all.
    ///
    /// A ratio alone fires far too easily near the start: one gap of G seconds evaluated at the 30 s
    /// mark reads G/30, so a 4-second gap is 13% and trips. Four-second gaps at the start of a HEALTHY
    /// recording are ordinary — a Bluetooth mic taking seconds to negotiate HFP, or one #86 restart
    /// whose first liveness probe misses. Labelling those "content is compromised" would make the
    /// warning background noise within a week, which is worse than not warning at all.
    ///
    /// Requiring real fabricated seconds as well as a high proportion separates them cleanly, and
    /// costs almost nothing in detection latency: a ~50% deficit (the incident) accrues 15 s of pad
    /// within about 30 s of audio, so the real thing is still caught in well under a minute.
    public let minimumPaddedSeconds: Double

    private var padFrames: Int64 = 0
    private var totalFrames: Int64 = 0
    private var reported = false
    /// Whether this track has ever delivered real frames.
    ///
    /// Padding BEFORE the first delivered frame is a start offset, not a deficit: there was nothing
    /// to capture, so nothing went missing. This distinction is what makes the detector usable —
    /// the Core Audio tap delivers NO buffers while the output device is idle, so a recording
    /// started before joining a call accrues pure padding until the call connects. Device-observed
    /// 2026-08-11: a healthy recording read 97.6% zeros in its first 30s and fired at ratio 0.911
    /// on leading silence alone. Starting the recording first is the ordinary way to use the app,
    /// so counting that as corruption makes the label worthless.
    private var hasDeliveredData = false
    /// Frames of padding still to forgive: what is left of a start offset or an idle stretch the padder has not caught
    /// up yet (`record`). Dropped at a rotation: the next chunk's anchor is new, and the old gap is never padded there.
    private var forgivableFrames: Int64 = 0
    /// An idle reading's ceiling, so a corrupt one cannot overflow the frame count (a day).
    private static let maximumIdleSeconds = 86_400.0

    public init(threshold: Double = 0.10, minimumSeconds: Double = 30, minimumPaddedSeconds: Double = 15) {
        self.threshold = threshold
        self.minimumSeconds = minimumSeconds
        self.minimumPaddedSeconds = minimumPaddedSeconds
    }

    /// Feed one append. `padFrames` is the silence just fabricated, `dataFrames` the real samples written alongside it.
    /// `gapFrames`: the gap the padder measured before its cap (`TimelinePad`; nil, `padFrames`). `idleSeconds`: at most
    /// how long nothing was playing since the previous append (`OutputIdleLatch.Reading.idleSecondsAtMost`, the tap only).
    ///
    /// Padding counts only when frames went missing. Not the start offset: the whole gap before the first delivered
    /// frame (the tap has no buffers before it, so its leading pad comes with that frame, gotcha 66; over the padder's
    /// 60 s cap, the rest comes with the next appends). Not a stretch with nothing playing (the tap's IO stops then,
    /// gotcha 78), up to what the watchdog's ticks saw of it. Both are a budget of frames, spent on the pads that follow
    /// until the track has caught up: never more than the gap still to pad, so it cannot outlive the catch-up, and an
    /// idle reading forgives no more than the idle it measured. The data alongside counts as usual.
    public mutating func record(padFrames newPad: Int64, dataFrames: Int64, rate: Double, gapFrames: Int64? = nil,
                                idleSeconds: Double = 0) -> Verdict {
        guard rate > 0, !reported else { return .notYet }
        // Nothing counts until the track proves it can deliver. Once it has, everything counts —
        // including padding, which is the whole point.
        let deliveredBefore = hasDeliveredData
        if dataFrames > 0 { hasDeliveredData = true }
        guard hasDeliveredData else { return .notYet }
        let pad = max(0, newPad)
        let gap = max(pad, gapFrames ?? pad)
        if !deliveredBefore {
            forgivableFrames = gap
        } else {
            let idle = idleSeconds.isFinite && idleSeconds > 0
                ? Int64((min(idleSeconds, Self.maximumIdleSeconds) * rate).rounded(.up)) : 0
            forgivableFrames = min(forgivableFrames + idle, gap)
        }
        let forgiven = min(forgivableFrames, pad)
        forgivableFrames -= forgiven
        let countedPad = pad - forgiven
        padFrames += countedPad
        totalFrames += countedPad + max(0, dataFrames)

        let totalSeconds = Double(totalFrames) / rate
        guard totalSeconds >= minimumSeconds, totalFrames > 0 else { return .notYet }

        let ratio = Double(padFrames) / Double(totalFrames)
        let paddedSeconds = Double(padFrames) / rate
        // BOTH conditions: a high proportion AND enough absolute fabricated time. Either alone
        // misfires — the ratio on early gaps, the absolute figure on genuinely long recordings.
        guard ratio > threshold, paddedSeconds >= minimumPaddedSeconds else { return .healthy }
        reported = true
        return .excessive(ratio: ratio, paddedSeconds: paddedSeconds, totalSeconds: totalSeconds)
    }

    /// Reset the per-CHUNK ratio state at a rotation.
    ///
    /// Deliberately does NOT clear `hasDeliveredData`: a track that delivered in chunk 0 keeps its
    /// pad ratio judged in every later chunk.
    public mutating func reset() {
        padFrames = 0
        totalFrames = 0
        reported = false
        forgivableFrames = 0
    }
}


/// The watchdog's idle readings between two tap appends: the liveness watchdog's 1 Hz tick counts the readings that saw
/// nothing playing (`OutputActivity`, the gate), and the next system append takes them (`PadRatioMonitor.record`'s
/// `idleSeconds`, `TapIOPauses.note`). The tap delivers nothing while nothing plays (gotcha 78), so the pad that append
/// brings covers that stretch. The readings bound how long the stretch was, so a device delivering short while
/// something plays keeps the gate open and its pad still counts. The probe fails open (reads "playing"), so a probe that
/// cannot answer leaves the pad counted, as before. A sleep is marked beside them: nothing is captured while asleep.
public struct OutputIdleLatch: Sendable {
    /// The watchdog's timer (`LivenessWatchdogDriver`): every second, with 100 ms leeway.
    public static let tickSeconds = 1.0
    public static let tickLeewaySeconds = 0.1

    public struct Reading: Equatable, Sendable {
        /// Ticks that saw nothing playing since the last append.
        public var idleTicks: Int
        /// The helper was told the Mac goes to sleep since the last append.
        public var slept: Bool

        public init(idleTicks: Int = 0, slept: Bool = false) {
            self.idleTicks = idleTicks
            self.slept = slept
        }

        /// At most how long nothing was playing: k closed readings of a 1 Hz timer with 100 ms leeway fit in less
        /// than (k + 1) × 1.1 s of idle. None, 0: an idle stretch that no tick saw is not known to have happened.
        public var idleSecondsAtMost: Double {
            idleTicks > 0 ? Double(idleTicks + 1) * (OutputIdleLatch.tickSeconds + OutputIdleLatch.tickLeewaySeconds) : 0
        }
    }

    private var reading = Reading()

    public init() {}

    /// One watchdog tick's gate reading.
    public mutating func tick(gateOpen: Bool) {
        if !gateOpen { reading.idleTicks += 1 }
    }

    /// The Mac is going to sleep (the watchdog's pause).
    public mutating func noteSleep() { reading.slept = true }

    /// What the ticks saw since the last take; clears it.
    public mutating func take() -> Reading {
        defer { reading = Reading() }
        return reading
    }

    public mutating func reset() { reading = Reading() }
}

/// The timeline padder's arithmetic (`AudioOutputHandler.timelineSilencePad`): how much silence puts a track's next
/// sample at its place on the shared timeline. Never trims. A gap over `capSeconds` is padded `capSeconds` at a time,
/// the rest at the next appends; `gap` is the whole of it, for `PadRatioMonitor`'s budget.
public enum TimelinePad {
    /// At most this much silence in one append (a pathological gap is clamped, `padCapExceeded`).
    public static let capSeconds = 60.0

    public static func plan(targetFrames: Int64, framesWritten: Int64, rate: Double) -> (pad: Int64, gap: Int64) {
        let gap = targetFrames - framesWritten
        guard gap > 0 else { return (0, 0) }
        let cap = Int64(rate * capSeconds)
        return (min(gap, max(0, cap)), gap)
    }
}
