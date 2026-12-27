import Darwin
import Foundation
import SQLite3

/// One meeting as the indexer hands it to the index (#152): its record, the stamp of the transcript it was read from, and
/// its summary when one sits beside it.
public struct LibraryEntry: Sendable {
    public struct Summary: Sendable {
        public let stamp: SourceStamp
        public let markdown: String

        public init(stamp: SourceStamp, markdown: String) {
            self.stamp = stamp
            self.markdown = markdown
        }
    }

    public let record: MeetingRecord
    public let source: SourceStamp
    public let summary: Summary?

    public init(record: MeetingRecord, source: SourceStamp, summary: Summary?) {
        self.record = record
        self.source = source
        self.summary = summary
    }
}

/// One connection to the library index (#152): `library-index.sqlite` in Application Support, a CACHE of what the
/// recordings folder holds — the visible text of every transcript and summary, so the Meetings window can search and
/// the MCP server never has to read the folder. Safe to delete: the next reconcile reads everything again.
///
/// SQLite from the system (`libsqlite3`), nothing newer than 3.27. Full-text search is FTS5, which the system build must
/// have been compiled with: it is probed at every open (`searchAvailable`) and `LibraryDatabaseTests` fails by name on a
/// system without it. Without FTS5 the list still works and `search` / `lines` throw
/// `MeetingLibraryError.searchUnavailable` (the lines' text lives only in the FTS table).
///
/// Synchronous, and one thread at a time (the system SQLite is built `THREADSAFE=2`): never used directly from the main
/// actor or the cooperative pool — `LibraryIndexConnection` confines each connection to a serial queue of its own.
///
/// - Write-ahead log, `synchronous=NORMAL` (a cache), `busy_timeout` 2 s, file mode 0600.
/// - `PRAGMA user_version` is `schemaVersion`. A writer that finds another version rebuilds INSIDE the file, in one
///   transaction, so a reader on another connection keeps a consistent database; only a file that cannot be opened is
///   deleted (`openForWriting`). A reader never creates, migrates or deletes anything.
/// - A line's rowid is `meeting id × lineLimit + ordinal`: one meeting's lines are a range of rowids, and the line before
///   or after a hit is a range query. `line_fts` is the only copy of the text.
public final class LibraryDatabase {

    /// Bump whenever the tables change, or anything stored that `MeetingRecord.rulesVersion` does not cover: the
    /// tokenizer, the rowid scheme, `MeetingRecord.Person.fold` (stored beside each label), `storageForm`. A writer
    /// rebuilds an index of another version in place; a reader refuses it.
    /// 2: the `screenshots` and `marks` tables (#209).
    public static let schemaVersion = 2
    public static let fileName = "library-index.sqlite"
    /// Lines per meeting the rowid scheme has room for. A transcript with more is indexed up to it and listed as partly read.
    public static let lineLimit = 1_000_000
    static let busyTimeoutMilliseconds: Int32 = 2_000

    /// The index in a data directory (the app passes `AppPaths.dataDirectory`).
    public static func url(in dataDirectory: URL) -> URL {
        dataDirectory.appendingPathComponent(fileName, isDirectory: false)
    }

    /// `~/Library/Application Support/Parley/library-index.sqlite`, as a path only: nothing is created or migrated by
    /// asking (the MCP server must never trigger `AppPaths.dataDirectory`'s legacy migration).
    public static var defaultURL: URL { url(in: AppPaths.defaultPreferredDirectory()) }

    public enum Access: Sendable { case readWrite, readOnly }

    public enum Failure: Error, Equatable {
        /// There is no index file, or it is an empty file with no schema yet.
        case missing
        /// The index was written by a newer Parley (its `user_version`).
        case newerSchema(Int)
        /// The index was written by an older Parley and this connection may not rebuild it.
        case olderSchema(Int)
        /// SQLite's own error. The message can quote a query: never logged `.public`.
        case sqlite(code: Int32, message: String)

        /// The work ran past its bound (`bounded`) and was cut off.
        case tookTooLong

        /// The file is not a database, or is a damaged one.
        public var isCorruption: Bool {
            if case .sqlite(let code, _) = self { return [SQLITE_CORRUPT, SQLITE_NOTADB].contains(code & 0xFF) }
            return false
        }

