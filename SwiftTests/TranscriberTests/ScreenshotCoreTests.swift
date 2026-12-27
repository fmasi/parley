import CoreGraphics
import Foundation
import Testing
@testable import TranscriberCore

/// Meeting screenshots (#209), the pure parts: target rule (§2.3), geometry (§2.4), the shortcut (§3.2), the policy
/// (§3.2, §5.4), the after-call offer (§3.3), the timeline (§4) and the placement (§6.4).
struct ScreenshotTargetPickerTests {
    static let parley: Int32 = 99
    static let main = WindowSnapshot.Display(id: 1, frame: CGRect(x: 0, y: 0, width: 1512, height: 982))
    static let left = WindowSnapshot.Display(id: 2, frame: CGRect(x: -1920, y: -100, width: 1920, height: 1080))

    static func window(_ id: UInt32, _ frame: CGRect, owner: String?, pid: Int32 = 10, layer: Int = 0,
                       onScreen: Bool = true) -> WindowSnapshot.Window {
        .init(id: id, frame: frame, layer: layer, ownerBundleID: owner, ownerPID: pid, isOnScreen: onScreen)
    }

    static func pick(_ windows: [WindowSnapshot.Window], at point: CGPoint, holders: Set<String>? = nil) -> ScreenshotTarget? {
        ScreenshotTargetPicker.pick(.init(snapshot: .init(windows: windows, displays: [main, left]), pointer: point,
                                          parleyPID: parley, micHolders: holders))
    }

    @Test func thePointerOnAZoomWindowTakesIt() {
        let zoom = Self.window(7, CGRect(x: 100, y: 100, width: 800, height: 600), owner: "us.zoom.xos")
        let target = Self.pick([zoom], at: CGPoint(x: 300, y: 300))
        #expect(target == ScreenshotTarget(kind: .window(7), rule: .pointer, appBundleID: "us.zoom.xos"))
    }

    @Test func theTopmostWindowUnderThePointerWins() {
        let notes = Self.window(3, CGRect(x: 200, y: 200, width: 400, height: 400), owner: "com.apple.Notes")
        let zoom = Self.window(7, CGRect(x: 100, y: 100, width: 800, height: 600), owner: "us.zoom.xos")
        #expect(Self.pick([notes, zoom], at: CGPoint(x: 300, y: 300))?.kind == .window(3))
        #expect(Self.pick([notes, zoom], at: CGPoint(x: 150, y: 150))?.kind == .window(7), "outside Notes: the window behind")
    }

    @Test func parleysOwnPanelGoesToTheMeetingAppHoldingTheMic() {
        let menu = Self.window(1, CGRect(x: 1100, y: 0, width: 300, height: 400), owner: "eu.fmasi.parley", pid: Self.parley,
                               layer: 25)
        let chrome = Self.window(5, CGRect(x: 0, y: 0, width: 1400, height: 900), owner: "com.google.Chrome")
        let zoom = Self.window(7, CGRect(x: 100, y: 100, width: 800, height: 600), owner: "us.zoom.xos")
        let target = Self.pick([menu, chrome, zoom], at: CGPoint(x: 1200, y: 100), holders: ["us.zoom.xos"])
        #expect(target == ScreenshotTarget(kind: .window(7), rule: .meetingApp, appBundleID: "us.zoom.xos"),
                "Zoom holds the mic, though Chrome's window is larger and in front")
    }

    @Test func aParleyWindowAtLayerZeroIsNeverPickedEither() {
        let meetings = Self.window(2, CGRect(x: 0, y: 0, width: 900, height: 700), owner: "eu.fmasi.parley", pid: Self.parley)
        let zoom = Self.window(7, CGRect(x: 100, y: 100, width: 800, height: 600), owner: "us.zoom.xos")
        let target = Self.pick([meetings, zoom], at: CGPoint(x: 300, y: 300))
        #expect(target?.kind == .window(7))
        #expect(target?.rule == .meetingApp)
    }

    @Test func withNobodyHoldingTheMicAnyMeetingFamilyAndTheLargestWins() {
        let dock = Self.window(1, CGRect(x: 0, y: 900, width: 1512, height: 82), owner: "com.apple.dock", layer: 20)
        let small = Self.window(4, CGRect(x: 0, y: 0, width: 400, height: 300), owner: "com.google.Chrome")
        let large = Self.window(5, CGRect(x: 0, y: 0, width: 1400, height: 800), owner: "com.google.Chrome")
        #expect(Self.pick([dock, small, large], at: CGPoint(x: 100, y: 950))?.kind == .window(5), "two Chrome windows: the largest")
        #expect(Self.pick([dock, small, large], at: CGPoint(x: 100, y: 950), holders: nil)?.rule == .meetingApp, "sensing off")
    }

    @Test func aMinimisedOrOtherSpaceWindowIsNeverPicked() {
        let hidden = Self.window(7, CGRect(x: 100, y: 100, width: 800, height: 600), owner: "us.zoom.xos", onScreen: false)
        let target = Self.pick([hidden], at: CGPoint(x: 300, y: 300), holders: ["us.zoom.xos"])
        #expect(target == ScreenshotTarget(kind: .display(1), rule: .display, appBundleID: nil))
    }

    @Test func nothingToTakeFallsToTheDisplayUnderThePointer() {
        #expect(Self.pick([], at: CGPoint(x: -500, y: 200))?.kind == .display(2))
        #expect(Self.pick([], at: CGPoint(x: 99_999, y: 99_999))?.kind == .display(1), "off every display: the first")
    }

    @Test func anOverlayTooSmallToBeAWindowIsLookedThrough() {
        let badge = Self.window(9, CGRect(x: 290, y: 290, width: 20, height: 20), owner: "com.example.badge")
        let zoom = Self.window(7, CGRect(x: 100, y: 100, width: 800, height: 600), owner: "us.zoom.xos")
        #expect(Self.pick([badge, zoom], at: CGPoint(x: 300, y: 300))?.kind == .window(7))
    }
}

