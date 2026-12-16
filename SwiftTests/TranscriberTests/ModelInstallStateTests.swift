import Testing
import Foundation
@testable import TranscriberCore

/// One model row's install state (spec §4.2): `absent → downloading → preparing → ready`, `failed` with Retry,
/// `blocked` on disk. Views render it and hold no download state.
struct ModelInstallStateTests {
    private func run(_ events: [ModelInstallState.Event], from start: ModelInstallState = .absent) -> ModelInstallState {
        events.reduce(start) { $0.reduced(by: $1) }
    }

    @Test func happyPath() {
        var s = ModelInstallState.absent
        s = s.reduced(by: .downloadStarted)
        #expect(s == .downloading(fraction: nil))
        s = s.reduced(by: .progress(0.4))
        #expect(s == .downloading(fraction: 0.4))
        s = s.reduced(by: .downloadFinished)
        #expect(s == .preparing)
        s = s.reduced(by: .prepareFinished)
        #expect(s == .ready)
    }

    @Test func progressIsClampedAndNeverGoesBack() {
        #expect(run([.downloadStarted, .progress(1.7)]) == .downloading(fraction: 1))
        #expect(run([.downloadStarted, .progress(-0.2)]) == .downloading(fraction: 0))
        #expect(run([.downloadStarted, .progress(0.6), .progress(0.5)]) == .downloading(fraction: 0.6))
        #expect(run([.downloadStarted, .progress(.nan)]) == .downloading(fraction: nil))
        // A downloader that reports no fraction keeps the spinner; a known fraction is kept over a nil.
        #expect(run([.downloadStarted, .progress(nil)]) == .downloading(fraction: nil))
        #expect(run([.downloadStarted, .progress(0.3), .progress(nil)]) == .downloading(fraction: 0.3))
    }

    @Test func downloadFailureThenRetryDownloadsAgain() {
        let failed = run([.downloadStarted, .progress(0.2), .failed("offline")])
        #expect(failed == .failed(reason: "offline", stage: .download))
        #expect(failed.reduced(by: .retry) == .downloading(fraction: nil))
    }

    @Test func prepareFailureThenRetryPreparesAgain() {
        let failed = run([.downloadStarted, .downloadFinished, .failed("compile")])
        #expect(failed == .failed(reason: "compile", stage: .prepare))
        #expect(failed.reduced(by: .retry) == .preparing)
    }

    @Test func retryOnlyFromFailed() {
        #expect(ModelInstallState.absent.reduced(by: .retry) == .absent)
        #expect(ModelInstallState.ready.reduced(by: .retry) == .ready)
    }

    @Test func notEnoughDiskBlocksTheDownload() {
        let blocked = ModelInstallState.absent.reduced(by: .diskShort(neededBytes: 1_500, freeBytes: 300))
        #expect(blocked == .blocked(neededBytes: 1_500, freeBytes: 300))
        #expect(blocked.reduced(by: .downloadStarted) == blocked)
        #expect(blocked.canStartDownload == false)
        #expect(blocked.reduced(by: .diskEnough) == .absent)
    }

    @Test func aFailedDownloadShortOfDiskIsBlockedButAFailedPrepareIsNot() {
        // Retry would only fail again for want of space; a failed preparation has its download on disk.
        let failedDownload = ModelInstallState.failed(reason: "offline", stage: .download)
        #expect(failedDownload.reduced(by: .diskShort(neededBytes: 2, freeBytes: 1)) == .blocked(neededBytes: 2, freeBytes: 1))
        let failedPrepare = ModelInstallState.failed(reason: "compile", stage: .prepare)
        #expect(failedPrepare.reduced(by: .diskShort(neededBytes: 2, freeBytes: 1)) == failedPrepare)
    }

    @Test func diskEventsDoNotTouchABusyOrReadyRow() {
        let downloading = run([.downloadStarted, .progress(0.5)])
        #expect(downloading.reduced(by: .diskShort(neededBytes: 2, freeBytes: 1)) == downloading)
        #expect(ModelInstallState.ready.reduced(by: .diskShort(neededBytes: 2, freeBytes: 1)) == .ready)
        #expect(ModelInstallState.ready.reduced(by: .diskEnough) == .ready)
    }

    @Test func aScanSetsIdleRowsButNeverABusyOne() {
        #expect(ModelInstallState.absent.reduced(by: .discovered(installed: true)) == .ready)
        #expect(ModelInstallState.ready.reduced(by: .discovered(installed: false)) == .absent)
        #expect(ModelInstallState.failed(reason: "x", stage: .download).reduced(by: .discovered(installed: true)) == .ready)
        #expect(ModelInstallState.blocked(neededBytes: 2, freeBytes: 1).reduced(by: .discovered(installed: true)) == .ready)
        let downloading = run([.downloadStarted, .progress(0.5)])
        #expect(downloading.reduced(by: .discovered(installed: false)) == downloading)
        #expect(ModelInstallState.preparing.reduced(by: .discovered(installed: false)) == .preparing)
    }

