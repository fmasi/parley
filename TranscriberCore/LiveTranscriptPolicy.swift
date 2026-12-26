import Foundation

/// Whether the user wants a live preview of the call while it records (#406, docs/specs/live-transcript.md). The
/// preview is a draft: the offline chunked pass stays the record and never reads it. Default `.off` on every Mac.
/// Decode-tolerant: anything but exactly `"on"` — an unknown word, another type, `null` — is `.off`, and never stops the
/// rest of config.json from loading.
public enum LiveTranscriptMode: String, Codable, Equatable, Sendable {
    case off
    case on

    public init(from decoder: Decoder) throws {
        self = (try? decoder.singleValueContainer().decode(String.self)).flatMap(LiveTranscriptMode.init(rawValue:)) ?? .off
    }
}

/// A Mac's memory class, the one input the per-Mac defaults read today (spec §8.4). From `ProcessInfo.physicalMemory`:
/// up to 8 GiB is `constrained`, up to 16 GiB `standard`, more `roomy`. Zero (an unreadable value) is `constrained`:
/// the cautious answer.
public enum MachineClass: String, CaseIterable, Equatable, Sendable {
    case constrained
    case standard
    case roomy

    static let gib: UInt64 = 1 << 30

    public init(ramBytes: UInt64) {
        switch ramBytes {
        case 0...(8 * Self.gib): self = .constrained
        case ...(16 * Self.gib): self = .standard
        default: self = .roomy
        }
    }
}

/// How much of a live preview a Mac can afford (spec §1). `finishedParts`: the chunks already processed, no extra model
/// or CPU. `streaming`: those, then words within seconds from a streaming pass on both streams.
public enum LiveTranscriptTier: String, Equatable, Sendable {
    case finishedParts = "finished_parts"
    case streaming
}

/// The defaults this Mac gets without the user tuning anything (spec §8.4). Only the live tier so far; the diarizer's
/// compute units and the chunk length join after the owner's decisions and the measurements (spec §9, M-3).
public struct SettingsProfile: Equatable, Sendable {
    public let machineClass: MachineClass
    /// Provisional (OWNER, spec §11 q3): an 8 GB Mac gets finished parts only until the M1 Air measurement.
    public let liveTranscriptTier: LiveTranscriptTier

    public init(machineClass: MachineClass) {
        self.machineClass = machineClass
        self.liveTranscriptTier = machineClass == .constrained ? .finishedParts : .streaming
    }

    public init(ramBytes: UInt64) {
        self.init(machineClass: MachineClass(ramBytes: ramBytes))
    }
}

/// Where the recording is, as the preview sees it.
public enum LiveRecordingActivity: Equatable, Sendable {
    /// No recording, or its transcript is written: the draft is gone.
    case idle
    case recording
    /// Stopped; the transcript is not written yet. Finished parts stay up, no new streamed words.
    case finishing
}

/// The system's state, read by the app (`ProcessInfo.thermalState`, `isLowPowerModeEnabled`, the memory-pressure
/// source `ResidentModels` watches) and handed over as values.
public struct LiveTranscriptConditions: Equatable, Sendable {
    public enum Thermal: Equatable, Sendable {
        case nominal, fair, serious, critical
    }

    public var thermal: Thermal
    public var lowPowerMode: Bool
    public var memoryPressure: Bool

    public init(thermal: Thermal = .nominal, lowPowerMode: Bool = false, memoryPressure: Bool = false) {
        self.thermal = thermal
        self.lowPowerMode = lowPowerMode
        self.memoryPressure = memoryPressure
    }

    public static let nominal = LiveTranscriptConditions()
}

/// Why the streaming tier is paused. Finished parts never pause: they cost nothing.
public enum LiveTranscriptPauseReason: String, Equatable, Sendable {
    case memoryPressure = "memory_pressure"
    case thermal
    case lowPowerMode = "low_power_mode"
}

/// What the preview does now.
public enum LiveTranscriptDecision: Equatable, Sendable {
    /// Nothing shown, nothing held.
    case off
    /// The finished parts only, because that is this Mac's tier or the recording is finishing.
    case finishedParts
    /// The finished parts; the streaming tier is paused and holds no model.
    case streamingPaused(LiveTranscriptPauseReason)
    /// The finished parts and the streamed tail.
    case streaming
}

/// The preview's one decision, pure (spec §7). The preview is the first thing to stop: capture and the offline pass are
/// never slowed to keep it running. Precedence of the pauses: memory pressure (what can hurt the record), then heat,
/// then Low Power Mode.
public enum LiveTranscriptPolicy {
    public static func decide(
        mode: LiveTranscriptMode,
        profile: SettingsProfile,
        activity: LiveRecordingActivity,
        conditions: LiveTranscriptConditions
    ) -> LiveTranscriptDecision {
        guard mode == .on else { return .off }
        switch activity {
        case .idle: return .off
        case .finishing: return .finishedParts
        case .recording: break
        }
        guard profile.liveTranscriptTier == .streaming else { return .finishedParts }
        if let reason = pauseReason(conditions) { return .streamingPaused(reason) }
        return .streaming
    }

    static func pauseReason(_ conditions: LiveTranscriptConditions) -> LiveTranscriptPauseReason? {
        if conditions.memoryPressure { return .memoryPressure }
        switch conditions.thermal {
        case .serious, .critical: return .thermal
        case .nominal, .fair: break
        }
        if conditions.lowPowerMode { return .lowPowerMode }
        return nil
    }
}
