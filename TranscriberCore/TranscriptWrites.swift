import Foundation

/// One read-modify-write of a given transcript JSON at a time, across every writer in the process (#224 review).
///
/// The storage limit's pass marks OLDER transcripts (`TranscriptAudioMark`) while the user may be renaming
/// speakers on, or re-detecting, the same file. Each writer reads the file, changes it and replaces it; two
/// interleaved, the later replace silently drops the earlier edit. Every read-modify-write of a transcript runs
/// inside `exclusive(_:)` for that file.
///
/// Observers (#152): every `exclusive` tells them the file it touched — the library index asks for that day folder again
/// — AFTER the file's lock is released, and whether the body threw or not (a replace may have happened before a later
/// throw; the index's reconcile decides by the file's stamp). Never inside the lock: an observer must never make a Save
/// on the main actor wait.
///
/// One lock PER FILE, not one for all: a write is a durable replace with no deadline, and on a stalled network
/// share it can hang. A mark on an old transcript must never hold up a rename saved on the main actor for another
/// one. Two writers of the SAME file wait for each other — the save would hang on that file's own write anyway.
public enum TranscriptWrites {
    private final class Entry { let lock = NSLock(); var users = 0 }
    private static let table = NSLock()
    nonisolated(unsafe) private static var entries: [String: Entry] = [:]

    /// An observer's registration, to remove it.
    public struct ObserverToken: Hashable, Sendable { fileprivate let id: UInt64 }
    private static let observerLock = NSLock()
    nonisolated(unsafe) private static var observers: [UInt64: @Sendable (URL) -> Void] = [:]
    nonisolated(unsafe) private static var nextObserver: UInt64 = 0

    /// `observer` is called with the file of every `exclusive` from now on, on the writer's thread, after the file's lock
    /// is released. It must not block.
    @discardableResult
    public static func addObserver(_ observer: @escaping @Sendable (URL) -> Void) -> ObserverToken {
        observerLock.withLock {
            nextObserver += 1
            observers[nextObserver] = observer
            return ObserverToken(id: nextObserver)
        }
    }

    public static func removeObserver(_ token: ObserverToken) {
        _ = observerLock.withLock { observers.removeValue(forKey: token.id) }
    }

    private static func written(_ url: URL) {
        let current = observerLock.withLock { Array(observers.values) }
        current.forEach { $0(url) }
    }

    public static func exclusive<T>(_ url: URL, _ body: () throws -> T) rethrows -> T {
        // Declared first, so it runs last: after the file's lock below is released (#152).
        defer { written(url) }
        let key = url.standardizedFileURL.resolvingSymlinksInPath().path
        table.lock()
        let entry = entries[key] ?? Entry()
        entry.users += 1
        entries[key] = entry
        table.unlock()
        defer {
            table.lock()
            entry.users -= 1
            if entry.users == 0 { entries[key] = nil }
            table.unlock()
        }
        entry.lock.lock()
        defer { entry.lock.unlock() }
        return try body()
    }

    /// Whether a writer is inside (or waiting for) `exclusive` for `url` right now. For tests: a rewrite seen from
    /// its own file calls can tell it runs under the lock.
    static func isInUse(_ url: URL) -> Bool {
        let key = url.standardizedFileURL.resolvingSymlinksInPath().path
        return table.withLock { entries[key] != nil }
    }
}