struct ScreenGeometryTests {
    @Test func cocoaToQuartzFlipsAroundThePrimaryHeight() {
        #expect(ScreenGeometry.quartzPoint(cocoa: CGPoint(x: 10, y: 0), primaryHeight: 982) == CGPoint(x: 10, y: 982))
        #expect(ScreenGeometry.quartzPoint(cocoa: CGPoint(x: 10, y: 982), primaryHeight: 982) == CGPoint(x: 10, y: 0))
        // A display above the primary: Cocoa y beyond the primary's height is negative in Quartz.
        #expect(ScreenGeometry.quartzPoint(cocoa: CGPoint(x: 0, y: 1500), primaryHeight: 982) == CGPoint(x: 0, y: -518))
        // Below the primary: negative Cocoa y.
        #expect(ScreenGeometry.quartzPoint(cocoa: CGPoint(x: -300, y: -200), primaryHeight: 982) == CGPoint(x: -300, y: 1182))
    }

    @Test func aPointOnTheSeamBelongsToExactlyOneDisplay() {
        let main = WindowSnapshot.Display(id: 1, frame: CGRect(x: 0, y: 0, width: 1512, height: 982))
        let right = WindowSnapshot.Display(id: 3, frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440))
        let above = WindowSnapshot.Display(id: 4, frame: CGRect(x: 0, y: -1080, width: 1920, height: 1080))
        let displays = [main, right, above]
        #expect(ScreenGeometry.display(at: CGPoint(x: 1512, y: 10), in: displays)?.id == 3)
        #expect(ScreenGeometry.display(at: CGPoint(x: 1511.5, y: 10), in: displays)?.id == 1)
        #expect(ScreenGeometry.display(at: CGPoint(x: 100, y: -1), in: displays)?.id == 4)
        #expect(ScreenGeometry.display(at: CGPoint(x: 100, y: 0), in: displays)?.id == 1)
    }

    @Test func pixelsAreThePointsTimesTheScaleCappedWithTheAspectKept() {
        #expect(ScreenGeometry.pixelSize(points: CGSize(width: 1000, height: 600), scale: 2, maxLongEdge: 2560) == (2000, 1200))
        #expect(ScreenGeometry.pixelSize(points: CGSize(width: 1512, height: 982), scale: 2, maxLongEdge: 2560) == (2560, 1663))
        #expect(ScreenGeometry.pixelSize(points: CGSize(width: 600, height: 1600), scale: 2, maxLongEdge: 2560) == (960, 2560))
        #expect(ScreenGeometry.pixelSize(points: CGSize(width: 1280, height: 720), scale: 2, maxLongEdge: 2560) == (2560, 1440),
                "exactly at the cap: unchanged")
        #expect(ScreenGeometry.pixelSize(points: CGSize(width: 1920, height: 1080), scale: 1, maxLongEdge: 2560) == (1920, 1080),
                "a 1× display below the cap")
        #expect(ScreenGeometry.pixelSize(points: CGSize(width: 0, height: 0), scale: .nan, maxLongEdge: 2560) == (1, 1))
    }
}

