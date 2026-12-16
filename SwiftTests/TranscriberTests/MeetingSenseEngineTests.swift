import Foundation
import Testing
@testable import TranscriberCore

/// Drives the pure engine like the presenter does: one state, a sequence of inputs, an injected clock.
private struct Sim {
    var state = MeetingSenseState()
    var mode: MeetingSenseMode = .prompt
    var ignored: Set<String> = []
    static let epoch = Date(timeIntervalSince1970: 1_700_000_000)
    func at(_ s: TimeInterval) -> Date { Self.epoch.addingTimeInterval(s) }

    @discardableResult
    mutating func step(_ input: MeetingSenseInput, at seconds: TimeInterval) -> [MeetingSenseAction] {
        let r = MeetingSenseEngine.step(state, input: input, mode: mode, ignored: ignored, now: at(seconds))
        state = r.state
        return r.actions
    }
    @discardableResult
    mutating func snap(_ ids: Set<String>, at seconds: TimeInterval) -> [MeetingSenseAction] {
        step(.snapshot(CaptureSnapshot(capturingBundleIDs: ids)), at: seconds)
    }
    /// The user's list changed: set it, then tell the engine (as the presenter does).
    @discardableResult
    mutating func setIgnored(_ ids: Set<String>, at seconds: TimeInterval) -> [MeetingSenseAction] {
        ignored = ids
        return step(.ignoredChanged, at: seconds)
    }
    @discardableResult
    mutating func phase(_ p: MeetingSensePhase, at seconds: TimeInterval) -> [MeetingSenseAction] {
        step(.phaseChanged(p), at: seconds)
    }
}

private let zoom = MeetingApps.classify(bundleID: "us.zoom.xos")!
private let chrome = MeetingApps.classify(bundleID: "com.google.Chrome")!
private let debounce = MeetingSenseEngine.stopDebounce
private let cooldown = MeetingSenseEngine.expansionCooldown

@Suite("MeetingSenseEngine — start offers")
struct MeetingSenseEngineStartTests {
    @Test("first snapshot counts as a transition: launching mid-call prompts (expanded)")
    func firstSnapshotOffers() {
        var s = Sim()
        #expect(s.snap(["us.zoom.xos"], at: 0) == [.offerStart(zoom, expand: true)])
        #expect(s.state.pendingStart == zoom)
    }

    @Test("a steady snapshot is not a transition")
    func steadyStateIsSilent() {
        var s = Sim()
        s.snap(["us.zoom.xos"], at: 0)
        #expect(s.snap(["us.zoom.xos"], at: 1) == [])
    }

    @Test("unknown bundle IDs never prompt")
    func unknownIsSilent() {
        var s = Sim()
        #expect(s.snap(["com.example.dictation", ""], at: 0) == [])
    }

    @Test("still offers while transcribing")
    func offersWhileTranscribing() {
        var s = Sim()
        s.phase(.transcribing, at: 0)
        #expect(s.snap(["us.zoom.xos"], at: 1) == [.offerStart(zoom, expand: true)])
    }

    @Test("a second app transitioning while one offer is pending folds in")
    func secondAppFoldsIn() {
        var s = Sim()
        s.snap(["us.zoom.xos"], at: 0)
        #expect(s.snap(["us.zoom.xos", "com.google.Chrome"], at: 1) == [])
        #expect(s.state.pendingStart == zoom)
    }

    @Test("the offered app releasing withdraws the offer")
    func earlyReleaseWithdraws() {
        var s = Sim()
        s.snap(["us.zoom.xos"], at: 0)
        #expect(s.snap([], at: 1) == [.withdrawStart])
        #expect(s.state.pendingStart == nil)
    }

    @Test("withdrawal promotes another app still capturing")
    func withdrawPromotesOther() {
        var s = Sim()
        s.snap(["us.zoom.xos"], at: 0)
        s.snap(["us.zoom.xos", "com.google.Chrome"], at: 1)
        #expect(s.snap(["com.google.Chrome"], at: 2) == [.withdrawStart, .offerStart(chrome, expand: true)])
    }

