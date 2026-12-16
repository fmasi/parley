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
    /// The first becoming-key after `show` is the open itself, already read.
    private var skipNextBecomeKey = false

    /// Shows the window over the recordings folder `root`, asking the index to look at it again.
    func show(root: URL, appState: AppState) {
        let service = LibraryIndexService.shared
        service.follow(appState)
        service.coordinator.setRoot(root)
        self.appState = appState

        if let window, let model {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            Task { await model.open(root: root) }
            return
        }

        let player = LibraryPlayer()
        let coordinator = service.coordinator
        let model = LibraryModel(sources: LibraryModel.Sources(
            library: service.reader, details: MeetingDetailReader(), player: player,
            reconcile: { coordinator.request($0) },
            settled: { await coordinator.settled() }))
        player.onEnded = { [weak model] in model?.playbackEnded() }
        self.model = model
        observeActivity(appState, model: model)

        let view = LibraryView(
            model: model,
            root: root,
            onRename: { transcript in RenameWindowController.shared.openPastRecording(transcript) },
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

    /// The model follows Parley's phase while the window exists: paused while recording or transcribing, and playback
    /// stops the moment a recording starts.
    private func observeActivity(_ appState: AppState, model: LibraryModel) {
        let phase = withObservationTracking { appState.phase } onChange: { [weak self, weak model] in
            Task { @MainActor in
                guard let self, let model, self.model === model else { return }
                self.observeActivity(appState, model: model)
            }
        }
        model.setActivity(phase)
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