struct ScreenshotShortcutTests {
    @Test func theDefaultIsControlOptionCommandS() {
        #expect(ScreenshotShortcut.default.displayString == "⌃⌥⌘S")
        #expect(ScreenshotShortcut.default.configString == "ctrl+opt+cmd+s")
        #expect(ScreenshotShortcut.default.isValid)
        #expect(ScreenshotShortcut.default.keyCode == 0x01)
    }

    @Test func optionOnlyAndOptionShiftOnlyAreRefused() {
        #expect(ScreenshotShortcut(key: "S", modifiers: [.option])?.problem == .needsCommandOrControl)
        #expect(ScreenshotShortcut(key: "S", modifiers: [.option, .shift])?.problem == .needsCommandOrControl)
        #expect(ScreenshotShortcut(key: "S", modifiers: [])?.problem == .needsCommandOrControl)
        #expect(ScreenshotShortcut(key: "S", modifiers: [.control])?.isValid == true)
    }

    @Test func theSystemScreenshotShortcutsAndReservedOnesAreRefused() {
        for key: Character in ["3", "4", "5", "6"] {
            #expect(ScreenshotShortcut(key: key, modifiers: [.command, .shift])?.problem == .systemScreenshot)
        }
        #expect(ScreenshotShortcut(key: "Q", modifiers: [.command])?.problem == .reserved)
        #expect(ScreenshotShortcut(key: "W", modifiers: [.command])?.problem == .reserved)
        #expect(ScreenshotShortcut(key: "7", modifiers: [.command, .shift])?.isValid == true)
    }

    @Test func theConfigStringRoundTripsInAnyModifierOrder() {
        let shortcut = ScreenshotShortcut(configString: "CMD + Shift+ctrl+k")
        #expect(shortcut == ScreenshotShortcut(key: "K", modifiers: [.command, .shift, .control]))
        #expect(shortcut.map { ScreenshotShortcut(configString: $0.configString) } == shortcut)
        #expect(shortcut?.displayString == "⌃⇧⌘K")
    }

    @Test func anUnreadableStringIsNoShortcutAndResolvesToTheDefault() {
        for bad in ["", "s", "ctrl+", "ctrl+ctrl+s", "hyper+s", "ctrl+opt+ss", "ctrl+opt+é", "ctrl+f13"] {
            #expect(ScreenshotShortcut(configString: bad) == nil, "\(bad)")
            #expect(ScreenshotShortcut.resolved(configString: bad) == .default)
        }
        #expect(ScreenshotShortcut.resolved(configString: "opt+s") == .default, "readable but not allowed")
        #expect(ScreenshotShortcut.resolved(configString: nil) == .default)
        #expect(ScreenshotShortcut.resolved(configString: "ctrl+cmd+9").displayString == "⌃⌘9")
    }

    @Test func everyLetterAndDigitHasAKeyCode() {
        for key in "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789" {
            #expect(ScreenshotShortcut(key: key, modifiers: [.command, .control]) != nil, "\(key)")
        }
        #expect(Set(ScreenshotShortcut.keyCodes.values).count == ScreenshotShortcut.keyCodes.count, "no two keys share a code")
    }
}

struct ScreenshotPolicyTests {
    static let now = Date(timeIntervalSince1970: 1_000_000)

    static func inputs(_ activity: ParleyActivity = .recording, featureOn: Bool = true,
                       permission: ScreenshotPolicy.PermissionState = .granted, lastPressAt: Date? = nil, taken: Int = 0,
                       freeBytes: Int? = 50_000_000_000) -> ScreenshotPolicy.Inputs {
        .init(activity: activity, featureOn: featureOn, permission: permission, lastPressAt: lastPressAt, now: now,
              taken: taken, maxPerRecording: 500, freeBytes: freeBytes, chunkMinutes: 30)
    }

    @Test func aPressWhileRecordingIsTaken() {
        #expect(ScreenshotPolicy.decide(Self.inputs()) == .take)
    }

    @Test func everyActivityButRecordingRefuses() {
        let expected: [ParleyActivity: ScreenshotRefusalReason] = [
            .idle: .notRecording, .naming: .notRecording, .importing: .notRecording, .starting: .starting,
            .stopping: .stopping, .transcribing: .transcribing,
        ]
        for activity in ParleyActivity.allCases where activity != .recording {
            #expect(ScreenshotPolicy.decide(Self.inputs(activity)) == .refuse(expected[activity]!), "\(activity)")
        }
    }

    @Test func theFeatureOffRefusesFirst() {
        #expect(ScreenshotPolicy.decide(Self.inputs(.idle, featureOn: false)) == .refuse(.featureOff))
    }

