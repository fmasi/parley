import AppKit
import SwiftUI
import TranscriberCore
import os

/// The calendar-suggested title, filled in late once the background lookup resolves (#197 — the
/// lookup must never hold up the panel's appearance). `SessionNameDialog` observes it directly.
/// `@MainActor`: always written from a main-actor `Task` (`SessionNameWindowController` is
/// `@MainActor`) and always read from SwiftUI's body/`onChange`, so pin that as a compile-time
/// guarantee rather than a call-site convention.
@Observable
@MainActor
final class SessionNameSuggestion {
    var eventTitle: String?
}

@MainActor
final class SessionNameWindowController {
    static let shared = SessionNameWindowController()
    private var panel: NSPanel?
    /// The latest show(); an earlier one still awaiting its device scan must not open a second panel.
    private var pendingRequest: UUID?
    /// The current `show()` until its panel is up: the device scan runs before any window exists, and a
    /// crash-protection hand-over must not exit in that gap (L round 5).
    private var preparingRequest: UUID?
    var isPreparing: Bool { preparingRequest != nil }
    /// The dialog is up (or about to be): a Record is being named, so "Transcribe a File…" waits (`isNamingRecording`).
    var isShowing: Bool { isPreparing || panel?.isVisible == true }

    func show(
        lastMicrophoneDeviceId: String?,
        calendarLookup: @escaping () async -> String? = { nil },
        onStart: @escaping @MainActor (String, String?) -> Void  // (sessionName, micDeviceId?)
    ) {
        panel?.close()
        panel = nil
        let request = UUID()
        pendingRequest = request
        preparingRequest = request
        let suggestion = SessionNameSuggestion()
        Task {
            // Scan devices off the main thread, bounded: a wedged audio device must not freeze the app
            // (#192). Past the deadline the dialog opens with the last known list.
            let scan = await AudioDeviceCatalog.shared.refreshed(timeout: 1)
            defer { endPreparing(request) }
            guard pendingRequest == request else { return }   // superseded by a later show()
            present(scan: scan, suggestion: suggestion, lastMicrophoneDeviceId: lastMicrophoneDeviceId, onStart: onStart)
        }
        // Independent of the panel above: the calendar lookup (a synchronous, potentially
        // multi-second EventKit query, #197) is never awaited before the panel appears. It fills
        // `suggestion.eventTitle` in whenever it resolves; the dialog picks that up live.
        Task {
            let title = await calendarLookup()
            guard pendingRequest == request else { return }   // superseded by a later show()
            suggestion.eventTitle = title
        }
    }

    /// Only the current request's end counts; a superseded one leaves the flag to its successor.
    private func endPreparing(_ request: UUID) {
        guard preparingRequest == request else { return }
        preparingRequest = nil
        NotificationCenter.default.post(name: .parleyActivityEnded, object: nil)
    }

    private func present(
        scan: (devices: [AudioInputDevice], isFresh: Bool),
        suggestion: SessionNameSuggestion,
        lastMicrophoneDeviceId: String?,
        onStart: @escaping @MainActor (String, String?) -> Void  // (sessionName, micDeviceId?)
    ) {
        let initialDeviceId = AudioDeviceEnumerator.resolveDeviceId(
            lastUsed: lastMicrophoneDeviceId, available: scan.devices, listIsFresh: scan.isFresh
        )

        let newPanel = NSPanel(
            contentRect: .zero,
            styleMask: [.titled, .closable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        // Bound to THIS panel: a late callback from a closed or replaced dialog must not close a newer one.
        let closePanel = { [weak self, weak newPanel] in
            Logger.state.debug("Panel closed: SessionName")
            newPanel?.close()
            if let self, self.panel === newPanel { self.panel = nil }
        }
        /// False once this panel was closed (Cancel, Esc, its close button) or replaced. The dialog waits
        /// up to a second for its level meter to let go of the mic before acting (#192); a Cancel in that
        /// wait must win.
        let isLive = { [weak self, weak newPanel] () -> Bool in
            guard let self, let newPanel else { return false }
            return self.panel === newPanel && newPanel.isVisible
        }

        let dialog = SessionNameDialog(
            suggestion: suggestion,
            initialDeviceId: initialDeviceId,
            // Sync and main-actor (its type says so), so isLive() is called directly here; the switcher's
            // onSwitch is async and needs MainActor.run for the same check.
            onStart: { name, deviceId in
                guard isLive() else { return }   // cancelled while the meter was releasing the mic
                closePanel()
                onStart(name, deviceId)
            },
            onCancel: closePanel
        )

        newPanel.title = "New Recording"
        newPanel.backgroundColor = .clear
        newPanel.isOpaque = false
        let hostingView = NSHostingView(rootView: dialog)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = .clear
        newPanel.contentView = hostingView
        newPanel.isFloatingPanel = true
        newPanel.hidesOnDeactivate = false
        newPanel.becomesKeyOnlyIfNeeded = false
        newPanel.center()
        newPanel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        self.panel = newPanel
        Logger.state.debug("Panel shown: SessionName")
    }
}
