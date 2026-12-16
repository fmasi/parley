import Foundation
import Testing
@testable import TranscriberCore

/// A `.json` in a day folder that is not named like a recording (`HHMMSS[-name].json`) cannot be keyed by the library
/// (#152): a transcript renamed by hand in Finder, a copy. It is never read as a meeting, and never silently dropped
/// either: the index lists it as skipped, and the Meetings window shows it. Parley's own `.json` files that are not
/// transcripts (session state, sidecars, hidden files) are not "skipped": they were never recordings.
@Suite struct LibrarySkippedFilesTests {
    private typealias F = LibraryFixture

    @Test func onlyAJsonNotNamedLikeARecordingIsSkipped() {
        let names = ["Weekly sync.json", "100000-weekly.json", "100000.json", "session.json", "session-100000-weekly.json",
                     "100000-weekly.diag.coverage.json", "100000-weekly.damaged.json", ".hidden.json", "notes.txt",
                     "100000-weekly-summary.md", "copy of 100000.json", "100000-weekly.json.bak", "12345.json"]
        #expect(LibraryReconcile.skipped(names: names) == ["12345.json", "Weekly sync.json", "copy of 100000.json"])
    }

    @Test func theIndexListsSkippedFilesAndForgetsThemWithTheirFolder() async throws {
        let scratch = try F.temporaryFolder("library-skipped")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let folder = FakeLibraryFolder()
        try folder.put("2026-01-05/100000-weekly.json", transcript: [F.line("Ana", "hello", at: 0)])
        folder.put("2026-01-05/Weekly sync.json", text: "{}")
        folder.put("2026-01-06/notes.json", text: "{}")
        folder.put("2026-01-06/session.json", text: "{}")
        let index = LibraryIndexConnection(url: LibraryDatabase.url(in: scratch), mode: .writer)
        let reader = LibraryReader(url: LibraryDatabase.url(in: scratch))
        let indexer = LibraryIndexer(index: index, reads: LibraryFolderReads(folder: folder, calendar: F.utc), gate: FakeGate(),
                                     now: { Date(timeIntervalSince1970: 1_781_000_000) })

        _ = await indexer.reconcile(root: FakeLibraryFolder.root, scope: .all)
        #expect(try await reader.skipped() == [LibrarySkippedFile(day: "2026-01-05", name: "Weekly sync.json"),
                                               LibrarySkippedFile(day: "2026-01-06", name: "notes.json")])
        #expect(try await reader.list(MeetingListRequest()).meetings.map(\.key.rawValue) == ["2026-01-05/100000-weekly"])

        // Renamed back to a recording's name: no longer skipped, read as a meeting.
        folder.rename("2026-01-05/Weekly sync.json", to: "2026-01-05/120000-sync.json")
        try folder.put("2026-01-05/120000-sync.json", transcript: [F.line("Marc", "sync", at: 0)])
        _ = await indexer.reconcile(root: FakeLibraryFolder.root, scope: .days(["2026-01-05"]))
        #expect(try await reader.skipped() == [LibrarySkippedFile(day: "2026-01-06", name: "notes.json")])

        // The day folder is gone: so is what it skipped.
        folder.remove("2026-01-06/notes.json")
        folder.remove("2026-01-06/session.json")
        _ = await indexer.reconcile(root: FakeLibraryFolder.root, scope: .all)
        #expect(try await reader.skipped().isEmpty)
        await index.close()
        await reader.close()
    }

    @Test func aDayFolderThatCannotBeListedKeepsWhatItSkipped() async throws {
        let scratch = try F.temporaryFolder("library-skipped")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let folder = FakeLibraryFolder()
        try folder.put("2026-01-05/100000-weekly.json", transcript: [F.line("Ana", "hello", at: 0)])
        folder.put("2026-01-05/Weekly sync.json", text: "{}")
        let index = LibraryIndexConnection(url: LibraryDatabase.url(in: scratch), mode: .writer)
        let reader = LibraryReader(url: LibraryDatabase.url(in: scratch))
        let indexer = LibraryIndexer(index: index, reads: LibraryFolderReads(folder: folder, calendar: F.utc), gate: FakeGate(),
                                     now: { Date(timeIntervalSince1970: 1_781_000_000) })
        _ = await indexer.reconcile(root: FakeLibraryFolder.root, scope: .all)
        folder.setListable("2026-01-05", false)
        _ = await indexer.reconcile(root: FakeLibraryFolder.root, scope: .all)
        #expect(try await reader.skipped() == [LibrarySkippedFile(day: "2026-01-05", name: "Weekly sync.json")])
        await index.close()
        await reader.close()
    }

    @Test func aSkippedFileNamesItsPath() {
        let file = LibrarySkippedFile(day: "2026-01-05", name: "Weekly sync.json")
        #expect(file.relativePath == "2026-01-05/Weekly sync.json")
        #expect(file.url(in: URL(fileURLWithPath: "/lib", isDirectory: true)).path == "/lib/2026-01-05/Weekly sync.json")
    }
}
