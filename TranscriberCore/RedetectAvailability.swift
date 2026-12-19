import Foundation

/// When the rename dialog's Re-detect may run: never beside a live capture.
///
/// A Re-detect decodes a whole channel and holds it with its embeddings (about 0.36 GB per hour of audio, and the decode
/// itself is several times that); on a long call that can push an 8 GB Mac into swap, and a swapping Mac is one whose
/// real-time capture can drop audio. So while a recording is starting, running or being finished the button is disabled
/// with one line of why, and a Re-detect that is already running when a recording starts is CANCELLED, not left to finish:
/// its work is a pure read until it writes the transcript at its very end (`TranscriptRediarizer`'s checkpoints throw
/// `CancellationError`, the transcript is untouched), so a cancel loses minutes of the user's patience and nothing else,
/// while finishing could cost the meeting. The names typed in the dialog stay; the user runs it again afterwards.
///
/// The same rule for an import already lives in `ImportAvailability` (refused while recording; a Record during one
/// stops it, #389) — deliberately a separate decision, the wording differs and an import has a queue of its own.
public enum RedetectAvailability {
    public static let whileRecording = "Not while recording — a re-detect needs a lot of memory and could disturb the recording."
    public static let whileFinishing = "Wait until the recording has been transcribed."

    /// What the dialog says when it stopped a running Re-detect for a recording that started.
    public static let stoppedNotice = "Re-detect was stopped because a recording started. Run it again once the recording is done."

    /// Why Re-detect can't run now, nil when it can. `startInFlight`: a start the UI has committed to whose phase is
    /// still `.idle` (the helper takes up to 20 s to answer).
    public static func blockedReason(isRecording: Bool, isTranscribing: Bool, startInFlight: Bool) -> String? {
        if isRecording || startInFlight { return whileRecording }
        if isTranscribing { return whileFinishing }
        return nil
    }

    /// Whether a Re-detect already running must stop for `blockedReason`: only for a recording — a transcription
    /// finishing in the background is not a capture to protect.
    public static func shouldStopRunning(blockedReason: String?, isRunning: Bool) -> Bool {
        isRunning && blockedReason == whileRecording
    }
}
