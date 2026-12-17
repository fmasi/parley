import Foundation
import Testing
@testable import TranscriberCore

/// The library index's file (#152): the system SQLite must have full-text search, the schema and its version, a meeting
/// replaced whole or not at all, the rowid ranges that make "one meeting's lines" a range, and what happens to a file
/// that is corrupt, older, newer or absent. Every database lives in a temporary folder; synthetic transcripts only.
@Suite struct LibraryDatabaseTests {

    private typealias F = LibraryFixture

    private func folder() throws -> URL { try F.temporaryFolder("library-db") }

    private func call() -> [LabeledSegment] {
        [F.line("Ana", "the budget is approved", at: 0, for: 4),
         F.line("Ana", "noise", at: 5, filtered: true),
         F.line("Local Speaker 1", "good news", at: 7, source: "local")]
    }

    private func tables(_ database: LibraryDatabase) throws -> Set<String> {
        Set(try database.query("SELECT name FROM sqlite_master WHERE type = 'table'") { $0.text(0) })
    }

    private func lineTexts(_ database: LibraryDatabase) throws -> [String] {
        try database.query("SELECT text FROM line_fts ORDER BY rowid") { $0.text(0) }
    }

    // MARK: - Full-text search in the system SQLite

    /// The spec's unverified point: the index needs FTS5 in the SQLite the system ships (confirmed on macOS 27's 3.54.0;
    /// macOS 15's is what CI and older Macs answer for). Two checks: the build option, and a real FTS5 table. A system
    /// SQLite without it fails here by name, never as an unexplained search error.
    @Test func theSystemSQLiteHasFullTextSearch() throws {
        #expect(LibraryDatabase.compiledWithFTS5, "the system SQLite (\(LibraryDatabase.sqliteVersion)) was built without ENABLE_FTS5")
        #expect(LibraryDatabase.sqliteVersionNumber >= 3_027_000, "remove_diacritics 2 needs SQLite 3.27; this is \(LibraryDatabase.sqliteVersion)")
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try F.database(in: folder)
        #expect(database.searchAvailable, "an FTS5 table could not be made in SQLite \(LibraryDatabase.sqliteVersion)")
        try database.replace(try F.entry("2026-01-05/100000-café", [F.line("Ana", "Crème brûlée for José", at: 0)]), indexedAt: F.indexedAt)
        let found = try database.query("SELECT text FROM line_fts WHERE line_fts MATCH ?", [.text("\"creme\" \"jose\"")]) { $0.text(0) }
        #expect(found == ["Crème brûlée for José"], "the tokenizer folds accents (unicode61 remove_diacritics 2)")
    }

    // MARK: - The file

