import Foundation

/// The one way the library index changes (#152), as a pure diff: what is indexed against what a listing of the
/// recordings folder found. No file, no database, no clock.
///
/// - A transcript is READ when it is new, or its stamp, its summary's stamp or the rules it was read under changed.
/// - A row is REMOVED only when a folder that WAS listed no longer holds its transcript, or when the root was listed and
///   its day folder is not in it. A root or a day folder that could not be listed removes nothing: the rows stay and the
///   pass is `unreachable`. A disconnected drive never empties the library.
/// - A file that would not parse is not parsed again until its stamp changes; one that could not be read is tried again
///   on every pass (fixing a permission changes no stamp).
public enum LibraryReconcile {

    /// Which day folders a pass judges. A trigger names the folder that may have changed; the reconcile decides.
    public enum Scope: Equatable, Sendable {
        case all
        case days(Set<String>)

        public func includes(_ day: String) -> Bool {
            switch self {
            case .all: return true
            case .days(let days): return days.contains(day)
            }
        }

        public func union(_ other: Scope) -> Scope {
            switch (self, other) {
            case (.days(let mine), .days(let theirs)): return .days(mine.union(theirs))
            default: return .all
            }
        }
    }

    /// A meeting in the index: the stamps it was read at and the rules it was read under.
    public struct Indexed: Equatable, Sendable {
        public let key: MeetingKey
        public let source: SourceStamp
        public let summary: SourceStamp?
        public let rulesVersion: Int

        public init(key: MeetingKey, source: SourceStamp, summary: SourceStamp?, rulesVersion: Int) {
            self.key = key
            self.source = source
            self.summary = summary
            self.rulesVersion = rulesVersion
        }
    }

    /// A transcript a listing found, with its stamp and its summary's. `source` is nil when the file was listed but its
    /// stamp could not be read: nothing says it changed and nothing says it is gone.
    public struct OnDisk: Equatable, Sendable {
        public let key: MeetingKey
        public let source: SourceStamp?
        public let summary: SourceStamp?

        public init(key: MeetingKey, source: SourceStamp?, summary: SourceStamp?) {
            self.key = key
            self.source = source
            self.summary = summary
        }
    }

    public enum Day: Equatable, Sendable {
        case listed([OnDisk])
        /// The folder is there (the root lists it) and could not be listed.
        case unreadable
    }

    public struct Listing: Equatable, Sendable {
        /// The root's day folders; nil when the root could not be listed.
        public let dayFolders: Set<String>?
        /// The day folders the pass scanned. One it did not get to is absent: that is not "listed".
        public let days: [String: Day]

        public init(dayFolders: Set<String>?, days: [String: Day]) {
            self.dayFolders = dayFolders
            self.days = days
        }
    }

    public struct Plan: Equatable, Sendable {
        /// Transcripts to read, newest first.
        public var read: [MeetingKey] = []
        /// Rows to remove.
        public var remove: [MeetingKey] = []
        /// Failures whose file is gone.
        public var forget: [MeetingKey] = []
        /// Day folders that are no longer in the root.
        public var goneDays: [String] = []
        /// The root or a day folder could not be listed: what it held was kept as it is.
        public var unreachable = false
    }

