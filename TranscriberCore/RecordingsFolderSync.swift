import Foundation

/// Whether the recordings folder is one a cloud service syncs — the decision behind the warnings in Setup, Settings and at
/// launch.
///
/// Parley's promise is that meetings never leave the Mac (AGENTS.md, "Airgap"). The default folder is
/// `~/Documents/Recordings`, and on a Mac with iCloud's "Desktop & Documents Folders" switched on, everything under
/// Documents — the recordings' audio and their transcripts — is uploaded to Apple's servers. Nothing in Parley noticed.
/// Third-party sync apps (Dropbox, OneDrive, Google Drive, Box) put their folders under `~/Library/CloudStorage` and do the
/// same.
///
/// How it is found (verified on macOS 27, 2026-12-19): `URLResourceKey.isUbiquitousItemKey` is true for
/// `~/Documents`, `~/Desktop`, anything inside them, `~/Library/Mobile Documents/…` (iCloud Drive) and for a File Provider
/// root under `~/Library/CloudStorage/…` (Google Drive), and nil / false for an ordinary folder. A folder not created yet
/// is judged by its nearest existing parent (the folder is made inside it). The probe is injected: nil means it could not
/// tell, which is never a warning (no evidence, no alarm); the two path families above are a warning on their own.
///
/// This only SAYS it. Nothing is moved: a folder choice is the owner's, and recordings are never relocated silently.
public enum RecordingsFolderSync {
    public enum Provider: Equatable, Sendable {
        case iCloudDrive
        case otherCloudService
    }

    public struct Finding: Equatable, Sendable {
        public let provider: Provider
        public init(provider: Provider) { self.provider = provider }
    }

    /// The warning's words and its two answers.
    public struct Warning: Equatable, Sendable {
        public let title: String
        public let message: String
        public let chooseButton: String
        public let keepButton: String
    }

    private static let levelLimit = 64

    /// The finding for `folder`, nil when it is not synced (or cannot be told to be).
    public static func finding(for folder: URL, home: URL, isUbiquitous: (URL) -> Bool?, exists: (URL) -> Bool) -> Finding? {
        // Where it really is: a link into iCloud Drive (or a temp home behind /var) is judged by its target.
        let path = resolved(folder, exists: exists)
        let homePath = resolved(home, exists: exists)
        let iCloudRoot = homePath + "/Library/Mobile Documents"
        let providerRoot = homePath + "/Library/CloudStorage"
        
        if isInside(path, iCloudRoot) { return Finding(provider: .iCloudDrive) }
        if isInside(path, providerRoot) { return Finding(provider: .otherCloudService) }

        var probe = URL(fileURLWithPath: path, isDirectory: true)
        var levels = 0
        while !exists(probe), probe.path != "/", levels < levelLimit {
            probe = probe.deletingLastPathComponent()
            levels += 1
        }
        guard exists(probe), isUbiquitous(probe) == true else { return nil }
        return Finding(provider: .iCloudDrive)
    }

    /// Whether to speak: not for a folder the owner chose to keep as it is (`Config.acceptedSyncedRecordingsFolder`, the
    /// very path). A different folder is asked about again.
    public static func shouldWarn(_ finding: Finding?, folder: String, acceptedFolder: String) -> Bool {
        guard finding != nil else { return false }
        guard !acceptedFolder.isEmpty else { return true }
        return normalized(folder) != normalized(acceptedFolder)
    }

    public static func warning(for finding: Finding) -> Warning {
        switch finding.provider {
        case .iCloudDrive:
            return Warning(
                title: "The recordings folder is synced to iCloud",
                message: "Everything Parley saves here — the audio and the transcripts — is uploaded to iCloud, so your meetings "
                    + "leave this Mac. Choose a folder that isn’t in iCloud Drive, Desktop or Documents, for example one in your home folder.",
                chooseButton: "Choose Another Folder…", keepButton: "Keep This Folder")
        case .otherCloudService:
            return Warning(
                title: "The recordings folder is synced by a cloud service",
                message: "Everything Parley saves here — the audio and the transcripts — is uploaded by the service that syncs this "
                    + "folder, so your meetings leave this Mac. Choose a folder that isn’t synced, for example one in your home folder.",
                chooseButton: "Choose Another Folder…", keepButton: "Keep This Folder")
        }
    }

    /// The finding for `folder` as the Mac has it now: a real stat, so off the main actor and bounded by the caller.
    public static func finding(forFolderAt path: String) -> Finding? {
        finding(for: URL(fileURLWithPath: path, isDirectory: true), home: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
                isUbiquitous: { try? $0.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem },
                exists: { FileManager.default.fileExists(atPath: $0.path) })
    }

    /// `finding(forFolderAt:)` off the caller's thread, bounded: a folder on a share that does not answer reads as not synced
    /// after `seconds` (no evidence, no alarm), and the stat that hung is left behind on its own task.
    public static func check(folderAt path: String, seconds: Double = 3) async -> Finding? {
        let found: Finding?? = try? await withDeadline(seconds: seconds, label: "recordings folder sync check") {
            await Task.detached(priority: .utility) { finding(forFolderAt: path) }.value
        }
        return found ?? nil
    }

    /// `url` with its links followed as far as it exists: `resolvingSymlinksInPath` leaves a path alone when its last
    /// component is missing, so the nearest existing parent is resolved and the rest put back.
    private static func resolved(_ url: URL, exists: (URL) -> Bool) -> String {
        var existing = url.standardizedFileURL
        var tail: [String] = []
        var levels = 0
        while !exists(existing), existing.path != "/", levels < levelLimit {
            tail.insert(existing.lastPathComponent, at: 0)
            existing = existing.deletingLastPathComponent()
            levels += 1
        }
        var result = existing.resolvingSymlinksInPath().standardizedFileURL
        for component in tail { result.appendPathComponent(component) }
        return result.standardizedFileURL.path
    }

    private static func isInside(_ path: String, _ root: String) -> Bool {
        path == root || path.hasPrefix(root + "/")
    }

    private static func normalized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }
}