    @Test func aNewIndexHasItsSchemaItsVersionAndWriteAheadLogging() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try F.database(in: folder)
        #expect(LibraryDatabase.schemaVersion >= 1)
        #expect(try database.query("PRAGMA user_version") { $0.int(0) } == [Int64(LibraryDatabase.schemaVersion)])
        #expect(try database.query("PRAGMA journal_mode") { $0.text(0) } == ["wal"])
        #expect(try tables(database).isSuperset(of: ["meta", "meetings", "meeting_people", "folders", "failures", "line_fts", "meeting_fts"]))
        #expect(!database.wasRebuilt)
        #expect(database.url.lastPathComponent == "library-index.sqlite")
    }

    /// 0600: the index holds the visible text of every transcript, outside the Documents privacy gate.
    @Test func theIndexAndItsLogAreReadableByTheUserOnly() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try F.database(in: folder)
        defer { database.close() }   // open until the end: closing the last connection removes the log
        try database.replace(try F.entry("2026-01-05/100000-weekly", call()), indexedAt: F.indexedAt)
        for name in ["library-index.sqlite", "library-index.sqlite-wal"] {
            let attributes = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(name).path)
            #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600, "\(name)")
        }
    }

    /// The app's index is in Application Support — of the throwaway home here, and no test ever makes it.
    /// The index is a plaintext copy of every transcript that Parley can rebuild: it stays out of Time Machine and
    /// every other backup, write-ahead files included (the newest text is in the log).
    @Test func theIndexAndItsLogAreExcludedFromBackup() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try F.database(in: folder)
        defer { database.close() }
        try database.replace(try F.entry("2026-01-05/100000-weekly", call()), indexedAt: F.indexedAt)
        for suffix in ["", "-wal", "-shm"] {
            let file = URL(fileURLWithPath: LibraryDatabase.url(in: folder).path + suffix)
            #expect(FileManager.default.fileExists(atPath: file.path), "\(suffix) is there to check")
            #expect(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true, "\(suffix) would be backed up")
        }
    }

    /// The write-ahead files go first: a crash between the unlinks must never leave an old log beside a new index.
    @Test func theLogIsDeletedBeforeTheIndex() throws {
        let url = URL(fileURLWithPath: "/nowhere/library-index.sqlite")
        var removed: [String] = []
        LibraryDatabase.deleteFiles(at: url) { removed.append($0) }
        #expect(removed == ["/nowhere/library-index.sqlite-wal", "/nowhere/library-index.sqlite-shm", "/nowhere/library-index.sqlite"])

        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try F.database(in: folder)
        try database.replace(try F.entry("2026-01-05/100000-weekly", call()), indexedAt: F.indexedAt)
        LibraryDatabase.deleteFiles(at: LibraryDatabase.url(in: folder))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        database.close()
    }

    /// A query far past its bound is cut off, says so, and leaves the connection usable and unbounded. (The query is
    /// long, not endless: were the bound to fail, this test fails — it does not hang the suite.)
    @Test func aQueryPastItsBoundIsCutOff() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try F.database(in: folder)
        let endless = "WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n WHERE x < 40000000) SELECT count(*) FROM n"
        let started = Date()
        #expect(throws: LibraryDatabase.Failure.tookTooLong) {
            try database.bounded(seconds: 0.05) { try database.query(endless) { $0.int(0) } }
        }
        #expect(Date().timeIntervalSince(started) < 2, "cut off at its bound, not run to its end")
        #expect(try database.query("SELECT count(*) FROM meetings") { $0.int(0) } == [0], "the connection is usable, and in no transaction")
        try database.transaction { try database.setMeta(.root, "/after") }
        // Past its bound, the next statement of the same bounded work does not start either.
        #expect(throws: LibraryDatabase.Failure.tookTooLong) {
            try database.bounded(seconds: -1) { try database.query("SELECT 1") { $0.int(0) } }
        }
        let finite = "WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n WHERE x < 300000) SELECT count(*) FROM n"
        #expect(try database.query(finite) { $0.int(0) } == [300_000], "outside a bound nothing is cut off")
        #expect(try database.bounded(seconds: 60) { try database.query("SELECT 7") { $0.int(0) } } == [7])
    }

    @Test func theDefaultIndexIsInApplicationSupportAndNoTestTouchesIt() {
        let path = LibraryDatabase.defaultURL.path
        #expect(path.hasSuffix("/Library/Application Support/Parley/library-index.sqlite"))
        #expect(path.hasPrefix(NSHomeDirectory() + "/"))
        #expect(!FileManager.default.fileExists(atPath: path), "a test wrote the default index")
        #expect(LibraryDatabase.url(in: URL(fileURLWithPath: "/data", isDirectory: true)).path == "/data/library-index.sqlite")
    }

    // MARK: - Replacing a meeting

    @Test func aMeetingIsReplacedWhole() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try F.database(in: folder)
        try database.replace(try F.entry("2026-01-05/100000-weekly", call(), summary: "# Budget\nApproved."), indexedAt: F.indexedAt)
        let id = try database.query("SELECT id FROM meetings") { $0.int(0) }
        #expect(try lineTexts(database) == ["the budget is approved", "good news"], "visible lines only")

        try database.replace(try F.entry("2026-01-05/100000-weekly", [F.line("Marc", "a new line", at: 0)]), indexedAt: F.indexedAt)
        #expect(try database.query("SELECT id FROM meetings") { $0.int(0) } == id, "the same row: one meeting")
        #expect(try lineTexts(database) == ["a new line"])
        #expect(try database.query("SELECT label FROM meeting_people") { $0.text(0) } == ["Marc"])
        #expect(try database.query("SELECT has_summary, summary IS NULL FROM meetings") { [$0.int(0), $0.int(1)] } == [[0, 1]])
        #expect(try database.query("SELECT count(*) FROM meeting_fts") { $0.int(0) } == [1])
    }

    /// One transaction: a replace that fails half way (here: two lines with one number) leaves the meeting as it was.
    @Test func aReplaceThatFailsLeavesTheOldRows() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try F.database(in: folder)
        try database.replace(try F.entry("2026-01-05/100000-weekly", call(), summary: "Approved."), indexedAt: F.indexedAt)

        let good = try F.record("2026-01-05/100000-weekly", [F.line("Marc", "first", at: 0), F.line("Marc", "second", at: 3)])
        let clash = MeetingRecord.Line(ordinal: 0, start: 3, end: 5, speaker: "Marc", source: "remote", text: "second")
        let broken = MeetingRecord(key: good.key, name: good.name, startedAt: good.startedAt, durationSeconds: 5, language: "en",
                                   lines: [good.lines[0], clash], hiddenLineCount: 0, people: good.people, qualityLine: nil,
                                   audio: good.audio, disclosure: nil)
        #expect(throws: (any Error).self) {
            try database.replace(LibraryEntry(record: broken, source: SourceStamp(size: 9, modifiedNanoseconds: 9), summary: nil),
                                 indexedAt: F.indexedAt)
        }
        #expect(try lineTexts(database) == ["the budget is approved", "good news"])
        #expect(try database.query("SELECT label FROM meeting_people ORDER BY position") { $0.text(0) } == ["Ana", "Local Speaker 1"])
        #expect(try database.query("SELECT json_size, has_summary FROM meetings") { [$0.int(0), $0.int(1)] } == [[100, 1]])
        // The connection is still usable: the failed transaction was rolled back, not left open.
        try database.replace(try F.entry("2026-01-06/100000", [F.line("Ana", "next day", at: 0)]), indexedAt: F.indexedAt)
        #expect(try database.query("SELECT count(*) FROM meetings") { $0.int(0) } == [2])
    }

    /// A line's rowid is its meeting's id times the line limit plus its number in the transcript: one meeting's lines are
    /// a range, and removing a meeting never touches another's.
    @Test func aMeetingsLinesAreARangeOfRowids() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try F.database(in: folder)
        try database.replace(try F.entry("2026-01-05/100000-weekly", call()), indexedAt: F.indexedAt)
        try database.replace(try F.entry("2026-01-06/100000-other", [F.line("Marc", "another meeting", at: 0)]), indexedAt: F.indexedAt)
        let ids = try database.query("SELECT id FROM meetings ORDER BY key") { $0.int(0) }
        let limit = Int64(LibraryDatabase.lineLimit)
        #expect(limit == 1_000_000)
        #expect(try database.query("SELECT rowid FROM line_fts ORDER BY rowid") { $0.int(0) }
                == [ids[0] * limit, ids[0] * limit + 2, ids[1] * limit], "the hidden line keeps its number")

        try database.remove(try F.key("2026-01-05/100000-weekly"))
        #expect(try lineTexts(database) == ["another meeting"])
        #expect(try database.query("SELECT label FROM meeting_people") { $0.text(0) } == ["Marc"])
        #expect(try database.query("SELECT count(*) FROM meeting_fts") { $0.int(0) } == [1])
        #expect(try database.query("SELECT key FROM meetings") { $0.text(0) } == ["2026-01-06/100000-other"])
    }

    /// Past the line limit a line's rowid would be the next meeting's: the transcript is read up to the limit and listed
    /// as partly read, never silently cut.
    @Test func aTranscriptPastTheLineLimitIsPartlyReadAndSaysSo() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try F.database(in: folder)
        let long = (0..<5).map { F.line("Ana", "line \($0)", at: Double($0) * 3) }
        try database.replace(try F.entry("2026-01-05/100000-long", long), indexedAt: F.indexedAt, lineLimit: 3)
        #expect(try lineTexts(database) == ["line 0", "line 1", "line 2"])
        let failures = try database.failures()
        #expect(failures.map(\.reason) == [.partlyRead])
        #expect(failures.first?.key.rawValue == "2026-01-05/100000-long")
        // Read whole again, the note goes.
        try database.replace(try F.entry("2026-01-05/100000-long", Array(long.prefix(2))), indexedAt: F.indexedAt, lineLimit: 3)
        #expect(try database.failures().isEmpty)
    }

    /// The stored person fold is `MeetingRecord.Person.fold`: what the person filter compares.
    @Test func eachPersonIsStoredWithTheirFoldedName() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try F.database(in: folder)
        try database.replace(try F.entry("2026-01-05/100000", [F.line("José  Álvarez", "hola", at: 0), F.line("Søren", "hej", at: 3),
                                                              F.line("Remote Speaker 2", "hi", at: 6)]), indexedAt: F.indexedAt)
        let rows = try database.query("SELECT label, folded, named FROM meeting_people ORDER BY position") { "\($0.text(0))|\($0.text(1))|\($0.int(2))" }
        #expect(rows == ["José  Álvarez|jose alvarez|1", "Søren|soren|1", "Remote Speaker 2|remote speaker 2|0"])
    }

    // MARK: - A file that cannot be used

    @Test func theWriterDeletesACorruptFileAndStartsAgainAReaderOnlyReportsIt() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = LibraryDatabase.url(in: folder)
        try Data(repeating: 0x5A, count: 8_192).write(to: url)

        #expect(throws: LibraryDatabase.Failure.self) { try LibraryDatabase(url: url, access: .readOnly) }
        #expect(try Data(contentsOf: url).count == 8_192, "a reader never deletes or repairs the index")

        let opened = try LibraryDatabase.openForWriting(url: url)
        #expect(opened.replacedFile, "the corrupt file was deleted and a new index made")
        try opened.database.replace(try F.entry("2026-01-05/100000-weekly", call()), indexedAt: F.indexedAt)
        #expect(try lineTexts(opened.database).count == 2)
        opened.database.close()
        #expect(try LibraryDatabase.openForWriting(url: url).replacedFile == false, "a good file is kept")
    }

    /// Busy is not broken: an index another connection is writing to is left alone, never deleted for it. (Deleting it
    /// would cost every transcript read again — and here, the other connection's file.)
    @Test func aBusyIndexIsNotThrownAway() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = LibraryDatabase.url(in: folder)
        let holder = try LibraryDatabase(url: url, access: .readWrite)
        try holder.replace(try F.entry("2026-01-05/100000-weekly", call()), indexedAt: F.indexedAt)
        try holder.transaction {
            try holder.run("UPDATE meetings SET name = 'held'")
            // Another schema version would rebuild — a write, which the open transaction refuses.
            #expect(throws: LibraryDatabase.Failure.self) {
                try LibraryDatabase.openForWriting(url: url, schemaVersion: LibraryDatabase.schemaVersion + 1, busyTimeoutMilliseconds: 50)
            }
        }
        #expect(try holder.query("SELECT name FROM meetings") { $0.text(0) } == ["held"])
        holder.close()
        let reader = try LibraryDatabase(url: url, access: .readOnly)
        #expect(try reader.query("SELECT name FROM meetings") { $0.text(0) } == ["held"], "the file is the one that was written")
    }

    @Test func aReaderNeverCreatesTheIndex() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = LibraryDatabase.url(in: folder)
        #expect(throws: LibraryDatabase.Failure.missing) { try LibraryDatabase(url: url, access: .readOnly) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func aReaderCannotWrite() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try F.database(in: folder).close()
        let reader = try LibraryDatabase(url: LibraryDatabase.url(in: folder), access: .readOnly)
        #expect(throws: (any Error).self) {
            try reader.replace(try F.entry("2026-01-05/100000-weekly", call()), indexedAt: F.indexedAt)
        }
        #expect(try reader.query("SELECT count(*) FROM meetings") { $0.int(0) } == [0])
    }

    /// A reader on its own connection sees the index as it was before a write in progress, and the new rows once it commits.
    @Test func aSecondConnectionReadsWhileAMeetingIsBeingReplaced() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let writer = try F.database(in: folder)
        try writer.replace(try F.entry("2026-01-05/100000-weekly", call()), indexedAt: F.indexedAt)
        let reader = try LibraryDatabase(url: writer.url, access: .readOnly)

        try writer.transaction {
            try writer.run("DELETE FROM line_fts")
            try writer.run("UPDATE meetings SET name = 'half way'")
            #expect(try lineTexts(reader) == ["the budget is approved", "good news"], "the reader is not blocked and sees the old rows")
            #expect(try reader.query("SELECT name FROM meetings") { $0.text(0) } == ["weekly"])
        }
        #expect(try lineTexts(reader).isEmpty)
        #expect(try reader.query("SELECT name FROM meetings") { $0.text(0) } == ["half way"])
    }

    // MARK: - Versions

    /// A schema change rebuilds inside the file: the rows made under the old schema go, the file stays (readers keep a
    /// consistent database), and the reconcile reads everything again.
    @Test func anotherSchemaVersionRebuildsTheIndexInPlace() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = LibraryDatabase.url(in: folder)
        let old = try LibraryDatabase(url: url, access: .readWrite, schemaVersion: 1)
        try old.replace(try F.entry("2026-01-05/100000-weekly", call()), indexedAt: F.indexedAt)
        try old.setMeta(.root, "/lib")
        old.close()
        let inode = try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber

        let new = try LibraryDatabase(url: url, access: .readWrite, schemaVersion: 2)
        #expect(new.wasRebuilt)
        #expect(try new.query("PRAGMA user_version") { $0.int(0) } == [2])
        #expect(try new.query("SELECT count(*) FROM meetings") { $0.int(0) } == [0])
        #expect(try lineTexts(new).isEmpty)
        #expect(try new.meta(.root) == nil)
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber == inode, "rebuilt in place, not deleted")
        new.close()

        // And back: an older Parley opening a newer index rebuilds too. It is a cache.
        let back = try LibraryDatabase(url: url, access: .readWrite, schemaVersion: 1)
        #expect(back.wasRebuilt)
        #expect(try back.query("PRAGMA user_version") { $0.int(0) } == [1])
    }

    /// The MCP server opens the index per call and never migrates it: a schema it does not know is an error it can name.
    @Test func aReaderRefusesASchemaItDoesNotKnow() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = LibraryDatabase.url(in: folder)
        try LibraryDatabase(url: url, access: .readWrite, schemaVersion: 2).close()
        #expect(throws: LibraryDatabase.Failure.newerSchema(2)) { try LibraryDatabase(url: url, access: .readOnly, schemaVersion: 1) }
        #expect(throws: LibraryDatabase.Failure.olderSchema(2)) { try LibraryDatabase(url: url, access: .readOnly, schemaVersion: 3) }
        #expect(try LibraryDatabase(url: url, access: .readOnly, schemaVersion: 2).query("PRAGMA user_version") { $0.int(0) } == [2])
    }

    // MARK: - No full-text search

    /// A system SQLite without FTS5 (probed at open): the list works, search says it is unavailable — never an empty
    /// result that reads as "nothing matches".
    @Test func withoutFullTextSearchTheListWorksAndSearchSaysItIsUnavailable() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = LibraryDatabase.url(in: folder)
        let database = try LibraryDatabase(url: url, access: .readWrite, hasFTS5: { _ in false })
        #expect(!database.searchAvailable)
        #expect(try tables(database).isDisjoint(with: ["line_fts", "meeting_fts"]))
        try database.replace(try F.entry("2026-01-05/100000-weekly", call()), indexedAt: F.indexedAt)

        #expect(try database.list(MeetingListRequest()).meetings.map(\.title) == ["weekly"])
        #expect(try database.status().searchAvailable == false)
        #expect(throws: MeetingLibraryError.searchUnavailable) { try database.search(MeetingSearchRequest(query: "budget")) }
        #expect(throws: MeetingLibraryError.searchUnavailable) {
            try database.lines(MeetingLinesRequest(key: try F.key("2026-01-05/100000-weekly")))
        }
        database.close()

        // A reader of that file says the same, and a writer that has FTS5 rebuilds the index with its text.
        #expect(try LibraryDatabase(url: url, access: .readOnly).searchAvailable == false)
        let again = try LibraryDatabase(url: url, access: .readWrite)
        #expect(again.searchAvailable && again.wasRebuilt)
        #expect(try tables(again).isSuperset(of: ["line_fts", "meeting_fts"]))
        #expect(try again.query("SELECT count(*) FROM meetings") { $0.int(0) } == [0], "rows without their text are read again")
    }
}