    @Test("expansion cooldown gates only `expand`; the offer itself always comes")
    func expansionCooldown() {
        var s = Sim()
        s.snap(["us.zoom.xos"], at: 0)                 // expanded
        s.snap([], at: 10)                             // call dropped
        #expect(s.snap(["us.zoom.xos"], at: 60) == [.offerStart(zoom, expand: false)])   // reconnect: compact
        s.snap([], at: 70)
        #expect(s.snap(["us.zoom.xos"], at: cooldown + 1) == [.offerStart(zoom, expand: true)])
    }

    @Test("expansion cooldown boundary: exactly at the window it expands again (>= is inclusive)")
    func expandsExactlyAtCooldownBoundary() {
        // Pins the >= vs > fence-post: at exactly `expansionCooldown` since the last expanded offer
        // the next one must expand again.
        var s = Sim()
        s.snap(["us.zoom.xos"], at: 0)                 // expanded; starts the cooldown
        s.snap([], at: 10)                             // call dropped
        #expect(s.snap(["us.zoom.xos"], at: cooldown) == [.offerStart(zoom, expand: true)])
    }

    @Test("Not now suppresses the episode until the app releases the mic")
    func notNowSuppressesEpisode() {
        var s = Sim()
        s.snap(["us.zoom.xos"], at: 0)
        #expect(s.step(.notNow, at: 1) == [.withdrawStart])
        #expect(s.state.suppressed == [zoom])
        #expect(s.snap(["us.zoom.xos"], at: 2) == [])      // same episode: quiet
        s.snap([], at: 3)                                  // released → suppression cleared
        #expect(s.state.suppressed.isEmpty)
        #expect(s.snap(["us.zoom.xos"], at: 4) == [.offerStart(zoom, expand: false)])   // new episode
    }

    @Test("Not now survives a sensing off→on toggle while the same call is still running")
    func notNowSurvivesModeToggle() {
        // Dismissing an offer is an answer about the call, not about the setting: toggling sensing off
        // and on again must not re-offer for a call that never stopped. The teardown snapshot the
        // presenter feeds on mode-off is empty, so without the mode guard it read as "Zoom released the
        // mic" and cleared the suppression.
        var s = Sim()
        s.snap(["us.zoom.xos"], at: 0)
        s.step(.notNow, at: 1)
        s.mode = .off
        s.snap([], at: 2)                                   // the presenter's teardown snapshot
        #expect(s.state.suppressed == [zoom])               // the call did not end; the answer stands
        s.mode = .prompt
        #expect(s.snap(["us.zoom.xos"], at: 3) == [])       // still the same episode: quiet
    }

    @Test("suppression does not outlive a call that ended while sensing was off")
    func suppressionEndsWithTheCallEvenWhenSensingWasOff() {
        // The other half of the rule above: while the mode is off no release is observed, so the
        // suppression has to be re-checked against the first snapshot after sensing comes back — an app
        // that is not capturing then has finished its episode, and its next call must prompt again.
        var s = Sim()
        s.snap(["us.zoom.xos"], at: 0)
        s.step(.notNow, at: 1)
        s.mode = .off
        s.snap([], at: 2)                                   // teardown snapshot; the call ends unseen
        s.mode = .prompt
        s.snap([], at: 3)                                   // first scan after re-arming: nobody capturing
        #expect(s.state.suppressed.isEmpty)
        #expect(s.snap(["us.zoom.xos"], at: 4) == [.offerStart(zoom, expand: false)])   // new episode
    }

    @Test("mode off withdraws a pending offer and never offers")
    func modeOffWithdraws() {
        var s = Sim()
        s.snap(["us.zoom.xos"], at: 0)
        s.mode = .off
        #expect(s.snap(["us.zoom.xos"], at: 1) == [.withdrawStart])
        #expect(s.snap(["com.google.Chrome"], at: 2) == [])
    }
}

@Suite("MeetingSenseEngine — recording, watched set, stop offers")
struct MeetingSenseEngineStopTests {
    /// Recording with Zoom already capturing (the prompt-Record or manual-Record path).
    private func recordingWithZoom() -> Sim {
        var s = Sim()
        s.snap(["us.zoom.xos"], at: 0)
        s.phase(.recording, at: 1)
        return s
    }

    @Test("phase → recording withdraws the start offer and seeds the watched set")
    func recordingSeedsWatched() {
        var s = Sim()
        s.snap(["us.zoom.xos"], at: 0)
        #expect(s.phase(.recording, at: 1) == [.withdrawStart, .watch(bundleIDs: ["us.zoom.xos"])])
        #expect(s.state.watched == [zoom])
    }

