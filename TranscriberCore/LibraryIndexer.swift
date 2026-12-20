import Foundation
import os

/// Whether the library index may scan the recordings folder and write now (#152). False while Parley records or
/// transcribes: the helper is writing audio then, and nothing of the index runs beside it — no folder scan, no index
/// write. Searching and reading the index stay available; they touch neither the folder nor the helper.
public protocol LibraryIndexGating: Sendable {
    var mayIndex: Bool { get }
}

/// One reconcile pass, as the coordinator sees it. A seam: its tests drive a fake.
public protocol LibraryIndexing: Sendable {
    func reconcile(root: URL, scope: LibraryReconcile.Scope) async -> LibraryIndexer.Outcome
    /// The full check waits for the Mac to cool, since `since`: recorded in the index so the window and an agent say an
    /// answer may miss changes made outside Parley meanwhile. Cleared by the next full pass that lists.
    func noteFullCheckDeferred(since: Date) async
}

extension LibraryIndexing {
    public func noteFullCheckDeferred(since: Date) async {}
}

/// Runs one reconcile pass over the recordings folder (#152): list, plan (`LibraryReconcile.plan`), then read what is
/// new or changed, one transcript in memory at a time, newest first.
///
/// - Every folder call is a bounded read on the library's own reader (`LibraryFolderReads`); every database call runs on
///   the index's queue (`LibraryIndexConnection`). Nothing blocks the caller, the main actor or the cooperative pool.
/// - The gate is asked before anything is listed, before each day folder and before each file: a recording that starts
///   during a pass stops it after the file it is on (`.paused`), with nothing written after that file.
/// - A root or day folder that cannot be listed, or a read that does not answer, removes nothing: the rows stay and the
///   state becomes `folder_unreachable` (`.unreachable`). Nothing retries on a timer.
/// - Only a full pass (`.all`) that listed everything writes `current` and `checked_at`. A day folder's pass leaves the
///   state as it found it: it says nothing of the folders it did not list.
/// - Another recordings folder is another library: the rows of the old one go only once the new one has listed.
/// - `TranscriptWrites` is never taken: a Save must never wait behind an index read. A stamp that moved under the read
///   is read again on the next pass.
public final class LibraryIndexer: LibraryIndexing {

    public struct Outcome: Equatable, Sendable {
        public enum End: Equatable, Sendable {
            /// Everything asked about was listed and reconciled.
            case finished
            /// The gate closed (a recording started): the rest waits for the return to idle.
            case paused
            /// The recordings folder, or part of it, could not be listed or did not answer. Nothing was removed for it.
            case unreachable
            /// The index itself could not be written.
            case failed
        }

        public var end: End
        /// Meetings read into the index.
        public var read: Int
        /// Meetings removed from it.
        public var removed: Int
        /// Recordings listed as failures (unreadable, not a transcript, partly read).
        public var failed: Int
        /// Transcripts that changed under the read: left for the next pass.
        public var retry: Int

        public init(end: End, read: Int = 0, removed: Int = 0, failed: Int = 0, retry: Int = 0) {
            self.end = end
            self.read = read
            self.removed = removed
            self.failed = failed
            self.retry = retry
        }
    }

    private let index: LibraryIndexConnection
    private let reads: LibraryFolderReads
    private let gate: any LibraryIndexGating
    private let now: @Sendable () -> Date
    private let rulesVersion: Int
    private let lineLimit: Int

    /// `index` is the writing connection. `rulesVersion` and `lineLimit` are for tests.
    public convenience init(index: LibraryIndexConnection, reads: LibraryFolderReads = LibraryFolderReads(), gate: any LibraryIndexGating) {
        self.init(index: index, reads: reads, gate: gate, now: { Date() })
    }

    init(index: LibraryIndexConnection, reads: LibraryFolderReads, gate: any LibraryIndexGating, now: @escaping @Sendable () -> Date,
         rulesVersion: Int = MeetingRecord.rulesVersion, lineLimit: Int = LibraryDatabase.lineLimit) {
        self.index = index
        self.reads = reads
        self.gate = gate
        self.now = now
        self.rulesVersion = rulesVersion
        self.lineLimit = lineLimit
    }

