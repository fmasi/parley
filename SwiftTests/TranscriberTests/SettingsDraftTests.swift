import Testing
import Foundation
@testable import TranscriberCore

/// A Settings Save never rolls back what was changed outside the form since Settings was first opened.
struct SettingsDraftTests {
    private func config(_ change: (inout Config) -> Void = { _ in }) -> Config {
        var config = Config.default
        change(&config)
        return config
    }

    @Test func voiceMemoryTurnedOnFromTheRenameDialogSurvivesASaveOfAnotherSetting() {
        let opened = config()
        let draft = config { $0.silenceTimeoutMinutes = 9 }
        let saved = SettingsDraft.rebased(draft, opened: opened, live: config { $0.speakerMemory = .on })
        #expect(saved.speakerMemory == .on)
        #expect(saved.silenceTimeoutMinutes == 9)
    }

    @Test func voiceMemoryTurnedOffInTheFormIsSaved() {
        let on = config { $0.speakerMemory = .on }
        #expect(SettingsDraft.rebased(config(), opened: on, live: on).speakerMemory == .off)
    }

    @Test func voiceMemoryTurnedOnInTheFormIsSaved() {
        let draft = config { $0.speakerMemory = .on }
        #expect(SettingsDraft.rebased(draft, opened: config(), live: config()).speakerMemory == .on)
    }

    @Test func turningItOffAfterTheFormCaughtUpIsSaved() {
        // On from the dialog, the open form follows, then the user turns it off in the form.
        let live = config { $0.speakerMemory = .on }
        var draft = SettingsDraft.rebased(config(), opened: config(), live: live)
        #expect(draft.speakerMemory == .on)
        draft.speakerMemory = .off
        #expect(SettingsDraft.rebased(draft, opened: live, live: live).speakerMemory == .off)
    }

    @Test func aRecordingsFolderChosenFromTheWarningIsNotRolledBack() {
        let opened = config { $0.recordingDirectory = "/synced" }
        let saved = SettingsDraft.rebased(opened, opened: opened, live: config { $0.recordingDirectory = "/local" })
        #expect(saved.recordingDirectory == "/local")
    }

    @Test func aRecordingsFolderChosenInTheFormWins() {
        let opened = config { $0.recordingDirectory = "/old" }
        let draft = config { $0.recordingDirectory = "/form" }
        let saved = SettingsDraft.rebased(draft, opened: opened, live: config { $0.recordingDirectory = "/menu" })
        #expect(saved.recordingDirectory == "/form")
    }

    @Test func anEngineChosenInSetupIsNotRolledBack() {
        let opened = config { $0.engine = .fluidAudio }
        let live = config { $0.engine = .speechAnalyzer }
        #expect(SettingsDraft.rebased(opened, opened: opened, live: live).engine == .speechAnalyzer)
        #expect(SettingsDraft.rebased(live, opened: opened, live: opened).engine == .speechAnalyzer, "chosen in the form: it wins")
    }

    @Test func aSyncedFolderKeptFromTheWarningStaysKept() {
        let live = config { $0.acceptedSyncedRecordingsFolder = "/synced" }
        #expect(SettingsDraft.rebased(config(), opened: config(), live: live).acceptedSyncedRecordingsFolder == "/synced")
    }

    @Test func whatTheFormNeverEditsIsAlwaysTheLiveValue() {
        let live = config { $0.recentMicrophoneDeviceIds = ["new"]; $0.meetingSensingIgnoredApps = ["zoom"]; $0.screenshotPermissionOffered = true }
        let draft = config { $0.recentMicrophoneDeviceIds = ["old"]; $0.meetingSensingIgnoredApps = ["teams"] }
        let saved = SettingsDraft.rebased(draft, opened: config(), live: live)
        #expect(saved.recentMicrophoneDeviceIds == ["new"])
        #expect(saved.meetingSensingIgnoredApps == ["zoom"])
        #expect(saved.screenshotPermissionOffered, "the after-call offer was made since: never offered again")
    }

    @Test func aSettingOnlyTheFormChangesIsTheDrafts() {
        let draft = config { $0.outputFormat = "srt" }
        #expect(SettingsDraft.rebased(draft, opened: config(), live: config()).outputFormat == "srt")
    }
}
