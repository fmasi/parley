import Foundation
import Testing
@testable import TranscriberCore

/// Re-detect decodes a whole channel (GBs on a long call): never beside a live capture on an 8 GB Mac. The pure decision
/// the rename dialog reads (perf/safety-gates).
@Suite struct RedetectAvailabilityTests {
    @Test func idleAllowsRedetect() {
        #expect(RedetectAvailability.blockedReason(isRecording: false, isTranscribing: false, startInFlight: false) == nil)
    }

    @Test func aRecordingBlocksIt() {
        let reason = RedetectAvailability.blockedReason(isRecording: true, isTranscribing: false, startInFlight: false)
        #expect(reason == RedetectAvailability.whileRecording)
        #expect(reason?.contains("recording") == true)
    }

    @Test func aStartInFlightBlocksItBeforeThePhaseSaysSo() {
        // The phase is still idle while the helper starts: the decision must not wait for `.recording`.
        #expect(RedetectAvailability.blockedReason(isRecording: false, isTranscribing: false, startInFlight: true)
                == RedetectAvailability.whileRecording)
    }

    @Test func aRecordingBeingFinishedBlocksIt() {
        let reason = RedetectAvailability.blockedReason(isRecording: false, isTranscribing: true, startInFlight: false)
        #expect(reason == RedetectAvailability.whileFinishing)
    }

    @Test func recordingOutranksFinishing() {
        // A recording that began while the last one finishes: say the one that matters.
        #expect(RedetectAvailability.blockedReason(isRecording: true, isTranscribing: true, startInFlight: true)
                == RedetectAvailability.whileRecording)
    }

    @Test func aRunningRedetectIsStoppedOnlyWhenBlockedAndRunning() {
        #expect(RedetectAvailability.shouldStopRunning(blockedReason: RedetectAvailability.whileRecording, isRunning: true))
        #expect(!RedetectAvailability.shouldStopRunning(blockedReason: RedetectAvailability.whileRecording, isRunning: false))
        #expect(!RedetectAvailability.shouldStopRunning(blockedReason: nil, isRunning: true))
    }

    @Test func aRunningRedetectIsStoppedOnlyForARecording() {
        // The recording is what it must not disturb: a transcription finishing in the background is not stopped.
        #expect(!RedetectAvailability.shouldStopRunning(blockedReason: RedetectAvailability.whileFinishing, isRunning: true))
    }

    @Test func theBlockedLinesAreRecognisedSoTheDialogCanClearThem() {
        // The dialog shows a refusal as its error line; once Re-detect is allowed again that line must not linger.
        #expect(RedetectAvailability.isBlockedMessage(RedetectAvailability.whileRecording))
        #expect(RedetectAvailability.isBlockedMessage(RedetectAvailability.whileFinishing))
        #expect(!RedetectAvailability.isBlockedMessage(RedetectAvailability.stoppedNotice))
        #expect(!RedetectAvailability.isBlockedMessage("Re-detection failed. See Console for details."))
        #expect(!RedetectAvailability.isBlockedMessage(nil))
    }

    @Test func theStoppedNoticeSaysWhatToDo() {
        #expect(RedetectAvailability.stoppedNotice.contains("again"))
        #expect(RedetectAvailability.stoppedNotice.contains("recording"))
    }
}
