import Foundation
import Testing
@testable import TranscriberCore

/// Every transcript write tells its observers which file it touched (#152, spec §4.2): a speaker rename, a re-detect, a
/// session rename, a storage-limit mark and an audio-path reconcile all go through `TranscriptWrites.exclusive`, and the
/// library index hears of each one without any of them knowing about it. The observer is called AFTER the file's lock is
/// released: an index request taken inside the lock could park a Save on the main actor behind it.
@Suite struct TranscriptWritesObserverTests {

    /// Records the files an observer was told about, and runs a check on the first one.
    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []
        var all: [URL] { lock.withLock { urls } }
        /// Returns whether this is the first time `url` was seen.
        func note(_ url: URL) -> Bool {
            lock.withLock {
                urls.append(url)
                return urls.filter { $0 == url }.count == 1
            }
        }
    }

    private func transcript() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("writes-\(UUID().uuidString)/2026-01-05/100000-weekly.json")
    }

    @Test func aWriteIsReportedWithItsFile() {
        let url = transcript()
        let seen = Seen()
        let token = TranscriptWrites.addObserver { _ = seen.note($0) }
        defer { TranscriptWrites.removeObserver(token) }
        let value = TranscriptWrites.exclusive(url) { 42 }
        #expect(value == 42)
        #expect(seen.all.filter { $0 == url }.count == 1)
    }

    /// The lock is free when the observer runs: another writer of the SAME file gets through while the observer waits.
    @Test func theObserverRunsAfterTheLockIsReleased() {
        let url = transcript()
        let seen = Seen()
        let released = Seen()
        let token = TranscriptWrites.addObserver { written in
            guard written == url, seen.note(written) else { return }
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                TranscriptWrites.exclusive(url) {}
                done.signal()
            }
            if done.wait(timeout: .now() + 2) == .success { _ = released.note(written) }
        }
        defer { TranscriptWrites.removeObserver(token) }
        TranscriptWrites.exclusive(url) {}
        #expect(released.all == [url], "another writer of the file waited for the observer: the lock was still held")
    }

    /// A write that throws may still have replaced the file: it is reported too (the index's reconcile decides).
    @Test func aWriteThatThrowsIsReportedToo() {
        struct Failed: Error {}
        let url = transcript()
        let seen = Seen()
        let token = TranscriptWrites.addObserver { _ = seen.note($0) }
        defer { TranscriptWrites.removeObserver(token) }
        #expect(throws: Failed.self) { try TranscriptWrites.exclusive(url) { throw Failed() } }
        #expect(seen.all.contains(url))
    }

    @Test func aRemovedObserverIsNotCalledAndOthersStillAre() {
        let url = transcript()
        let first = Seen(), second = Seen()
        let firstToken = TranscriptWrites.addObserver { _ = first.note($0) }
        let secondToken = TranscriptWrites.addObserver { _ = second.note($0) }
        defer { TranscriptWrites.removeObserver(secondToken) }
        TranscriptWrites.removeObserver(firstToken)
        TranscriptWrites.exclusive(url) {}
        #expect(!first.all.contains(url))
        #expect(second.all.contains(url))
    }
}
