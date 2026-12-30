import AppKit
import Foundation
import TranscriberCore
import os

/// Parley's Apple Events (#209, spec §3.7; `packaging/Parley.sdef`). Each command goes through the same entry points as
/// the menu and the shortcut, on the main actor; one that waits suspends and answers within 10 s what it knows. Results
/// are `ParleyScriptResult`'s fixed words: status only, never meeting content. One log line per command: the command,
/// the result word and the sender's bundle id.
@MainActor
final class ParleyScripting {
    static var shared: ParleyScripting?

    private let coordinator: RecordingCoordinator
    private let appState: AppState
    private let launcher: RecordingLauncher
    private let screenshots: ScreenshotController
    private let permissions: PermissionManager
    /// The launch gate's answer (`LaunchGate.permissionsReady`: permissions AND the model).
    private let launchReady: () -> Bool
    /// The last start or stop, whatever asked for it: `too_soon` within 3 s of it.
    private var lastStartOrStopAt: Date?
    private var wasRecording = false

    init(coordinator: RecordingCoordinator, appState: AppState, launcher: RecordingLauncher,
         screenshots: ScreenshotController, permissions: PermissionManager, launchReady: @escaping () -> Bool) {
        self.coordinator = coordinator
        self.appState = appState
        self.launcher = launcher
        self.screenshots = screenshots
        self.permissions = permissions
        self.launchReady = launchReady
        observePhase()
        // The sdef names each command's class; one Cocoa scripting cannot find answers -10000 to every sender. Said once.
        for command in ParleyScriptCommands.commands
        where !(NSClassFromString(command.className).map { $0 is NSScriptCommand.Type } ?? false) {
            Logger.state.fault("Apple Event \(command.name, privacy: .public): class \(command.className, privacy: .public) not found")
        }
    }

    private func observePhase() {
        withObservationTracking { _ = appState.isRecording } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.appState.isRecording != self.wasRecording { self.lastStartOrStopAt = Date() }
                self.wasRecording = self.appState.isRecording
                self.observePhase()
            }
        }
    }

    func takeScreenshot() async -> ParleyScriptResult {
        ParleyScriptDecisions.screenshot(await screenshots.press(trigger: .appleEvent).value)
    }

    func markMoment() async -> ParleyScriptResult {
        await screenshots.mark(trigger: .appleEvent).value
    }

    func start(naming: ParleyScriptDecisions.Naming) async -> ParleyScriptResult {
        let action = ParleyScriptDecisions.start(
            activity: coordinator.activity, naming: naming, mandatoryPermissionsMissing: !permissions.missingRequired.isEmpty,
            launchReady: launchReady(), recoveringAtLaunch: coordinator.isRecoveryInProgress,
            lastStartOrStopAt: lastStartOrStopAt, now: Date())
        switch action {
        case .answer(let result):
            return result
        case .openNaming:
            Task { await launcher.promptAndStart(trigger: .appleEvent) }
            return .naming
        case .quickStart:
            lastStartOrStopAt = Date()
            coordinator.announceStart()
            let started = await launcher.quickStartFromScript(detected: appState.detectedMeeting?.app)
            if started { return .started }
            // The pre-flight refused it, as it would the menu's Record: the reason is in the menu and the notice.
            return .refused(appState.isRecording ? .notIdle : .captureFailed)
        }
    }

    func stop() -> ParleyScriptResult {
        switch ParleyScriptDecisions.stop(activity: coordinator.activity, lastStartOrStopAt: lastStartOrStopAt, now: Date()) {
        case .answer(let result):
            return result
        case .stop:
            lastStartOrStopAt = Date()
            let coordinator = coordinator
            Task { await coordinator.stopRecording() }
            return .stopped
        }
    }

    func status() -> ParleyScriptResult {
        var since: Date?
        if case .recording(let start) = appState.phase { since = start }
        let counts = screenshots.counts
        return ParleyScriptDecisions.status(activity: coordinator.activity, recordingSince: since, now: Date(),
                                            shots: counts.shots, marks: counts.marks)
    }

    /// A command still running at its bound answers the status of that moment (`ParleyScriptDecisions.atDeadline`).
    func deadlineAnswer() -> ParleyScriptResult {
        var since: Date?
        if case .recording(let start) = appState.phase { since = start }
        let counts = screenshots.counts
        return ParleyScriptDecisions.atDeadline(activity: coordinator.activity, recordingSince: since, now: Date(),
                                                shots: counts.shots, marks: counts.marks)
    }

    // MARK: - Sender

    /// The sender's bundle id, for the log (an app, `.public`).
    nonisolated static func senderBundleID(of event: NSAppleEventDescriptor?) -> String {
        let pid = event?.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value
        return ParleyScriptSender.bundleID(
            pid: pid,
            bundleOf: { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier },
            responsible: responsiblePID,
            parent: parentPID)
    }

    /// `responsibility_get_pid_responsible_for_pid` (libquarantine, private): the app a helper process runs for.
    private nonisolated static let responsibleFunction: (@convention(c) (pid_t) -> pid_t)? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (pid_t) -> pid_t).self)
    }()

    private nonisolated static func responsiblePID(_ pid: Int32) -> Int32? {
        guard let function = responsibleFunction else { return nil }
        let owner = function(pid)
        return owner > 0 ? owner : nil
    }

    private nonisolated static func parentPID(_ pid: Int32) -> Int32? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let parent = info.kp_eproc.e_ppid
        return parent > 0 ? parent : nil
    }
}

