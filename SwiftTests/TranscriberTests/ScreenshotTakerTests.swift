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
                resume: { _ in self.lock.withLock { self.resume } },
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
