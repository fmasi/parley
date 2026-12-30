import CoreGraphics
import Foundation
import Testing
@testable import TranscriberCore

/// The press, end to end over fakes (#209, §9): policy → pick → capture → encode → write → journal. The image lands
/// before its journal line; a refusal that matters is journaled; nothing is requested; a resumed session continues
/// its numbers; a folder that does not answer and a capture the system refuses say so.
struct ScreenshotTakerTests {
    final class FakeCapture: ScreenshotCapturing, @unchecked Sendable {
        let lock = NSLock()
        var error: ScreenshotCaptureError?
        var captured: [ScreenshotTarget] = []
        var listed = 0
        let snapshot = WindowSnapshot(
            windows: [WindowSnapshot.Window(id: 7, frame: CGRect(x: 0, y: 0, width: 800, height: 600), layer: 0,
                                            ownerBundleID: "us.zoom.xos", ownerPID: 900, isOnScreen: true)],
            displays: [WindowSnapshot.Display(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900))])

        func windows() async throws -> WindowSnapshot {
            lock.withLock { listed += 1 }
            return snapshot
        }

        func capture(_ target: ScreenshotTarget, maxLongEdge: Int) async throws -> CGImage {
            if let error = lock.withLock({ error }) { throw error }
            lock.withLock { captured.append(target) }
            return ScreenshotEncoderTests.image(width: 64, height: 48)
        }
    }

    final class FakeDisk: @unchecked Sendable {
        let lock = NSLock()
        var events: [String] = []
        var journal: [ScreenshotJournal.Entry] = []
        var existing: Set<String> = []
        var hangs = false
        var resume: (next: Int, shots: Int, marks: Int) = (1, 0, 0)
        var free: Int? = 100_000_000_000
        var resumeDelay: Duration = .zero

        var disk: ScreenshotTaker.Disk {
            ScreenshotTaker.Disk(
                writeImage: { _, name, _ in
                    self.lock.withLock {
                        if self.hangs { return nil }
                        if self.existing.contains(name) { return .failure(.exists) }
                        self.events.append("image \(name)")
                        return .success(())
                    }
                },
                appendJournal: { entry, _ in
                    self.lock.withLock {
                        if self.hangs { return nil }
                        self.journal.append(entry)
                        self.events.append("journal")
                        return .success(())
                    }
                },
                resume: { _ in
                    let delay = self.lock.withLock { self.resumeDelay }
                    if delay > .zero { try? await Task.sleep(for: delay) }
                    return self.lock.withLock { self.resume }
                },
                freeBytes: { _ in self.lock.withLock { self.free } })
        }
    }

    let session = ScreenshotSession(folder: URL(fileURLWithPath: "/rec/2026-12-26"), sessionID: "100000-standup")
    let settings = ScreenshotTaker.Settings(featureOn: true, maxPerRecording: 500, maxLongEdge: 2560, quality: 0.55,
                                            chunkMinutes: 30)
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func press(at seconds: Double, permission: ScreenshotPolicy.PermissionState = .granted,
               activity: ParleyActivity = .recording, trigger: ScreenshotTrigger = .hotkey) -> ScreenshotPress {
        ScreenshotPress(trigger: trigger, reading: .init(chunk: 0, chunkOffsetSeconds: seconds, capturedAt: t0 + seconds),
                        activity: activity, pointer: CGPoint(x: 100, y: 100), micHolders: ["us.zoom.xos"],
                        permission: permission, now: t0 + seconds)
    }

    @Test func aPressWritesTheImageThenItsLine() async throws {
        let capture = FakeCapture(), disk = FakeDisk()
        let taker = ScreenshotTaker(capturing: capture, disk: disk.disk, parleyPID: 1)
        await taker.begin(session, startTrigger: .menu)
        #expect(await taker.press(press(at: 5), settings: settings) == .taken(1))
        #expect(disk.events == ["journal", "image 100000-standup.shot-001.heic", "journal"])
        guard case .shot(let shot) = disk.journal.last else { Issue.record("no shot line"); return }
        #expect(shot.number == 1 && shot.app == "us.zoom.xos" && shot.rule == .pointer)
        #expect(shot.reading.chunkOffsetSeconds == 5)
        #expect(disk.journal.first == .start(.menu))
        #expect(await taker.counts.shots == 1)
    }

    /// Review of f3034fb9: a press that comes before the taker's `begin` (the recording just started) is taken, not
    /// answered "stopping"; the start line still lands when `begin` comes.
    @Test func aPressBeforeBeginIsTaken() async {
        let disk = FakeDisk()
        let taker = ScreenshotTaker(capturing: FakeCapture(), disk: disk.disk, parleyPID: 1)
        var early = press(at: 1)
        early.session = session
        #expect(await taker.press(early, settings: settings) == .taken(1))
        await taker.begin(session, startTrigger: .appleEvent)
        #expect(disk.journal.contains(.start(.appleEvent)))
        #expect(await taker.press(press(at: 3), settings: settings) == .taken(2))
        #expect(await taker.mark(trigger: .menu, reading: .init(chunk: 0, chunkOffsetSeconds: 4, capturedAt: t0 + 4),
                                 activity: .recording, now: t0 + 4, session: session) == .marked(1))
        // Without a session it is still the stop's answer.
        await taker.end()
        #expect(await taker.press(press(at: 9), settings: settings) == .refused(.stopping))
    }

    /// Review of f3034fb9: a press taken while a resumed session's numbers are still being read waits for them: it never
    /// reuses a number the folder already holds.
    @Test func aPressDuringTheResumeWaitsForItsNumbers() async {
        let disk = FakeDisk()
        disk.resume = (next: 5, shots: 4, marks: 0)
        disk.resumeDelay = .milliseconds(200)
        let taker = ScreenshotTaker(capturing: FakeCapture(), disk: disk.disk, parleyPID: 1)
        let session = session
        let beginning = Task { await taker.begin(session, startTrigger: nil) }
        try? await Task.sleep(for: .milliseconds(50))
        var during = press(at: 1)
        during.session = session
        #expect(await taker.press(during, settings: settings) == .taken(5))
        await beginning.value
        #expect(await taker.counts.shots == 5)
    }

    /// Review of f3034fb9: a minute's refusals of one reason are one journal line, then one counting the rest, so a
    /// held key cannot fill the journal; the record and the notice count every press.
    @Test func refusalsOfOneReasonAreJournaledOnceAMinuteWithACount() async {
        let disk = FakeDisk()
        let taker = ScreenshotTaker(capturing: FakeCapture(), disk: disk.disk, parleyPID: 1)
        await taker.begin(session, startTrigger: nil)
        for second in stride(from: 2.0, through: 50, by: 2) {
            _ = await taker.press(press(at: second, permission: .notGranted), settings: settings)
        }
        var refusals: [ScreenshotJournal.Refusal] {
            disk.journal.compactMap { if case .refused(let r) = $0 { return r } else { return nil } }
        }
        #expect(refusals.map(\.count) == [1], "the first only, while its minute runs")
        _ = await taker.press(press(at: 70, permission: .notGranted), settings: settings)
        #expect(refusals.map(\.count) == [1, 24, 1])
        #expect(refusals[1].chunkOffsetSeconds == 50, "placed at the last of them")
        _ = await taker.press(press(at: 75, permission: .notGranted), settings: settings)
        await taker.end()
        #expect(refusals.map(\.count) == [1, 24, 1, 1])
        let total = refusals.reduce(0) { $0 + $1.count }
        #expect(total == 27)
    }

    @Test func aPressWithoutTheGrantIsRefusedRecordedAndNeverCaptured() async {
        let capture = FakeCapture(), disk = FakeDisk()
        let taker = ScreenshotTaker(capturing: capture, disk: disk.disk, parleyPID: 1)
        await taker.begin(session, startTrigger: nil)
        #expect(await taker.press(press(at: 5, permission: .notGranted), settings: settings)
                == .refused(.screenRecordingNotGranted))
        #expect(capture.listed == 0, "nothing is listed or captured, so nothing can prompt")
        guard case .refused(let refusal) = disk.journal.last else { Issue.record("not recorded"); return }
        #expect(refusal.reason == .screenRecordingNotGranted)
    }

    @Test func theSystemRefusingTheCaptureIsTheGrantsRefusalAndNoted() async {
        let capture = FakeCapture(), disk = FakeDisk()
        capture.error = .notPermitted
        let noted = MCPHarness.Counter()
        let taker = ScreenshotTaker(capturing: capture, disk: disk.disk, parleyPID: 1, onNotPermitted: { noted.increment() })
        await taker.begin(session, startTrigger: nil)
        #expect(await taker.press(press(at: 5), settings: settings) == .refused(.screenRecordingNotGranted))
        #expect(noted.value == 1)
        capture.error = .failed
        #expect(await taker.press(press(at: 7), settings: settings) == .refused(.captureFailed))
    }

    @Test func theDebounceAndTheCap() async {
        let disk = FakeDisk()
        let taker = ScreenshotTaker(capturing: FakeCapture(), disk: disk.disk, parleyPID: 1)
        await taker.begin(session, startTrigger: nil)
        var capped = settings
        capped.maxPerRecording = 2
        #expect(await taker.press(press(at: 1), settings: capped) == .taken(1))
        #expect(await taker.press(press(at: 1.5), settings: capped) == .refused(.tooSoon))
        #expect(await taker.press(press(at: 2.2), settings: capped) == .taken(2))
        #expect(await taker.press(press(at: 4), settings: capped) == .refused(.atCap))
        let refusals = disk.journal.compactMap { entry -> ScreenshotRefusalReason? in
            if case .refused(let r) = entry { return r.reason } else { return nil }
        }
        #expect(refusals == [.atCap], "too_soon is not journaled")
    }

    @Test func outsideARecordingNothingIsTakenOrWritten() async {
        let disk = FakeDisk(), capture = FakeCapture()
        let taker = ScreenshotTaker(capturing: capture, disk: disk.disk, parleyPID: 1)
        for activity in ParleyActivity.allCases where activity != .recording {
            let outcome = await taker.press(press(at: Double(activity.hashValue & 0xff) + 10, activity: activity), settings: settings)
            guard case .refused = outcome else { Issue.record("\(activity) took a shot"); continue }
        }
        // Recording, but the session already ended (the stop is under way): refused, nothing written.
        #expect(await taker.press(press(at: 100), settings: settings) == .refused(.stopping))
        #expect(disk.events.isEmpty)
        #expect(capture.listed == 0)
    }

    @Test func aFolderThatDoesNotAnswerIsSaid() async {
        let disk = FakeDisk()
        let taker = ScreenshotTaker(capturing: FakeCapture(), disk: disk.disk, parleyPID: 1)
        await taker.begin(session, startTrigger: nil)
        disk.hangs = true
        #expect(await taker.press(press(at: 3), settings: settings) == .refused(.folderNotAnswering))
    }

    @Test func aResumedSessionContinuesItsNumbersAndATakenNameMovesOn() async {
        let disk = FakeDisk()
        disk.resume = (next: 4, shots: 3, marks: 1)
        disk.existing = ["100000-standup.shot-004.heic"]
        let taker = ScreenshotTaker(capturing: FakeCapture(), disk: disk.disk, parleyPID: 1)
        await taker.begin(session, startTrigger: nil)
        #expect(await taker.press(press(at: 3), settings: settings) == .taken(5))
        #expect(await taker.counts == (4, 1))
        #expect(await taker.mark(trigger: .appleEvent, reading: .init(chunk: 0, chunkOffsetSeconds: 9, capturedAt: t0),
                                 activity: .recording, now: t0 + 9) == .marked(2))
    }

    @Test func aMarkIsOneLineAndDebounced() async {
        let disk = FakeDisk()
        let taker = ScreenshotTaker(capturing: FakeCapture(), disk: disk.disk, parleyPID: 1)
        await taker.begin(session, startTrigger: nil)
        let reading = ScreenshotClockReading(chunk: 1, chunkOffsetSeconds: 12.5, capturedAt: t0)
        #expect(await taker.mark(trigger: .menu, reading: reading, activity: .recording, now: t0) == .marked(1))
        #expect(await taker.mark(trigger: .menu, reading: reading, activity: .recording, now: t0 + 0.5) == .refused(.tooSoon))
        #expect(await taker.mark(trigger: .menu, reading: reading, activity: .idle, now: t0 + 5) == .refused(.notRecording))
        #expect(disk.journal == [.mark(.init(number: 1, chunk: 1, chunkOffsetSeconds: 12.5, trigger: .menu))])
    }

    @Test func theFeatureOffTakesNothing() async {
        let disk = FakeDisk(), capture = FakeCapture()
        let taker = ScreenshotTaker(capturing: capture, disk: disk.disk, parleyPID: 1)
        await taker.begin(session, startTrigger: nil)
        var off = settings
        off.featureOn = false
        #expect(await taker.press(press(at: 3), settings: off) == .refused(.featureOff))
        #expect(capture.listed == 0)
    }

    @MainActor @Test func theRotatorsReadingIsOnItsOwnClock() {
        let rotator = ChunkRotator(captureClient: NoRotation(), outputDirectory: "/tmp", sessionBaseName: "x",
                                   chunkDurationMinutes: 30, startIndex: 2, startTime: Date(), onChunkFinalized: { _ in })
        let reading = rotator.screenshotReading()
        #expect(reading.chunk == 2)
        #expect(reading.chunkOffsetSeconds >= 0 && reading.chunkOffsetSeconds < 5)
    }
}

