import AppKit
import TranscriberCore
import os

/// The menu's and launch's side of the synced-recordings-folder warning (`RecordingsFolderSync`): looks at the folder off
/// the main actor, says so in the menu, and carries out the owner's answer. Never moves a recording: choosing another
/// folder changes where NEW recordings go; the old ones stay where they are, and the owner decides what to do with them.
@MainActor
enum RecordingsFolderSyncCheck {
    /// The app's state, set once at launch, for the callers (Setup) that changed the folder without having it at hand.
    private static var attached: AppState?

    static func attach(_ appState: AppState) { attached = appState }

    /// After a config change made elsewhere (Setup's Continue).
    static func refreshAfterConfigChange() {
        guard let appState = attached else { return }
        Task { await refresh(appState: appState, configManager: .shared) }
    }

    /// Looks at the configured folder and sets or clears the menu's warning. `announce`: also one notification (the launch's
    /// check), since a menu banner alone is seen only when the menu is opened.
    static func refresh(appState: AppState, configManager: ConfigManager, announce: Bool = false) async {
        let asked = configManager.config.recordingDirectory
        let finding = await RecordingsFolderSync.check(folderAt: asked)
        // The config as it is NOW: the look can take seconds, and a Keep clicked meanwhile must not be undone by a stale copy.
        let config = configManager.config
        guard config.recordingDirectory == asked else { return }   // changed meanwhile: its own check follows
        guard RecordingsFolderSync.shouldWarn(finding, folder: config.recordingDirectory, acceptedFolder: config.acceptedSyncedRecordingsFolder),
              let finding else {
            appState.recordingsFolderSyncWarning = nil
            return
        }
        let warning = RecordingsFolderSync.warning(for: finding)
        appState.recordingsFolderSyncWarning = warning
        Logger.files.notice("The recordings folder is synced by \(finding.provider == .iCloudDrive ? "iCloud" : "another cloud service", privacy: .public) — warning shown")
        if announce {
            MenuView.postNotification(title: warning.title, body: "Open Parley’s menu to choose another folder.",
                                      interruptionLevel: .active, identifier: "recordings-folder-synced")
        }
    }

    /// The owner picks another folder: new recordings go there from now on.
    static func chooseAnother(appState: AppState, configManager: ConfigManager) {
        guard let path = chooseFolderPath(message: "Choose where to save recordings — a folder that no cloud service syncs") else { return }
        configManager.update { $0.recordingDirectory = path }
        Task { await refresh(appState: appState, configManager: configManager) }
    }

    /// The owner keeps this folder on purpose: not asked about again for this very folder.
    static func keep(appState: AppState, configManager: ConfigManager) {
        let folder = configManager.config.recordingDirectory
        configManager.update { $0.acceptedSyncedRecordingsFolder = folder }
        appState.recordingsFolderSyncWarning = nil
    }
}