    @Test("re-attach: phase is recording before any snapshot; the first snapshot seeds watched, no start offer")
    func reattachSeedsFromFirstSnapshot() {
        var s = Sim()
        #expect(s.phase(.recording, at: 0) == [.watch(bundleIDs: [])])
        #expect(s.snap(["us.zoom.xos"], at: 1) == [.watch(bundleIDs: ["us.zoom.xos"])])
        #expect(s.state.watched == [zoom])
        #expect(s.state.pendingStart == nil)
    }

    @Test("an app that starts capturing mid-recording joins the watched set")
    func joinerIsWatched() {
        var s = recordingWithZoom()
        #expect(s.snap(["us.zoom.xos", "com.google.Chrome"], at: 2) == [.watch(bundleIDs: ["us.zoom.xos", "com.google.Chrome"])])
        #expect(s.state.watched == [zoom, chrome])
    }

    @Test("helper bundle IDs of a watched app accumulate into the watch list")
    func helpersAccumulate() {
        var s = recordingWithZoom()
        #expect(s.snap(["us.zoom.xos", "us.zoom.xos.helper"], at: 2) == [.watch(bundleIDs: ["us.zoom.xos", "us.zoom.xos.helper"])])
    }

    @Test("all watched released → schedule a scan at the debounce; at the deadline → one stop offer")
    func stopDebounceExactlyOnce() {
        var s = recordingWithZoom()
        #expect(s.snap([], at: 10) == [.scheduleScan(after: debounce)])
        #expect(s.snap([], at: 10 + debounce) == [.offerStop(zoom)])
        #expect(s.snap([], at: 11 + debounce) == [])
    }

    @Test("a snapshot before the deadline reschedules for the remainder (an early timer can't strand the offer)")
    func earlySnapshotReschedules() {
        var s = recordingWithZoom()
        s.snap([], at: 10)
        #expect(s.snap([], at: 20) == [.scheduleScan(after: debounce - 10)])
    }

    @Test("re-acquire (mute/unmute, device switch) cancels the pending release")
    func reacquireCancels() {
        var s = recordingWithZoom()
        s.snap([], at: 10)
        #expect(s.snap(["us.zoom.xos"], at: 20) == [])
        #expect(s.state.releasedAt == nil)
        #expect(s.snap([], at: 25) == [.scheduleScan(after: debounce)])   // a fresh release
        #expect(s.snap([], at: 25 + debounce - 1) == [.scheduleScan(after: 1)])
    }

    @Test("re-acquire after the stop offer withdraws it")
    func reacquireWithdrawsStop() {
        var s = recordingWithZoom()
        s.snap([], at: 10)
        s.snap([], at: 10 + debounce)
        #expect(s.snap(["us.zoom.xos"], at: 50) == [.withdrawStop])
    }

    @Test("Keep recording suppresses until the app re-acquires and releases again")
    func keepRecordingSuppresses() {
        var s = recordingWithZoom()
        s.snap([], at: 10)
        s.snap([], at: 10 + debounce)
        #expect(s.step(.keepRecording, at: 45) == [.withdrawStop])
        #expect(s.snap([], at: 200) == [])                              // still released, still quiet
        s.snap(["us.zoom.xos"], at: 300)                                // re-acquire
        #expect(s.snap([], at: 310) == [.scheduleScan(after: debounce)])
        #expect(s.snap([], at: 310 + debounce) == [.offerStop(zoom)])
    }

    @Test("Keep recording does not outlive the recording: the next meeting still gets a start offer")
    func keepRecordingDoesNotOutliveRecording() {
        // An answer given about THIS recording must never silence the offer for the NEXT meeting.
        var s = recordingWithZoom()
        s.snap([], at: 10)
        s.snap([], at: 10 + debounce)                   // stop offer
        s.step(.keepRecording, at: 45)                  // suppresses zoom for the rest of this recording
        s.phase(.idle, at: 60)                          // the user stops the recording manually
        #expect(s.state.suppressed.isEmpty)
        #expect(s.snap(["us.zoom.xos"], at: 70) == [.offerStart(zoom, expand: false)])
    }

    @Test("recording with no meeting app ever capturing never offers to stop")
    func emptyWatchedNoStop() {
        var s = Sim()
        s.phase(.recording, at: 0)
        #expect(s.snap([], at: 10) == [])
        #expect(s.snap([], at: 100) == [])
    }

