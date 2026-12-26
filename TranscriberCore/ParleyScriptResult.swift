import Foundation

/// Parley's Apple Events (§3.7): the results the scripting commands answer and the decisions behind them, pure.
///
/// The surface carries commands and status only, never meeting content: a result is one line of fixed words then
/// integers. No name, no title, no path, no transcript text, no time of day. A refusal is a normal result, not an error,
/// so a sender (the Logi plugin) can answer it with a pulse.
public enum ParleyScriptReason: String, Sendable, CaseIterable {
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
    /// A mandatory recording permission is missing: a start is refused as the menu's would be.
    case permissionMissing = "permission_missing"
    /// The naming panel is already up.
    case namingOpen = "naming_open"
    case notIdle = "not_idle"

    /// A screenshot refusal's word: the same closed set.
    public init(_ reason: ScreenshotRefusalReason) {
        self = ParleyScriptReason(rawValue: reason.rawValue)!
    }
}

/// One command's answer. `text` is the wire form; a golden file pins the grammar.
public enum ParleyScriptResult: Equatable, Sendable {
    case taken(Int)
    case marked(Int)
    case started
    case naming
    case alreadyRecording
    case stopped
    case notRecording
    case refused(ParleyScriptReason)
    case status(Status)

    public enum Status: Equatable, Sendable {
        case idle
        case starting
        /// Elapsed whole seconds, shots taken, moments marked.
        case recording(seconds: Int, shots: Int, marks: Int)
        case stopping
        case transcribing
        case importing
    }

    public var text: String {
        switch self {
        case .taken(let n): return "taken \(max(0, n))"
        case .marked(let n): return "marked \(max(0, n))"
        case .started: return "started"
        case .naming: return "naming"
        case .alreadyRecording: return "already_recording"
        case .stopped: return "stopped"
        case .notRecording: return "not_recording"
        case .refused(let reason): return "refused \(reason.rawValue)"
        case .status(let status):
            switch status {
            case .idle: return "idle"
            case .starting: return "starting"
            case .recording(let s, let shots, let marks): return "recording \(max(0, s)) \(max(0, shots)) \(max(0, marks))"
            case .stopping: return "stopping"
            case .transcribing: return "transcribing"
            case .importing: return "importing"
            }
        }
    }

    /// Whether `text` is a line of the grammar: what a test holds every result to, and what the plugin may rely on.
    public static func isWellFormed(_ text: String) -> Bool {
        let parts = text.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard let head = parts.first else { return false }
        func integers(_ rest: ArraySlice<String>) -> Bool {
            rest.allSatisfy { !$0.isEmpty && $0.count <= 12 && $0.allSatisfy { $0.isASCII && $0.isNumber } }
        }
        switch head {
        case "taken", "marked": return parts.count == 2 && integers(parts.dropFirst())
        case "recording": return parts.count == 4 && integers(parts.dropFirst())
        case "refused": return parts.count == 2 && ParleyScriptReason(rawValue: parts[1]) != nil
        case "started", "naming", "already_recording", "stopped", "not_recording", "idle", "starting", "stopping",
             "transcribing", "importing":
            return parts.count == 1
        default: return false
        }
    }
}

/// The command decisions (§3.7), over what Parley is doing. The app carries them out through the same entry points as
/// the menu and the shortcut; a start or a stop happens only on a command, as it would on a click.
public enum ParleyScriptDecisions {
    /// Start and stop refuse `too_soon` within this of the last start or stop, whatever triggered it.
    public static let startStopDebounceSeconds: TimeInterval = 3
    /// Every other command's debounce, per kind (the shortcut's).
    public static let commandDebounceSeconds: TimeInterval = 1
    /// A command that waits (a start, a screenshot) answers what it knows by then.
    public static let commandTimeoutSeconds: TimeInterval = 10

    public enum Naming: Equatable, Sendable { case quick, ask }

    public enum StartAction: Equatable, Sendable {
        /// `RecordingLauncher`'s one-click quick start.
        case quickStart
        /// Open the naming panel and answer `naming` at once.
        case openNaming
        case answer(ParleyScriptResult)
    }

    /// `launchReady`: the launch gate passed (permissions AND the engine's model, `LaunchGate.permissionsReady`);
    /// `recoveringAtLaunch`: a recovery pass holds the gate (the launch's `recoverAtLaunch`, or a retry). A start before
    /// either is refused — the menu shows no Record button then either.
    public static func start(activity: ParleyActivity, naming: Naming, mandatoryPermissionsMissing: Bool,
                             launchReady: Bool, recoveringAtLaunch: Bool,
                             lastStartOrStopAt: Date?, now: Date) -> StartAction {
        if !launchReady { return .answer(.refused(.permissionMissing)) }
        if recoveringAtLaunch { return .answer(.refused(.notIdle)) }
        switch activity {
        case .recording: return .answer(.alreadyRecording)
        case .starting: return .answer(.refused(.starting))
        case .stopping: return .answer(.refused(.stopping))
        case .transcribing: return .answer(.refused(.transcribing))
        case .naming: return .answer(.refused(.namingOpen))
        case .idle, .importing: break   // an import gives way to a meeting, as a Record press does
        }
        if tooSoon(lastStartOrStopAt, now, startStopDebounceSeconds) { return .answer(.refused(.tooSoon)) }
        if mandatoryPermissionsMissing { return .answer(.refused(.permissionMissing)) }
        return naming == .ask ? .openNaming : .quickStart
    }

    public enum StopAction: Equatable, Sendable {
        case stop
        case answer(ParleyScriptResult)
    }

