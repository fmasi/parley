import Foundation
import os

/// The screenshots' file work in a session's day folder (§5.1, §6): the image's durable write and the look finalize
/// takes. Blocking file calls: run only on the folder's `FolderReads` queue, bounded, never on the main actor or an
/// audio queue.
public enum ScreenshotFolder {

    /// What finalize reads: the journal, the session's images, and — when there is no journal (a re-run after the first
    /// finalize deleted it) — the transcript's metadata as it is on disk, so its blocks are kept.
    public struct Look: Sendable {
        public var look: ScreenshotMetadata.FolderLook
        public var previousMetadata: [String: Any]? { previous?.value }
        let previous: UncheckedMetadata?
    }

    struct UncheckedMetadata: @unchecked Sendable { let value: [String: Any] }

    public static func look(sessionID: String, in folder: URL, transcriptURL: URL,
                            fileManager: FileManager = .default) -> Look {
        let journalURL = folder.appendingPathComponent(ScreenshotFiles.journalName(sessionID: sessionID))
        let journalExists = fileManager.fileExists(atPath: journalURL.path)
        let read = journalExists ? (try? ScreenshotJournal.read(journalURL)) : nil
        let journalReadFailed = journalExists && read == nil
        let journal = read ?? .init()
        let named = Set(journal.entries.compactMap { entry -> String? in
            if case .shot(let shot) = entry { return shot.image.file }
            return nil
        })
        var images: [ScreenshotMetadata.OrphanImage] = []
        let names = (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names.sorted() where ScreenshotFiles.imageNumber(name, sessionID: sessionID) != nil {
            let url = folder.appendingPathComponent(name)
            let attributes = try? fileManager.attributesOfItem(atPath: url.path)
            let created = (attributes?[.creationDate] as? Date) ?? (attributes?[.modificationDate] as? Date) ?? Date()
            let bytes = (attributes?[.size] as? NSNumber)?.intValue ?? 0
            // Only an image no line names is hashed here: a journal line already carries its digest.
            let sha = named.contains(name) ? nil : (try? Data(contentsOf: url)).map(ScreenshotEncoder.sha256)
            images.append(.init(name: name, created: created, bytes: bytes, sha256: sha))
        }
        var previous: UncheckedMetadata?
        if !journalExists || journalReadFailed, let data = try? Data(contentsOf: transcriptURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let metadata = json["metadata"] as? [String: Any] {
            previous = UncheckedMetadata(value: metadata)
        }
        return Look(look: .init(journal: journal, imagesOnDisk: images, journalExists: journalExists,
                                journalReadFailed: journalReadFailed), previous: previous)
    }

    public enum WriteFailure: Error, Equatable {
        case exists
        case failed(step: String, errno: Int32)
    }

    /// Writes `data` as `<folder>/<name>`: `<name>.tmp` (exclusive, `O_NOFOLLOW`, mode 0644), fully written, synced to the
    /// disk, then renamed into place without replacing anything. A crash leaves at most a `.tmp`, which belongs to no
    /// session (`SessionRenamer.belongs`).
    public static func writeImage(_ data: Data, named name: String, in folder: URL) throws {
        let final = folder.appendingPathComponent(name)
        let temporary = folder.appendingPathComponent(name + ".tmp")
        unlink(temporary.path)
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw WriteFailure.failed(step: "open", errno: errno) }
        var closed = false
        defer { if !closed { close(fd) } }
        do {
            try data.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let written = write(fd, buffer.baseAddress.map { $0 + offset }, buffer.count - offset)
                    if written < 0, errno == EINTR { continue }
                    guard written > 0 else { throw WriteFailure.failed(step: "write", errno: written < 0 ? errno : 0) }
                    offset += written
                }
            }
            if fcntl(fd, F_FULLFSYNC) != 0, fsync(fd) != 0 { throw WriteFailure.failed(step: "sync", errno: errno) }
            close(fd)
            closed = true
            // Never over an existing image: `renamex_np` with RENAME_EXCL, else a link-then-unlink.
            if renamex_np(temporary.path, final.path, UInt32(RENAME_EXCL)) != 0 {
                let error = errno
                if error == EEXIST { throw WriteFailure.exists }
                guard link(temporary.path, final.path) == 0 else {
                    throw errno == EEXIST ? WriteFailure.exists : WriteFailure.failed(step: "rename", errno: error)
                }
                unlink(temporary.path)
            }
        } catch {
            unlink(temporary.path)
            throw error
        }
    }

    /// The next free shot number in `folder` for `sessionID`: one past the highest on disk or in the journal, so a
    /// resumed session (relaunch) never writes over an image the crash left.
    public static func nextNumber(sessionID: String, in folder: URL, fileManager: FileManager = .default) -> Int {
        let names = (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []
        let onDisk = names.compactMap { ScreenshotFiles.imageNumber($0, sessionID: sessionID) }.max() ?? 0
        let journalURL = folder.appendingPathComponent(ScreenshotFiles.journalName(sessionID: sessionID))
        let inJournal = ((try? ScreenshotJournal.read(journalURL))?.entries ?? []).compactMap { entry -> Int? in
            if case .shot(let shot) = entry { return shot.number }
            return nil
        }.max() ?? 0
        return max(onDisk, inJournal) + 1
    }

    /// Counts already in a session's journal (a resumed session continues them): shots, marks.
    public static func counts(sessionID: String, in folder: URL) -> (shots: Int, marks: Int) {
        let journalURL = folder.appendingPathComponent(ScreenshotFiles.journalName(sessionID: sessionID))
        let entries = (try? ScreenshotJournal.read(journalURL))?.entries ?? []
        var shots = 0, marks = 0
        for entry in entries {
            switch entry {
            case .shot: shots += 1
            case .mark: marks += 1
            default: break
            }
        }
        return (shots, marks)
    }
}