    @Test("no start offer while recording")
    func noStartWhileRecording() {
        var s = Sim()
        s.phase(.recording, at: 0)
        let actions = s.snap(["com.google.Chrome"], at: 1)
        #expect(!actions.contains(.offerStart(chrome, expand: true)))
        #expect(!actions.contains(.offerStart(chrome, expand: false)))
    }

    @Test("mode off then back on mid-recording re-arms the watch, so the stop offer still comes")
    func modeOffThenOnMidRecordingRearmsWatch() {
        // The blocker this test exists for: with the watch mirror left standing while the mode was off,
        // the next snapshot found the IDs already "watched", emitted no `.watch`, and the sensor held no
        // per-process listeners for the rest of the recording — the stop offer could never arrive.
        var s = recordingWithZoom()
        s.mode = .off
        s.snap([], at: 2)                                   // the presenter's teardown snapshot
        #expect(s.state.watchedBundleIDs.isEmpty)           // the engine's mirror follows the sensor's
        s.mode = .prompt
        // The sensor restarts and its first scan still sees Zoom holding the mic.
        #expect(s.snap(["us.zoom.xos"], at: 3) == [.watch(bundleIDs: ["us.zoom.xos"])])
        // And the whole point of re-arming: ending the call still offers to stop.
        #expect(s.snap([], at: 10) == [.scheduleScan(after: debounce)])
        #expect(s.snap([], at: 10 + debounce) == [.offerStop(zoom)])
    }

    @Test("phase leaves recording: clears watched, withdraws the stop offer, releases the listeners")
    func leavingRecordingClears() {
        var s = recordingWithZoom()
        s.snap([], at: 10)
        s.snap([], at: 10 + debounce)
        #expect(s.phase(.transcribing, at: 50) == [.withdrawStop, .watch(bundleIDs: [])])
        #expect(s.state.watched.isEmpty)
        #expect(s.state.releasedAt == nil)
    }
}

@Suite("MeetingSenseEngine — ignored apps")
struct MeetingSenseEngineIgnoredTests {
    @Test("an ignored app never produces a start offer")
    func ignoredNeverOffers() {
        var s = Sim()
        s.ignored = [zoom.id]
        #expect(s.snap(["us.zoom.xos"], at: 0) == [])
        #expect(s.state.pendingStart == nil)
        // The helper process is the same family.
        #expect(s.snap(["us.zoom.xos", "us.zoom.xos.helper"], at: 1) == [])
    }

    @Test("another app in the same call still offers")
    func otherAppStillOffers() {
        var s = Sim()
        s.ignored = [zoom.id]
        #expect(s.snap(["us.zoom.xos", "com.google.Chrome"], at: 0) == [.offerStart(chrome, expand: true)])
    }

    @Test("the ignored app does not take over after the offered app drops")
    func ignoredDoesNotTakeOver() {
        var s = Sim()
        s.ignored = [zoom.id]
        s.snap(["us.zoom.xos", "com.google.Chrome"], at: 0)
        #expect(s.snap(["us.zoom.xos"], at: 1) == [.withdrawStart])
        #expect(s.state.pendingStart == nil)
    }

    @Test("ignoring the app of the offer on screen withdraws it at once")
    func ignoringWithdrawsPendingOffer() {
        var s = Sim()
        s.snap(["us.zoom.xos"], at: 0)
        #expect(s.setIgnored([zoom.id], at: 1) == [.withdrawStart])
        #expect(s.state.pendingStart == nil)
        // And it stays quiet: the call is steady, nothing else changed.
        #expect(s.snap(["us.zoom.xos"], at: 2) == [])
    }

    @Test("ignoring another app leaves the offer on screen alone")
    func ignoringOtherAppKeepsOffer() {
        var s = Sim()
        s.snap(["us.zoom.xos"], at: 0)
        #expect(s.setIgnored([chrome.id], at: 1) == [])
        #expect(s.state.pendingStart == zoom)
    }

    @Test("removing an app from the list while it holds the mic offers it now")
    func removingOffersImmediately() {
        var s = Sim()
        s.ignored = [zoom.id]
        s.setIgnored([zoom.id], at: 0)
        s.snap(["us.zoom.xos"], at: 1)
        #expect(s.setIgnored([], at: 2) == [.offerStart(zoom, expand: true)])
    }

