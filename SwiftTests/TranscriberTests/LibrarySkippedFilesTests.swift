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

    /// A skipped file is not searchable, and the index's status says so: the window's footer and the MCP `index` envelope
    /// (`unread_recordings`) count it, so neither says "up to date" over a transcript it never read (PR 5).
    @Test func theIndexCountsSkippedFilesAsNotSearchable() async throws {
        let scratch = try F.temporaryFolder("library-skipped")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let folder = FakeLibraryFolder()
        try folder.put("2026-01-05/100000-weekly.json", transcript: [F.line("Ana", "hello", at: 0)])
        folder.put("2026-01-05/Weekly sync.json", text: "{}")
        folder.put("2026-01-06/copy of 100000.json", text: "{}")
        let index = LibraryIndexConnection(url: LibraryDatabase.url(in: scratch), mode: .writer)
        let reader = LibraryReader(url: LibraryDatabase.url(in: scratch))
        let indexer = LibraryIndexer(index: index, reads: LibraryFolderReads(folder: folder, calendar: F.utc), gate: FakeGate(),
                                     now: { Date(timeIntervalSince1970: 1_781_000_000) })
        _ = await indexer.reconcile(root: FakeLibraryFolder.root, scope: .all)
        let status = try await reader.status()
        #expect(status.meetings == 1)
        #expect(status.unreadRecordings == 2)

        folder.remove("2026-01-06/copy of 100000.json")
        _ = await indexer.reconcile(root: FakeLibraryFolder.root, scope: .all)
        #expect(try await reader.status().unreadRecordings == 1)
        await index.close()
        await reader.close()
    }

    /// The window counts them too, but never as recordings "not read yet" or "to read": a pass will not read them.
    @Test func theWindowSaysSkippedFilesAreNotSearchableNeverNotReadYet() {
        func status(_ state: LibraryStatus.State = .current, meetings: Int, unread: Int) -> LibraryStatus {
            LibraryStatus(state: state, meetings: meetings, onDisk: meetings, newestMeetingAt: nil, checkedAt: nil,
                          unreadRecordings: unread, searchAvailable: true)
        }
        let S = LibraryWindowState.self
        // Only skipped files on disk: no meeting, nothing to read.
        let onlySkipped = status(meetings: 0, unread: 2)
        #expect(S.listContent(status: onlySkipped, error: nil, pause: nil, probe: .present, rows: [], query: "", search: .idle,
                              failures: 0, skipped: 2, indexing: false) == .empty)
        #expect(S.listContent(status: onlySkipped, error: nil, pause: .recording, probe: .present, rows: [], query: "", search: .idle,
                              failures: 0, skipped: 2, indexing: false) == .empty)
        #expect(S.listContent(status: status(meetings: 0, unread: 3), error: nil, pause: nil, probe: .present, rows: [], query: "",
                              search: .idle, failures: 0, skipped: 2, indexing: false) == .notReadYet(1))
        // The footer: not searchable, yes; to read, no.
        #expect(S.footer(status: status(meetings: 5, unread: 2), error: nil, pause: nil, skipped: 2) == "5 meetings · 2 not searchable")
        #expect(S.footer(status: status(meetings: 5, unread: 3), error: nil, pause: .recording, skipped: 2)
                == "Updating paused while Parley records · 1 recording to read")
        #expect(S.footer(status: status(meetings: 5, unread: 2), error: nil, pause: .recording, skipped: 2)
                == "Updating paused while Parley records")
        #expect(S.footer(status: status(.building, meetings: 5, unread: 4), error: nil, pause: nil, skipped: 1) == "5 meetings · reading 3 more")
    }

    /// The model hands the window's decisions the skipped files it read.
    @MainActor @Test func theModelCountsSkippedFilesInTheWindow() async {
        let library = FakeWindowLibrary()
        library.currentStatus = LibraryStatus(state: .current, meetings: 0, onDisk: 0, newestMeetingAt: nil, checkedAt: nil,
                                              unreadRecordings: 1, searchAvailable: true)
        library.skippedList = [LibrarySkippedFile(day: "2026-12-16", name: "Weekly sync.json")]
        let model = LibraryModel(sources: LibraryModel.Sources(
            library: library, details: FakeDetails(), player: FakePlayer(), reconcile: { _ in }, settled: {},
            isIndexing: { false }, passesEnded: { AsyncStream { $0.finish() } }, sleep: { _ in }), locale: Locale(identifier: "en_GB"), timeZone: TimeZone(identifier: "UTC")!)
        await model.open(root: FakeLibraryFolder.root)
        #expect(model.listContent == .empty)
        #expect(model.banners == [.skipped(1)])
        #expect(model.footer == "0 meetings · 1 not searchable")
        model.setActivity(.recording(since: Date(timeIntervalSince1970: 0)), startInFlight: false)
        #expect(model.footer == "Updating paused while Parley records")
        model.close()
    }

    @Test func aSkippedFileNamesItsPath() {
        let file = LibrarySkippedFile(day: "2026-01-05", name: "Weekly sync.json")
        #expect(file.relativePath == "2026-01-05/Weekly sync.json")
        #expect(file.url(in: URL(fileURLWithPath: "/lib", isDirectory: true)).path == "/lib/2026-01-05/Weekly sync.json")
    }
}
