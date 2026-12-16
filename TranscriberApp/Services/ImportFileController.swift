import AppKit
import TranscriberCore
import UniformTypeIdentifiers

/// "Transcribe a File…": the open panel, and the hand-off to `RecordingCoordinator.importRecording` (all decisions and
/// all file work are in TranscriberCore: `ImportPlan`, `ImportedRecording`).
@MainActor
enum ImportFileController {
    /// Any audio or video macOS knows, plus the common extensions named, in case a type is not registered.
    static var allowedTypes: [UTType] {
        [.audiovisualContent] + ImportPlan.offeredExtensions.compactMap { UTType(filenameExtension: $0) }
    }

    /// Asks for a file, then imports it. A refusal (not idle) is said by the coordinator.
    static func chooseAndImport(coordinator: RecordingCoordinator) {
        let open = NSOpenPanel()
        open.title = "Transcribe a File"
        open.message = "Choose an audio or video file. Parley keeps a copy of its audio with the transcript; the file itself is left as it is."
        open.prompt = "Transcribe"
        open.allowedContentTypes = allowedTypes
        open.allowsMultipleSelection = false
        open.canChooseDirectories = false
        NSApp.activate()
        guard open.runModal() == .OK, let url = open.url else { return }
        importFile(url, coordinator: coordinator)
    }

    /// A file dropped on the menu panel, or chosen: imported in the background; the menu shows the progress.
    static func importFile(_ url: URL, coordinator: RecordingCoordinator) {
        Task { await coordinator.importRecording(from: url) }
    }
}