    /// `countedDays`: the day folders the index keeps an on-disk count for, so a folder that vanished with nothing read
    /// from it is still noticed.
    public static func plan(indexed: [Indexed], failures: [LibraryFailure], listing: Listing, scope: Scope,
                            rulesVersion: Int = MeetingRecord.rulesVersion, countedDays: Set<String> = []) -> Plan {
        var plan = Plan()
        guard let dayFolders = listing.dayFolders else {
            plan.unreachable = true
            return plan
        }
        let rowsByDay = Dictionary(grouping: indexed, by: \.key.day)
        let failuresByDay = Dictionary(grouping: failures, by: \.key.day)
        let days: Set<String>
        switch scope {
        case .all: days = dayFolders.union(rowsByDay.keys).union(failuresByDay.keys).union(countedDays)
        case .days(let asked): days = asked
        }
        for day in days {
            let rows = rowsByDay[day] ?? [], failed = failuresByDay[day] ?? []
            guard dayFolders.contains(day) else {
                // The root listed, and the folder is not in it: the folder is gone, with everything in it.
                plan.remove += rows.map(\.key)
                plan.forget += failed.map(\.key)
                plan.goneDays.append(day)
                continue
            }
            switch listing.days[day] {
            case nil:
                continue
            case .unreadable:
                plan.unreachable = true
            case .listed(let entries):
                let onDisk = Set(entries.map(\.key))
                plan.remove += rows.filter { !onDisk.contains($0.key) }.map(\.key)
                plan.forget += failed.filter { !onDisk.contains($0.key) }.map(\.key)
                let row = Dictionary(rows.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
                let failure = Dictionary(failed.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
                for entry in entries {
                    guard let source = entry.source else { continue }
                    if let row = row[entry.key] {
                        if !isCurrent(row, entry, rulesVersion: rulesVersion) { plan.read.append(entry.key) }
                    } else if let failure = failure[entry.key], failure.reason != .unreadable, failure.source == source {
                        continue   // it did not parse, and it is the same file
                    } else {
                        plan.read.append(entry.key)
                    }
                }
            }
        }
        plan.read.sort(by: >)
        plan.remove.sort()
        plan.forget.sort()
        plan.goneDays.sort()
        return plan
    }

    // MARK: - Is the folder that listed the library?

    public enum RootVerdict: Equatable, Sendable {
        /// The folder the index was read from (or there is nothing in the index to protect).
        case same
        /// The path is on another volume than when it last listed as the library: its files must say it is the library
        /// (`holdsIndexedLibrary`) before anything in the index changes.
        case anotherVolume
        /// It listed, and it is not the library: nothing is removed.
        case unreachable
    }

    /// A folder that LISTS is not always the library. An unmounted drive can leave its mount point behind as an empty
    /// folder on the startup disk, and another disk can be mounted under the old name.
    public static func rootVerdict(dayFolders: Set<String>, volume: String?, storedVolume: String?, indexHasContent: Bool) -> RootVerdict {
        // Nothing indexed: nothing a wrong folder could take away.
        guard indexHasContent else { return .same }
        // The index holds meetings and the folder holds no day folder at all: never read as "every meeting is gone".
        guard !dayFolders.isEmpty else { return .unreachable }
        // A volume was remembered and this is not it (or it no longer says which it is).
        if let storedVolume, storedVolume != volume { return .anotherVolume }
        return .same
    }

    /// Whether the folder that listed holds the library the index was read from: one transcript the index holds is
    /// there with the very stamp it was read at (size, and modification time to the nanosecond).
    public static func holdsIndexedLibrary(indexed: [Indexed], listing: Listing) -> Bool {
        var onDisk: [MeetingKey: SourceStamp] = [:]
        for case .listed(let entries) in listing.days.values {
            for entry in entries { onDisk[entry.key] = entry.source }
        }
        return indexed.contains { onDisk[$0.key] == $0.source }
    }

    /// Whether a row is what is on disk now, read under the rules of now.
    static func isCurrent(_ row: Indexed, _ file: OnDisk, rulesVersion: Int) -> Bool {
        row.source == file.source && row.summary == file.summary && row.rulesVersion == rulesVersion
    }

    /// The recordings' transcripts among a day folder's `names`, by the recording picker's one rule
    /// (`PastRecordings.transcripts`): never a session file, a sidecar, a summary, a backup or a hidden file.
    public static func transcripts(day: String, names: [String]) -> [MeetingKey] {
        PastRecordings.transcripts(in: names).compactMap { MeetingKey(day: day, sessionId: $0.id) }.sorted()
    }

    /// The `.json` files among a day folder's `names` that are not named like a recording, so the library cannot key them
    /// (#152): a transcript renamed by hand, a copy. Listed as skipped, never dropped in silence. Not one of Parley's own
    /// `.json` files that are not transcripts: a hidden file, session state (`session.json`, `session-*.json`), a sidecar
    /// (`<id>.diag.coverage.json`, a `.damaged` copy — they carry a recording's id, so they are named like one).
    public static func skipped(names: [String]) -> [String] {
        names.filter { name in
            name.hasSuffix(".json") && !name.hasPrefix(".")
                && name != "session.json" && !name.hasPrefix("session-")
                && SessionRenamer.sessionId(ofTranscript: URL(fileURLWithPath: name, isDirectory: false)) == nil
        }.sorted()
    }

    /// The day folders among a recordings folder's entries (`StorageManager.isDayFolderName`: one rule).
    public static func dayFolders(among names: [String]) -> Set<String> {
        Set(names.filter(StorageManager.isDayFolderName))
    }

    /// The day folder a file the app wrote sits in (a transcript, its summary), when that is a day folder directly under
    /// the recordings folder; nil for a file that is not the library's (#152 PR 5). `roots`: the recordings folder as the
    /// app knows it and as it is on disk (its real path), matched as FSEvents paths are (`placed`). No file-system call.
    public static func scope(ofFile file: URL, roots: [URL]) -> Scope? {
        guard let rest = placed(file.path, under: roots.map(\.path)), rest.count == 2, StorageManager.isDayFolderName(rest[0])
        else { return nil }
        return .days([rest[0]])
    }

    /// `path`'s components below the first of `roots` it sits under, or nil. Lexical — "." and ".." resolved, no
    /// file-system call — and case-insensitive, component by component (the default volume format ignores case; a
    /// false match only asks for a pass, a miss would leave a change unread). One rule for a file the app wrote and for
    /// what FSEvents reports (`LibraryFolderEvents`).
    public static func placed(_ path: String, under roots: [String]) -> [String]? {
        let parts = components(path)
        for root in roots.map(components) where parts.count >= root.count && Array(parts.prefix(root.count)) == root {
            return Array(parts.dropFirst(root.count))
        }
        return nil
    }

    private static func components(_ path: String) -> [String] {
        var parts: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": _ = parts.popLast()
            default: parts.append(part.lowercased())
            }
        }
        return parts
    }
}