    @Test("removing an app that is not capturing offers nothing, and the next call offers")
    func removingRestoresNextCall() {
        var s = Sim()
        s.ignored = [zoom.id]
        s.setIgnored([zoom.id], at: 0)
        #expect(s.setIgnored([], at: 1) == [])
        #expect(s.snap(["us.zoom.xos"], at: 2) == [.offerStart(zoom, expand: true)])
    }

    @Test("a list that did not change offers nothing, even with an app capturing")
    func unchangedListIsSilent() {
        var s = Sim()
        s.ignored = [zoom.id]
        s.setIgnored([zoom.id], at: 0)
        s.snap(["us.zoom.xos"], at: 1)
        #expect(s.setIgnored([zoom.id], at: 2) == [])
    }

    @Test("a removal does not override Not now for the same call")
    func removalRespectsNotNow() {
        var s = Sim()
        s.snap(["us.zoom.xos"], at: 0)
        s.step(.notNow, at: 1)
        s.setIgnored([zoom.id], at: 2)
        #expect(s.setIgnored([], at: 3) == [])
    }

    @Test("an id no app family carries matches nothing")
    func unknownIdsAreInert() {
        var s = Sim()
        s.ignored = ["com.example.retired", ""]
        #expect(s.snap(["us.zoom.xos"], at: 0) == [.offerStart(zoom, expand: true)])
    }

    @Test("sensing off: a change of the list does nothing")
    func offModeIgnoresChange() {
        var s = Sim()
        s.mode = .off
        s.snap(["us.zoom.xos"], at: 0)   // capturing, as tracked while sensing is off
        #expect(s.setIgnored([zoom.id], at: 1) == [])
        #expect(s.setIgnored([], at: 2) == [])
        #expect(s.state.pendingStart == nil)
    }

    @Test("stop offer: a recording started by hand while only an ignored app is in the call still gets its stop offer")
    func ignoredAppStillGetsStopOffer() {
        var s = Sim()
        s.ignored = [zoom.id]
        #expect(s.snap(["us.zoom.xos"], at: 0) == [])
        // Manual Record: the ignored app is part of this recording.
        #expect(s.phase(.recording, at: 1) == [.watch(bundleIDs: ["us.zoom.xos"])])
        #expect(s.snap([], at: 2) == [.scheduleScan(after: debounce)])
        #expect(s.snap([], at: 2 + debounce) == [.offerStop(zoom)])
    }

    @Test("stop offer: an ignored app joining during a recording is watched too")
    func ignoredAppJoiningIsWatched() {
        var s = Sim()
        s.ignored = [zoom.id]
        s.phase(.recording, at: 0)
        #expect(s.snap(["us.zoom.xos"], at: 1) == [.watch(bundleIDs: ["us.zoom.xos"])])
        s.snap([], at: 2)
        #expect(s.snap([], at: 2 + debounce) == [.offerStop(zoom)])
    }

    @Test("after the recording, the ignored app is still quiet for the next call")
    func quietAfterRecording() {
        var s = Sim()
        s.ignored = [zoom.id]
        s.phase(.recording, at: 0)
        s.phase(.idle, at: 5)
        s.snap([], at: 6)
        #expect(s.snap(["us.zoom.xos"], at: 7) == [])
    }

    @Test("a list change while recording changes nothing")
    func changeWhileRecording() {
        var s = Sim()
        s.snap(["us.zoom.xos"], at: 0)
        s.phase(.recording, at: 1)
        #expect(s.setIgnored([zoom.id], at: 2) == [])
        s.snap([], at: 3)
        #expect(s.snap([], at: 3 + debounce) == [.offerStop(zoom)])
    }

    @Test("ignoring the app of the offer on screen hands the offer to another app that is capturing")
    func ignoringHandsOfferToOtherCapturingApp() {
        var s = Sim()
        // Chrome sorts first, so it holds the offer; Zoom captures too.
        #expect(s.snap(["com.google.Chrome", "us.zoom.xos"], at: 0) == [.offerStart(chrome, expand: true)])
        #expect(s.setIgnored([chrome.id], at: 1) == [.withdrawStart, .offerStart(zoom, expand: true)])
        #expect(s.state.pendingStart == zoom)
    }

