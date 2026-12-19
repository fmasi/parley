import Foundation

/// Decides which device may CLOCK the system-audio capture aggregate.
///
/// The tap is a global process tap — it captures system-wide content regardless of route. But the
/// aggregate is clocked by its main sub-device, and that device's cadence decides how many frames
/// per second actually reach the IOProc. Clock off a device that runs slower than the format we
/// declared and the writer pads silence to hold the wall clock: 2x-fast speech with gaps, correct
/// duration, corrupt content.
///
/// The subtle part, and the whole reason this is a separate type: a Bluetooth device's rate at build
/// time predicts nothing about its rate a second later. Recording a call means we open the mic, and
/// opening the mic on an AirPod is exactly what makes macOS flip it A2DP → HFP (48 kHz → 24 kHz).
/// That transition is not a device change, so no HAL listener fires and nothing rebuilds. Reading
/// the rate and trusting it — which is what shipped — loses that race whenever the headset connects
/// just before the mic opens.
///
/// So the rule is transport-based, not rate-based: never clock off Bluetooth. The user keeps
/// listening on their headset either way; we simply stop letting its profile dictate what we record.
public enum ClockAnchorPolicy {

    public enum Reason: String, Equatable, Sendable {
        /// The output is already running at a hands-free rate.
        case degradedRate
        /// The output is Bluetooth: healthy *now*, but free to drop to HFP with no notification.
        case bluetoothVolatileRate
        /// The output is virtual or an aggregate (e.g. a Multi-Output Device): it reports its own
        /// nominal rate while its clock is actually some member device we cannot see from here.
        case virtualVolatileClock
        /// The watchdog measured a real frame shortfall — the device is not delivering what it claims.
        case driftRemediation
        /// The output has input streams of its own (a USB headset, a speakerphone, a dock, an audio interface). As
        /// the aggregate's sub-device it would put its microphone beside the tap's stream, and nothing tells the
        /// two apart (`TapInputLayout`). Its clock is fine; its inputs are the problem.
        case outputHasInputs
    }

    public enum Decision: Equatable, Sendable {
        /// The default output is a safe clock; use it (keeps the aggregate on the device the user hears).
        case keepOutput
        /// Clock off a full-rate device instead.
        case reanchor(Reason)
    }

    /// Rates that only ever appear because a Bluetooth link dropped to a hands-free profile
    /// (A2DP -> HFP). 44.1 kHz is a perfectly healthy rate and must NOT appear here: substituting
    /// the clock for a device that is fine is a risk with no upside.
    public static let handsFreeRates: Set<Int> = [8000, 16000, 24000, 32000]

    /// A rebuild resets the drift monitor, so a device that keeps drifting would rebuild forever,
    /// tearing a dead window in the recording each time. Two attempts, then live with it and let the
    /// anomaly stand in the diagnostics.
    public static let maxDriftRemediations = 2

    /// - Parameters:
    ///   - outputRate: nominal sample rate the default output device reports right now.
    ///   - isBluetooth: whether that device's transport is Bluetooth (classic or LE).
    ///   - isVirtual: whether it is a virtual or aggregate device (e.g. a Multi-Output Device,
    ///     ZoomAudioDevice, BlackHole). Such a device reports its own nominal rate while its actual
    ///     clock comes from a member we cannot inspect here — which may itself be Bluetooth. Without
    ///     this, a Multi-Output of speakers + AirPods reads as a healthy 48 kHz wired device and
    ///     reopens the exact failure this policy exists to prevent, one indirection down.
    ///   - hasInputStreams: whether that device has input streams of its own (or they could not be read:
    ///     pass true, it cannot be ruled out). A sub-device brings its inputs into the aggregate beside the
    ///     tap's, and nothing tells them apart (`TapInputLayout`).
    ///   - forcedByDrift: the watchdog has measured a sustained frame shortfall this session.
    public static func decide(
        outputRate: Int,
        isBluetooth: Bool,
        isVirtual: Bool,
        hasInputStreams: Bool,
        forcedByDrift: Bool
    ) -> Decision {
        // Measured beats claimed: if frames are genuinely short, nothing the device reports about
        // itself is worth consulting.
        if forcedByDrift { return .reanchor(.driftRemediation) }
        // Degraded-rate first — it is the more specific and more actionable diagnosis when both hold.
        if handsFreeRates.contains(outputRate) { return .reanchor(.degradedRate) }
        if isBluetooth { return .reanchor(.bluetoothVolatileRate) }
        if isVirtual { return .reanchor(.virtualVolatileClock) }
        // Last: AirPods have a microphone too, and the more specific reasons above say what to look at.
        if hasInputStreams { return .reanchor(.outputHasInputs) }
        return .keepOutput
    }

    /// One output device the helper could clock the aggregate off instead, as `fullRateAnchor` judges it.
    public struct AnchorCandidate: Equatable, Sendable {
        public var isBuiltIn: Bool
        public var hasOutputStreams: Bool
        /// Its input stream count; nil when it could not be read.
        public var inputStreams: Int?
        public var nominalRate: Double
        public var isVirtual: Bool
        public var isBluetooth: Bool

        public init(isBuiltIn: Bool, hasOutputStreams: Bool, inputStreams: Int?, nominalRate: Double,
                    isVirtual: Bool, isBluetooth: Bool) {
            self.isBuiltIn = isBuiltIn
            self.hasOutputStreams = hasOutputStreams
            self.inputStreams = inputStreams
            self.nominalRate = nominalRate
            self.isVirtual = isVirtual
            self.isBluetooth = isBluetooth
        }
    }

    /// Which device takes over the clock when the output is not kept (the index into `candidates`), or nil when
    /// none may. The Mac's own speakers first (always there, a stable clock); else any physical output that is
    /// neither virtual nor Bluetooth. At `minimum` Hz or more, and never a device with input streams, or whose
    /// input streams could not be read: its microphone would sit in the aggregate beside the tap's input.
    public static func fullRateAnchor(among candidates: [AnchorCandidate], minimum: Double) -> Int? {
        func eligible(_ c: AnchorCandidate) -> Bool {
            c.hasOutputStreams && c.nominalRate >= minimum && c.inputStreams == 0
        }
        if let i = candidates.firstIndex(where: { eligible($0) && $0.isBuiltIn }) { return i }
        return candidates.firstIndex { eligible($0) && !$0.isVirtual && !$0.isBluetooth }
    }

    public static func shouldRemediate(attemptsSoFar: Int) -> Bool {
        attemptsSoFar < maxDriftRemediations
    }
}
