import Foundation

/// The Mac's thermal state as `ProcessInfo` reports it, mirrored so the policy is pure and comparable.
public enum ThermalLevel: Int, Sendable, Comparable, CaseIterable, CustomStringConvertible {
    case nominal, fair, serious, critical

    public init(_ state: ProcessInfo.ThermalState) {
        switch state {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        // A state a later macOS adds is read as hot: chunks one at a time, required work at utility at most, optional
        // work held (the full library check at most `LibraryIndexCoordinator.fullCheckBound`). Nothing is skipped.
        @unknown default: self = .serious
        }
    }

    public static func < (lhs: ThermalLevel, rhs: ThermalLevel) -> Bool { lhs.rawValue < rhs.rawValue }

    public var description: String {
        switch self {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        }
    }
}

/// What the Mac says about its heat and power now: `ProcessInfo.thermalState` and `isLowPowerModeEnabled`.
public struct DeviceConditions: Equatable, Hashable, Sendable, CustomStringConvertible {
    public var thermal: ThermalLevel
    public var lowPowerMode: Bool

    public init(thermal: ThermalLevel = .nominal, lowPowerMode: Bool = false) {
        self.thermal = thermal
        self.lowPowerMode = lowPowerMode
    }

    /// A cool Mac on mains power (and what the test process always sees).
    public static let normal = DeviceConditions()

    /// `serious` or `critical`: macOS is already throttling to cool down. `fair` is a normal working state.
    public var isHot: Bool { thermal >= .serious }
    /// Hot, or in Low Power Mode: Parley takes less of the Mac at once.
    public var isConstrained: Bool { isHot || lowPowerMode }

    public var description: String { "thermal \(thermal), Low Power Mode \(lowPowerMode ? "on" : "off")" }
}

/// Parley's own processing, by what the policy may do to it. Capture is not here: nothing in this policy touches the
/// capture helper, a rotation or a recording's start or stop.
public enum ProcessingWork: String, CaseIterable, Sendable {
    /// A recording's finalized chunk: transcribe, diarize, VAD, echo, archive, persist (`ChunkProcessor`).
    case recordingChunk
    /// A whole file transcribed in one run: "Transcribe a File…", the CLI, a legacy recovery (`TranscriptionRunner.run`).
    /// The plan reaches its echo cancellation and far-end lift (Parley's own queues); the ASR and diarization run in
    /// the caller's task at the caller's priority (an import's, a Stop's), which the policy does not lower.
    case fileTranscription
    /// The rename dialog's Re-detect: the user waits on it.
    case redetect
    /// The Meetings window's index reconcile (`LibraryIndexCoordinator`).
    case libraryIndex
    /// Speaker memory's one-off back-fill (#68; asked through `SpeakerBackfillGating` once it is wired).
    case speakerBackfill
    /// The auto-summary after the rename dialog closes.
    case summary

    /// Required work is never deferred: a recording's words, a file the user asked for, a re-detect the user waits on,
    /// and the summary (see `ProcessingPolicy`). Only the library index and the back-fill may wait for a cooler Mac.
    public var isRequired: Bool {
        switch self {
        case .recordingChunk, .fileTranscription, .redetect, .summary: true
        case .libraryIndex, .speakerBackfill: false
        }
    }
}

/// What the policy says about one kind of work under the current conditions.
public struct ProcessingPlan: Equatable, Sendable {
    public enum Start: Equatable, Sendable {
        /// Run it now.
        case now
        /// Optional work: wait until the Mac is no longer hot (it resumes on its own, and the wait is shown).
        case untilCooler
    }

    public var start: Start
    /// At most this many of this kind at once; nil: the policy sets no limit.
    public var maxConcurrent: Int?
    /// The QoS Parley's own queues and tasks for this work run at. FluidAudio's diarizer workers set their own
    /// (`.userInitiated`, hard-coded in the dependency) and are not reached by it.
    public var qos: DispatchQoS.QoSClass

    public init(start: Start, maxConcurrent: Int?, qos: DispatchQoS.QoSClass) {
        self.start = start
        self.maxConcurrent = maxConcurrent
        self.qos = qos
    }

    /// The Swift task priority matching `qos` (`.userInitiated` and `.high` are one priority; there is no task
    /// priority above it).
    public var taskPriority: TaskPriority {
        switch qos {
        case .userInteractive: .high
        case .userInitiated: .userInitiated
        case .background: .background
        case .utility: .utility
        default: .medium
        }
    }
}