        /// The file itself is the problem, and starting a new one is the way out. Never a busy or locked database, a full
        /// disk or a permission: those pass, and the index they would cost is every transcript read again.
        var fileIsUnusable: Bool { isCorruption }
    }

    public enum Value {
        case integer(Int64), real(Double), text(String), null

        static func optional(_ text: String?) -> Value { text.map(Value.text) ?? .null }
        static func optional(_ number: Int64?) -> Value { number.map(Value.integer) ?? .null }
        static func optional(_ date: Date?) -> Value { date.map { .real($0.timeIntervalSince1970) } ?? .null }
        static func optional(_ number: Double?) -> Value { number.map(Value.real) ?? .null }
    }

    /// One result row. Valid only inside the closure it is handed to.
    struct Row {
        fileprivate let statement: OpaquePointer

        func isNull(_ column: Int32) -> Bool { sqlite3_column_type(statement, column) == SQLITE_NULL }
        func int(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
        func double(_ column: Int32) -> Double { sqlite3_column_double(statement, column) }
        func text(_ column: Int32) -> String { sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "" }
        func optionalText(_ column: Int32) -> String? { isNull(column) ? nil : text(column) }
        func optionalInt(_ column: Int32) -> Int64? { isNull(column) ? nil : int(column) }
        func optionalDate(_ column: Int32) -> Date? { isNull(column) ? nil : Date(timeIntervalSince1970: double(column)) }
        func optionalDouble(_ column: Int32) -> Double? { isNull(column) ? nil : double(column) }
    }

    public let url: URL
    public let access: Access
    /// Whether FTS5 is there (probed at open) and the index has its text tables: `search` and `lines` need it.
    public private(set) var searchAvailable = false
    /// Whether this open found an index of another schema (or without its text tables) and rebuilt it in place.
    public private(set) var wasRebuilt = false

    private var handle: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]
    private var inTransaction = false
    /// When the bounded work under way must have ended; nil outside `bounded`. Only on the connection's thread.
    private var boundEnd: DispatchTime?

    // MARK: - Opening

    /// `schemaVersion` and `hasFTS5` are for tests: another build's schema, a system SQLite without FTS5.
    init(url: URL, access: Access, schemaVersion: Int = LibraryDatabase.schemaVersion,
         hasFTS5: ((LibraryDatabase) -> Bool)? = nil, busyTimeoutMilliseconds: Int32 = LibraryDatabase.busyTimeoutMilliseconds) throws {
        self.url = url
        self.access = access
        do {
            try open(busyTimeoutMilliseconds: busyTimeoutMilliseconds)
            try configure(schemaVersion: schemaVersion, hasFTS5: hasFTS5 ?? { $0.probeFTS5() })
        } catch {
            close()
            throw error
        }
    }

    deinit { close() }

    /// The app's way in: opens the index for writing, and when the FILE is unusable (not a database, corrupt) deletes it
    /// and starts a new one. The index is a cache; the recordings folder is the
    /// record. Any other failure — a database another connection holds, a full disk — is thrown and the file kept.
    /// `replacedFile` says a file was thrown away.
    static func openForWriting(url: URL, schemaVersion: Int = LibraryDatabase.schemaVersion,
                               hasFTS5: ((LibraryDatabase) -> Bool)? = nil,
                               busyTimeoutMilliseconds: Int32 = LibraryDatabase.busyTimeoutMilliseconds)
        throws -> (database: LibraryDatabase, replacedFile: Bool) {
        func open() throws -> LibraryDatabase {
            try LibraryDatabase(url: url, access: .readWrite, schemaVersion: schemaVersion, hasFTS5: hasFTS5,
                                busyTimeoutMilliseconds: busyTimeoutMilliseconds)
        }
        do {
            return (try open(), false)
        } catch let failure as Failure where failure.fileIsUnusable {
            deleteFiles(at: url)
            return (try open(), true)
        }
    }

    /// Removes the index and its write-ahead files, the write-ahead files FIRST: stopped between two unlinks, an index
    /// without its log is an older index, while a log without its index would be found by the next one made at the path.
    /// `remove` is for tests.
    static func deleteFiles(at url: URL, remove: (String) -> Void = { _ = unlink($0) }) {
        for suffix in ["-wal", "-shm", ""] { remove(url.path + suffix) }
    }

