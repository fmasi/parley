import Foundation
import Testing
@testable import TranscriberCore

/// The words on an offer and the queued-start rule: the two pure halves of `MeetingPromptPresenter`
/// (app target, unreachable from tests). Everything else in the presenter is wiring.
@Suite("MeetingOfferText")
struct MeetingOfferTextTests {
    private let zoom = MeetingApps.zoom

    @Test("An ordinary start offer names the app and says what it is doing")
    func startSubtitle() {
        #expect(MeetingOfferText.startSubtitle(app: zoom, firstEver: false)
            == "Zoom is using the microphone")
    }

    @Test("The first-ever offer carries the disclosure instead of the subtitle (D6)")
    func firstEverSubtitleIsTheDisclosure() {
        let subtitle = MeetingOfferText.startSubtitle(app: zoom, firstEver: true)
        #expect(subtitle == "Parley noticed Zoom using the mic — it only checks which app, on this Mac, and never listens.")
        // The two promises that make this the disclosure rather than a description.
        #expect(subtitle.contains("on this Mac"))
        #expect(subtitle.contains("never listens"))
    }

    @Test("The menu entry names the app it will stop asking for")
    func neverAskTitle() {
        #expect(MeetingOfferText.neverAskTitle(app: zoom) == "Never ask for Zoom")
        #expect(MeetingOfferText.neverAskTitle(app: MeetingApps.chrome) == "Never ask for Chrome")
    }

    @Test("The ignored-apps caption says the stop offer survives, and the empty state says how to add one")
    func ignoredAppsCopy() {
        #expect(MeetingOfferText.ignoredAppsCaption.contains("never offers to record"))
        #expect(MeetingOfferText.ignoredAppsCaption.contains("offer to stop"))
        #expect(MeetingOfferText.ignoredAppsEmpty.contains("Never ask for"))
    }

    @Test("A calendar title decorates the subtitle, keeping the app name")
    func calendarSubtitle() {
        #expect(MeetingOfferText.startSubtitle(calendarTitle: "Weekly sync", app: zoom)
            == "Weekly sync · Zoom")
    }

    @Test("While recording, the island names the recording and says where the name came from (#358)")
    func recordingIsland() {
        #expect(MeetingOfferText.recordingTitle == "Recording")
        #expect(MeetingOfferText.recordingSubtitle(name: "Weekly sync", fromCalendar: true, pending: false)
                == "Weekly sync · from your calendar")
        #expect(MeetingOfferText.recordingSubtitle(name: "Zoom call", fromCalendar: false, pending: false) == "Zoom call")
        #expect(MeetingOfferText.recordingSubtitle(name: "Mine", fromCalendar: false, pending: true)
                == "Mine · applied when it finishes")
        #expect(MeetingOfferText.recordingSubtitle(name: " ", fromCalendar: false, pending: true)
                == "Untitled recording · applied when it finishes")
        #expect(MeetingOfferText.recordingLabel(name: "") == "Untitled recording")
        #expect(MeetingOfferText.recordingLabel(name: "Weekly sync") == "Weekly sync")
    }

    @Test("The stop offer names the app and the session being recorded")
    func stopSubtitle() {
        #expect(MeetingOfferText.stopSubtitle(app: zoom, sessionName: "Weekly sync")
            == "Zoom released the microphone · Weekly sync")
    }
}

/// In-memory stand-in for `UserDefaults`, counting writes so "writes the flag once" is observable.
private final class FakeFlagStore: OneShotFlagStore {
    var flags: [String: Bool] = [:]
    private(set) var writes = 0
    func bool(forKey key: String) -> Bool { flags[key] ?? false }
    func set(_ value: Bool, forKey key: String) {
        flags[key] = value
        writes += 1
    }
}

@Suite("MeetingDisclosure")
struct MeetingDisclosureTests {
    @Test("The disclosure is claimed exactly once, ever")
    func onlyTheFirstCallGetsIt() {
        let store = FakeFlagStore()
        #expect(MeetingDisclosure.consumeFirstShowing(store: store) == true)
        #expect(MeetingDisclosure.consumeFirstShowing(store: store) == false)
        #expect(MeetingDisclosure.consumeFirstShowing(store: store) == false)
    }

