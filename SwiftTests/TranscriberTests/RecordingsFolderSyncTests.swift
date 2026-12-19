import Foundation
import Testing
@testable import TranscriberCore

/// A recordings folder that a cloud service syncs uploads recordings and transcripts off the Mac, which Parley promises
/// never to do (AGENTS.md "Airgap"). The pure decision behind the Setup, Settings and launch warnings (perf/safety-gates).
@Suite struct RecordingsFolderSyncTests {
    private let home = URL(fileURLWithPath: "/Users/test", isDirectory: true)

    /// A folder tree where `existing` paths exist and `synced` ones are ubiquitous (their children are, too, as iCloud's are).
    private func finding(_ folder: String, existing: [String], synced: [String], unknown: [String] = []) -> RecordingsFolderSync.Finding? {
        RecordingsFolderSync.finding(
            for: URL(fileURLWithPath: folder, isDirectory: true), home: home,
            isUbiquitous: { url in
                if unknown.contains(url.path) { return nil }
                return synced.contains { url.path == $0 || url.path.hasPrefix($0 + "/") }
            },
            exists: { existing.contains($0.path) })
    }

    @Test func theDefaultFolderOnADocumentsSyncedMacWarns() {
        let found = finding("/Users/test/Documents/Recordings",
                            existing: ["/Users/test", "/Users/test/Documents", "/Users/test/Documents/Recordings"],
                            synced: ["/Users/test/Documents"])
        #expect(found?.provider == .iCloudDrive)
    }

    @Test func aFolderNotCreatedYetIsJudgedByItsNearestExistingParent() {
        let found = finding("/Users/test/Documents/Recordings",
                            existing: ["/Users/test", "/Users/test/Documents"], synced: ["/Users/test/Documents"])
        #expect(found?.provider == .iCloudDrive)
        #expect(finding("/Users/test/Meetings/Recordings", existing: ["/Users/test"], synced: ["/Users/test/Documents"]) == nil)
    }

    @Test func aLocalFolderDoesNotWarn() {
        #expect(finding("/Users/test/Recordings", existing: ["/Users/test", "/Users/test/Recordings"],
                        synced: ["/Users/test/Documents"]) == nil)
    }

    @Test func anExternalVolumeDoesNotWarn() {
        #expect(finding("/Volumes/Work/Recordings", existing: ["/Volumes/Work", "/Volumes/Work/Recordings"], synced: []) == nil)
    }

    @Test func iCloudDriveItselfWarnsEvenIfTheProbeCannotTell() {
        // Under `~/Library/Mobile Documents` the path alone says it: a probe that answers nil must not hide it.
        let found = finding("/Users/test/Library/Mobile Documents/com~apple~CloudDocs/Meetings",
                            existing: ["/Users/test/Library/Mobile Documents/com~apple~CloudDocs"], synced: [],
                            unknown: ["/Users/test/Library/Mobile Documents/com~apple~CloudDocs"])
        #expect(found?.provider == .iCloudDrive)
    }

    @Test func aCloudStorageProviderFolderWarnsAsAnotherService() {
        let path = "/Users/test/Library/CloudStorage/Dropbox/Meetings"
        #expect(finding(path, existing: ["/Users/test/Library/CloudStorage/Dropbox/Meetings"], synced: [])?.provider == .otherCloudService)
        // And the provider's own marker agrees.
        #expect(finding(path, existing: ["/Users/test/Library/CloudStorage/Dropbox/Meetings"],
                        synced: ["/Users/test/Library/CloudStorage/Dropbox"])?.provider == .otherCloudService)
    }

    @Test func aProbeThatCannotTellIsNotAWarning() {
        // No evidence, no alarm: a nil answer for an ordinary folder says nothing.
        #expect(finding("/Users/test/Recordings", existing: ["/Users/test/Recordings"], synced: [],
                        unknown: ["/Users/test/Recordings"]) == nil)
    }

    @Test func aRelativeOrDottedPathIsJudgedByItsStandardisedForm() {
        let found = finding("/Users/test/Recordings/../Documents/Recordings",
                            existing: ["/Users/test/Documents"], synced: ["/Users/test/Documents"])
        #expect(found?.provider == .iCloudDrive)
    }

    // MARK: Whether to speak

    @Test func warnsUnlessThisVeryFolderWasKept() {
        let found = RecordingsFolderSync.Finding(provider: .iCloudDrive)
        #expect(RecordingsFolderSync.shouldWarn(found, folder: "/Users/test/Documents/Recordings", acceptedFolder: ""))
        #expect(!RecordingsFolderSync.shouldWarn(found, folder: "/Users/test/Documents/Recordings", acceptedFolder: "/Users/test/Documents/Recordings"))
        // Another folder than the one the owner kept: asked again.
        #expect(RecordingsFolderSync.shouldWarn(found, folder: "/Users/test/Desktop/Recordings", acceptedFolder: "/Users/test/Documents/Recordings"))
        #expect(!RecordingsFolderSync.shouldWarn(nil, folder: "/x", acceptedFolder: ""))
    }

    @Test func aTrailingSlashIsTheSameFolder() {
        let found = RecordingsFolderSync.Finding(provider: .iCloudDrive)
        #expect(!RecordingsFolderSync.shouldWarn(found, folder: "/Users/test/Documents/Recordings/",
                                                 acceptedFolder: "/Users/test/Documents/Recordings"))
    }

    // MARK: Copy

    @Test func theCopyNamesTheProblemAndTheWayOut() {
        let icloud = RecordingsFolderSync.warning(for: .init(provider: .iCloudDrive))
        #expect(icloud.title.contains("iCloud"))
        #expect(icloud.message.contains("uploaded"))
        #expect(icloud.message.contains("leave this Mac"))
        #expect(icloud.chooseButton == "Choose Another Folder…")
        #expect(icloud.keepButton == "Keep This Folder")
        let other = RecordingsFolderSync.warning(for: .init(provider: .otherCloudService))
        #expect(other.title.contains("cloud"))
        #expect(!other.title.contains("iCloud"))
    }

    // MARK: The kept folder in config.json

    private func decoded(_ edit: (inout [String: Any]) -> Void) throws -> Config {
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(Config.default)) as? [String: Any])
        edit(&json)
        return try JSONDecoder().decode(Config.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test func theKeptFolderRoundTripsAndDefaultsToNone() throws {
        #expect(Config.default.acceptedSyncedRecordingsFolder == "")
        #expect(try decoded { $0["accepted_synced_recordings_folder"] = "/Users/test/Documents/Recordings" }
            .acceptedSyncedRecordingsFolder == "/Users/test/Documents/Recordings")
        #expect(try decoded { $0["accepted_synced_recordings_folder"] = nil }.acceptedSyncedRecordingsFolder == "")
        // A wrong type reads as none kept: the warning shows again, never a config that fails to load.
        #expect(try decoded { $0["accepted_synced_recordings_folder"] = 5 }.acceptedSyncedRecordingsFolder == "")
    }

    // MARK: The menu

    @MainActor @Test func theMenuShowsItsAlertAreaForTheWarning() {
        let state = AppState()
        #expect(!state.hasMenuAlerts)
        state.recordingsFolderSyncWarning = RecordingsFolderSync.warning(for: .init(provider: .iCloudDrive))
        #expect(state.hasMenuAlerts)
        state.recordingsFolderSyncWarning = nil
        #expect(!state.hasMenuAlerts)
    }
}
