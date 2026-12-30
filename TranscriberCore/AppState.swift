import Foundation
import Observation
import os

/// A meeting the sensor noticed and the user has not answered yet. Drives the menu-bar icon and the
/// in-menu banner — the backup surfaces behind the island (#118).
public struct DetectedMeeting: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// "Zoom call in progress" + Record.
        case start
        /// The user chose Record while transcribing; starts when the phase becomes idle.
        case queued
        /// "Zoom released the microphone" + Stop.
        case stop
    }
    public let app: MeetingApp
    public let kind: Kind
    public init(app: MeetingApp, kind: Kind) { self.app = app; self.kind = kind }
}

@MainActor
@Observable
public final class AppState {
    public enum Phase: Equatable {
        case idle
        case recording(since: Date)
        case transcribing(progress: String)
    }

    public var phase: Phase = .idle {
        didSet {
            if oldValue != self.phase {
                Logger.state.info("State: \(String(describing: oldValue), privacy: .public) -> \(String(describing: self.phase), privacy: .public)")
            }
            // Alarms scoped to the recording go with it; machine-level and unacknowledged ones stay.
            if !isRecording { changeAlarms { $0.recordingEnded() } }
        }
    }
    public var lastTranscriptPath: String?
    public var lastJsonPath: String?
    /// Non-nil when recording was interrupted and auto-recovered.
    /// Shown as a warning in the menu until the user explicitly dismisses it.
    public var interruptionWarning: String?
    /// Non-nil when recording failed unrecoverably (e.g. XPC crash with failed retry).
    /// Shown as a critical alert in the menu. Stays until user explicitly dismisses.
    public var criticalError: String?
    /// Non-nil while a meeting-sensing offer is standing (start, queued, or stop).
    public var detectedMeeting: DetectedMeeting?
    /// Sticky alarms (§6). Helper-owned kinds mirror the helper's snapshot; app-owned kinds are
    /// raised here. Nothing benign can overwrite them; `interruptionWarning` stays the transient slot.
    /// A single past-tense banner is exactly how #220 went unnoticed for 51 minutes.
    ///
    /// Observed by what it shows only (`CaptureAlarmRegistry.shown`): the 5 s status poll applies a snapshot and clears
    /// `helperUnresponsive` every time, and a write that changed nothing a reader sees would re-evaluate the menu bar
    /// scene and every view that reads the alarms. The registry's bookkeeping (sequence, episodes) still changes.
    public var alarms: CaptureAlarmRegistry {
        access(keyPath: \.alarms)
        return alarmRegistry
    }
    @ObservationIgnored private var alarmRegistry = CaptureAlarmRegistry()
    public var activeAlarms: [AlarmKind: ActiveAlarm] { alarms.alarms }

    /// Every change to the alarms goes through here: observers hear of it only when what the registry shows changed.
    private func changeAlarms<Result>(_ change: (inout CaptureAlarmRegistry) -> Result) -> Result {
        var registry = alarmRegistry
        let result = change(&registry)
        if registry.shown != alarmRegistry.shown {
            withMutation(keyPath: \.alarms) { alarmRegistry = registry }
        } else {
            alarmRegistry = registry
        }
        return result
    }

    public var errorMessage: String? {
        didSet {
            if let msg = self.errorMessage {
                Logger.state.info("Error set: \(msg, privacy: .private)")
            } else if oldValue != nil {
                Logger.state.info("Error cleared")
            }
        }
    }

    public var truncatedErrorMessage: String? {
        guard let msg = errorMessage else { return nil }
        if msg.count <= 80 { return msg }
        return String(msg.prefix(80)) + "..."
    }

    public init() {}

    /// Apply a live capture-quality anomaly from the helper: a transient notice only (the sticky state
    /// is the helper's alarm snapshot). Returns true when the System Audio Recording permission needs
    /// fixing, so the caller can open the repair window (#220).
    @discardableResult
    public func noteQualityAnomaly(kind: String, message: String) -> Bool {
        interruptionWarning = message
        return kind == CaptureEventKind.systemAudioPermissionDenied.rawValue
    }

