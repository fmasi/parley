import CoreGraphics
import Foundation
import os

/// The capture seam (§9): the window list and one capture. The app implements it with ScreenCaptureKit; tests with fakes.
/// Never asked for a window title: `WindowSnapshot` has no field for one.
public protocol ScreenshotCapturing: Sendable {
    /// The on-screen windows and the displays, front to back.
    func windows() async throws -> WindowSnapshot
    /// One image of `target`, at most `maxLongEdge` pixels on its long side, without the cursor.
    func capture(_ target: ScreenshotTarget, maxLongEdge: Int) async throws -> CGImage
}

/// What a capture can fail with, as the taker records it.
public enum ScreenshotCaptureError: Error, Equatable, Sendable {
    /// The system refused for want of Screen Recording (the user declined, or it was revoked).
    case notPermitted
    /// Anything else: the window went away, the capture threw.
    case failed
}

/// The recording a press belongs to: where its journal and images go.
public struct ScreenshotSession: Equatable, Sendable {
    public let folder: URL
    public let sessionID: String

    public init(folder: URL, sessionID: String) {
        self.folder = folder
        self.sessionID = sessionID
    }

    public var journal: URL { folder.appendingPathComponent(ScreenshotFiles.journalName(sessionID: sessionID)) }
}

/// Everything about one press that the app reads at the moment of the press, on the main actor (the clock reading
/// first, so the place on the timeline is the press's, not the capture's).
public struct ScreenshotPress: Sendable {
    public var trigger: ScreenshotTrigger
    public var reading: ScreenshotClockReading
    public var activity: ParleyActivity
    /// The pointer, Quartz global coordinates.
    public var pointer: CGPoint
    public var micHolders: Set<String>?
    public var permission: ScreenshotPolicy.PermissionState
    public var now: Date
    /// The live session as the coordinator says at the press: a press that comes before the taker's `begin` (the
    /// recording just started) begins it itself, and is recorded, never answered "stopping".
    public var session: ScreenshotSession?

    public init(trigger: ScreenshotTrigger, reading: ScreenshotClockReading, activity: ParleyActivity, pointer: CGPoint,
                micHolders: Set<String>?, permission: ScreenshotPolicy.PermissionState, now: Date,
                session: ScreenshotSession? = nil) {
        self.session = session
        self.trigger = trigger
        self.reading = reading
        self.activity = activity
        self.pointer = pointer
        self.micHolders = micHolders
        self.permission = permission
        self.now = now
    }
}