    @Test func aSecondPressInsideTheSecondIsTooSoon() {
        #expect(ScreenshotPolicy.decide(Self.inputs(lastPressAt: Self.now.addingTimeInterval(-0.4))) == .refuse(.tooSoon))
        #expect(ScreenshotPolicy.decide(Self.inputs(lastPressAt: Self.now.addingTimeInterval(-1))) == .take)
        #expect(ScreenshotPolicy.decide(Self.inputs(lastPressAt: Self.now.addingTimeInterval(5))) == .take,
                "a clock that went back is never a debounce that never ends")
    }

    @Test func theCapAndTheDiskRefuse() {
        #expect(ScreenshotPolicy.decide(Self.inputs(taken: 499)) == .take)
        #expect(ScreenshotPolicy.decide(Self.inputs(taken: 500)) == .refuse(.atCap))
        let oneChunk = DiskSpaceCheck.bytesPerChunk(chunkMinutes: 30)
        #expect(ScreenshotPolicy.decide(Self.inputs(freeBytes: oneChunk - 1)) == .refuse(.diskLow))
        #expect(ScreenshotPolicy.decide(Self.inputs(freeBytes: oneChunk)) == .take)
        #expect(ScreenshotPolicy.decide(Self.inputs(freeBytes: nil)) == .take, "unknown free space never blocks")
    }

    @Test func withoutTheGrantAPressIsRefusedAndNothingIsRequested() {
        #expect(ScreenshotPolicy.decide(Self.inputs(permission: .notGranted)) == .refuse(.screenRecordingNotGranted))
        #expect(ScreenshotPolicy.decide(Self.inputs(.starting, permission: .notGranted)) == .refuse(.starting),
                "a press refused anyway does not count as pressed without the grant")
    }

    @Test func onlyRealFailuresGoIntoTheJournal() {
        #expect(!ScreenshotRefusalReason.tooSoon.isRecorded)
        #expect(!ScreenshotRefusalReason.notRecording.isRecorded)
        #expect(ScreenshotRefusalReason.screenRecordingNotGranted.isRecorded)
        #expect(ScreenshotRefusalReason.diskLow.isRecorded)
        #expect(ScreenshotRefusalReason.atCap.isRecorded)
    }
}

struct ScreenshotPermissionFallbackTests {
    static func inputs(_ activity: ParleyActivity = .idle, pressed: Bool = true, granted: Bool = false,
                       offered: Bool = false, startInFlight: Bool = false) -> ScreenshotPermissionFallback.Inputs {
        .init(activity: activity, pressedWithoutGrant: pressed, granted: granted, offeredBefore: offered,
              startInFlight: startInFlight)
    }

    @Test func theOfferIsShownOnceToAUserWhoPressedWithoutTheGrantWhileIdle() {
        #expect(ScreenshotPermissionFallback.shouldOffer(Self.inputs()))
        #expect(!ScreenshotPermissionFallback.shouldOffer(Self.inputs(offered: true)), "once ever")
        #expect(!ScreenshotPermissionFallback.shouldOffer(Self.inputs(pressed: false)))
        #expect(!ScreenshotPermissionFallback.shouldOffer(Self.inputs(granted: true)))
        #expect(!ScreenshotPermissionFallback.shouldOffer(Self.inputs(startInFlight: true)))
    }

    /// Exhaustive over the phases: no path asks for Screen Recording in any phase but idle.
    @Test func neitherTheOfferNorARequestHappensInAnyPhaseButIdle() {
        for activity in ParleyActivity.allCases {
            let idle = activity == .idle
            #expect(ScreenshotPermissionFallback.shouldOffer(Self.inputs(activity)) == idle, "\(activity)")
            #expect(ScreenshotPermissionFallback.mayRequest(activity: activity, startInFlight: false) == idle, "\(activity)")
            #expect(!ScreenshotPermissionFallback.mayRequest(activity: activity, startInFlight: true), "\(activity)")
        }
    }

    /// The same TCC item is mandatory for the legacy ScreenCaptureKit audio path and optional for screenshots: the tap's
    /// requirements never contain it, so the repair window never lists it for a tap user.
    @Test func screenRecordingIsNeverRequiredToRecordWithTheTap() {
        #expect(!CaptureReadiness.required(for: .coreAudioTap).contains(.screenRecording))
        #expect(CaptureReadiness.required(for: .screenCaptureKit).contains(.screenRecording))
        #expect(OptionalPermissions.screenshotScreenRecording.tier(source: .coreAudioTap, screenshotsOn: true) == .optional)
        #expect(OptionalPermissions.screenshotScreenRecording.tier(source: .screenCaptureKit, screenshotsOn: true) == .mandatory)
        #expect(OptionalPermissions.screenshotScreenRecording.tier(source: .coreAudioTap, screenshotsOn: false) == nil)
    }
}

