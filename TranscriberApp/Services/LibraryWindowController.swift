import AppKit
import Observation
import SwiftUI
import TranscriberCore

/// The Meetings window (#152, spec §4.5): a normal, resizable window that activates the app like Settings. One window;
/// the menu's "Meetings…" brings it forward. Everything it decides is `LibraryModel`'s (Core); this only builds it and
/// forwards the window's events — open, back to the front, closed — and Parley's phase.
@MainActor
final class LibraryWindowController: NSObject, NSWindowDelegate {
    static let shared = LibraryWindowController()

    private var window: NSWindow?
    private var model: LibraryModel?
    private var appState: AppState?
    private var recording: RecordingCoordinator?
    /// The first becoming-key after `show` is the open itself, already read.
    private var skipNextBecomeKey = false

    /// Shows the window over the recordings folder `root`, asking the index to look at it again.
    func show(root: URL, appState: AppState, recording: RecordingCoordinator) {
        let service = LibraryIndexService.shared
        // Started at launch already, unless the window opened first (launch recovery still running): idempotent.
        service.start(config: ConfigManager.shared, appState: appState, recording: recording)
        self.appState = appState
        self.recording = recording

        if let window, let model {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            Task { await model.open(root: root) }
            return
        }

        let player = LibraryPlayer()
        let coordinator = service.coordinator
        let model = LibraryModel(sources: LibraryModel.Sources(
            library: service.reader, details: service.details, player: player,
            reconcile: { coordinator.request($0) },
            settled: { await coordinator.settled() },
            isIndexing: { coordinator.isRunning },
            passesEnded: { coordinator.passesEnded() },
            summaryConfig: { ConfigManager.shared.config },
            summarize: { transcript in await Self.summarize(transcript) },
            isSessionInFlight: { [weak recording] transcript in recording?.isSessionInFlight(transcript: transcript) ?? true }))
        player.onEnded = { [weak model] in model?.playbackEnded() }
        player.onFailed = { [weak model] in model?.playbackFailed() }
        self.model = model
        observeActivity(appState, recording, model: model)

        let view = LibraryView(
            model: model,
            onRename: { [weak model] transcript in
                // The rename dialog plays its own samples: never two things at once.
                model?.stopPlayback()
                RenameWindowController.shared.openPastRecording(transcript)
            },
            onReveal: { url in NSWorkspace.shared.activateFileViewerSelecting([url]) },
            onOpenFolder: { NSWorkspace.shared.open(root) },
            onOpenSettings: {
                NSApp.activate()
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            })
        let newWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 640),
                                 styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        newWindow.title = LibraryWindowText.windowTitle
        newWindow.contentView = NSHostingView(rootView: view)
        newWindow.contentMinSize = NSSize(width: 720, height: 420)
        newWindow.isReleasedWhenClosed = false
        newWindow.delegate = self
        newWindow.setFrameAutosaveName("ParleyMeetings")
        if !newWindow.setFrameUsingName("ParleyMeetings") { newWindow.center() }
        skipNextBecomeKey = true
        newWindow.makeKeyAndOrderFront(nil)
        NSApp.activate()
        window = newWindow
        Task { await model.open(root: root) }
    }

    /// Summarize / Regenerate (owner feedback, 0.13.0-beta.1): the automatic summary's path (`MenuView.autoSummarize`),
    /// from a click — `summarizeIfConfigured` through `SummaryRoute`, its disclosure stamp written before anything is
    /// sent — keeping the summary it replaces. Counted as post-recording work (a Quit waits for it) and the transcript
    /// held in use (a session rename waits). Off the main actor. The index is told the day changed, as after an
    /// auto-summary, even if the window closed meanwhile.
    nonisolated static func summarize(_ transcript: URL) async -> SummaryOutcome {
        let config = await MainActor.run {
            PostRecordingWork.begin()
            return ConfigManager.shared.config
        }
        TranscriptsInUse.shared.begin(transcript)
        let outcome = await Task.detached(priority: .userInitiated) {
            await MeetingSummarizer.summarizeIfConfigured(transcriptPath: transcript, config: config, keepingPreviousSummary: true)
        }.value
        TranscriptsInUse.shared.end(transcript)
        await MainActor.run {
            LibraryIndexService.built?.fileChanged(transcript)
            PostRecordingWork.end()
        }
        return outcome
    }

    /// A capture is about to start (`RecordingCoordinator.onCaptureWillStart`), before the phase says so: playback stops
    /// and the index pauses now, synchronously, before the helper is asked.
    func captureWillStart() {
        model?.captureWillStart()
        LibraryIndexService.built?.captureWillStart()
    }

    /// The model follows Parley's phase and its start in flight while the window exists: paused while recording,
    /// starting or transcribing. (`captureWillStart` already stopped playback before any of these lands.)
    private func observeActivity(_ appState: AppState, _ recording: RecordingCoordinator, model: LibraryModel) {
        let (phase, starting) = withObservationTracking { (appState.phase, recording.isStartInFlight) } onChange: { [weak self, weak model] in
            Task { @MainActor in
                guard let self, let model, self.model === model else { return }
                self.observeActivity(appState, recording, model: model)
            }
        }
        model.setActivity(phase, startInFlight: starting)
    }

    // MARK: - NSWindowDelegate

    nonisolated func windowDidBecomeKey(_ notification: Notification) {
        MainActor.assumeIsolated {
            guard let model, (notification.object as? NSWindow) === window else { return }
            if skipNextBecomeKey {
                skipNextBecomeKey = false
                return
            }
            // A rename dialog may have changed the meeting on screen: the list follows.
            Task { await model.windowBecameKey() }
        }
    }

    nonisolated func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated {
            guard (notification.object as? NSWindow) === window else { return }
            model?.close()
            model = nil
            window = nil
        }
    }
}