    @Test("the hand-over skips an app that is suppressed (Not now) or itself ignored")
    func handOverSkipsSuppressedAndIgnored() {
        var s = Sim()
        s.snap(["com.google.Chrome", "us.zoom.xos"], at: 0)
        // Zoom was answered "Not now" earlier in this call: nothing takes over when Chrome is ignored.
        s.state.suppressed = [zoom]
        #expect(s.setIgnored([chrome.id], at: 1) == [.withdrawStart])
        #expect(s.state.pendingStart == nil)

        var t = Sim()
        t.snap(["com.google.Chrome", "us.zoom.xos"], at: 0)
        // Both ignored: nothing to hand to.
        #expect(t.setIgnored([chrome.id, zoom.id], at: 1) == [.withdrawStart])
    }

    @Test("a snapshot carrying a list the engine was not yet told about still withdraws the offer")
    func snapshotWithNewerListWithdraws() {
        var s = Sim()
        s.snap(["us.zoom.xos"], at: 0)
        s.ignored = [zoom.id]   // the list changed; `.ignoredChanged` has not arrived yet
        #expect(s.snap(["us.zoom.xos"], at: 1) == [.withdrawStart])
        #expect(s.state.pendingStart == nil)
    }

    @Test("stop offer: an ignored app that keeps the mic does not hold back the stop offer for the call app")
    func ignoredBrowserDoesNotHoldBackStop() {
        var s = Sim()
        s.ignored = [chrome.id]
        s.snap(["us.zoom.xos", "com.google.Chrome"], at: 0)
        s.phase(.recording, at: 1)
        // Zoom releases, the ignored browser keeps the mic (a tab, dictation).
        #expect(s.snap(["com.google.Chrome"], at: 2) == [.scheduleScan(after: debounce)])
        #expect(s.snap(["com.google.Chrome"], at: 2 + debounce) == [.offerStop(zoom)])
    }

    @Test("stop offer: the ignored app re-taking the mic does not cancel the countdown, the call app does")
    func ignoredAppDoesNotCancelCountdown() {
        var s = Sim()
        s.ignored = [chrome.id]
        s.snap(["us.zoom.xos"], at: 0)
        s.phase(.recording, at: 1)
        s.snap([], at: 2)
        // The countdown keeps running (a scan is scheduled for what is left of it); the ignored app only joins the watch.
        #expect(s.snap(["com.google.Chrome"], at: 10)
                == [.watch(bundleIDs: ["us.zoom.xos", "com.google.Chrome"]), .scheduleScan(after: debounce - 8)])
        #expect(s.snap(["com.google.Chrome"], at: 2 + debounce) == [.offerStop(zoom)])
        // The call app coming back withdraws it, as before.
        #expect(s.snap(["us.zoom.xos"], at: 2 + debounce + 1) == [.withdrawStop])
    }

    @Test("stop offer: with only ignored apps watched, they decide, and holding the mic holds the offer back")
    func onlyIgnoredWatchedStillDecide() {
        var s = Sim()
        s.ignored = [zoom.id]
        s.snap(["us.zoom.xos"], at: 0)
        s.phase(.recording, at: 1)
        #expect(s.snap(["us.zoom.xos"], at: 2 + debounce) == [])
        #expect(s.state.stopOffered == false)
    }

    @Test("a removal while recording offers no start; the app is offered nothing when the recording ends either")
    func removalWhileRecordingOffersNothing() {
        var s = Sim()
        s.ignored = [zoom.id]
        s.setIgnored([zoom.id], at: 0)
        s.snap(["us.zoom.xos"], at: 1)
        s.phase(.recording, at: 2)
        #expect(s.setIgnored([], at: 3) == [])
        #expect(s.state.pendingStart == nil)
    }

    @Test("a change to the list that removes nothing never offers an app that merely is capturing")
    func additionWithoutRemovalDoesNotOffer() {
        var s = Sim()
        // Zoom's call was recorded and the recording ended while the call goes on: no offer is pending, Zoom is not
        // suppressed any more, and nothing is a transition.
        s.snap(["us.zoom.xos"], at: 0)
        s.phase(.recording, at: 1)
        s.phase(.idle, at: 2)
        s.step(.notNow, at: 3)
        #expect(s.state.pendingStart == nil)
        #expect(s.setIgnored([chrome.id], at: 4) == [])
        #expect(s.state.pendingStart == nil)
    }
}