@MainActor private final class NoRotation: ChunkRotationClient {
    func rotateChunk(outputDirectory: String, newBaseName: String) async throws -> (systemPath: String, micPath: String) { ("", "") }
}

struct ParleyActivityTests {
    @Test(arguments: [
        (AppState.Phase.idle, false, false, false, false, ParleyActivity.idle),
        (.idle, true, false, false, false, .starting),
        (.idle, false, false, false, true, .naming),
        (.idle, true, false, false, true, .starting),
        (.recording(since: Date(timeIntervalSince1970: 0)), false, false, false, false, .recording),
        (.recording(since: Date(timeIntervalSince1970: 0)), false, true, false, false, .stopping),
        (.transcribing(progress: ""), false, false, false, false, .transcribing),
        (.transcribing(progress: ""), false, true, false, false, .stopping),
        (.transcribing(progress: ""), false, false, true, false, .importing),
    ])
    func theActivityFollowsTheCoordinator(_ phase: AppState.Phase, _ starting: Bool, _ stopping: Bool, _ importing: Bool,
                                          _ naming: Bool, _ expected: ParleyActivity) {
        #expect(ParleyActivity.of(phase: phase, startInFlight: starting, stopInFlight: stopping, importing: importing,
                                  naming: naming) == expected)
    }
}