    public func reconcile(root: URL, scope: LibraryReconcile.Scope) async -> Outcome {
        // Not idle: nothing is listed, nothing is read, nothing is written — not even a state.
        guard gate.mayIndex else { return Outcome(end: .paused) }
        // Lexically: "/a/../b" and "/b/" are one folder, and no file-system call is made to find out.
        let root = URL(fileURLWithPath: root.path, isDirectory: true).standardized
        var outcome = Outcome(end: .finished)
        do {
            // 1. The root. Not listed: every row stays.
            guard case .answered(let listed) = await reads.root(root), let listedRoot = listed else {
                try await markUnreachable()
                return Outcome(end: .unreachable)
            }
            let dayFolders = listedRoot.dayFolders, volume = listedRoot.volume

            // 2. Another root is another library — now that it has listed. (The gate again before each write: the
            //    listing above can take seconds, and a recording may have started.)
            guard gate.mayIndex else { return Outcome(end: .paused) }
            //    And a folder that lists is not always the library: empty where the index holds meetings, or on another
            //    volume than last time, it is a mount point left behind — nothing is removed for it.
            let rootPath = root.path
            let verdict = try await index.perform { database -> LibraryReconcile.RootVerdict in
                let indexedRoot = try database.meta(.root)
                guard indexedRoot == rootPath else {
                    try database.transaction {
                        if indexedRoot != nil { try database.reset() }
                        try database.setMeta(.root, rootPath)
                        try database.setMeta(.rootVolume, volume)
                    }
                    return .same
                }
                let storedVolume = try database.meta(.rootVolume)
                let verdict = LibraryReconcile.rootVerdict(dayFolders: dayFolders, volume: volume, storedVolume: storedVolume,
                                                           indexHasContent: try database.hasContent())
                switch verdict {
                case .same: if storedVolume != volume { try database.setMeta(.rootVolume, volume) }
                case .unreachable: try database.setMeta(.state, LibraryStatus.State.folderUnreachable.rawValue)
                case .anotherVolume: break
                }
                return verdict
            }
            guard verdict != .unreachable else {
                Self.log.notice("Library reconcile: the recordings folder listed empty while the index holds meetings; nothing was removed")
                return Outcome(end: .unreachable)
            }

            // 3. The day folders asked about, newest first: their transcripts and stamps.
            var scanned: [String: LibraryReconcile.Day] = [:]
            var skipped: [String: [String]] = [:]
            for day in dayFolders.filter(scope.includes).sorted(by: >) {
                guard gate.mayIndex else { return Outcome(end: .paused) }
                guard case .answered(let result) = await reads.scan(day: day, in: root) else {
                    try await markUnreachable()
                    return Outcome(end: .unreachable)
                }
                scanned[day] = result.day
                skipped[day] = result.skipped
            }

            // 4. The plan, and everything in it that needs no file read: removals and the folders' counts.
            guard gate.mayIndex else { return Outcome(end: .paused) }
            let listing = LibraryReconcile.Listing(dayFolders: dayFolders, days: scanned)
            let listedDays = scanned, skippedByDay = skipped
            let rulesVersion = rulesVersion
            let planned = try await index.perform { database -> (LibraryReconcile.Plan, String?)? in
                var indexed: [LibraryReconcile.Indexed] = [], failures: [LibraryFailure] = []
                switch scope {
                case .all:
                    indexed = try database.indexed()
                    failures = try database.failures()
                case .days(let days):
                    for day in days {
                        indexed += try database.indexed(day: day)
                        failures += try database.failures(day: day)
                    }
                }
                if verdict == .anotherVolume {
                    // The same path on another volume: it is the library only when a transcript the index read is there
                    // unchanged (a library moved whole to a new disk). Otherwise the rows stay as they are.
                    guard LibraryReconcile.holdsIndexedLibrary(indexed: indexed, listing: listing) else {
                        try database.setMeta(.state, LibraryStatus.State.folderUnreachable.rawValue)
                        return nil
                    }
                    try database.setMeta(.rootVolume, volume)
                }
                let plan = LibraryReconcile.plan(indexed: indexed, failures: failures, listing: listing, scope: scope,
                                                 rulesVersion: rulesVersion, countedDays: try database.countedDays())
                // What the library was before this pass: a day folder's pass puts it back (step 6).
                let stateBefore = try database.meta(.state)
                try database.transaction {
                    for key in plan.remove { try database.remove(key) }
                    for key in plan.forget { try database.forgetFailure(key) }
                    for day in plan.goneDays { try database.forgetFolder(day) }
                    for (day, result) in listedDays {
                        if case .listed(let entries) = result {
                            try database.setOnDisk(entries.count, day: day)
                            // What the folder holds that the library cannot key: listed as skipped, never dropped.
                            try database.setSkipped(skippedByDay[day] ?? [], day: day)
                        }
                    }
                    if !plan.read.isEmpty { try database.setMeta(.state, LibraryStatus.State.building.rawValue) }
                }
                return (plan, stateBefore)
            }
            guard let (plan, stateBefore) = planned else {
                Self.log.notice("Library reconcile: the recordings folder is on another volume and holds none of the indexed recordings; nothing was removed")
                return Outcome(end: .unreachable)
            }
            outcome.removed = plan.remove.count

            // 5. The reads, one transcript at a time.
            let lineLimit = lineLimit
            for key in plan.read {
                guard gate.mayIndex else {
                    outcome.end = .paused
                    return outcome
                }
                guard case .answered(let load) = await reads.load(key, in: root) else {
                    try await markUnreachable()
                    outcome.end = .unreachable
                    return outcome
                }
                let at = now()
                switch load {
                case .entry(let entry):
                    let partlyRead = try await index.perform { try $0.replace(entry, indexedAt: at, rulesVersion: rulesVersion, lineLimit: lineLimit) }
                    outcome.read += 1
                    if partlyRead { outcome.failed += 1 }
                case .failure(let reason, let stamp):
                    // A file that is no longer a transcript must not stay searchable as the text it once held. One that
                    // could only not be READ keeps its row: nothing says its content changed.
                    let removedRow = try await index.perform { database in
                        try database.transaction {
                            try database.recordFailure(LibraryFailure(key: key, reason: reason, source: stamp, seenAt: at))
                            return reason == .unreadable ? false : try database.remove(key)
                        }
                    }
                    outcome.failed += 1
                    if removedRow { outcome.removed += 1 }
                case .moved, .gone:
                    outcome.retry += 1
                }
            }

            // 6. What the pass found.
            guard gate.mayIndex else {
                outcome.end = .paused
                return outcome
            }
            let unreachable = plan.unreachable
            let full = scope == .all
            let checkedAt = now()
            try await index.perform { database in
                try database.transaction {
                    if unreachable {
                        try database.setMeta(.state, LibraryStatus.State.folderUnreachable.rawValue)
                    } else if full {
                        // Only a full pass that listed everything says the library is current, and when it last was.
                        try database.setMeta(.state, LibraryStatus.State.current.rawValue)
                        try database.setMeta(.checkedAt, String(checkedAt.timeIntervalSince1970))
                        try database.setMeta(.fullCheckDeferredSince, nil)
                    } else if let stateBefore {
                        // A day folder's pass says nothing of the others (#152 PR 5 review): after a full pass where a
                        // folder did not answer, the library stays "not reachable", never "current" because another day
                        // listed since. The "building" said while it read is undone.
                        try database.setMeta(.state, stateBefore)
                    }
                }
            }
            outcome.end = unreachable ? .unreachable : .finished
            Self.log.info("Library reconcile: \(outcome.read, privacy: .public) read, \(outcome.removed, privacy: .public) removed, \(outcome.failed, privacy: .public) not readable, \(outcome.retry, privacy: .public) to retry, unreachable \(unreachable, privacy: .public)")
            return outcome
        } catch {
            // SQLite's message can quote a query: the category only.
            Self.log.error("Library reconcile stopped: the index could not be written (\(outcome.read, privacy: .public) read before)")
            outcome.end = .failed
            return outcome
        }
    }

    /// The full check waits for a cooler Mac: kept from its first deferral until a full pass lists everything. Not while
    /// a recording runs (nothing is written then).
    public func noteFullCheckDeferred(since: Date) async {
        guard gate.mayIndex else { return }
        do {
            try await index.perform { database in
                guard try database.meta(.fullCheckDeferredSince) == nil else { return }
                try database.setMeta(.fullCheckDeferredSince, String(since.timeIntervalSince1970))
            }
        } catch {
            Self.log.error("Library index: could not record that the full check waits for the Mac to cool")
        }
    }

    /// The folder did not answer: the rows stay, and the index says so. `checked_at` keeps the last good check. Not while
    /// a recording runs: the read may have timed out long after one started.
    private func markUnreachable() async throws {
        guard gate.mayIndex else { return }
        try await index.perform { try $0.setMeta(.state, LibraryStatus.State.folderUnreachable.rawValue) }
        Self.log.notice("Library reconcile: the recordings folder could not be listed or did not answer; nothing was removed")
    }

    /// The library's log category (counts and states `.public`; ids, names and queries `.private`; paths `.sensitive`).
    static let log = Logger(subsystem: "eu.fmasi.parley", category: "library")
}
