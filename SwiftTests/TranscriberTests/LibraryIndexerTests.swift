import Foundation
import Testing
@testable import TranscriberCore

/// One reconcile pass over a recordings folder (#152), against an in-memory folder that can fail to list, change a file
/// under a read or hang, and a real index in a temporary folder. What must hold: a folder that could not be listed
/// deletes nothing, nothing is scanned or written while Parley records, a file that will not parse is listed and never
/// found, and no file-system or database call runs on the caller's thread.
@Suite struct LibraryIndexerTests {

    private typealias F = LibraryFixture

    private let weekly = "2026-01-05/100000-weekly", review = "2026-01-05/110000-review", later = "2026-01-06/090000-later"

    private final class Harness: @unchecked Sendable {
        let scratch: URL
        let folder = FakeLibraryFolder()
        let gate = FakeGate()
        let index: LibraryIndexConnection
        let reader: LibraryReader
        /// The clock of the passes made from now on.
        var now = Date(timeIntervalSince1970: 1_781_000_000)

        init() throws {
            scratch = try LibraryFixture.temporaryFolder("library-indexer")
            index = LibraryIndexConnection(url: LibraryDatabase.url(in: scratch), mode: .writer)
            reader = LibraryReader(url: LibraryDatabase.url(in: scratch))
        }

        func indexer(rulesVersion: Int = MeetingRecord.rulesVersion, lineLimit: Int = LibraryDatabase.lineLimit,
                     reads: LibraryFolderReads? = nil) -> LibraryIndexer {
            let now = now
            return LibraryIndexer(index: index, reads: reads ?? LibraryFolderReads(folder: folder, calendar: LibraryFixture.utc),
                                  gate: gate, now: { now }, rulesVersion: rulesVersion, lineLimit: lineLimit)
        }

        @discardableResult
        func pass(_ scope: LibraryReconcile.Scope = .all, root: URL = FakeLibraryFolder.root) async -> LibraryIndexer.Outcome {
            await indexer().reconcile(root: root, scope: scope)
        }

        func keys() async throws -> [String] {
            try await reader.list(MeetingListRequest(limit: 100)).meetings.map(\.key.rawValue)
        }

        func found(_ query: String) async throws -> [String] {
            try await reader.search(MeetingSearchRequest(query: query, limit: 25)).map(\.meeting.key.rawValue)
        }

        func close() async {
            await index.close()
            await reader.close()
            try? FileManager.default.removeItem(at: scratch)
        }
    }

    private func three(_ h: Harness) throws {
        try h.folder.put("\(weekly).json", transcript: [F.line("Ana", "the budget is approved", at: 0)])
        try h.folder.put("\(review).json", transcript: [F.line("Marc", "the vendor is chosen", at: 0)])
        try h.folder.put("\(later).json", transcript: [F.line("Ana", "rollout next week", at: 0)])
    }

    // MARK: - A pass