/// The discreet confirmation (§3.5): a one-second glyph for taken, a dot that stays until the menu opens for refused,
/// the menu's words. No window: the indicator has nothing that could make one.
@MainActor struct ScreenshotIndicatorTests {
    @Test func takenFlashesTheGlyphForASecondAndCounts() async {
        let indicator = ScreenshotIndicator()
        let slept = AsyncStream<Void>.makeStream()
        indicator.record(.taken(1)) { _ in await withCheckedContinuation { c in slept.continuation.yield(); c.resume() } }
        #expect(indicator.icon(base: "mic") == ScreenshotIndicator.takenSymbol)
        #expect(indicator.menuTitle(shortcut: "⌃⌥⌘S", granted: true) == "Take Screenshot ⌃⌥⌘S · 1 taken")
        for await _ in slept.stream { break }
        await Task.yield()
        #expect(indicator.badge == false)
    }

    @Test func aRefusalBadgesUntilTheMenuOpensAndSaysWhy() {
        let indicator = ScreenshotIndicator()
        indicator.record(.refused(.screenRecordingNotGranted))
        #expect(indicator.badge)
        #expect(indicator.refusalLine == "1 not taken: Screen Recording is off")
        indicator.menuOpened()
        #expect(!indicator.badge)
        #expect(indicator.refusalLine != nil, "the row stays for the recording")
        indicator.record(.refused(.tooSoon))
        #expect(!indicator.badge, "a held key is not a refusal to tell")
        #expect(indicator.menuTitle(shortcut: "⌃⌥⌘S", granted: false) == "Take Screenshot (needs Screen Recording)")
        indicator.reset()
        #expect(indicator.refusalLine == nil)
    }
}

struct ScreenshotNoticeTests {
    @Test func theCompletionNoticeCountsShotsAndNamesWhyOnesWereNotTaken() {
        let root: [String: Any] = ["metadata": ["screenshots": ["version": 1, "items": [
            ["n": 1, "file": "a.shot-001.heic"], ["n": 2, "file": "a.shot-002.heic"], ["n": 3, "file": "a.shot-003.heic"],
        ], "refused": [["reason": "screen_recording_not_granted", "offset_seconds": 4.0]]]]]
        #expect(CaptureQualityNotice.screenshotLine(json: root)
                == "3 screenshots, 1 screenshot not taken (Screen Recording was off)")
        #expect(CaptureQualityNotice.screenshotLine(json: ["metadata": [String: Any]()]) == nil)
        let one: [String: Any] = ["metadata": ["screenshots": ["items": [["n": 1, "file": "a.shot-001.heic"]]]]]
        #expect(CaptureQualityNotice.screenshotLine(json: one) == "1 screenshot")
    }
}