/// The base: suspends the command, runs `work` on the main actor, answers its text, bounded at 10 s.
class ParleyScriptCommand: NSScriptCommand {
    var commandName: String { "command" }

    @MainActor func run() async -> ParleyScriptResult { .refused(.notIdle) }

    override func performDefaultImplementation() -> Any? {
        let sender = ParleyScripting.senderBundleID(of: appleEvent)
        let name = commandName
        suspendExecution()
        let answered = ResumeGuard()
        let deadline = DispatchWorkItem { [weak self] in
            guard answered.claim() else { return }
            // Answers what it knows by now, the status word: the command still runs to its end (a start is not cancelled).
            let answer = MainActor.assumeIsolated { ParleyScripting.shared?.deadlineAnswer() ?? .status(.idle) }
            Logger.state.info("Apple Event \(name, privacy: .public): bound reached, answered \(answer.text, privacy: .public) (sender \(sender, privacy: .public))")
            self?.resumeExecution(withResult: answer.text)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + ParleyScriptDecisions.commandTimeoutSeconds, execute: deadline)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.run()
            guard answered.claim() else { return }
            deadline.cancel()
            Logger.state.info("""
                Apple Event \(name, privacy: .public): \(result.text, privacy: .public) (sender \(sender, privacy: .public))
                """)
            self.resumeExecution(withResult: result.text)
        }
        return nil
    }
}

/// Exactly one answer, whichever of the result and the deadline comes first.
private final class ResumeGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.withLock { defer { done = true }; return !done } }
}

@objc(ParleyTakeScreenshotCommand)
final class ParleyTakeScreenshotCommand: ParleyScriptCommand {
    override var commandName: String { "take screenshot" }
    @MainActor override func run() async -> ParleyScriptResult {
        await ParleyScripting.shared?.takeScreenshot() ?? .refused(.featureOff)
    }
}

@objc(ParleyMarkMomentCommand)
final class ParleyMarkMomentCommand: ParleyScriptCommand {
    override var commandName: String { "mark moment" }
    @MainActor override func run() async -> ParleyScriptResult {
        await ParleyScripting.shared?.markMoment() ?? .refused(.notRecording)
    }
}

@objc(ParleyStartRecordingCommand)
final class ParleyStartRecordingCommand: ParleyScriptCommand {
    override var commandName: String { "start recording" }
    @MainActor override func run() async -> ParleyScriptResult {
        let code = (evaluatedArguments?["naming"] as? NSNumber)?.uint32Value
        return await ParleyScripting.shared?.start(naming: ParleyScriptSender.naming(code: code)) ?? .refused(.notIdle)
    }
}

@objc(ParleyStopRecordingCommand)
final class ParleyStopRecordingCommand: ParleyScriptCommand {
    override var commandName: String { "stop recording" }
    @MainActor override func run() async -> ParleyScriptResult {
        ParleyScripting.shared?.stop() ?? .notRecording
    }
}

@objc(ParleyGetStatusCommand)
final class ParleyGetStatusCommand: ParleyScriptCommand {
    override var commandName: String { "get status" }
    @MainActor override func run() async -> ParleyScriptResult {
        ParleyScripting.shared?.status() ?? .status(.idle)
    }
}