    @Test func theFirstPassReadsEveryTranscriptAndNothingElse() async throws {
        let h = try Harness()
        try three(h)
        h.folder.put("\(weekly)-summary.md", text: "# Weekly\nThe budget was approved.")
        for sidecar in ["2026-01-05/session.json", "2026-01-05/100000-weekly.diag.coverage.json", "2026-01-05/100000-weekly.m4a",
                        "2026-01-05/.100000-weekly.finalized", "2026-01-05/100000-weekly.txt", "notes/100000-stray.json",
                        "100000-in-the-root.json", "2026-01-05/100000-weekly.damaged.json"] {
            h.folder.put(sidecar, text: "{}")
        }

        let outcome = await h.pass()
        #expect(outcome == LibraryIndexer.Outcome(end: .finished, read: 3))
        #expect(try await h.keys() == [later, review, weekly])
        #expect(Set(h.folder.read) == ["\(weekly).json", "\(weekly)-summary.md", "\(review).json", "\(later).json"])
        #expect(!h.folder.listed.contains(FakeLibraryFolder.root.appendingPathComponent("notes").path), "only day folders are listed")

        let status = try await h.reader.status()
        #expect(status == LibraryStatus(state: .current, meetings: 3, onDisk: 3, newestMeetingAt: status.newestMeetingAt,
                                        checkedAt: h.now, unreadRecordings: 0, searchAvailable: true))
        #expect(try await h.found("budget") == [weekly])
        let summary = try await h.reader.summary(of: try F.key(weekly)).value
        #expect(summary?.hasSummary == true && summary?.markdown == "# Weekly\nThe budget was approved.")
        let detail = try #require(try await h.reader.meeting(try F.key(weekly)).value)
        #expect(detail.indexedAt == h.now && detail.source != nil)
        await h.close()
    }

    @Test func aPassOverAnUnchangedFolderReadsNoFile() async throws {
        let h = try Harness()
        try three(h)
        await h.pass()
        h.folder.forget()
        #expect(await h.pass() == LibraryIndexer.Outcome(end: .finished))
        #expect(h.folder.read.isEmpty, "stamps only")
        await h.close()
    }

    @Test func aChangedTranscriptOrSummaryIsReadAgain() async throws {
        let h = try Harness()
        try three(h)
        await h.pass()
        h.folder.forget()

        try h.folder.put("\(weekly).json", transcript: [F.line("Ana", "the forecast changed", at: 0)])
        #expect(await h.pass().read == 1)
        #expect(h.folder.read == ["\(weekly).json"])
        #expect(try await h.found("budget").isEmpty)
        #expect(try await h.found("forecast") == [weekly])

        h.folder.put("\(review)-summary.md", text: "Chose the vendor from Lisbon.")
        #expect(await h.pass().read == 1)
        #expect(try await h.found("lisbon") == [review])
        h.folder.remove("\(review)-summary.md")
        #expect(await h.pass().read == 1)
        #expect(try await h.found("lisbon").isEmpty)
        #expect(try await h.reader.summary(of: try F.key(review)).value?.hasSummary == false)
        await h.close()
    }

    @Test func aTranscriptGoneFromItsFolderIsRemoved() async throws {
        let h = try Harness()
        try three(h)
        await h.pass()
        h.folder.remove("\(review).json")
        #expect(await h.pass() == LibraryIndexer.Outcome(end: .finished, removed: 1))
        #expect(try await h.keys() == [later, weekly])
        #expect(try await h.found("vendor").isEmpty)
        #expect(try await h.reader.status().onDisk == 2)
        await h.close()
    }

    /// A session renamed on disk: the old id goes, the new one is read, and the old id still finds it by its start time.
    @Test func aRenamedSessionIsOneRemoveAndOneRead() async throws {
        let h = try Harness()
        try three(h)
        await h.pass()
        h.folder.rename("\(weekly).json", to: "2026-01-05/100000-planning.json")
        #expect(await h.pass() == LibraryIndexer.Outcome(end: .finished, read: 1, removed: 1))
        #expect(try await h.keys() == [later, review, "2026-01-05/100000-planning"])
        let lookup = try await h.reader.meeting(try F.key(weekly))
        #expect(lookup.value?.listing.title == "planning")
        if case .found(_, let from) = lookup { #expect(from == (try F.key(weekly))) } else { Issue.record("not found by its start time") }
        await h.close()
    }

    // MARK: - A folder that cannot be listed

    /// A disconnected drive never empties the library: the rows stay, the state says the folder did not answer, and the
    /// time of the last good check is kept.
    @Test func aRootThatCannotBeListedDeletesNothing() async throws {
        let h = try Harness()
        try three(h)
        await h.pass()
        h.folder.setListable("", false)
        h.folder.forget()

        #expect(await h.pass() == LibraryIndexer.Outcome(end: .unreachable))
        #expect(try await h.keys() == [later, review, weekly])
        #expect(try await h.found("budget") == [weekly], "what was read stays searchable")
        let status = try await h.reader.status()
        #expect(status.state == .folderUnreachable && status.meetings == 3 && status.onDisk == 3 && status.checkedAt == h.now)
        #expect(h.folder.read.isEmpty)

        h.folder.setListable("", true)
        #expect(await h.pass().end == .finished)
        #expect(try await h.reader.status().state == .current)
        await h.close()
    }

    /// The drive is unmounted and its mount point stays behind as an empty folder: it LISTS, with nothing in it. The
    /// library is not empty for that — the rows stay, searchable, and the state says the folder is not reachable, never
    /// "no meetings".
    @Test func anEmptyRecordingsFolderDoesNotEmptyTheLibrary() async throws {
        let h = try Harness()
        try three(h)
        await h.pass()
        for key in [weekly, review, later] { h.folder.remove("\(key).json") }
        h.folder.forget()

        #expect(await h.pass() == LibraryIndexer.Outcome(end: .unreachable))
        #expect(try await h.keys() == [later, review, weekly])
        #expect(try await h.found("budget") == [weekly])
        let status = try await h.reader.status()
        #expect(status.state == .folderUnreachable && status.meetings == 3 && status.onDisk == 3 && status.checkedAt == h.now)

        // A recording made into the folder says it is the library again: what is gone from it goes.
        try h.folder.put("2026-01-07/100000-new.json", transcript: [F.line("Ana", "a new start", at: 0)])
        #expect(await h.pass() == LibraryIndexer.Outcome(end: .finished, read: 1, removed: 3))
        #expect(try await h.reader.status().state == .current)
        await h.close()
    }

    /// A library that never held anything is simply empty.
    @Test func aNewEmptyRecordingsFolderIsAnEmptyLibrary() async throws {
        let h = try Harness()
        #expect(await h.pass() == LibraryIndexer.Outcome(end: .finished))
        #expect(await h.pass() == LibraryIndexer.Outcome(end: .finished), "and stays one: there is nothing to protect")
        let status = try await h.reader.status()
        #expect(status.state == .current && status.meetings == 0 && status.onDisk == 0)
        await h.close()
    }

    /// A volume that had no identity when the library was first read (some shares) and has one later is remembered from
    /// then on.
    @Test func aVolumeIsRememberedFromTheFirstListingThatNamesIt() async throws {
        let h = try Harness()
        try three(h)
        h.folder.volume = nil
        await h.pass()
        h.folder.volume = "disk-A"
        #expect(await h.pass() == LibraryIndexer.Outcome(end: .finished))

        for key in [weekly, review, later] { h.folder.remove("\(key).json") }
        try h.folder.put("2026-01-06/150000-stray.json", transcript: [F.line("Ana", "another disk", at: 0)])
        h.folder.volume = "startup-disk"
        #expect(await h.pass() == LibraryIndexer.Outcome(end: .unreachable))
        #expect(try await h.keys() == [later, review, weekly])
        await h.close()
    }

    /// The same path, another volume — the mount point's folder on the startup disk, with a recording made into it while
    /// the drive was away. It lists and it is not empty, and it is still not the library: nothing is removed, nothing of
    /// it is read.
    @Test func aRootThatIsNowOnAnotherVolumeDeletesNothing() async throws {
        let h = try Harness()
        try three(h)
        await h.pass()
        for key in [weekly, review, later] { h.folder.remove("\(key).json") }
        try h.folder.put("2026-01-06/150000-stray.json", transcript: [F.line("Ana", "made while the drive was away", at: 0)])
        h.folder.volume = "startup-disk"
        h.folder.forget()

        #expect(await h.pass() == LibraryIndexer.Outcome(end: .unreachable))
        #expect(try await h.keys() == [later, review, weekly])
        #expect(h.folder.read.isEmpty, "no file of the other volume is read")
        let status = try await h.reader.status()
        #expect(status.state == .folderUnreachable && status.meetings == 3 && status.checkedAt == h.now)

        // The drive is back.
        h.folder.remove("2026-01-06/150000-stray.json")
        try three(h)
        h.folder.volume = "disk-A"
        #expect(await h.pass().end == .finished)
        #expect(try await h.keys() == [later, review, weekly])
        #expect(try await h.reader.status().state == .current)
        await h.close()
    }

    /// The whole library moved to another disk (a new Mac, a restore): the files the index read are there, unchanged, so
    /// it is the library — reconciled as usual, and the new volume is the one remembered.
    @Test func aLibraryMovedToAnotherVolumeIsTheSameLibrary() async throws {
        let h = try Harness()
        try three(h)
        await h.pass()
        h.folder.volume = "new-disk"
        h.folder.remove("\(review).json")
        h.folder.forget()

        #expect(await h.pass() == LibraryIndexer.Outcome(end: .finished, removed: 1))
        #expect(h.folder.read.isEmpty, "nothing is read again for the move")
        #expect(try await h.keys() == [later, weekly])

        h.folder.volume = "disk-A"
        for key in [weekly, later] { h.folder.remove("\(key).json") }
        try h.folder.put("2026-01-06/150000-stray.json", transcript: [F.line("Ana", "on the old disk's name", at: 0)])
        #expect(await h.pass().end == .unreachable, "the volume remembered is the new one")
        #expect(try await h.keys() == [later, weekly])
        await h.close()
    }

    @Test func aDayFolderThatCannotBeListedKeepsItsRows() async throws {
        let h = try Harness()
        try three(h)
        await h.pass()
        h.folder.setListable("2026-01-05", false)
        h.folder.remove("\(later).json")
        h.folder.addFolder("2026-01-06")

        #expect(await h.pass() == LibraryIndexer.Outcome(end: .unreachable, removed: 1), "the folder that listed is still reconciled")
        #expect(try await h.keys() == [review, weekly])
        #expect(try await h.reader.status().state == .folderUnreachable)
        await h.close()
    }

    @Test func aDayFolderGoneFromTheRootIsRemoved() async throws {
        let h = try Harness()
        try three(h)
        await h.pass()
        h.folder.remove("\(later).json")   // the fake's folder goes with its last file
        #expect(await h.pass() == LibraryIndexer.Outcome(end: .finished, removed: 1))
        #expect(try await h.keys() == [review, weekly])
        #expect(try await h.reader.status().onDisk == 2)
        await h.close()
    }

    /// Another recordings folder is another library — but its rows replace the old ones only once it has listed.
    @Test func aChangedRootReplacesTheLibraryOnlyOnceItLists() async throws {
        let h = try Harness()
        try three(h)
        // The same folder spelled another way is the same root.
        #expect(await h.pass(root: URL(fileURLWithPath: "/lib/../lib/./", isDirectory: true)).read == 3)
        #expect(await h.pass() == LibraryIndexer.Outcome(end: .finished))

        let elsewhere = URL(fileURLWithPath: "/elsewhere", isDirectory: true)
        let moved = FakeLibraryFolder(root: elsewhere)
        moved.setListable("", false)
        let indexer = h.indexer(reads: LibraryFolderReads(folder: moved, calendar: F.utc))
        #expect(await indexer.reconcile(root: elsewhere, scope: .all) == LibraryIndexer.Outcome(end: .unreachable))
        #expect(try await h.keys() == [later, review, weekly], "the new folder did not list: nothing is removed")

        moved.setListable("", true)
        try moved.put("2026-02-01/100000-moved.json", transcript: [F.line("Ana", "in the new folder", at: 0)])
        #expect(await indexer.reconcile(root: elsewhere, scope: .all) == LibraryIndexer.Outcome(end: .finished, read: 1))
        #expect(try await h.keys() == ["2026-02-01/100000-moved"], "the old folder's meetings are not this library's")
        #expect(try await h.found("budget").isEmpty)
        #expect(try await h.reader.status().onDisk == 1)
        await h.close()
    }

    // MARK: - Files that cannot be read

    @Test func aFileThatWillNotParseIsListedAndNeverFound() async throws {
        let h = try Harness()
        try three(h)
        h.folder.put("2026-01-06/100000-torn.json", text: "{ \"segments\": [ budget")
        h.folder.put("2026-01-06/110000-other.json", text: "{\"budget\": true}")
        h.folder.put("2026-01-06/120000-list.json", text: "[\"budget\"]")

        #expect(await h.pass() == LibraryIndexer.Outcome(end: .finished, read: 3, failed: 3))
        let failures = try await h.reader.failures()
        #expect(failures.map(\.key.rawValue) == ["2026-01-06/100000-torn", "2026-01-06/110000-other", "2026-01-06/120000-list"])
        #expect(failures.map(\.reason) == [.notJSON, .notATranscript, .notATranscript])
        #expect(failures.allSatisfy { $0.source != nil && $0.seenAt == h.now })
        #expect(try await h.found("budget") == [weekly])
        let status = try await h.reader.status()
        #expect(status.state == .current && status.meetings == 3 && status.onDisk == 6 && status.unreadRecordings == 3)

        // Not parsed again while it is the same file…
        h.folder.forget()
        #expect(await h.pass() == LibraryIndexer.Outcome(end: .finished))
        #expect(h.folder.read.isEmpty)
        // …read again once it changes, and no longer a failure once it parses.
        try h.folder.put("2026-01-06/100000-torn.json", transcript: [F.line("Ana", "mended now", at: 0)])
        #expect(await h.pass() == LibraryIndexer.Outcome(end: .finished, read: 1))
        #expect(try await h.reader.failures().map(\.key.rawValue) == ["2026-01-06/110000-other", "2026-01-06/120000-list"])
        #expect(try await h.found("mended") == ["2026-01-06/100000-torn"])
        // A failure whose file is gone is forgotten.
        h.folder.remove("2026-01-06/110000-other.json")
        await h.pass()
        #expect(try await h.reader.failures().map(\.key.rawValue) == ["2026-01-06/120000-list"])
        await h.close()
    }

    /// A transcript that was read and is now not one: its old text must not stay searchable as if it were the file.
    @Test func anIndexedTranscriptThatNoLongerParsesLeavesTheIndex() async throws {
        let h = try Harness()
        try three(h)
        await h.pass()
        h.folder.put("\(weekly).json", text: "not json any more")
        #expect(await h.pass() == LibraryIndexer.Outcome(end: .finished, removed: 1, failed: 1))
        #expect(try await h.keys() == [later, review])
        #expect(try await h.found("budget").isEmpty)
        #expect(try await h.reader.failures().map(\.reason) == [.notJSON])
        await h.close()
    }

    /// Stat, read, parse, stat again: a file that changed in between is not written — the next pass reads it.
    @Test func aStampThatMovesDuringTheReadIsRetriedOnTheNextPass() async throws {
        let h = try Harness()
        try three(h)
        let folder = h.folder
        let changed = try F.data(F.transcript([F.line("Ana", "rewritten under the read", at: 0)]))
        let once = LibraryTestOnce()
        folder.beforeContents = { path in
            guard path.hasSuffix("100000-weekly.json"), once.take() else { return }
            folder.put("2026-01-05/100000-weekly.json", changed)
        }
        #expect(await h.pass() == LibraryIndexer.Outcome(end: .finished, read: 2, retry: 1))
        #expect(try await h.keys() == [later, review], "nothing is written from a read the file moved under")
        #expect(try await h.reader.failures().isEmpty, "and it is not a failure")
        #expect(try await h.reader.status().unreadRecordings == 1)

        #expect(await h.pass() == LibraryIndexer.Outcome(end: .finished, read: 1))
        #expect(try await h.found("rewritten") == [weekly])
        await h.close()
    }

    @Test func aTranscriptPastTheLineLimitIsListedAsPartlyRead() async throws {
        let h = try Harness()
        try h.folder.put("\(weekly).json", transcript: (0..<4).map { F.line("Ana", "word\($0)", at: Double($0) * 3) })
        #expect(await h.indexer(lineLimit: 2).reconcile(root: FakeLibraryFolder.root, scope: .all)
                == LibraryIndexer.Outcome(end: .finished, read: 1, failed: 1))
        #expect(try await h.found("word1") == [weekly])
        #expect(try await h.found("word2").isEmpty)
        #expect(try await h.reader.failures().map(\.reason) == [.partlyRead])
        h.folder.forget()
        #expect(await h.indexer(lineLimit: 2).reconcile(root: FakeLibraryFolder.root, scope: .all) == LibraryIndexer.Outcome(end: .finished))
        #expect(h.folder.read.isEmpty, "an unchanged long transcript is not read on every pass")
        await h.close()
    }

    /// A `.json` far too large to be a transcript is never read into memory: listed, and tried again when it changes.
    @Test func aFileTooLargeToBeATranscriptIsNotRead() async throws {
        let h = try Harness()
        try three(h)
        h.folder.put("2026-01-06/100000-huge.json", Data(repeating: 0x20, count: 5_000))
        let indexer = h.indexer(reads: LibraryFolderReads(folder: h.folder, calendar: F.utc, maximumBytes: 4_096))
        #expect(await indexer.reconcile(root: FakeLibraryFolder.root, scope: .all) == LibraryIndexer.Outcome(end: .finished, read: 3, failed: 1))
        #expect(!h.folder.read.contains("2026-01-06/100000-huge.json"))
        let failure = try #require(try await h.reader.failures().first)
        #expect(failure.key.rawValue == "2026-01-06/100000-huge" && failure.reason == .unreadable)
        await h.close()
    }

    // MARK: - Versions

    /// Rows made under older rules are read again: a row never keeps a rule that no longer holds.
    @Test func aNewRulesVersionReadsEveryMeetingAgain() async throws {
        let h = try Harness()
        try three(h)
        await h.pass()
        h.folder.forget()
        let next = MeetingRecord.rulesVersion + 1
        #expect(await h.indexer(rulesVersion: next).reconcile(root: FakeLibraryFolder.root, scope: .all).read == 3)
        #expect(Set(h.folder.read) == ["\(weekly).json", "\(review).json", "\(later).json"])
        h.folder.forget()
        #expect(await h.indexer(rulesVersion: next).reconcile(root: FakeLibraryFolder.root, scope: .all).read == 0)
        await h.close()
    }

    // MARK: - While Parley records

    /// Not idle: no folder is listed, no file is read, nothing is written — not even a state.
    @Test func nothingIsScannedOrWrittenWhileTheGateIsClosed() async throws {
        let h = try Harness()
        try three(h)
        h.gate.set(false)
        #expect(await h.pass() == LibraryIndexer.Outcome(end: .paused))
        #expect(h.folder.listed.isEmpty && h.folder.read.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: LibraryDatabase.url(in: h.scratch).path), "the index was not even opened")
        await h.close()
    }

    /// A recording that starts during a pass: the pass stops after the file it is on and says what is left.
    @Test func aPassStopsAfterTheFileItIsOnWhenTheGateCloses() async throws {
        let h = try Harness()
        try three(h)
        let gate = h.gate
        h.folder.beforeContents = { _ in gate.set(false) }
        #expect(await h.pass() == LibraryIndexer.Outcome(end: .paused, read: 1))
        #expect(try await h.keys() == [later], "the newest was being read; it is finished, the others wait")
        let status = try await h.reader.status()
        #expect(status.state == .building && status.onDisk == 3 && status.unreadRecordings == 2)

        h.folder.beforeContents = nil
        h.gate.set(true)
        #expect(await h.pass() == LibraryIndexer.Outcome(end: .finished, read: 2))
        #expect(try await h.reader.status().state == .current)
        await h.close()
    }

    /// A listing can take seconds on a slow share, and a recording can start meanwhile: the gate is asked again before
    /// anything is written. Here it closes while the root lists — the index is not even opened.
    @Test func aRecordingThatStartsWhileTheRootListsWritesNothing() async throws {
        let h = try Harness()
        try three(h)
        let gate = h.gate
        h.folder.beforeNames = { path in if path == FakeLibraryFolder.root.path { gate.set(false) } }
        #expect(await h.pass() == LibraryIndexer.Outcome(end: .paused))
        #expect(h.folder.listed == [FakeLibraryFolder.root.path], "no day folder was listed after it")
        #expect(!FileManager.default.fileExists(atPath: LibraryDatabase.url(in: h.scratch).path))
        await h.close()
    }

    /// The same for a root that does not list: "the folder did not answer" is a write too.
    @Test func aRecordingThatStartsWhileAnUnreachableRootListsWritesNothing() async throws {
        let h = try Harness()
        try three(h)
        h.folder.setListable("", false)
        let gate = h.gate
        h.folder.beforeNames = { _ in gate.set(false) }
        #expect(await h.pass().read == 0)
        #expect(!FileManager.default.fileExists(atPath: LibraryDatabase.url(in: h.scratch).path))
        await h.close()
    }

    /// It closes while the first day folder lists: the next is not listed.
    @Test func aRecordingThatStartsWhileADayFolderListsStopsTheListing() async throws {
        let h = try Harness()
        try three(h)
        await h.pass()
        h.folder.forget()
        let gate = h.gate
        h.folder.beforeNames = { path in if path.hasSuffix("2026-01-06") { gate.set(false) } }
        #expect(await h.pass() == LibraryIndexer.Outcome(end: .paused))
        #expect(h.folder.listed == [FakeLibraryFolder.root.path, "/lib/2026-01-06"])
        await h.close()
    }

    /// It closes while the LAST day folder lists: what the listing found is not acted on — no row is removed.
    @Test func aRecordingThatStartsDuringTheListingRemovesNothing() async throws {
        let h = try Harness()
        try three(h)
        await h.pass()
        h.folder.remove("\(review).json")
        let gate = h.gate
        h.folder.beforeNames = { path in if path.hasSuffix("2026-01-05") { gate.set(false) } }
        #expect(await h.pass() == LibraryIndexer.Outcome(end: .paused))
        #expect(try await h.keys() == [later, review, weekly], "the row waits for the return to idle")

        h.folder.beforeNames = nil
        h.gate.set(true)
        #expect(await h.pass() == LibraryIndexer.Outcome(end: .finished, removed: 1))
        await h.close()
    }

    /// It closes while the last file is read: that file is finished, and the pass does not go on to say "up to date".
    @Test func aRecordingThatStartsDuringTheLastFileLeavesThePassUnfinished() async throws {
        let h = try Harness()
        try three(h)
        let gate = h.gate
        h.folder.beforeContents = { path in if path.contains("100000-weekly") { gate.set(false) } }
        #expect(await h.pass() == LibraryIndexer.Outcome(end: .paused, read: 3))
        let status = try await h.reader.status()
        #expect(status.state == .building && status.checkedAt == nil && status.meetings == 3)
        await h.close()
    }

    // MARK: - A folder that does not answer

    /// A hung share: the read is bounded, the pass ends, the rows stay. Nothing retries on a timer.
    @Test func aFolderReadThatHangsEndsThePass() async throws {
        let h = try Harness()
        try three(h)
        await h.pass()
        let hang = DispatchSemaphore(value: 0)
        let hung = FolderReads(label: "eu.fmasi.parley.library-reads.test-hang", beforeEachRead: { _ in hang.wait() })
        let indexer = h.indexer(reads: LibraryFolderReads(folder: h.folder, reads: hung, listSeconds: 0.2, parseSeconds: 0.2, calendar: F.utc))
        #expect(await indexer.reconcile(root: FakeLibraryFolder.root, scope: .all) == LibraryIndexer.Outcome(end: .unreachable))
        hang.signal()
        #expect(try await h.keys() == [later, review, weekly])
        #expect(try await h.reader.status().state == .folderUnreachable)
        await h.close()
    }

    /// The folder lists and then one transcript does not come back (a file on a share that went away mid-pass): the pass
    /// ends there, unreachable, instead of going on to call the index current.
    @Test func aTranscriptReadThatHangsEndsThePass() async throws {
        let h = try Harness()
        try three(h)
        let hang = DispatchSemaphore(value: 0)
        h.folder.beforeContents = { _ in hang.wait() }
        let indexer = h.indexer(reads: LibraryFolderReads(folder: h.folder, listSeconds: 10, parseSeconds: 0.2, calendar: F.utc))
        #expect(await indexer.reconcile(root: FakeLibraryFolder.root, scope: .all) == LibraryIndexer.Outcome(end: .unreachable))
        for _ in 0..<6 { hang.signal() }
        let status = try await h.reader.status()
        #expect(status.state == .folderUnreachable && status.meetings == 0 && status.checkedAt == nil)
        await h.close()
    }

    // MARK: - Threads

    /// The main thread never waits on the folder or the database: every folder call is on the library's read queue.
    @MainActor @Test func theFolderIsOnlyTouchedOnTheLibrarysReadQueue() async throws {
        let h = try Harness()
        try three(h)
        await h.pass()
        #expect(h.folder.callsOnMain == 0)
        #expect(!h.folder.queueLabels.isEmpty)
        #expect(h.folder.queueLabels.allSatisfy { $0.hasPrefix("eu.fmasi.parley.library-reads") }, "\(h.folder.queueLabels)")
        let label = try await h.index.perform { _ in LibraryFixture.queueLabel }
        #expect(label == "eu.fmasi.parley.library-db")
        let onMain = try await h.index.perform { _ in Thread.isMainThread }
        #expect(!onMain)
        await h.close()
    }

    // MARK: - On disk

    /// The production seam, on a real folder: list, stat, read.
    @Test func aRealFolderIsIndexedThroughTheDiskSeam() async throws {
        let h = try Harness()
        let root = try F.temporaryFolder("library-root")
        defer { try? FileManager.default.removeItem(at: root) }
        let day = root.appendingPathComponent("2026-01-05", isDirectory: true)
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        try F.data(F.transcript([F.line("Ana", "on a real disk", at: 0)], recordedAt: Date(timeIntervalSince1970: 1_767_607_200)))
            .write(to: day.appendingPathComponent("100000-weekly.json"))
        try Data("Summary on disk.".utf8).write(to: day.appendingPathComponent("100000-weekly-summary.md"))
        try Data("{}".utf8).write(to: day.appendingPathComponent("session.json"))

        let indexer = h.indexer(reads: LibraryFolderReads(folder: DiskLibraryFolder()))
        #expect(DiskLibraryFolder().volumeIdentity(of: root)?.isEmpty == false, "the disk says which volume the folder is on")
        #expect(DiskLibraryFolder().volumeIdentity(of: root) == DiskLibraryFolder().volumeIdentity(of: day))
        #expect(await indexer.reconcile(root: root, scope: .all) == LibraryIndexer.Outcome(end: .finished, read: 1))
        #expect(try await h.found("disk") == [weekly])
        let detail = try #require(try await h.reader.meeting(try F.key(weekly)).value)
        #expect(detail.source == SourceStamp.read(path: day.appendingPathComponent("100000-weekly.json").path))
        #expect(detail.listing.startedAt == Date(timeIntervalSince1970: 1_767_607_200))
        #expect(detail.listing.hasSummary)
        #expect(await indexer.reconcile(root: root, scope: .all) == LibraryIndexer.Outcome(end: .finished))

        try FileManager.default.removeItem(at: root)
        #expect(await indexer.reconcile(root: root, scope: .all).end == .unreachable)
        #expect(try await h.keys() == [weekly], "the folder is gone: the library keeps what it read")
        await h.close()
    }

    /// A trigger names a day folder: only it is listed and reconciled.
    @Test func aScopedPassListsOnlyItsDayFolder() async throws {
        let h = try Harness()
        try three(h)
        await h.pass()
        h.folder.forget()
        try h.folder.put("2026-01-06/100000-new.json", transcript: [F.line("Ana", "a new one", at: 0)])
        h.folder.remove("\(review).json")   // not asked about: stays until its folder is

        #expect(await h.pass(.days(["2026-01-06"])) == LibraryIndexer.Outcome(end: .finished, read: 1))
        #expect(h.folder.listed == [FakeLibraryFolder.root.path, FakeLibraryFolder.root.appendingPathComponent("2026-01-06").path])
        #expect(try await h.keys() == ["2026-01-06/100000-new", later, review, weekly])
        #expect(try await h.reader.status().onDisk == 4, "the other folder's count is as it was last listed")
        #expect(await h.pass(.days(["2026-01-05"])) == LibraryIndexer.Outcome(end: .finished, removed: 1))
        #expect(try await h.reader.status().onDisk == 3)
        await h.close()
    }

    /// A pass over one day folder says nothing of the others (#152 PR 5 review): after a full pass a day folder did not
    /// answer, the library is not "current" because another day listed since, and `checked_at` stays the last full check.
    @Test func aScopedPassNeverSaysTheLibraryIsCurrentWhenAFullPassDidNotFinish() async throws {
        let h = try Harness()
        try three(h)
        await h.pass()
        let lastFullCheck = h.now
        h.now = lastFullCheck.addingTimeInterval(60)
        h.folder.setListable("2026-01-05", false)
        #expect(await h.pass().end == .unreachable)

        try h.folder.put("2026-01-06/100000-new.json", transcript: [F.line("Ana", "a new one", at: 0)])
        h.now = lastFullCheck.addingTimeInterval(120)
        #expect(await h.pass(.days(["2026-01-06"])) == LibraryIndexer.Outcome(end: .finished, read: 1))
        var status = try await h.reader.status()
        #expect(status.state == .folderUnreachable, "the day folder that did not answer has not been listed since")
        #expect(status.checkedAt == lastFullCheck)

        h.folder.setListable("2026-01-05", true)
        h.now = lastFullCheck.addingTimeInterval(180)
        #expect(await h.pass().end == .finished)
        status = try await h.reader.status()
        #expect(status.state == .current && status.checkedAt == h.now, "a full pass that finished says so")
        await h.close()
    }

    /// A day folder's pass over a current library leaves it current — the "building" it says while it reads is undone —
    /// and only a full pass moves `checked_at`.
    @Test func aScopedPassKeepsACurrentLibraryCurrentAndTheLastFullCheck() async throws {
        let h = try Harness()
        try three(h)
        await h.pass()
        let lastFullCheck = h.now
        h.now = lastFullCheck.addingTimeInterval(60)
        try h.folder.put("2026-01-06/100000-new.json", transcript: [F.line("Ana", "a new one", at: 0)])
        #expect(await h.pass(.days(["2026-01-06"])) == LibraryIndexer.Outcome(end: .finished, read: 1))
        let status = try await h.reader.status()
        #expect(status.state == .current)
        #expect(status.checkedAt == lastFullCheck, "a day folder is not a check of the whole folder")
        await h.close()
    }
}

/// True once.
final class LibraryTestOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false
    func take() -> Bool { lock.withLock { if taken { return false }; taken = true; return true } }
}
