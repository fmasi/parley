import Darwin
import Foundation

/// One connection to the library index on a serial queue of its own (#152): the database blocks, so nothing calls it in
/// place. `perform` hops to the queue and resumes the caller when the work is done — neither the main actor nor the
/// cooperative pool ever waits on SQLite — and the connection is used by one thread at a time (the system SQLite is
/// `THREADSAFE=2`).
///
/// - `.writer`: the app's one writing connection (`eu.fmasi.parley.library-db`, utility priority). It creates the index,
///   rebuilds another schema in place, and deletes a file it cannot open — or that turns out corrupt under a pass.
/// - `.reader`: a second, read-only connection (`….library-db.read`) kept open for the Meetings window, so a rebuild
///   never blocks a search. It follows a file the writer replaced.
/// - `.readerPerCall`: opened read-only for each call and closed (about a millisecond): the MCP server's, so a rebuild,
///   a schema change or an app update under a long-lived server is seen at the next call.
///
/// A reader never creates, migrates or deletes the index.
public final class LibraryIndexConnection: @unchecked Sendable {
    public enum Mode: Sendable { case writer, reader, readerPerCall }

    public let url: URL
    public let mode: Mode
    private let queue: DispatchQueue
    /// Only on `queue`.
    private var database: LibraryDatabase?
    /// The open reader's file: another file at the path means the writer replaced the index.
    private var openedFile: FileIdentity?

    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    public init(url: URL, mode: Mode) {
        self.url = url
        self.mode = mode
        queue = mode == .writer
            ? DispatchQueue(label: "eu.fmasi.parley.library-db", qos: .utility)
            : DispatchQueue(label: "eu.fmasi.parley.library-db.read", qos: .userInitiated)
    }

    /// `work` on the connection's queue, with the database open.
    func perform<T: Sendable>(_ work: @escaping @Sendable (LibraryDatabase) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try self.onQueue(work) }) }
        }
    }

    /// Closes the connection; the next call opens it again.
    public func close() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.drop()
                continuation.resume()
            }
        }
    }

    private func onQueue<T>(_ work: (LibraryDatabase) throws -> T) throws -> T {
        let database = try opened()
        defer { if mode == .readerPerCall { drop() } }
        do {
            return try work(database)
        } catch let failure as LibraryDatabase.Failure {
            // Corrupt under a pass: the writer throws the file away, and the next pass builds a new index. Any other
            // SQLite error drops the connection, so the next call starts from a fresh open.
            drop()
            if mode == .writer, failure.fileIsUnusable { LibraryDatabase.deleteFiles(at: url) }
            throw failure
        }
    }

    private func opened() throws -> LibraryDatabase {
        if let database {
            guard mode == .reader, fileIdentity() != openedFile else { return database }
            drop()   // the index at the path is another file now
        }
        let fresh: LibraryDatabase
        if mode == .writer {
            let opened = try LibraryDatabase.openForWriting(url: url)
            if opened.replacedFile { LibraryIndexer.log.notice("The library index could not be used and was started again; the next pass reads every recording") }
            fresh = opened.database
        } else {
            fresh = try LibraryDatabase(url: url, access: .readOnly)
        }
        database = fresh
        openedFile = fileIdentity()
        return fresh
    }

    private func drop() {
        database?.close()
        database = nil
        openedFile = nil
    }

    private func fileIdentity() -> FileIdentity? {
        var info = stat()
        return stat(url.path, &info) == 0 ? FileIdentity(device: info.st_dev, inode: info.st_ino) : nil
    }
}

/// The library as the Meetings window and the MCP server read it (#152): `MeetingLibraryReading` over the index, every
/// call on the reader's own queue. What stops it answering is a `MeetingLibraryError` — no index yet, an index this
/// build cannot read, one from a newer Parley, no full-text search — never a raw database error, and never an empty
/// answer in its place.
public struct LibraryReader: MeetingLibraryReading {
    let connection: LibraryIndexConnection
    let searchDeadlineSeconds: Double

    /// `perCall`: open the index for each call and close it (the MCP server); otherwise one connection is kept (the window).
    public init(url: URL, perCall: Bool = false) {
        self.init(url: url, perCall: perCall, searchDeadlineSeconds: LibraryDatabase.searchDeadlineSeconds)
    }

    init(url: URL, perCall: Bool = false, searchDeadlineSeconds: Double) {
        connection = LibraryIndexConnection(url: url, mode: perCall ? .readerPerCall : .reader)
        self.searchDeadlineSeconds = searchDeadlineSeconds
    }

    public func status() async throws -> LibraryStatus { try await read { try $0.status() } }
    public func list(_ request: MeetingListRequest) async throws -> MeetingListPage { try await read { try $0.list(request) } }
    public func search(_ request: MeetingSearchRequest) async throws -> [MeetingSearchResult] { try await searchPage(request).results }
    public func meeting(_ key: MeetingKey) async throws -> MeetingLookup<MeetingDetail> { try await read { try $0.meeting(key) } }
    public func lines(_ request: MeetingLinesRequest) async throws -> MeetingLookup<MeetingLinesPage> { try await read { try $0.lines(request) } }
    public func summary(of key: MeetingKey) async throws -> MeetingLookup<MeetingSummaryText> { try await read { try $0.summary(of: key) } }
    public func people(limit: Int) async throws -> [PersonListing] { try await read { try $0.people(limit: limit) } }
    public func failures() async throws -> [LibraryFailure] { try await read { try $0.failures() } }

    /// `search` with paging and the count of every meeting that matched (the protocol's `search` is its first page).
    public func searchPage(_ request: MeetingSearchRequest, offset: Int = 0) async throws -> LibrarySearchPage {
        let deadline = searchDeadlineSeconds
        return try await read { try $0.search(request, offset: offset, deadlineSeconds: deadline) }
    }

    public func close() async { await connection.close() }

    private func read<T: Sendable>(_ work: @escaping @Sendable (LibraryDatabase) throws -> T) async throws -> T {
        do {
            return try await connection.perform(work)
        } catch let error as MeetingLibraryError {
            throw error
        } catch LibraryDatabase.Failure.missing {
            throw MeetingLibraryError.indexMissing
        } catch LibraryDatabase.Failure.newerSchema {
            throw MeetingLibraryError.indexNewerThanThisBuild
        } catch {
            throw MeetingLibraryError.indexUnreadable
        }
    }
}