/// Trigger → policy → pick → capture → encode → write → journal (§9's controller, its testable half). An actor: presses
/// are taken one at a time, off the main actor, never on an audio queue. Nothing here makes a sound or opens a window.
///
/// Order on disk: the image is renamed into place BEFORE its journal line is appended, so a line never names an image
/// that is not there (an image with no line is found by its name at finalize).
public actor ScreenshotTaker {
    /// The file operations, behind a seam so a folder that does not answer, an existing name and the order of writes can
    /// be tested. Each runs bounded; nil means it did not answer within its bound.
    public struct Disk: Sendable {
        public var writeImage: @Sendable (Data, String, URL) async -> Result<Void, ScreenshotFolder.WriteFailure>?
        public var appendJournal: @Sendable (ScreenshotJournal.Entry, URL) async -> Result<Void, Error>?
        /// The next free number and the counts already in the session's folder (a resumed recording continues them).
        public var resume: @Sendable (ScreenshotSession) async -> (next: Int, shots: Int, marks: Int)?
        public var freeBytes: @Sendable (URL) async -> Int?

        public init(writeImage: @escaping @Sendable (Data, String, URL) async -> Result<Void, ScreenshotFolder.WriteFailure>?,
                    appendJournal: @escaping @Sendable (ScreenshotJournal.Entry, URL) async -> Result<Void, Error>?,
                    resume: @escaping @Sendable (ScreenshotSession) async -> (next: Int, shots: Int, marks: Int)?,
                    freeBytes: @escaping @Sendable (URL) async -> Int?) {
            self.writeImage = writeImage
            self.appendJournal = appendJournal
            self.resume = resume
            self.freeBytes = freeBytes
        }

        static let boundSeconds: Double = 10

        /// The real folder, every call bounded on `reads` (the recordings folder can be a share that hangs).
        public static func folder(reads: FolderReads = .shared) -> Disk {
            Disk(
                writeImage: { data, name, folder in
                    await reads.read("screenshot: write", folder: folder.path, key: "#shot:\(name)", seconds: boundSeconds) {
                        Result { try ScreenshotFolder.writeImage(data, named: name, in: folder) }
                            .mapError { $0 as? ScreenshotFolder.WriteFailure ?? .failed(step: "write", errno: EIO) }
                    }
                },
                appendJournal: { entry, journal in
                    await reads.read("screenshot: journal", folder: journal.deletingLastPathComponent().path,
                                     key: "#journal:\(journal.lastPathComponent)", seconds: boundSeconds) {
                        Result { try ScreenshotJournal.append(entry, to: journal) }
                    }
                },
                resume: { session in
                    await reads.read("screenshot: resume", folder: session.folder.path, key: "#resume:\(session.sessionID)",
                                     seconds: boundSeconds) {
                        let counts = ScreenshotFolder.counts(sessionID: session.sessionID, in: session.folder)
                        return (ScreenshotFolder.nextNumber(sessionID: session.sessionID, in: session.folder),
                                counts.shots, counts.marks)
                    }
                },
                freeBytes: { folder in
                    await reads.read("screenshot: free space", folder: folder.path, key: "#free:\(folder.path)",
                                     seconds: boundSeconds) {
                        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                        return values?.volumeAvailableCapacityForImportantUsage.map { Int(clamping: $0) }
                    } ?? nil
                })
        }
    }

    public struct Settings: Equatable, Sendable {
        public var featureOn: Bool
        public var maxPerRecording: Int
        public var maxLongEdge: Int
        public var quality: Double
        public var chunkMinutes: Int

        public init(featureOn: Bool, maxPerRecording: Int, maxLongEdge: Int, quality: Double, chunkMinutes: Int) {
            self.featureOn = featureOn
            self.maxPerRecording = maxPerRecording
            self.maxLongEdge = maxLongEdge
            self.quality = quality
            self.chunkMinutes = chunkMinutes
        }

        public init(config: Config) {
            self.init(featureOn: config.screenshots == .on, maxPerRecording: config.resolvedScreenshotMaxPerRecording,
                      maxLongEdge: config.resolvedScreenshotMaxLongEdge, quality: config.resolvedScreenshotQuality,
                      chunkMinutes: config.validatedChunkDuration)
        }
    }

    private let capturing: any ScreenshotCapturing
    private let disk: Disk
    private let parleyPID: Int32
    private let encode: @Sendable (CGImage, Int, Double) throws -> ScreenshotEncoder.Encoded

    private var session: ScreenshotSession?
    private var nextNumber = 1
    public private(set) var shots = 0
    public private(set) var marks = 0
    private var lastPressAt: Date?
    private var lastMarkAt: Date?
    /// The resumed session's numbers, still being read: every press and mark waits for them first (the actor is
    /// re-entrant across that read, and a press taken meanwhile would reuse number 1).
    private var resuming: Task<(next: Int, shots: Int, marks: Int)?, Never>?
    /// Refusals of one reason are journaled at most once a minute (`refusalWindowSeconds`): the first, then one line
    /// counting the rest of that minute when the next one comes after it, or at `end`.
    private var refusalWindows: [ScreenshotRefusalReason: RefusalWindow] = [:]
    public static let refusalWindowSeconds: TimeInterval = 60

    private struct RefusalWindow {
        var openedAt: Date
        var suppressed = 0
        var last: ScreenshotJournal.Refusal?
    }
    /// Told when the system refused a capture for want of Screen Recording (the permission state then says not granted).
    private let onNotPermitted: @Sendable () -> Void

    public init(capturing: any ScreenshotCapturing, disk: Disk = .folder(), parleyPID: Int32 = getpid(),
                encode: @escaping @Sendable (CGImage, Int, Double) throws -> ScreenshotEncoder.Encoded = {
                    try ScreenshotEncoder.heic($0, maxLongEdge: $1, quality: $2)
                },
                onNotPermitted: @escaping @Sendable () -> Void = {}) {
        self.capturing = capturing
        self.disk = disk
        self.parleyPID = parleyPID
        self.encode = encode
        self.onNotPermitted = onNotPermitted
    }

    /// A recording's capture has started (or resumed in the same session): its numbers continue what its folder holds.
    /// `trigger` (a new recording only, nil for a resume) is journaled as how it began.
    public func begin(_ session: ScreenshotSession, startTrigger: RecordingStartTrigger?) async {
        if self.session != session {
            self.session = session
            nextNumber = 1
            shots = 0
            marks = 0
            lastPressAt = nil
            lastMarkAt = nil
            refusalWindows = [:]
            let disk = disk
            resuming = Task { await disk.resume(session) }
        }
        await settleResume()
        if let startTrigger, case .failure? = await disk.appendJournal(.start(startTrigger), session.journal) {
            Logger.files.error("Screenshots: the start line could not be journaled")
        }
    }

    private func settleResume() async {
        guard let task = resuming else { return }
        let resumed = await task.value
        guard resuming == task else { return }   // another press applied it meanwhile
        resuming = nil
        if let resumed {
            nextNumber = resumed.next
            shots = resumed.shots
            marks = resumed.marks
        }
    }

    /// The recording ended: presses refuse until the next `begin`. The refusals counted and not yet journaled are.
    public func end() async {
        if let session { await flushRefusals(in: session) }
        session = nil
        resuming = nil
    }

    private func flushRefusals(in session: ScreenshotSession, only reason: ScreenshotRefusalReason? = nil) async {
        for (key, window) in refusalWindows where reason == nil || key == reason {
            if window.suppressed > 0, let last = window.last {
                let line = ScreenshotJournal.Refusal(reason: key, chunk: last.chunk, chunkOffsetSeconds: last.chunkOffsetSeconds,
                                                     trigger: last.trigger, count: window.suppressed)
                if case .failure? = await disk.appendJournal(.refused(line), session.journal) {
                    Logger.files.error("Screenshots: a refusal count could not be journaled")
                }
            }
            refusalWindows[key] = nil
        }
    }

    public var counts: (shots: Int, marks: Int) { (shots, marks) }

    /// One press of the shortcut, the menu row or the Apple Event.
    public func press(_ press: ScreenshotPress, settings: Settings) async -> ScreenshotPressOutcome {
        if session == nil, press.activity == .recording, let live = press.session { await begin(live, startTrigger: nil) }
        await settleResume()
        let activity: ParleyActivity = session == nil && press.activity == .recording ? .stopping : press.activity
        var free: Int?
        if activity == .recording, let session { free = await disk.freeBytes(session.folder) }
        let decision = ScreenshotPolicy.decide(ScreenshotPolicy.Inputs(
            activity: activity, featureOn: settings.featureOn, permission: press.permission, lastPressAt: lastPressAt,
            now: press.now, taken: shots, maxPerRecording: settings.maxPerRecording, freeBytes: free,
            chunkMinutes: settings.chunkMinutes))
        if case .refuse(let reason) = decision {
            if reason != .tooSoon { lastPressAt = press.now }
            return await refuse(reason, press)
        }
        lastPressAt = press.now
        guard let session else { return await refuse(.stopping, press) }

        let target: ScreenshotTarget
        let image: CGImage
        do {
            let snapshot = try await capturing.windows()
            guard let picked = ScreenshotTargetPicker.pick(ScreenshotTargetPicker.Inputs(
                snapshot: snapshot, pointer: press.pointer, parleyPID: parleyPID, micHolders: press.micHolders))
            else { return await refuse(.captureFailed, press) }
            target = picked
            image = try await capturing.capture(target, maxLongEdge: settings.maxLongEdge)
        } catch ScreenshotCaptureError.notPermitted {
            onNotPermitted()
            return await refuse(.screenRecordingNotGranted, press)
        } catch {
            return await refuse(.captureFailed, press)
        }

        let encoded: ScreenshotEncoder.Encoded
        do {
            encoded = try encode(image, settings.maxLongEdge, settings.quality)
        } catch {
            return await refuse(.captureFailed, press)
        }

        // A number another writer took meanwhile (a second instance cannot, but a file left from a crash can) moves on.
        var number = nextNumber
        var written = false
        for _ in 0..<3 {
            switch await disk.writeImage(encoded.data, ScreenshotFiles.imageName(sessionID: session.sessionID, number: number),
                                         session.folder) {
            case .success?: written = true
            case .failure(.exists)?: number += 1; continue
            case .failure?: return await refuse(.captureFailed, press)
            case nil: return await refuse(.folderNotAnswering, press)
            }
            break
        }
        guard written else { return await refuse(.captureFailed, press) }
        nextNumber = number + 1
        shots += 1

        let facts = ScreenshotImageFacts(file: ScreenshotFiles.imageName(sessionID: session.sessionID, number: number),
                                         pixelWidth: encoded.pixelWidth, pixelHeight: encoded.pixelHeight,
                                         bytes: encoded.data.count, sha256: encoded.sha256)
        let line = ScreenshotJournal.Entry.shot(.init(number: number, reading: press.reading, trigger: press.trigger,
                                                      rule: target.rule, app: target.appBundleID, image: facts))
        switch await disk.appendJournal(line, session.journal) {
        case .success?: break
        // The image is on disk: finalize finds it by its name, placed by the file's date. Taken, not refused.
        case .failure?, nil: Logger.files.error("Screenshots: shot \(number, privacy: .public) written, its journal line not")
        }
        Logger.files.info("""
            Screenshot \(number, privacy: .public) taken (\(press.trigger.rawValue, privacy: .public), \
            \(target.rule.rawValue, privacy: .public), \(encoded.data.count, privacy: .public) bytes)
            """)
        return .taken(number)
    }

    private func refuse(_ reason: ScreenshotRefusalReason, _ press: ScreenshotPress) async -> ScreenshotPressOutcome {
        if reason.isRecorded, let session {
            let refusal = ScreenshotJournal.Refusal(reason: reason, chunk: press.reading.chunk,
                                                    chunkOffsetSeconds: press.reading.chunkOffsetSeconds, trigger: press.trigger)
            if var window = refusalWindows[reason], press.now.timeIntervalSince(window.openedAt) < Self.refusalWindowSeconds {
                window.suppressed += 1
                window.last = refusal
                refusalWindows[reason] = window
            } else {
                await flushRefusals(in: session, only: reason)
                refusalWindows[reason] = RefusalWindow(openedAt: press.now)
                if case .failure? = await disk.appendJournal(.refused(refusal), session.journal) {
                    Logger.files.error("Screenshots: a refusal could not be journaled")
                }
            }
        }
        let why = reason.rawValue, trigger = press.trigger.rawValue
        Logger.files.info("Screenshot refused: \(why, privacy: .public) (\(trigger, privacy: .public))")
        return .refused(reason)
    }

    /// "Mark Moment": one journal line, a time and nothing else.
    public func mark(trigger: ScreenshotTrigger, reading: ScreenshotClockReading, activity: ParleyActivity, now: Date,
                     session live: ScreenshotSession? = nil) async -> ParleyScriptResult {
        if session == nil, activity == .recording, let live { await begin(live, startTrigger: nil) }
        await settleResume()
        let effective: ParleyActivity = session == nil && activity == .recording ? .stopping : activity
        switch ParleyScriptDecisions.mark(activity: effective, marksSoFar: marks, lastMarkAt: lastMarkAt, now: now) {
        case .answer(let result):
            if result != .refused(.tooSoon) { lastMarkAt = now }
            return result
        case .mark(let n):
            lastMarkAt = now
            guard let session else { return .refused(.stopping) }
            let line = ScreenshotJournal.Entry.mark(.init(number: n, chunk: reading.chunk,
                                                          chunkOffsetSeconds: reading.chunkOffsetSeconds, trigger: trigger))
            switch await disk.appendJournal(line, session.journal) {
            case .success?:
                marks = n
                Logger.files.info("Moment \(n, privacy: .public) marked (\(trigger.rawValue, privacy: .public))")
                return .marked(n)
            case .failure?: return .refused(.captureFailed)
            case nil: return .refused(.folderNotAnswering)
            }
        }
    }
}