    func close() {
        finalizeStatements()
        if let handle { sqlite3_close_v2(handle) }
        handle = nil
    }

    private func open(busyTimeoutMilliseconds: Int32) throws {
        let path = url.path
        let flags: Int32
        switch access {
        case .readOnly:
            var info = stat()
            guard stat(path, &info) == 0 else { throw Failure.missing }
            flags = SQLITE_OPEN_READONLY
        case .readWrite:
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // 0600 from its first byte: SQLite gives the write-ahead files the database's own mode.
            let descriptor = Darwin.open(path, O_CREAT | O_RDWR, 0o600)
            if descriptor >= 0 {
                fchmod(descriptor, 0o600)
                Darwin.close(descriptor)
            }
            flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        }
        var opened: OpaquePointer?
        let code = sqlite3_open_v2(path, &opened, flags, nil)
        handle = opened
        guard code == SQLITE_OK else { throw failure(code) }
        sqlite3_busy_timeout(opened, busyTimeoutMilliseconds)
    }

    private func configure(schemaVersion: Int, hasFTS5: (LibraryDatabase) -> Bool) throws {
        if access == .readWrite {
            _ = try query("PRAGMA journal_mode = WAL") { $0.text(0) }
            try execute("PRAGMA synchronous = NORMAL")
        }
        let found = Int(try query("PRAGMA user_version") { $0.int(0) }.first ?? 0)
        let fts5 = hasFTS5(self)
        finalizeStatements()   // the probe's and the pragmas': nothing prepared survives a schema change below
        let hasTables = try hasTable("meetings")
        let hasTextTables = try hasTable("line_fts")
        switch access {
        case .readOnly:
            guard found != 0 || hasTables else { throw Failure.missing }
            guard found <= schemaVersion else { throw Failure.newerSchema(found) }
            guard found == schemaVersion else { throw Failure.olderSchema(found) }
            searchAvailable = fts5 && hasTextTables
        case .readWrite:
            let isNew = try found == 0 && query("SELECT count(*) FROM sqlite_master") { $0.int(0) }.first == 0
            if isNew {
                try transaction { try createSchema(version: schemaVersion, fts5: fts5) }
            } else if found != schemaVersion || !hasTables || hasTextTables != fts5 {
                try rebuild(version: schemaVersion, fts5: fts5)
                wasRebuilt = true
            }
            searchAvailable = fts5
            excludeFromBackup()
        }
    }

    /// The index is a plaintext copy of every transcript, and Parley can rebuild it from the recordings folder: it is
    /// kept out of Time Machine and every other backup, with its write-ahead files (the newest text is in the log).
    /// Set by the writer at every open, once SQLite has made them: a file started again starts excluded. Best effort —
    /// an index that cannot be marked is still an index.
    private func excludeFromBackup() {
        for suffix in ["", "-wal", "-shm"] {
            var file = URL(fileURLWithPath: url.path + suffix, isDirectory: false)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? file.setResourceValues(values)
        }
    }

    // MARK: - Full-text search in the system SQLite

    /// Whether the system SQLite was compiled with FTS5 (`ENABLE_FTS5`).
    public static var compiledWithFTS5: Bool { sqlite3_compileoption_used("ENABLE_FTS5") != 0 }
    public static var sqliteVersion: String { String(cString: sqlite3_libversion()) }
    public static var sqliteVersionNumber: Int { Int(sqlite3_libversion_number()) }

    /// Whether this connection can make an FTS5 table with the index's tokenizer: tried, in the connection's temporary
    /// database, never guessed from the version.
    func probeFTS5() -> Bool {
        do {
            try execute("CREATE VIRTUAL TABLE temp.library_fts5_probe USING fts5(text, tokenize='\(Self.tokenizer)', prefix='2 3')")
            try execute("DROP TABLE temp.library_fts5_probe")
            return true
        } catch {
            return false
        }
    }

    /// Case- and accent-insensitive words (`remove_diacritics 2` is SQLite 3.27's). No stemming.
    static let tokenizer = "unicode61 remove_diacritics 2"

