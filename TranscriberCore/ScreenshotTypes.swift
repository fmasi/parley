import CoreGraphics
import Foundation

/// Meeting screenshots (#209, docs/specs/meeting-screenshots.md): the values every part of the feature shares.
///
/// A screenshot is one image of one window (or, failing that, one display), taken by a deliberate press while Parley
/// records, placed on the transcript's timeline like a line (§4), kept beside the audio (§5) and listed in
/// `metadata.screenshots` (§6.4). No window title is ever held by any of these types: titles carry meeting and
/// document names.

/// What asked for the shot. Its raw value is the record's `trigger`.
public enum ScreenshotTrigger: String, Sendable, CaseIterable, Codable {
    /// The global shortcut (⌃⌥⌘S by default), or a mouse button mapped to it in the mouse's own software.
    case hotkey
    /// The menu's "Take Screenshot" row.
    case menu
    /// The `take screenshot` Apple Event (§3.7), e.g. the Logi plugin.
    case appleEvent = "apple_event"
}

/// Which rule of §2.3 chose the target. Its raw value is the record's `rule`.
public enum ScreenshotTargetRule: String, Sendable, CaseIterable, Codable {
    /// The topmost normal window under the pointer.
    case pointer
    /// The largest window of the meeting app (the one holding the mic, else any meeting app).
    case meetingApp = "meeting_app"
    /// The whole display under the pointer, Parley's windows excluded.
    case display
}

/// What to capture, as decided by `ScreenshotTargetPicker`.
public struct ScreenshotTarget: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// A window by its `CGWindowID`.
        case window(UInt32)
        /// A display by its `CGDirectDisplayID`.
        case display(UInt32)
    }

    public let kind: Kind
    public let rule: ScreenshotTargetRule
    /// The owner's bundle id (an app, not a person: `.public` in logs); nil for a display.
    public let appBundleID: String?

    public init(kind: Kind, rule: ScreenshotTargetRule, appBundleID: String?) {
        self.kind = kind
        self.rule = rule
        self.appBundleID = appBundleID
    }
}

/// Why a press saved nothing: a closed set, shared by the record (`metadata.screenshots.refused[].reason`), the menu's
/// line and the Apple Events results (§3.7). Never free text.
public enum ScreenshotRefusalReason: String, Sendable, CaseIterable, Codable {
    case notRecording = "not_recording"
    case starting
    case stopping
    case transcribing
    case screenRecordingNotGranted = "screen_recording_not_granted"
    case diskLow = "disk_low"
    case atCap = "at_cap"
    case tooSoon = "too_soon"
    case featureOff = "feature_off"
    case folderNotAnswering = "folder_not_answering"
    case captureFailed = "capture_failed"

    /// Whether the refusal goes into the recording's journal. Only refusals during a recording can (there is no session
    /// otherwise), and `too_soon` never does: it is a repeat of a press already answered, and a stuck key or a looping
    /// sender must not fill the journal.
    public var isRecorded: Bool {
        switch self {
        case .screenRecordingNotGranted, .diskLow, .atCap, .folderNotAnswering, .captureFailed: return true
        case .notRecording, .starting, .stopping, .transcribing, .tooSoon, .featureOff: return false
        }
    }

    /// The menu's words after "1 not taken: ".
    public var menuPhrase: String {
        switch self {
        case .screenRecordingNotGranted: return "Screen Recording is off"
        case .diskLow: return "disk almost full"
        case .atCap: return "the limit for one recording was reached"
        case .folderNotAnswering: return "the recordings folder did not answer"
        case .captureFailed: return "the window could not be captured"
        case .notRecording: return "not recording"
        case .starting: return "the recording was starting"
        case .stopping: return "the recording was stopping"
        case .transcribing: return "Parley was transcribing"
        case .tooSoon: return "pressed again too soon"
        case .featureOff: return "screenshots are off"
        }
    }

    /// The Meetings window's and the completion notice's words ("Screenshot not taken: Screen Recording was off").
    public var recordPhrase: String {
        switch self {
        case .screenRecordingNotGranted: return "Screen Recording was off"
        case .diskLow: return "the disk was almost full"
        case .atCap: return "the limit for one recording was reached"
        case .folderNotAnswering: return "the recordings folder did not answer"
        case .captureFailed: return "the window could not be captured"
        default: return menuPhrase
        }
    }
}

/// Where a shot sits on the recording's clock, taken at the press (§4): the chunk being recorded and the seconds since
/// that chunk began, both from `ChunkRotator` and its `MonotonicWallClock`.
public struct ScreenshotClockReading: Equatable, Sendable {
    public let chunk: Int
    public let chunkOffsetSeconds: Double
    /// The rotator's clock at the press: for display only, never for placement.
    public let capturedAt: Date

    public init(chunk: Int, chunkOffsetSeconds: Double, capturedAt: Date) {
        self.chunk = chunk
        self.chunkOffsetSeconds = chunkOffsetSeconds
        self.capturedAt = capturedAt
    }

    /// The reading for a press at `now` during chunk `index`, which began at `chunkStart` (both on the rotator's clock).
    /// A clock read slightly before the chunk's start (a rotation racing the press) is 0, never negative.
    public static func at(_ now: Date, chunk index: Int, chunkStart: Date) -> ScreenshotClockReading {
        ScreenshotClockReading(chunk: index, chunkOffsetSeconds: max(0, now.timeIntervalSince(chunkStart)), capturedAt: now)
    }
}

/// One image as written: what the journal line and the record hold about it.
public struct ScreenshotImageFacts: Equatable, Sendable {
    public let file: String
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let bytes: Int
    public let sha256: String
    public let format: String

    public init(file: String, pixelWidth: Int, pixelHeight: Int, bytes: Int, sha256: String, format: String = "heic") {
        self.file = file
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.bytes = bytes
        self.sha256 = sha256
        self.format = format
    }
}

/// File names of a session's screenshots (§5.1): `<id>.shot-<NNN>.heic` and the journal `<id>.shots.jsonl`. Every one is
/// `<id>.<anything>`, so `SessionRenamer.belongs` already takes them.
public enum ScreenshotFiles {
    public static let imageExtension = "heic"
    public static let journalSuffix = ".shots.jsonl"

    /// `<id>.shot-001.heic`: three digits, more past 999.
    public static func imageName(sessionID: String, number: Int) -> String {
        "\(sessionID).shot-\(String(format: "%03d", max(0, number))).\(imageExtension)"
    }

    public static func journalName(sessionID: String) -> String { sessionID + journalSuffix }

    /// The shot number when `name` is exactly one of session `sessionID`'s images (`<id>.shot-<digits>.heic`), else nil.
    /// Strict: no path separator, no `..`, ASCII digits only, the session's own id. What the MCP read accepts (§7.1).
    public static func imageNumber(_ name: String, sessionID: String) -> Int? {
        guard !sessionID.isEmpty, !name.contains("/"), !name.contains("\\"), !name.contains("\0") else { return nil }
        let prefix = "\(sessionID).shot-", suffix = ".\(imageExtension)"
        guard name.hasPrefix(prefix), name.hasSuffix(suffix), name.count > prefix.count + suffix.count else { return nil }
        let digits = name.dropFirst(prefix.count).dropLast(suffix.count)
        guard digits.count >= 3, digits.count <= 9, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(digits)
    }
}