struct ScreenshotTimelineTests {
    static let meetingStart = Date(timeIntervalSince1970: 1_700_000_000)

    static func chunk(_ index: Int, startingAt seconds: Double, segmentAt start: Double) -> ProcessedChunk {
        ProcessedChunk(index: index, startTime: meetingStart.addingTimeInterval(seconds), audioPath: "x-\(index).m4a",
                       segments: [.init(start: start, end: start + 2, text: "w", speaker: "S1", source: "")],
                       speakerDatabase: [:])
    }

    /// A shot taken at the same chunk offset as a word is placed exactly where the merger places that word.
    @Test func aShotIsPlacedExactlyAsTheMergerPlacesTheWords() {
        let chunks = [Self.chunk(0, startingAt: 0, segmentAt: 12.25), Self.chunk(1, startingAt: 1803.7, segmentAt: 119.5)]
        let merged = TranscriptMerger.merge(chunks: chunks, speakerMapping: [:], meetingStart: Self.meetingStart)
        let starts = ScreenshotTimeline.chunkStarts(chunks)
        #expect(ScreenshotTimeline.place(chunk: 0, chunkOffsetSeconds: 12.25, chunkStarts: starts,
                                         meetingStart: Self.meetingStart) == .clock(merged.segments[0].elapsed))
        #expect(ScreenshotTimeline.place(chunk: 1, chunkOffsetSeconds: 119.5, chunkStarts: starts,
                                         meetingStart: Self.meetingStart) == .clock(merged.segments[1].elapsed))
    }

    /// A resumed session re-anchors the rotator's clock; a shot is stored against its own chunk's start, so its place
    /// follows that chunk, never the new anchor.
    @Test func aResumedSessionKeepsItsOffsets() {
        let resumed = [Self.chunk(0, startingAt: 0, segmentAt: 0), Self.chunk(1, startingAt: 2400, segmentAt: 0)]
        #expect(ScreenshotTimeline.place(chunk: 1, chunkOffsetSeconds: 10, chunkStarts: ScreenshotTimeline.chunkStarts(resumed),
                                         meetingStart: Self.meetingStart) == .clock(2410))
    }

    @Test func aShotWhoseChunkWasLostIsUnplacedNeverDropped() {
        #expect(ScreenshotTimeline.place(chunk: 3, chunkOffsetSeconds: 10, chunkStarts: [:],
                                         meetingStart: Self.meetingStart) == .unplaced)
    }

    @Test func theReadingAtAPressIsFromTheChunkStartNeverNegative() {
        let start = Self.meetingStart
        #expect(ScreenshotClockReading.at(start.addingTimeInterval(65.5), chunk: 2, chunkStart: start).chunkOffsetSeconds == 65.5)
        #expect(ScreenshotClockReading.at(start.addingTimeInterval(-0.2), chunk: 2, chunkStart: start).chunkOffsetSeconds == 0)
    }
}

struct ScreenshotPlacementTests {
    static let lines: [ScreenshotPlacement.Line] = [
        .init(ordinal: 0, start: 5, end: 9, hidden: false),
        .init(ordinal: 1, start: 10, end: 14, hidden: true),
        .init(ordinal: 2, start: 15, end: 20, hidden: false),
    ]

    @Test func insideAVisibleLineItIsThatLine() {
        #expect(ScreenshotPlacement.line(at: 16, in: Self.lines) == 2)
        #expect(ScreenshotPlacement.line(at: 5, in: Self.lines) == 0)
    }

    @Test func betweenLinesOrInAHiddenOneItIsTheLastVisibleLineBefore() {
        #expect(ScreenshotPlacement.line(at: 9.5, in: Self.lines) == 0)
        #expect(ScreenshotPlacement.line(at: 12, in: Self.lines) == 0, "a hidden line is never a shot's line")
        #expect(ScreenshotPlacement.line(at: 400, in: Self.lines) == 2, "after the last")
    }

    @Test func beforeTheFirstVisibleLineThereIsNone() {
        #expect(ScreenshotPlacement.line(at: 1, in: Self.lines) == nil)
        #expect(ScreenshotPlacement.line(at: 1, in: []) == nil)
        #expect(ScreenshotPlacement.line(at: .nan, in: Self.lines) == nil)
    }

    @Test func timesReadLikeTheTranscriptsLines() {
        #expect(ScreenshotTime.string(1923.4) == "00:32:03")
        #expect(ScreenshotTime.string(-3) == "00:00:00")
    }
}
