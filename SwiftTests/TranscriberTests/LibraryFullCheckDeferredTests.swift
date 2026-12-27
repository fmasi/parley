import Foundation
import Testing
@testable import TranscriberCore

/// A full check of the recordings folder held back while the Mac is hot (`ProcessingPolicy`, `LibraryIndexCoordinator`)
/// is recorded in the index, so neither the Meetings window nor an agent reads an index that missed changes as the whole
/// answer: an empty result is never "nothing found" while the check waits.
@Suite struct LibraryFullCheckDeferredTests {
    private typealias F = LibraryFixture

    private func status(deferredSince: Date?, state: LibraryStatus.State = .current) -> LibraryStatus {
        LibraryStatus(state: state, meetings: 3, onDisk: 3, newestMeetingAt: nil, checkedAt: Date(timeIntervalSince1970: 1_797_000_000),
                      unreadRecordings: 0, searchAvailable: true, fullCheckDeferredSince: deferredSince)
    }

    /// The index keeps the earliest deferral until a full pass runs, and the status reads it.
    @Test func theIndexRecordsTheDeferralUntilAFullPassRuns() async throws {
        let scratch = try F.temporaryFolder("library-deferred")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let folder = FakeLibraryFolder()
        try folder.put("2026-01-05/100000-weekly.json", transcript: [F.line("Ana", "hello", at: 0)])
        let index = LibraryIndexConnection(url: LibraryDatabase.url(in: scratch), mode: .writer)
        let reader = LibraryReader(url: LibraryDatabase.url(in: scratch))
        let indexer = LibraryIndexer(index: index, reads: LibraryFolderReads(folder: folder, calendar: F.utc), gate: FakeGate(),
                                     now: { Date(timeIntervalSince1970: 1_781_000_000) })
        _ = await indexer.reconcile(root: FakeLibraryFolder.root, scope: .all)
        #expect(try await reader.status().fullCheckDeferredSince == nil)

        let since = Date(timeIntervalSince1970: 1_781_000_100)
        await indexer.noteFullCheckDeferred(since: since)
        await indexer.noteFullCheckDeferred(since: since.addingTimeInterval(60))
        #expect(try await reader.status().fullCheckDeferredSince == since, "the earliest deferral is kept")
        #expect(try await reader.status().state == .current)

        _ = await indexer.reconcile(root: FakeLibraryFolder.root, scope: .days(["2026-01-05"]))
        #expect(try await reader.status().fullCheckDeferredSince == since, "a day folder's pass is not the full check")
        _ = await indexer.reconcile(root: FakeLibraryFolder.root, scope: .all)
        #expect(try await reader.status().fullCheckDeferredSince == nil)
        await index.close()
        await reader.close()
    }

    /// Not idle (a recording started): the note is not written, as nothing else is.
    @Test func nothingIsNotedWhileNotIdle() async throws {
        let scratch = try F.temporaryFolder("library-deferred-closed")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let folder = FakeLibraryFolder()
        try folder.put("2026-01-05/100000-weekly.json", transcript: [F.line("Ana", "hello", at: 0)])
        let index = LibraryIndexConnection(url: LibraryDatabase.url(in: scratch), mode: .writer)
        let reader = LibraryReader(url: LibraryDatabase.url(in: scratch))
        let gate = FakeGate()
        let indexer = LibraryIndexer(index: index, reads: LibraryFolderReads(folder: folder, calendar: F.utc), gate: gate,
                                     now: { Date(timeIntervalSince1970: 1_781_000_000) })
        _ = await indexer.reconcile(root: FakeLibraryFolder.root, scope: .all)
        gate.set(false)
        await indexer.noteFullCheckDeferred(since: Date(timeIntervalSince1970: 1_781_000_100))
        #expect(try await reader.status().fullCheckDeferredSince == nil)
        await index.close()
        await reader.close()
    }

    /// An agent is told the full check waits, and that a meeting missing from the answer may be among what it missed.
    @Test func anAgentIsToldTheFullCheckWaits() throws {
        let since = Date(timeIntervalSince1970: 1_797_000_600)
        let gaps = LibraryCoverage(status: status(deferredSince: since), toRead: 0, unreadable: 0, skipped: 0, partlyRead: 0)
        let note = try #require(MCPTools.incompleteNote(gaps))
        #expect(note.contains("postponed its full check"))
        #expect(note.contains("do not report it as nonexistent"))
        let envelope = MCPTools.indexEnvelope(gaps, recordingSince: nil)
        #expect(envelope["full_check_deferred_since"] as? String == MCPDates.string(since))
        #expect(envelope["note"] as? String == note)

        let current = LibraryCoverage(status: status(deferredSince: nil), toRead: 0, unreadable: 0, skipped: 0, partlyRead: 0)
        #expect(MCPTools.incompleteNote(current) == nil)
        #expect(MCPTools.indexEnvelope(current, recordingSince: nil)["full_check_deferred_since"] == nil)
    }

    /// The Meetings window says it too, except when the folder is not reachable (that banner says more).
    @Test func theWindowSaysTheFullCheckWaits() {
        let since = Date(timeIntervalSince1970: 1_797_000_600)
        let banners = LibraryWindowState.banners(status: status(deferredSince: since), pause: nil, probe: .present,
                                                 rootPath: "/Users/someone/Documents/Recordings", failures: 0, skipped: 0)
        #expect(banners == [.fullCheckDeferred(since: since)])
        let unreachable = LibraryWindowState.banners(status: status(deferredSince: since, state: .folderUnreachable), pause: nil,
                                                     probe: .present, rootPath: "/r", failures: 0, skipped: 0)
        #expect(!unreachable.contains(.fullCheckDeferred(since: since)))
        #expect(LibraryWindowState.banners(status: status(deferredSince: nil), pause: nil, probe: .present, rootPath: "/r",
                                           failures: 0, skipped: 0).isEmpty)
        #expect(LibraryWindowText.fullCheckDeferred.contains("hot"))
    }
}
