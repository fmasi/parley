import Foundation

/// When the rename dialog's Re-detect may run: never beside a live capture.
///
/// A Re-detect decodes a whole channel and holds it with its embeddings (about 0.36 GB per hour of audio; the decode
/// streams each archive into it, gotcha 119, but a 2-hour channel still holds about 0.5 GB with the diarizer's own on
/// top); on a long call that can push an 8 GB Mac into swap, and a swapping Mac is one whose
/// real-time capture can drop audio. So while a recording is starting, running or being finished the button is disabled
/// with one line of why, and a Re-detect that is already running when a recording starts is CANCELLED, not left to finish:
/// its work is a pure read until it writes the transcript at its very end (`TranscriptRediarizer`'s checkpoints throw
/// `CancellationError`; a cancel before its final write leaves the transcript untouched), so a cancel loses minutes of the
/// user's patience and nothing else, while finishing could cost the meeting. A cancel that arrives after the last
/// checkpoint cannot stop the write — the Re-detect then completes, and the dialog must say it did, not that it stopped.
/// The names typed in the dialog stay; the user runs it again afterwards.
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

    /// Whether `message` is one of the refusals above (the dialog shows a refusal as its error line, and clears it once
    /// Re-detect is allowed again — never another error, nor the stopped notice, which stays until the next run).
    public static func isBlockedMessage(_ message: String?) -> Bool {
        message == whileRecording || message == whileFinishing
    }

    /// Whether a Re-detect already running must stop for `blockedReason`: only for a recording — a transcription
    /// finishing in the background is not a capture to protect.
    public static func shouldStopRunning(blockedReason: String?, isRunning: Bool) -> Bool {
        isRunning && blockedReason == whileRecording
    }
}