    // MARK: - Schema

    private func createSchema(version: Int, fts5: Bool) throws {
        try execute("""
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT) WITHOUT ROWID;
            CREATE TABLE meetings(
                id INTEGER PRIMARY KEY, key TEXT UNIQUE NOT NULL, day TEXT NOT NULL, time TEXT NOT NULL, name TEXT NOT NULL,
                started_at REAL, duration REAL NOT NULL, language TEXT, line_count INTEGER NOT NULL,
                hidden_lines INTEGER NOT NULL, word_count INTEGER NOT NULL, quality TEXT, audio TEXT NOT NULL, disclosure TEXT,
                has_summary INTEGER NOT NULL, summary TEXT,
                json_size INTEGER NOT NULL, json_mtime_ns INTEGER NOT NULL, summary_size INTEGER, summary_mtime_ns INTEGER,
                rules_version INTEGER NOT NULL, indexed_at REAL NOT NULL);
            CREATE INDEX meetings_by_time ON meetings(day, time, name);
            CREATE INDEX meetings_by_start ON meetings(started_at);
            CREATE TABLE meeting_people(
                meeting_id INTEGER NOT NULL, position INTEGER NOT NULL, label TEXT NOT NULL, folded TEXT NOT NULL,
                named INTEGER NOT NULL, source TEXT NOT NULL, seconds REAL NOT NULL,
                PRIMARY KEY(meeting_id, position)) WITHOUT ROWID;
            CREATE INDEX meeting_people_by_name ON meeting_people(folded, meeting_id);
            CREATE TABLE folders(day TEXT PRIMARY KEY, on_disk INTEGER NOT NULL) WITHOUT ROWID;
            CREATE TABLE screenshots(
                meeting_id INTEGER NOT NULL, n INTEGER NOT NULL, offset_s REAL, line INTEGER, file TEXT NOT NULL,
                sha256 TEXT, width INTEGER, height INTEGER, bytes INTEGER, app TEXT, time_source TEXT NOT NULL,
                PRIMARY KEY(meeting_id, n)) WITHOUT ROWID;
            CREATE TABLE marks(
                meeting_id INTEGER NOT NULL, n INTEGER NOT NULL, offset_s REAL, line INTEGER,
                PRIMARY KEY(meeting_id, n)) WITHOUT ROWID;
            CREATE TABLE failures(
                key TEXT PRIMARY KEY, day TEXT NOT NULL, reason TEXT NOT NULL, json_size INTEGER, json_mtime_ns INTEGER,
                seen_at REAL) WITHOUT ROWID;
            """)
        if fts5 {
            try execute("""
                CREATE VIRTUAL TABLE line_fts USING fts5(
                    text, speaker UNINDEXED, source UNINDEXED, start_s UNINDEXED, end_s UNINDEXED,
                    tokenize='\(Self.tokenizer)', prefix='2 3');
                CREATE VIRTUAL TABLE meeting_fts USING fts5(title, people, summary, tokenize='\(Self.tokenizer)', prefix='2 3');
                """)
        }
        try execute("PRAGMA user_version = \(version)")
    }

    /// Drops every table and makes the schema again, in one transaction: readers on other connections see the old index
    /// until it commits, then an empty one of this version.
    private func rebuild(version: Int, fts5: Bool) throws {
        finalizeStatements()
        try transaction {
            // Virtual tables first: dropping one drops its shadow tables.
            let virtual = try query("SELECT name FROM sqlite_master WHERE type = 'table' AND sql LIKE 'CREATE VIRTUAL TABLE%'") { $0.text(0) }
            for name in virtual { try execute("DROP TABLE IF EXISTS \(Self.quoted(name))") }
            let plain = try query("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'") { $0.text(0) }
            for name in plain { try execute("DROP TABLE IF EXISTS \(Self.quoted(name))") }
            finalizeStatements()
            try createSchema(version: version, fts5: fts5)
        }
    }

    /// Empties the index, keeping the file: another recordings folder is another library.
    func reset() throws {
        let version = Int(try query("PRAGMA user_version") { $0.int(0) }.first ?? Int64(Self.schemaVersion))
        try rebuild(version: version, fts5: searchAvailable)
    }