/// The thermal and Low Power policy for Parley's own processing (pure; `ProcessingThrottle` carries it out).
///
/// - A cool Mac on mains power (`nominal`, `fair`): nothing changes.
/// - Hot (`serious`, `critical`) or Low Power Mode: a recording's chunks run one at a time (per recording); required
///   work runs at utility at most (a QoS the user configured lower is kept). Never below utility otherwise: a Stop's
///   wait on its chunks is bounded by the audio still to process, and background QoS on a hot laptop can starve.
///   What the QoS reaches is listed in docs/pipeline.md ("Thermal and Low Power Mode"): Parley's own tasks and queues,
///   never FluidAudio's workers, and a task a Stop awaits is raised to the Stop's priority by Swift itself.
/// - Hot: the library index's full check and the back-fill wait until the Mac cools, and say so; they resume on their
///   own. The index's day-folder passes still run (a recording just finished must appear), in the background, and its
///   full check waits at most `LibraryIndexCoordinator.fullCheckBound`.
/// - Low Power Mode alone defers nothing (some people leave it on for good): optional work runs at background QoS.
/// - The summary always runs now: it runs once, when the rename dialog closes, on a transcript the user may rename
///   next, and its model runs in another process (a local server, macOS) that Parley's QoS does not reach. Holding it
///   back would need a durable queue; that is the owner's call (docs/pipeline.md, "Thermal and Low Power").
public enum ProcessingPolicy {
    public static func plan(for work: ProcessingWork, under conditions: DeviceConditions,
                            configuredQoS: DispatchQoS.QoSClass = .utility) -> ProcessingPlan {
        let base = baseQoS(for: work, configured: configuredQoS)
        switch work {
        case .recordingChunk:
            guard conditions.isConstrained else { return ProcessingPlan(start: .now, maxConcurrent: nil, qos: base) }
            return ProcessingPlan(start: .now, maxConcurrent: 1, qos: lower(base, .utility))
        case .fileTranscription, .redetect:
            return ProcessingPlan(start: .now, maxConcurrent: nil, qos: conditions.isConstrained ? lower(base, .utility) : base)
        case .libraryIndex, .speakerBackfill:
            if conditions.isHot { return ProcessingPlan(start: .untilCooler, maxConcurrent: nil, qos: .background) }
            return ProcessingPlan(start: .now, maxConcurrent: nil, qos: conditions.lowPowerMode ? .background : base)
        case .summary:
            return ProcessingPlan(start: .now, maxConcurrent: nil, qos: base)
        }
    }

    /// Where each kind runs on a cool Mac: the configured `chunk_processing_qos` for a recording's and a file's
    /// transcription, user-initiated for a re-detect (the user waits), utility for the rest.
    static func baseQoS(for work: ProcessingWork, configured: DispatchQoS.QoSClass) -> DispatchQoS.QoSClass {
        switch work {
        case .recordingChunk, .fileTranscription: configured
        case .redetect: .userInitiated
        case .libraryIndex, .speakerBackfill, .summary: .utility
        }
    }

    /// The lower of two QoS classes.
    static func lower(_ a: DispatchQoS.QoSClass, _ b: DispatchQoS.QoSClass) -> DispatchQoS.QoSClass {
        rank(a) <= rank(b) ? a : b
    }

    /// QoS classes in order, background lowest. `unspecified` counts as `default`.
    static func rank(_ qos: DispatchQoS.QoSClass) -> Int {
        switch qos {
        case .background: 0
        case .utility: 1
        case .userInitiated: 3
        case .userInteractive: 4
        default: 2
        }
    }
}

/// The menu's line about work the policy holds back (pure). Nothing is said while nothing waits, hot or not.
public enum ProcessingNotice {
    public static func menuLine(_ snapshot: ProcessingThrottle.Snapshot) -> String? {
        let chunksWaiting = snapshot.waiting[.recordingChunk, default: 0] > 0
        let deferred = [
            (ProcessingWork.libraryIndex, "the Meetings list’s full check waits until it cools down (10 minutes at most)"),
            (.speakerBackfill, "voice learning waits until it cools down"),
        ].filter { snapshot.deferred.contains($0.0) }.map(\.1)
        guard chunksWaiting || !deferred.isEmpty else { return nil }
        let cause = snapshot.conditions.isHot ? "The Mac is hot" : "Low Power Mode"
        var parts: [String] = []
        if chunksWaiting { parts.append("transcribing one part of the recording at a time") }
        parts += deferred
        return "\(cause): \(parts.joined(separator: "; "))."
    }
}
