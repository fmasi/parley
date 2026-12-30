import Foundation

/// What a Settings Save writes, pure. Settings edits a copy of the config that outlives its window (the Settings scene
/// keeps its state across a close and reopen), so the copy can be days older than the config it is saved over.
public enum SettingsDraft {
    /// `draft` brought up to date with `live`, the config as it is now. `opened` is the config the draft was last brought
    /// up to date with. A setting that can also be changed outside the form follows `live` unless the user changed it in
    /// the form; every other setting is the draft's.
    public static func rebased(_ draft: Config, opened: Config, live: Config) -> Config {
        var result = draft
        // Changed in the form or outside it: the form wins only where the user touched it.
        func follow<Value: Equatable>(_ key: WritableKeyPath<Config, Value>) {
            if draft[keyPath: key] == opened[keyPath: key] { result[keyPath: key] = live[keyPath: key] }
        }
        follow(\.speakerMemory)                    // the rename dialog's "Remember these voices?" (#68)
        follow(\.engine)                           // the setup window's engine choice
        follow(\.recordingDirectory)               // the synced-folder warning's Choose Another Folder…
        follow(\.acceptedSyncedRecordingsFolder)   // and its Keep This Folder
        // Never edited in the form's copy: always as they are now.
        result.recentMicrophoneDeviceIds = live.recentMicrophoneDeviceIds    // recordings remember these (#315)
        result.meetingSensingIgnoredApps = live.meetingSensingIgnoredApps    // the island's "Never ask for…", Settings' Remove
        result.screenshotPermissionOffered = live.screenshotPermissionOffered  // the after-call offer writes it (#209)
        return result
    }
}
