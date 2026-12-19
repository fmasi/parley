import Darwin
import Foundation

/// Who may be using decoded-audio scratch in the temp folder right now (`TemporaryAudioSweep`).
///
/// Every run that makes scratch — the app, a `Parley transcribe` CLI run, a dev build, the test runner — takes a SHARED
/// `flock` on one file in the temp folder the first time it does, and keeps it until it exits (the kernel drops it with
/// the process, a crash included). The launch sweep takes the same lock EXCLUSIVELY without waiting, and sweeps only if
/// it got it: nobody else is using scratch, so anything old enough is a dead run's. Which executable a process runs
/// says nothing about that (a dev build under `.build/`, the test runner, or a long-lived `Parley mcp` that never makes
/// scratch); holding the lease does.
///
/// A run never waits for the sweep: `hold` gives up after a few short tries and goes on without the lease. What it
/// makes then is newer than the sweep's own process start, which the sweep leaves alone anyway.
public final class ScratchLease: @unchecked Sendable {
    /// The one lease of this process, on the real temp folder.
    public static let process = ScratchLease(directory: FileManager.default.temporaryDirectory)

    /// Takes the process's lease (idempotent, cheap once taken). Call before making decoded-audio scratch.
    public static func hold() { _ = process.hold() }

    private let url: URL
    private let lock = NSLock()
    private var descriptor: Int32 = -1

    public init(directory: URL) {
        url = directory.appendingPathComponent("parley-scratch.lease")
    }

    deinit { release() }

    /// Takes a shared lock, keeping it until `release` or exit. False when a sweep held the file the whole time
    /// (`retries` tries, `pause` apart) or the file cannot be opened: the caller goes on without it.
    @discardableResult
    public func hold(retries: Int = 20, pause: Duration = .milliseconds(25)) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if descriptor >= 0 { return true }
        let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        for attempt in 0...retries {
            if flock(fd, LOCK_SH | LOCK_NB) == 0 {
                descriptor = fd
                return true
            }
            guard errno == EWOULDBLOCK, attempt < retries else { break }
            let (seconds, attoseconds) = pause.components
            usleep(UInt32(seconds * 1_000_000 + attoseconds / 1_000_000_000_000))
        }
        close(fd)
        return false
    }

    /// Lets go of the lease (a test; a process just exits).
    public func release() {
        lock.lock(); defer { lock.unlock() }
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    /// Runs `body` only if no run holds the lease (the lock taken exclusively, without waiting); nil otherwise.
    public func tryExclusive<T>(_ body: () -> T) -> T? {
        let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        defer { flock(fd, LOCK_UN); close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return nil }
        return body()
    }
}