    @Test("Claiming it records the flag, and only on the first claim")
    func writesTheFlagOnce() {
        let store = FakeFlagStore()
        MeetingDisclosure.consumeFirstShowing(store: store)
        #expect(store.flags[MeetingDisclosure.shownKey] == true)
        #expect(store.writes == 1)
        MeetingDisclosure.consumeFirstShowing(store: store)
        #expect(store.writes == 1)   // no second write
    }

    /// A user who has seen it in an earlier session must never see it again.
    @Test("A store that already carries the flag never offers it")
    func respectsAPreviousSession() {
        let store = FakeFlagStore()
        store.flags[MeetingDisclosure.shownKey] = true
        #expect(MeetingDisclosure.consumeFirstShowing(store: store) == false)
        #expect(store.writes == 0)
    }
}

@Suite("MeetingQueuedStart")
struct MeetingQueuedStartTests {
    private let zoom = MeetingApps.zoom
    private let chrome = MeetingApps.chrome

    @Test("Nothing queued: nothing to do")
    func nothingQueued() {
        #expect(MeetingQueuedStart.decide(queued: nil, isIdle: true, capturing: [zoom]) == .wait)
    }

    @Test("Still transcribing: the queued start waits")
    func waitsWhileBusy() {
        #expect(MeetingQueuedStart.decide(queued: zoom, isIdle: false, capturing: [zoom]) == .wait)
    }

    @Test("Idle and the call is still on: start it")
    func startsWhenIdleAndStillCapturing() {
        #expect(MeetingQueuedStart.decide(queued: zoom, isIdle: true, capturing: [zoom, chrome])
            == .start(zoom))
    }

    /// The consent-adjacent rule: never open the mic for a call that already ended.
    @Test("Idle but the call ended meanwhile: drop it")
    func dropsWhenTheCallEnded() {
        #expect(MeetingQueuedStart.decide(queued: zoom, isIdle: true, capturing: [chrome]) == .drop)
        #expect(MeetingQueuedStart.decide(queued: zoom, isIdle: true, capturing: []) == .drop)
    }
}

@Suite("MeetingIgnoredApps")
struct MeetingIgnoredAppsTests {
    @Test("adding appends once, keeps the order, and never duplicates")
    func adding() {
        #expect(MeetingIgnoredApps.adding("us.zoom.xos", to: []) == ["us.zoom.xos"])
        #expect(MeetingIgnoredApps.adding("com.google.Chrome", to: ["us.zoom.xos"]) == ["us.zoom.xos", "com.google.Chrome"])
        #expect(MeetingIgnoredApps.adding("us.zoom.xos", to: ["us.zoom.xos"]) == ["us.zoom.xos"])
    }

    @Test("removing takes the id out and leaves everything else, unknown ids included")
    func removing() {
        let ids = ["us.zoom.xos", "com.example.retired", "com.google.Chrome"]
        #expect(MeetingIgnoredApps.removing("us.zoom.xos", from: ids) == ["com.example.retired", "com.google.Chrome"])
        #expect(MeetingIgnoredApps.removing("com.example.absent", from: ids) == ids)
    }

    @Test("Settings lists the known apps in table order with their display names, and skips unknown ids")
    func listed() {
        let apps = MeetingIgnoredApps.listed(["com.google.Chrome", "com.example.retired", "us.zoom.xos"])
        #expect(apps.map(\.displayName) == ["Zoom", "Chrome"])
        #expect(MeetingIgnoredApps.listed([]).isEmpty)
    }

    @Test("every app of the table can be found by its id, and an unknown id finds none")
    func appLookup() {
        for app in MeetingApps.knownApps { #expect(MeetingApps.app(id: app.id) == app) }
        #expect(MeetingApps.app(id: "com.example.retired") == nil)
        // One entry per app: Teams and Safari have two rows each.
        #expect(MeetingApps.knownApps.map(\.displayName) == MeetingApps.supportedDisplayNames)
    }
}