    @Test func outOfOrderEventsAreIgnored() {
        #expect(ModelInstallState.absent.reduced(by: .progress(0.5)) == .absent)
        #expect(ModelInstallState.absent.reduced(by: .downloadFinished) == .absent)
        #expect(ModelInstallState.absent.reduced(by: .prepareFinished) == .absent)
        #expect(ModelInstallState.absent.reduced(by: .failed("x")) == .absent)
        #expect(ModelInstallState.ready.reduced(by: .failed("x")) == .ready)
        #expect(run([.downloadStarted]).reduced(by: .prepareFinished) == .downloading(fraction: nil))
        #expect(ModelInstallState.preparing.reduced(by: .progress(0.5)) == .preparing)
        #expect(ModelInstallState.preparing.reduced(by: .downloadStarted) == .preparing)
    }

    @Test func aSecondStartWhileDownloadingKeepsTheProgress() {
        #expect(run([.downloadStarted, .progress(0.5), .downloadStarted]) == .downloading(fraction: 0.5))
    }

    @Test func cancel() {
        // A cancelled download leaves nothing new on disk (staged): back to absent.
        #expect(run([.downloadStarted, .progress(0.5), .cancelled]) == .absent)
        // A cancelled preparation: the model is on disk; the compile is paid at its first use instead.
        #expect(run([.downloadStarted, .downloadFinished, .cancelled]) == .ready)
        #expect(ModelInstallState.ready.reduced(by: .cancelled) == .ready)
    }

    @Test func redownloadFromReadyAndDelete() {
        #expect(ModelInstallState.ready.reduced(by: .downloadStarted) == .redownloading(fraction: nil))
        #expect(ModelInstallState.ready.reduced(by: .deleted) == .absent)
        #expect(run([.downloadStarted]).reduced(by: .deleted) == .downloading(fraction: nil))
    }

    /// A re-download is staged (ModelRedownload): until the swap the old model stays and keeps working.
    @Test func aReDownloadRunsToPreparing() {
        #expect(run([.downloadStarted, .progress(0.4), .progress(0.2)], from: .ready) == .redownloading(fraction: 0.4))
        #expect(run([.downloadStarted, .progress(0.4), .downloadFinished], from: .ready) == .preparing)
    }

    @Test func aCancelledReDownloadKeepsTheModel() {
        #expect(run([.downloadStarted, .progress(0.5), .cancelled], from: .ready) == .ready)
    }

    @Test func aFailedReDownloadSaysTheOldModelIsKept() {
        let failed = run([.downloadStarted, .failed("offline")], from: .ready)
        #expect(failed == .failed(reason: "offline", stage: .redownload))
        #expect(failed.reduced(by: .retry) == .redownloading(fraction: nil))
        #expect(failed.reduced(by: .cancelled) == failed)
        // The model is still there: a disk shortage does not turn it into "no model".
        #expect(failed.reduced(by: .diskShort(neededBytes: 2, freeBytes: 1)) == failed)
    }

    @Test func aScanLeavesAReDownloadAlone() {
        let busy = run([.downloadStarted, .progress(0.5)], from: .ready)
        #expect(busy.reduced(by: .discovered(installed: false)) == busy)
        #expect(busy.reduced(by: .deleted) == busy)
        #expect(busy.isBusy)
        #expect(!busy.canStartDownload)
    }

    @Test func twoRowsAreIndependent() {
        var rows: [ModelID: ModelInstallState] = [.parakeetV3: .absent, .cohereNano: .absent]
        rows[.parakeetV3] = rows[.parakeetV3]!.reduced(by: .downloadStarted)
        rows[.cohereNano] = rows[.cohereNano]!.reduced(by: .downloadStarted)
        rows[.parakeetV3] = rows[.parakeetV3]!.reduced(by: .failed("offline"))
        rows[.cohereNano] = rows[.cohereNano]!.reduced(by: .progress(0.7))
        #expect(rows[.parakeetV3] == .failed(reason: "offline", stage: .download))
        #expect(rows[.cohereNano] == .downloading(fraction: 0.7))
    }

    @Test func busyAndStartable() {
        #expect(ModelInstallState.downloading(fraction: 0.1).isBusy)
        #expect(ModelInstallState.preparing.isBusy)
        #expect(!ModelInstallState.absent.isBusy)
        #expect(ModelInstallState.absent.canStartDownload)
        #expect(ModelInstallState.ready.canStartDownload)
        #expect(ModelInstallState.failed(reason: "x", stage: .download).canStartDownload)
        #expect(!ModelInstallState.preparing.canStartDownload)
    }
}