    public static func stop(activity: ParleyActivity, lastStartOrStopAt: Date?, now: Date) -> StopAction {
        switch activity {
        case .recording: break
        case .starting: return .answer(.refused(.starting))
        case .stopping: return .answer(.refused(.stopping))
        case .idle, .naming, .transcribing, .importing: return .answer(.notRecording)
        }
        if tooSoon(lastStartOrStopAt, now, startStopDebounceSeconds) { return .answer(.refused(.tooSoon)) }
        return .stop
    }

    public enum MarkAction: Equatable, Sendable {
        /// Write mark number `n`.
        case mark(Int)
        case answer(ParleyScriptResult)
    }

    public static func mark(activity: ParleyActivity, marksSoFar: Int, lastMarkAt: Date?, now: Date) -> MarkAction {
        switch activity {
        case .recording: break
        case .starting: return .answer(.refused(.starting))
        case .stopping: return .answer(.refused(.stopping))
        case .transcribing: return .answer(.refused(.transcribing))
        case .idle, .naming, .importing: return .answer(.refused(.notRecording))
        }
        if tooSoon(lastMarkAt, now, commandDebounceSeconds) { return .answer(.refused(.tooSoon)) }
        return .mark(marksSoFar + 1)
    }

    public static func status(activity: ParleyActivity, recordingSince: Date?, now: Date, shots: Int, marks: Int)
        -> ParleyScriptResult {
        switch activity {
        case .idle, .naming: return .status(.idle)
        case .starting: return .status(.starting)
        case .recording:
            let seconds = recordingSince.map { Int(max(0, now.timeIntervalSince($0))) } ?? 0
            return .status(.recording(seconds: seconds, shots: shots, marks: marks))
        case .stopping: return .status(.stopping)
        case .transcribing: return .status(.transcribing)
        case .importing: return .status(.importing)
        }
    }

    /// What a command answers when it is still running at its 10 s bound: the `get status` word of that moment, the
    /// truth about Parley, never a refusal (the command still runs to its end: a start is not cancelled, so "refused" could
    /// be followed by a recording). No new word: the grammar is the contract.
    public static func atDeadline(activity: ParleyActivity, recordingSince: Date?, now: Date, shots: Int, marks: Int)
        -> ParleyScriptResult {
        status(activity: activity, recordingSince: recordingSince, now: now, shots: shots, marks: marks)
    }

    /// The result of a screenshot press: `taken N` or the refusal.
    public static func screenshot(_ outcome: ScreenshotPressOutcome) -> ParleyScriptResult {
        switch outcome {
        case .taken(let n): return .taken(n)
        case .refused(let reason): return .refused(ParleyScriptReason(reason))
        }
    }

    private static func tooSoon(_ last: Date?, _ now: Date, _ window: TimeInterval) -> Bool {
        guard let last else { return false }
        let since = now.timeIntervalSince(last)
        return since >= 0 && since < window
    }
}

/// How a press ended, whatever triggered it.
public enum ScreenshotPressOutcome: Equatable, Sendable {
    case taken(Int)
    case refused(ScreenshotRefusalReason)
}

/// How a recording began (`metadata.start_trigger`): the record tells how it started.
public enum RecordingStartTrigger: String, Sendable, CaseIterable {
    case menu
    case island
    case appleEvent = "apple_event"
}

/// The scripting dictionary's command codes (`packaging/Parley.sdef`): a golden the app's suite test checks.
public enum ParleyScriptCommands {
    public static let suiteCode = "PRLY"
    /// Each command's name, its code (suite + event) and the `@objc` class the sdef's `<cocoa class>` names.
    public static let commands: [(name: String, code: String, className: String)] = [
        ("take screenshot", "PRLYshot", "ParleyTakeScreenshotCommand"),
        ("mark moment", "PRLYmark", "ParleyMarkMomentCommand"),
        ("start recording", "PRLYstrt", "ParleyStartRecordingCommand"),
        ("stop recording", "PRLYstop", "ParleyStopRecordingCommand"),
        ("get status", "PRLYstat", "ParleyGetStatusCommand"),
    ]
    /// The `naming` parameter: its code, its enumeration's code and the two enumerators'.
    public static let namingParameterCode = "PRnm"
    public static let namingEnumerators: [(name: String, code: String)] = [("quick", "PRnq"), ("ask", "PRna")]
}

/// Who sent an Apple Event, for its one log line (§3.7): an app's bundle id, never a person. `keySenderPIDAttr` names
/// the sending process; a command-line sender (`osascript`) has no bundle id, so the process responsible for it (the
/// app that launched it: Terminal, the Logi plugin's host) is asked, then its ancestors, else `unknown`. A sender with
/// no bundle id never fails the command.
public enum ParleyScriptSender {
    public static let unknown = "unknown"
    /// How far up the parent chain to look: a shell under a terminal under launchd is three.
    static let maxAncestors = 8

    public static func bundleID(pid: Int32?, bundleOf: (Int32) -> String?, responsible: (Int32) -> Int32?,
                                parent: (Int32) -> Int32?) -> String {
        guard let pid, pid > 0 else { return unknown }
        if let id = bundleOf(pid) { return id }
        if let owner = responsible(pid), owner > 0, owner != pid, let id = bundleOf(owner) { return id }
        var current = pid
        for _ in 0..<maxAncestors {
            guard let next = parent(current), next > 1, next != current else { break }
            if let id = bundleOf(next) { return id }
            current = next
        }
        return unknown
    }

    /// The `naming` parameter's codes (`PRnq` quick, `PRna` ask) as Cocoa scripting hands them over: the enumerator's
    /// four-character code as a number. Anything else is the default, quick.
    public static func naming(code: UInt32?) -> ParleyScriptDecisions.Naming {
        code == fourCharCode("PRna") ? .ask : .quick
    }

    public static func fourCharCode(_ text: String) -> UInt32 {
        text.utf8.prefix(4).reduce(0) { ($0 << 8) | UInt32($1) }
    }
}
