import Foundation

/// What the screenshot controller and the Apple Events read of the recording (#209): what Parley is doing, the place on
/// the timeline of a press, and where the session's files go. All on the main actor, none blocks.
extension RecordingCoordinator {
    /// What Parley is doing, in the words the screenshot policy and the scripting commands decide on.
    public var activity: ParleyActivity {
        ParleyActivity.of(phase: appState.phase, startInFlight: isStartInFlight, stopInFlight: stopInFlight,
                          importing: isImporting, naming: isNamingRecording())
    }

    /// A recovery pass holds the gate (the launch's `recoverAtLaunch` until it ends, or a retry pass): no start yet.
    public var isRecoveryInProgress: Bool { recoveryGateHeld }

    /// A press's place: the chunk being recorded and the offset into it; nil when no chunk is being recorded.
    public func screenshotReading() -> ScreenshotClockReading? {
        transcriptionRunner.chunkRotator?.screenshotReading()
    }

    /// The live session's folder and id; nil when nothing is recorded.
    public var screenshotSession: ScreenshotSession? {
        transcriptionRunner.chunkRotator.map { ScreenshotSession(folder: $0.sessionLocation.outputDir, sessionID: $0.sessionLocation.sessionId) }
    }

    /// The start's trigger, once: nil for a recording no one asked to start in this process (a relaunch's resume).
    public func takeStartTrigger() -> RecordingStartTrigger? {
        defer { pendingStartTrigger = nil }
        return pendingStartTrigger
    }
}

extension ParleyActivity {
    /// From the coordinator's state. The order matters: a stop under way is `stopping` even while the phase still says
    /// recording; an import owns `.transcribing`; the naming panel counts only while nothing else runs.
    public static func of(phase: AppState.Phase, startInFlight: Bool, stopInFlight: Bool, importing: Bool, naming: Bool)
        -> ParleyActivity {
        switch phase {
        case .recording:
            return stopInFlight ? .stopping : .recording
        case .transcribing:
            if importing { return .importing }
            return stopInFlight ? .stopping : .transcribing
        case .idle:
            if startInFlight { return .starting }
            if naming { return .naming }
            return .idle
        }
    }
}