    private func hasTable(_ name: String) throws -> Bool {
        try !query("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", [.text(name)]) { _ in () }.isEmpty
    }

    private static func quoted(_ name: String) -> String { "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }

    // MARK: - Statements

    /// Runs `sql` (one statement, prepared once per connection) and reads every row. Never call it from inside `read`.
    func query<T>(_ sql: String, _ values: [Value] = [], _ read: (Row) throws -> T) throws -> [T] {
        guard !isPastBound else { throw Failure.tookTooLong }
        let statement = try prepared(sql)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let code: Int32
            switch value {
            case .integer(let number): code = sqlite3_bind_int64(statement, index, number)
            case .real(let number): code = sqlite3_bind_double(statement, index, number)
            case .text(let text): code = sqlite3_bind_text(statement, index, text, -1, Self.transient)
            case .null: code = sqlite3_bind_null(statement, index)
            }
            guard code == SQLITE_OK else { throw failure(code) }
        }
        var rows: [T] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_ROW {
                rows.append(try read(Row(statement: statement)))
            } else if code == SQLITE_DONE {
                return rows
            } else if code & 0xFF == SQLITE_INTERRUPT {
                throw Failure.tookTooLong
            } else {
                throw failure(code)
            }
        }
    }

    func run(_ sql: String, _ values: [Value] = []) throws {
        _ = try query(sql, values) { _ in () }
    }

    /// Runs a script of statements, none prepared or kept.
    private func execute(_ sql: String) throws {
        let code = sqlite3_exec(handle, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw failure(code) }
    }

    /// `body` in one write transaction: all of it, or — when it throws — none.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try transaction(begin: "BEGIN IMMEDIATE", body)
    }

    /// `body` over one snapshot of the index: a write on another connection lands before or after it, never in between.
    func reading<T>(_ body: () throws -> T) throws -> T {
        try transaction(begin: "BEGIN", body)
    }

    private func transaction<T>(begin: String, _ body: () throws -> T) throws -> T {
        guard !inTransaction else { return try body() }
        try execute(begin)
        inTransaction = true
        defer { inTransaction = false }
        do {
            let value = try body()
            try execute("COMMIT")
            return value
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    // MARK: - A bound on the work

    /// SQLite calls the bound's check every this many of its virtual-machine steps.
    static let boundCheckSteps: Int32 = 1_000

    /// `body` with a bound on awake time: SQLite is interrupted in the statement it is running once the bound has
    /// passed, no later statement of `body` starts, and `Failure.tookTooLong` is thrown. The connection stays usable. A
    /// text a person typed or an agent sent decides how much a search has to read; nothing it sends can hold the
    /// connection for longer than this. An inner bound never extends an outer one. The `COMMIT` or `ROLLBACK` that ends
    /// a transaction inside it always runs: `execute` neither asks the bound nor runs long enough to be checked.
    func bounded<T>(seconds: Double, _ body: () throws -> T) throws -> T {
        guard boundEnd == nil else { return try body() }
        boundEnd = DispatchTime.now() + max(0, seconds)
        sqlite3_progress_handler(handle, Self.boundCheckSteps, { context in
            guard let context else { return 0 }
            return Unmanaged<LibraryDatabase>.fromOpaque(context).takeUnretainedValue().isPastBound ? 1 : 0
        }, Unmanaged.passUnretained(self).toOpaque())
        defer {
            sqlite3_progress_handler(handle, 0, nil, nil)
            boundEnd = nil
        }
        return try body()
    }

    private var isPastBound: Bool { boundEnd.map { DispatchTime.now() >= $0 } ?? false }

    private func prepared(_ sql: String) throws -> OpaquePointer {
        if let statement = statements[sql] { return statement }
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw failure(code) }
        statements[sql] = statement
        return statement
    }

    private func finalizeStatements() {
        statements.values.forEach { sqlite3_finalize($0) }
        statements = [:]
    }

    private func failure(_ code: Int32) -> Failure {
        .sqlite(code: code, message: handle.map { String(cString: sqlite3_errmsg($0)) } ?? "")
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    // MARK: - Writing a meeting

    /// Replaces the meeting `entry` is of — its row, people, lines and search text — in ONE transaction: a failure half way
    /// leaves the meeting exactly as it was. Lines past `lineLimit` are not stored, and the meeting is then listed in
    /// `failures` as partly read (returned as true); read whole, that note goes.
    @discardableResult
    func replace(_ entry: LibraryEntry, indexedAt: Date, rulesVersion: Int = MeetingRecord.rulesVersion,
                 lineLimit: Int = LibraryDatabase.lineLimit) throws -> Bool {
        let record = entry.record
        let limit = max(0, min(lineLimit, Self.lineLimit))
        let lines = record.lines.filter { (0..<limit).contains($0.ordinal) }
        let partlyRead = lines.count < record.lines.count
        let key = record.key.rawValue
        let words = lines.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
        try transaction {
            let fields: [Value] = [
                .text(record.key.day), .text(record.key.time), .text(record.name), .optional(record.startedAt),
                .real(record.durationSeconds), .optional(record.language), .integer(Int64(lines.count)),
                .integer(Int64(record.hiddenLineCount)), .integer(Int64(words)), .optional(record.qualityLine),
                .text(record.audio.storageForm), .optional(record.disclosure), .integer(entry.summary == nil ? 0 : 1),
                .optional(entry.summary?.markdown), .integer(entry.source.size), .integer(entry.source.modifiedNanoseconds),
                .optional(entry.summary?.stamp.size), .optional(entry.summary?.stamp.modifiedNanoseconds),
                .integer(Int64(rulesVersion)), .real(indexedAt.timeIntervalSince1970),
            ]
            let id: Int64
            if let existing = try query("SELECT id FROM meetings WHERE key = ?", [.text(key)], { $0.int(0) }).first {
                id = existing
                try run("""
                    UPDATE meetings SET day = ?, time = ?, name = ?, started_at = ?, duration = ?, language = ?, line_count = ?,
                        hidden_lines = ?, word_count = ?, quality = ?, audio = ?, disclosure = ?, has_summary = ?, summary = ?,
                        json_size = ?, json_mtime_ns = ?, summary_size = ?, summary_mtime_ns = ?, rules_version = ?, indexed_at = ?
                    WHERE id = ?
                    """, fields + [.integer(id)])
                try removeParts(of: id)
            } else {
                try run("""
                    INSERT INTO meetings(day, time, name, started_at, duration, language, line_count, hidden_lines, word_count,
                        quality, audio, disclosure, has_summary, summary, json_size, json_mtime_ns, summary_size,
                        summary_mtime_ns, rules_version, indexed_at, key)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, fields + [.text(key)])
                id = sqlite3_last_insert_rowid(handle)
            }
            for (position, person) in record.people.enumerated() {
                try run("INSERT INTO meeting_people(meeting_id, position, label, folded, named, source, seconds) VALUES (?, ?, ?, ?, ?, ?, ?)",
                        [.integer(id), .integer(Int64(position)), .text(person.label), .text(MeetingRecord.Person.fold(person.label)),
                         .integer(person.isNamed ? 1 : 0), .text(person.source), .real(person.seconds)])
            }
            // The screenshots' rows (#209): never the image, never text read from it. A number twice (a damaged record)
            // keeps the first.
            for shot in record.screenshots {
                try run("""
                    INSERT OR IGNORE INTO screenshots(meeting_id, n, offset_s, line, file, sha256, width, height, bytes, app, time_source)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                        [.integer(id), .integer(Int64(shot.number)), .optional(shot.offsetSeconds), .optional(shot.line.map(Int64.init)),
                         .text(shot.file), .optional(shot.sha256), .optional(shot.pixelWidth.map(Int64.init)),
                         .optional(shot.pixelHeight.map(Int64.init)), .optional(shot.bytes.map(Int64.init)), .optional(shot.app),
                         .text(shot.timeSource)])
            }
            for mark in record.marks {
                try run("INSERT OR IGNORE INTO marks(meeting_id, n, offset_s, line) VALUES (?, ?, ?, ?)",
                        [.integer(id), .integer(Int64(mark.number)), .optional(mark.offsetSeconds), .optional(mark.line.map(Int64.init))])
            }
            if searchAvailable {
                for line in lines {
                    // One rowid per line number: FTS5 refuses a second line under a number, and the transaction undoes
                    // the whole meeting.
                    try run("INSERT INTO line_fts(rowid, text, speaker, source, start_s, end_s) VALUES (?, ?, ?, ?, ?, ?)",
                            [.integer(id * Int64(Self.lineLimit) + Int64(line.ordinal)), .text(line.text), .text(line.speaker),
                             .text(line.source), .real(line.start), .real(line.end)])
                }
                // A pipeline label ("Remote Speaker 2") is not a name anybody would search a meeting by.
                let names = record.people.filter(\.isNamed).map(\.label).joined(separator: "\n")
                try run("INSERT INTO meeting_fts(rowid, title, people, summary) VALUES (?, ?, ?, ?)",
                        [.integer(id), .text(record.name), .text(names), .text(entry.summary?.markdown ?? "")])
            }
            if partlyRead {
                try recordFailure(LibraryFailure(key: record.key, reason: .partlyRead, source: entry.source, seenAt: indexedAt))
            } else {
                try forgetFailure(record.key)
            }
        }
        return partlyRead
    }

    /// Removes a meeting and everything of it; false when it was not there.
    @discardableResult
    func remove(_ key: MeetingKey) throws -> Bool {
        try transaction {
            guard let id = try query("SELECT id FROM meetings WHERE key = ?", [.text(key.rawValue)], { $0.int(0) }).first else { return false }
            try removeParts(of: id)
            try run("DELETE FROM meetings WHERE id = ?", [.integer(id)])
            return true
        }
    }

    private func removeParts(of id: Int64) throws {
        try run("DELETE FROM meeting_people WHERE meeting_id = ?", [.integer(id)])
        try run("DELETE FROM screenshots WHERE meeting_id = ?", [.integer(id)])
        try run("DELETE FROM marks WHERE meeting_id = ?", [.integer(id)])
        guard searchAvailable else { return }
        let range = Self.rowids(of: id)
        try run("DELETE FROM line_fts WHERE rowid >= ? AND rowid < ?", [.integer(range.lowerBound), .integer(range.upperBound)])
        try run("DELETE FROM meeting_fts WHERE rowid = ?", [.integer(id)])
    }

    /// The rowids of a meeting's lines.
    static func rowids(of id: Int64) -> Range<Int64> {
        id * Int64(lineLimit)..<(id + 1) * Int64(lineLimit)
    }

    // MARK: - Failures, folders, meta

    func recordFailure(_ failure: LibraryFailure) throws {
        try run("INSERT OR REPLACE INTO failures(key, day, reason, json_size, json_mtime_ns, seen_at) VALUES (?, ?, ?, ?, ?, ?)",
                [.text(failure.key.rawValue), .text(failure.key.day), .text(failure.reason.rawValue), .optional(failure.source?.size),
                 .optional(failure.source?.modifiedNanoseconds), .optional(failure.seenAt)])
    }

    func forgetFailure(_ key: MeetingKey) throws {
        try run("DELETE FROM failures WHERE key = ?", [.text(key.rawValue)])
    }

    /// The recordings the index could not read, oldest first; of one day folder when `day` is given.
    func failures(day: String? = nil) throws -> [LibraryFailure] {
        let filter = day == nil ? "" : " WHERE day = ?"
        return try query("SELECT key, reason, json_size, json_mtime_ns, seen_at FROM failures\(filter) ORDER BY key",
                         day.map { [.text($0)] } ?? []) { row -> LibraryFailure? in
            guard let key = MeetingKey(rawValue: row.text(0)), let reason = LibraryFailure.Reason(rawValue: row.text(1)) else { return nil }
            let source = row.optionalInt(2).flatMap { size in row.optionalInt(3).map { SourceStamp(size: size, modifiedNanoseconds: $0) } }
            return LibraryFailure(key: key, reason: reason, source: source, seenAt: row.optionalDate(4))
        }.compactMap { $0 }
    }

    /// What the reconcile compares with the folder: each meeting's stamps and the rules it was read under.
    func indexed(day: String? = nil) throws -> [LibraryReconcile.Indexed] {
        let filter = day == nil ? "" : " WHERE day = ?"
        return try query("SELECT key, json_size, json_mtime_ns, summary_size, summary_mtime_ns, rules_version FROM meetings\(filter)",
                         day.map { [.text($0)] } ?? []) { row -> LibraryReconcile.Indexed? in
            guard let key = MeetingKey(rawValue: row.text(0)) else { return nil }
            let summary = row.optionalInt(3).flatMap { size in row.optionalInt(4).map { SourceStamp(size: size, modifiedNanoseconds: $0) } }
            return LibraryReconcile.Indexed(key: key, source: SourceStamp(size: row.int(1), modifiedNanoseconds: row.int(2)),
                                            summary: summary, rulesVersion: Int(row.int(5)))
        }.compactMap { $0 }
    }

    /// How many recordings a day folder held when it was last listed.
    func setOnDisk(_ count: Int, day: String) throws {
        try run("INSERT OR REPLACE INTO folders(day, on_disk) VALUES (?, ?)", [.text(day), .integer(Int64(count))])
    }

    func forgetFolder(_ day: String) throws {
        try run("DELETE FROM folders WHERE day = ?", [.text(day)])
        try setSkipped([], day: day)
    }

    /// The `.json` files in day folders the library cannot key (`LibraryReconcile.skipped`), per folder, as a meta row
    /// `skipped/<day>` holding a JSON array of names: no schema change. Replaced whenever the folder lists; gone with it.
    func setSkipped(_ names: [String], day: String) throws {
        let key = Self.skippedPrefix + day
        guard !names.isEmpty, let data = try? JSONSerialization.data(withJSONObject: names.sorted()),
              let json = String(data: data, encoding: .utf8)
        else {
            try run("DELETE FROM meta WHERE key = ?", [.text(key)])
            return
        }
        try run("INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)", [.text(key), .text(json)])
    }

    /// Every skipped file, by day folder (oldest first), then name.
    func skipped() throws -> [LibrarySkippedFile] {
        let rows = try query("SELECT key, value FROM meta WHERE substr(key, 1, ?) = ? ORDER BY key",
                             [.integer(Int64(Self.skippedPrefix.count)), .text(Self.skippedPrefix)]) { ($0.text(0), $0.text(1)) }
        return rows.flatMap { key, value -> [LibrarySkippedFile] in
            let day = String(key.dropFirst(Self.skippedPrefix.count))
            let names = (try? JSONSerialization.jsonObject(with: Data(value.utf8))) as? [String] ?? []
            return names.map { LibrarySkippedFile(day: day, name: $0) }
        }
    }

    static let skippedPrefix = "skipped/"

    /// The day folders with a count.
    func countedDays() throws -> Set<String> {
        Set(try query("SELECT day FROM folders") { $0.text(0) })
    }

    enum MetaKey: String {
        /// The recordings folder the rows were read from.
        case root
        /// `LibraryStatus.State`.
        case state
        /// When a pass last listed everything it was asked about, seconds since 1970.
        case checkedAt = "checked_at"
        /// The volume the recordings folder was on when it last listed as the library (`LibraryFolder.volumeIdentity`).
        case rootVolume = "root_volume"
        /// Since when a full check of the folder has waited for the Mac to cool (`LibraryIndexCoordinator`), seconds
        /// since 1970; gone once a full pass ran. Changes made outside Parley meanwhile may be missing from the index.
        case fullCheckDeferredSince = "full_check_deferred_since"
    }

    /// Whether the index holds anything a listing could take away: a meeting, a recording it could not read, or a day
    /// folder with transcripts in it.
    func hasContent() throws -> Bool {
        try query("""
            SELECT (SELECT count(*) FROM meetings) + (SELECT count(*) FROM failures)
                 + (SELECT count(*) FROM folders WHERE on_disk > 0)
            """) { $0.int(0) }.first ?? 0 > 0
    }

    func meta(_ key: MetaKey) throws -> String? {
        try query("SELECT value FROM meta WHERE key = ?", [.text(key.rawValue)]) { $0.optionalText(0) }.first ?? nil
    }

    func setMeta(_ key: MetaKey, _ value: String?) throws {
        if let value {
            try run("INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)", [.text(key.rawValue), .text(value)])
        } else {
            try run("DELETE FROM meta WHERE key = ?", [.text(key.rawValue)])
        }
    }
}