    /// Applies the helper's snapshot; a kind this build does not know becomes one generic app alarm
    /// (never silently dropped — a newer helper is telling us something), cleared once it is gone.
    /// Returns whether the registry adopted it: a rejected (late or replaced-helper) snapshot changes
    /// nothing, the unknown-kind alarm included.
    @discardableResult
    public func applyHelperSnapshot(_ snapshot: CaptureStatusSnapshot) -> Bool {
        guard changeAlarms({ $0.apply(snapshot) }) else { return false }
        if snapshot.unknownAlarmKinds.isEmpty {
            _ = changeAlarms { $0.clear(.unknownHelperAlarm) }
        } else {
            changeAlarms { $0.raise(.unknownHelperAlarm, message: "The capture helper reported a problem this version of Parley can’t show (\(snapshot.unknownAlarmKinds.joined(separator: ", "))). Update Parley.", now: Date()) }
        }
        return true
    }
    @discardableResult
    public func raiseAppAlarm(_ kind: AlarmKind, message: String, now: Date = Date()) -> Bool { changeAlarms { $0.raise(kind, message: message, now: now) } }
    /// A pass's row, part by part (L review 271): see `CaptureAlarmRegistry.raise(_:parts:now:)`.
    @discardableResult
    public func raiseAppAlarm(_ kind: AlarmKind, parts: [String], now: Date = Date()) -> Bool { changeAlarms { $0.raise(kind, parts: parts, now: now) } }
    /// A per-session row's message revised (L review 255): see `CaptureAlarmRegistry.revise`.
    @discardableResult
    public func reviseAppAlarm(_ kind: AlarmKind, replacing old: String, with new: String, now: Date = Date()) -> Bool {
        changeAlarms { $0.revise(kind, replacing: old, with: new, now: now) }
    }
    public func clearAppAlarm(_ kind: AlarmKind) { _ = changeAlarms { $0.clear(kind) } }
    /// Only past events (`isAcknowledgeable`) can be dismissed; a live condition clears only when it ends. Through
    /// the registry's `acknowledge` (L review 91): a helper-owned one stays dismissed across that helper's next
    /// snapshots of the same episode.
    public func acknowledge(_ kind: AlarmKind) { changeAlarms { $0.acknowledge(kind) } }
    public func markNotified(_ kind: AlarmKind, now: Date = Date()) { changeAlarms { $0.markNotified(kind, now: now) } }
    /// The helper's evidence (§6.2): each clears only the stale kinds it disproves on that track.
    public func noteFirstFrames(track: CaptureTrack, helperSessionId: String) { changeAlarms { $0.noteFirstFrames(track: track, helperSessionId: helperSessionId) } }
    public func noteRealAudio(track: CaptureTrack, helperSessionId: String) { changeAlarms { $0.noteRealAudio(track: track, helperSessionId: helperSessionId) } }
    public func noteWriteSucceeded(helperSessionId: String) { changeAlarms { $0.noteWriteSucceeded(helperSessionId: helperSessionId) } }

    /// The other side is not being captured, for whatever reason the helper reported.
    public var remoteAudioNotCaptured: Bool { alarms.alarms.keys.contains { $0.track == .system } }
    public var crashProtectionOff: Bool { alarms.alarms[.crashProtectionOff] != nil }

    /// Whether the menu's alert area has anything to show. The sticky alarm rows live in that area, so
    /// they must count here: gating the area on the dismissible banners alone hid the row as soon as
    /// the user dismissed one (PR #222 review).
    public var hasMenuAlerts: Bool {
        criticalError != nil || interruptionWarning != nil || truncatedErrorMessage != nil || !alarms.isEmpty
            || recordingsFolderSyncWarning != nil
    }

    /// The recordings folder is one a cloud service syncs, so the meetings in it leave the Mac (`RecordingsFolderSync`):
    /// set at launch and after a folder change, cleared when the folder is changed or kept on purpose. Shown in the menu.
    public var recordingsFolderSyncWarning: RecordingsFolderSync.Warning?

    /// What Parley's processing holds back while the Mac is hot or in Low Power Mode (`ProcessingNotice`), or nil while
    /// nothing waits. Informational, shown in the menu; it clears itself when the work starts.
    public var processingNotice: String?

    public var isIdle: Bool {
        if case .idle = phase { return true }
        return false
    }

    public var isRecording: Bool {
        if case .recording = phase { return true }
        return false
    }

    public var isTranscribing: Bool {
        if case .transcribing = phase { return true }
        return false
    }

    public var menuBarIcon: String {
        if criticalError != nil { return "exclamationmark.triangle.fill" }
        if errorMessage != nil { return "exclamationmark.triangle" }
        switch phase {
        // Only kinds that outlive a recording can still be active while idle. An alarm outranks a
        // standing meeting offer.
        case .idle:
            if !alarms.isEmpty { return "exclamationmark.triangle" }
            return detectedMeeting != nil ? "mic.badge.plus" : "mic"
        case .recording:
            if !alarms.isEmpty || interruptionWarning != nil { return "exclamationmark.bubble" }
            return "microphone.and.signal.meter.fill"
        case .transcribing: return "hourglass"
        }
    }

}
