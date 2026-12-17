import Darwin
import Foundation
import os

/// Agent access in the record (#152, spec §4.7): every content read the access log records is folded into the
/// transcript it read, as `metadata.disclosure.agent_access`, with `transcript_transmitted: true` — Parley cannot see
/// where the agent sends what it reads, so a content read counts as transmitted.
///
/// The app does this, never the MCP server: the server has no right to the recordings folder (the privacy prompt would
/// carry the agent's name) and a second process writing a transcript would defeat `TranscriptWrites`' in-process lock.
/// The cost is a lag — a read made while Parley is not running is stamped at its next launch — so a transcript never
/// states that no agent read it: absence means "none folded in yet", and the log is the authority.
///
/// - **Which reads**: every line whose kind is not `metadata` (an excerpt, a summary, a transcript page; a kind this
///   build does not know counts as content). A listing — names, dates, people — is logged, never stamped.
/// - **One writer**: `TranscriptDisclosure.add`, under the transcript's lock. It only adds: nothing here can remove a
///   client, a kind or the transmitted mark, or move the first read later.
/// - **Once per new fact**: a transcript is rewritten when a client or a kind is new for it, not once per read.
/// - **It heals**: `agent-access-stamps.json` keeps, per meeting, what the log says and the transcript's stamp when it
///   was last seen to say so. A transcript written again since (re-transcribed, finished a second time, restored from a
///   backup) is read again, and stamped again if the block is gone. The file is a cache: without it the log is folded
///   from its first line and every transcript it names is checked once.
public enum AgentAccessStamp {
    public static let stateFileName = "agent-access-stamps.json"
    /// The client's name when it reported none (`agent (unknown)` among the hosts).
    public static let unknownClient = "unknown"

    static let log = Logger.library

    /// Where the stamp keeps what it has folded, beside the access log.
    public static func stateFile(in dataDirectory: URL) -> URL {
        dataDirectory.appendingPathComponent(stateFileName, isDirectory: false)
    }

    // MARK: - The log's lines

    /// One line of the access log, as far as the stamp and Settings read it: who, when, what kind, which meetings.
    public struct LoggedRead: Equatable, Sendable {
        public let at: Date
        /// As reported, printable and at most 64 characters (`AgentAccessEntry.Client`); `unknownClient` when it gave none.
        public let client: String
        public let kind: String
        public let meetings: [MeetingKey]

        /// Whether the read returned what was said: anything but a listing. A kind this build does not know is content
        /// (over-claiming a disclosure is the safe direction).
        public var isContent: Bool { kind != AgentAccessEntry.Kind.metadata.rawValue }
    }

    /// The read `line` records; nil when it is not a line the server wrote (torn, edited, not JSON). A meeting id that
    /// is not one (`MeetingKey(rawValue:)`: a real day folder, no `/`, no `..`) is dropped: the log is a file anyone
    /// with the user's rights can edit, and a key names the transcript to rewrite.
    static func read(line: Data) -> LoggedRead? {
        guard !line.isEmpty, line.count <= maxLineBytes, MCPServer.nestingDepth(of: line, limit: 8) <= 8,
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let at = (object["at"] as? String).flatMap(AgentAccessDates.date),
              let kind = object["kind"] as? String, isKind(kind)
        else { return nil }
        let name = (object["client"] as? [String: Any])?["name"] as? String
        let meetings = ((object["meetings"] as? [Any]) ?? []).compactMap { ($0 as? String).flatMap(MeetingKey.init(rawValue:)) }
        return LoggedRead(at: at, client: AgentAccessEntry.Client.printable(name) ?? unknownClient, kind: kind, meetings: meetings)
    }

    /// A line the server writes is a few kilobytes at most (25 ids of 300 characters).
    static let maxLineBytes = 64 * 1024

    /// A kind is a short lowercase word (`excerpt`, `summary`, `transcript`, `metadata`): it is copied into transcripts.
    private static func isKind(_ text: String) -> Bool {
        (1...32).contains(text.utf8.count) && text.utf8.allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x5F }
    }

    // MARK: - What is folded

    /// What the log says agents read of one meeting, and whether its transcript says so.
    struct Entry: Codable, Equatable, Sendable {
        var firstAt: Date
        var clients: [String]
        var kinds: [String]
        /// The transcript's stamp when its disclosure was last seen to say all of the above; nil while it does not yet.
        var written: Written?

        var reads: TranscriptDisclosure.AgentReads {
            TranscriptDisclosure.AgentReads(firstAt: firstAt, clients: clients, kinds: kinds)
        }

        /// Adds one read. Anything new — a client, a kind, an earlier first read — makes the transcript owe a stamp.
        mutating func add(_ read: LoggedRead) {
            var grew = false
            if read.at < firstAt { firstAt = read.at; grew = true }
            if !clients.contains(read.client) { clients.append(read.client); grew = true }
            if !kinds.contains(read.kind) { kinds.append(read.kind); grew = true }
            if grew { written = nil }
        }
    }

    /// A transcript file's stamp (`SourceStamp`), storable.
    struct Written: Codable, Equatable, Sendable {
        var size: Int64
        var modifiedNanoseconds: Int64

        init(_ stamp: SourceStamp) {
            size = stamp.size
            modifiedNanoseconds = stamp.modifiedNanoseconds
        }
    }

    /// How far the log is folded: the file it was (a log replaced or cut short is folded from its first line again).
    struct LogPosition: Codable, Equatable, Sendable {
        var device: Int64
        var inode: UInt64
        var offset: Int64
    }

    /// `agent-access-stamps.json`.
    struct State: Codable, Equatable, Sendable {
        static let currentVersion = 1
        var version = currentVersion
        var log: LogPosition?
        /// By meeting id as the log wrote it (a meeting renamed since is found by its day and start time).
        var meetings: [String: Entry] = [:]

        mutating func fold(_ read: LoggedRead) {
            guard read.isContent else { return }
            for key in read.meetings {
                if meetings[key.rawValue] == nil {
                    meetings[key.rawValue] = Entry(firstAt: read.at, clients: [read.client], kinds: [read.kind], written: nil)
                } else {
                    meetings[key.rawValue]?.add(read)
                }
            }
        }

        var pending: Int { meetings.values.reduce(0) { $0 + ($1.written == nil ? 1 : 0) } }
    }

    static func loadState(_ file: URL) -> State {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: file), let state = try? decoder.decode(State.self, from: data),
              state.version == State.currentVersion
        else { return State() }
        return state
    }

    /// Atomic, mode 0600 (it names meetings). A cache: a failed save costs a second look at the same lines, nothing else.
    @discardableResult
    static func save(_ state: State, to file: URL) -> Bool {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(state) else { return false }
        let temporary = file.deletingLastPathComponent().appendingPathComponent(".\(stateFileName).\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        let wrote = data.withUnsafeBytes { buffer -> Bool in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(fd, buffer.baseAddress.map { $0 + offset }, buffer.count - offset)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { return false }
                offset += written
            }
            return true
        }
        close(fd)
        guard wrote, Darwin.rename(temporary.path, file.path) == 0 else {
            unlink(temporary.path)
            return false
        }
        return true
    }

    // MARK: - Folding the log

    /// How much of the log one read takes; the fold goes on from there until the end.
    static let chunkBytes = 1 << 20

    /// Folds the log's complete lines after `state.log` into `state`; returns how many lines it read. A last line with
    /// no line end yet is a write in progress: it is left for the next pass. No log is nothing new — what is already
    /// folded stays (a log somebody removed does not un-say what it said).
    @discardableResult
    static func foldLog(_ logFile: URL, into state: inout State, chunkBytes: Int = chunkBytes) -> Int {
        let fd = open(logFile.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return 0 }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return 0 }
        let size = Int64(info.st_size)
        var offset: Int64 = 0
        if let position = state.log, position.device == Int64(info.st_dev), position.inode == UInt64(info.st_ino),
           position.offset <= size {
            offset = position.offset
        }
        var lines = 0
        var buffer = [UInt8](repeating: 0, count: chunkBytes)
        while offset < size {
            let got = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off_t(offset)) }
            if got < 0, errno == EINTR { continue }
            guard got > 0 else { break }
            guard let end = buffer[0..<got].lastIndex(of: 0x0A) else {
                // No line end in what was read. A whole chunk of it is not a line the server wrote (one is a few
                // kilobytes): skipped. Less is the file's last line, still being written.
                guard got == chunkBytes else { break }
                offset += Int64(got)
                continue
            }
            for line in buffer[0..<end].split(separator: 0x0A) {
                lines += 1
                if let read = read(line: Data(line)) { state.fold(read) }
            }
            offset += Int64(end + 1)
        }
        state.log = LogPosition(device: Int64(info.st_dev), inode: UInt64(info.st_ino), offset: offset)
        return lines
    }

    // MARK: - Finding the transcript

    enum Location: Equatable, Sendable {
        case found(URL, SourceStamp)
        /// No transcript under that id, nor one renamed from it (or its day folder cannot be listed).
        case missing
        /// Two recordings started that second and neither has the id: which one was read is not known.
        case ambiguous
    }

    /// The transcript the log's `key` names under `root` now: the same id, else the one recording of that day and start
    /// time (it was renamed since: `MeetingKey.resolve`, the rule the index and the MCP server answer by).
    static func locate(_ key: MeetingKey, in root: URL, folder: any LibraryFolder) -> Location {
        let exact = key.transcript(in: root)
        if let stamp = folder.stamp(of: exact) { return .found(exact, stamp) }
        guard let names = folder.names(in: root.appendingPathComponent(key.day, isDirectory: true)) else { return .missing }
        let keys = PastRecordings.transcripts(in: names).compactMap { MeetingKey(day: key.day, sessionId: $0.id) }
        switch MeetingKey.resolve(key, among: keys) {
        case .found(let now, _):
            let transcript = now.transcript(in: root)
            return folder.stamp(of: transcript).map { .found(transcript, $0) } ?? .missing
        case .notFound: return .missing
        case .ambiguous: return .ambiguous
        }
    }

    // MARK: - Stamping one transcript

    enum Said: Equatable, Sendable {
        /// The transcript says it, as the file with this stamp; `wrote` when this pass put it there.
        case said(Written, wrote: Bool)
        /// Written, but not read back yet: the next pass looks again.
        case unconfirmed
        case failed
    }

    /// Makes the transcript at `transcript` say `reads`, and reports the stamp of the file that was SEEN to say it: the
    /// stamp is taken before the read, so a file replaced in between is looked at again, never taken for stamped.
    static func stamp(_ reads: TranscriptDisclosure.AgentReads, into transcript: URL, folder: any LibraryFolder,
                      io: TranscriptDisclosure.IO) -> Said {
        var wrote = false
        for _ in 0..<2 {
            guard let before = folder.stamp(of: transcript) else { return .failed }
            do {
                switch try TranscriptDisclosure.add(TranscriptDisclosure.Addition(agent: reads), to: transcript, io: io) {
                case .unchanged: return .said(Written(before), wrote: wrote)
                case .written: wrote = true
                case .notATranscript: return .failed
                }
            } catch {
                log.error("Agent access: a transcript's disclosure could not be written (\(String(describing: error), privacy: .private))")
                return .failed
            }
        }
        return .unconfirmed
    }
}

/// Runs the stamp's passes (#152): one at a time, off the main thread, only while Parley is idle and never on a session
/// in flight. The app asks at launch, on every return to idle (both check every stamped transcript's file stamp) and
/// when the access log changes (the new lines only).
public actor AgentAccessStamper {

    public struct Environment: Sendable {
        public var logFile: URL
        public var stateFile: URL
        /// The recordings folder now; nil when it is not known.
        public var root: @Sendable () async -> URL?
        /// Whether Parley is idle: not recording, not transcribing, no start in flight.
        public var isIdle: @Sendable () async -> Bool
        /// Whether the session of this transcript is still being written by the pipeline or a summary
        /// (`RecordingCoordinator.isSessionInFlight`).
        public var isInFlight: @Sendable (URL) async -> Bool
        var folder: any LibraryFolder = DiskLibraryFolder()
        var io: TranscriptDisclosure.IO = .disk
        /// The stamp's own folder reader: a hung share holds only its queue, never the index's or the coordinator's.
        var reads = FolderReads(label: "eu.fmasi.parley.agent-stamp-reads")
        /// How long one step (the log, finding a transcript, writing one) may take.
        var seconds: Double = 10

        public init(logFile: URL, stateFile: URL, root: @escaping @Sendable () async -> URL?,
                    isIdle: @escaping @Sendable () async -> Bool, isInFlight: @escaping @Sendable (URL) async -> Bool) {
            self.logFile = logFile
            self.stateFile = stateFile
            self.root = root
            self.isIdle = isIdle
            self.isInFlight = isInFlight
        }
    }

    public struct Outcome: Equatable, Sendable {
        public enum Stop: Equatable, Sendable {
            /// Parley is recording or transcribing: nothing was read or written.
            case notIdle
            /// The data folder or the recordings folder did not answer in time, or is not known.
            case folderNotAnswering
        }

        /// Log lines read this pass.
        public var linesFolded = 0
        /// Transcripts rewritten.
        public var written = 0
        /// Meetings whose transcript does not say it yet (not found, in flight, not writable).
        public var pending = 0
        public var stopped: Stop?
    }

    private let environment: Environment
    private var running = false
    /// The pass queued behind the running one: whether it checks every transcript, and the day folders it checks anyway.
    private var queued: (verifyAll: Bool, days: Set<String>)?

    public init(_ environment: Environment) {
        self.environment = environment
    }

    /// Runs a pass, or — one is running — queues ONE more behind it and returns nil at once. `verifyAll`: also look at
    /// every transcript already stamped (its file stamp, and the file itself only when that moved). `days`: look at the
    /// stamped transcripts of these day folders too.
    @discardableResult
    public func request(verifyAll: Bool, days: Set<String> = []) async -> Outcome? {
        if running {
            queued = (verifyAll: (queued?.verifyAll ?? false) || verifyAll, days: (queued?.days ?? []).union(days))
            return nil
        }
        running = true
        defer { running = false }
        var next: (verifyAll: Bool, days: Set<String>)? = (verifyAll, days)
        var last: Outcome?
        while let now = next {
            last = await pass(verifyAll: now.verifyAll, days: now.days)
            next = queued
            queued = nil
        }
        return last
    }

    /// A transcript was written, or the work that kept it in flight ended (`TranscriptWrites.addObserver`,
    /// `TranscriptsInUse.addEndObserver`): its day folder's stamped transcripts are looked at now — a writer that dropped
    /// the stamp is answered at once, not at the next launch — and one that was owed is tried again. nil when `file` is
    /// not a transcript in a day folder (nothing runs), or a pass is running (queued).
    @discardableResult
    public func transcriptWritten(_ file: URL) async -> Outcome? {
        guard let day = Self.day(ofTranscript: file) else { return nil }
        return await request(verifyAll: false, days: [day])
    }

    /// The day folder of a transcript's path, lexically (no file-system call): a `.json` directly in a folder named like
    /// a day. The session may have been renamed since the log named it, so the whole day is looked at.
    static func day(ofTranscript file: URL) -> String? {
        let day = file.deletingLastPathComponent().lastPathComponent
        return file.pathExtension == "json" && StorageManager.isDayFolderName(day) ? day : nil
    }

    func pass(verifyAll: Bool, days: Set<String> = []) async -> Outcome {
        let env = environment
        var outcome = Outcome()
        guard await env.isIdle() else {
            outcome.stopped = .notIdle
            return outcome
        }

        let folded = await env.reads.outcome("agent stamp: access log", folder: env.stateFile.deletingLastPathComponent().path,
                                             seconds: env.seconds) { () -> (AgentAccessStamp.State, Int) in
            var state = AgentAccessStamp.loadState(env.stateFile)
            let before = state
            let lines = AgentAccessStamp.foldLog(env.logFile, into: &state)
            if state != before { AgentAccessStamp.save(state, to: env.stateFile) }
            return (state, lines)
        }
        guard case .answered(let answer) = folded else {
            outcome.stopped = .folderNotAnswering
            return outcome
        }
        var state = answer.0
        outcome.linesFolded = answer.1
        outcome.pending = state.pending

        let wanted = state.meetings.filter { entry in
            verifyAll || entry.value.written == nil || days.contains { entry.key.hasPrefix($0 + "/") }
        }.keys.sorted()
        guard !wanted.isEmpty else { return outcome }
        guard let root = await env.root() else {
            outcome.stopped = .folderNotAnswering
            return outcome
        }
        env.reads.noteRecordingRoot(root.path)

        let before = state
        candidates: for raw in wanted {
            guard let key = MeetingKey(rawValue: raw), let entry = state.meetings[raw] else { continue }
            let day = root.appendingPathComponent(key.day, isDirectory: true).path
            let found = await env.reads.outcome("agent stamp: find", folder: day, seconds: env.seconds) {
                AgentAccessStamp.locate(key, in: root, folder: env.folder)
            }
            guard case .answered(let location) = found else {
                outcome.stopped = .folderNotAnswering
                break candidates
            }
            // Not found (deleted, another folder, the drive away) or ambiguous: it stays owed and is looked for again.
            guard case .found(let transcript, let stamp) = location else { continue }
            // Seen to say it, and not written since.
            if let written = entry.written, written == AgentAccessStamp.Written(stamp) { continue }

            guard await env.isIdle() else {
                outcome.stopped = .notIdle
                break candidates
            }
            if await env.isInFlight(transcript) {
                state.meetings[raw]?.written = nil
                continue
            }
            let stamped = await env.reads.outcome("agent stamp: write", folder: day, seconds: env.seconds) {
                AgentAccessStamp.stamp(entry.reads, into: transcript, folder: env.folder, io: env.io)
            }
            switch stamped {
            case .answered(.said(let written, let wrote)):
                state.meetings[raw]?.written = written
                if wrote { outcome.written += 1 }
            case .answered(.unconfirmed):
                state.meetings[raw]?.written = nil
                outcome.written += 1
            case .answered(.failed):
                state.meetings[raw]?.written = nil
            case .timedOut:
                state.meetings[raw]?.written = nil
                outcome.stopped = .folderNotAnswering
                break candidates
            }
        }

        if state != before {
            let final = state
            _ = await env.reads.outcome("agent stamp: state", folder: env.stateFile.deletingLastPathComponent().path,
                                        seconds: env.seconds) { AgentAccessStamp.save(final, to: env.stateFile) }
        }
        outcome.pending = state.pending
        AgentAccessStamp.log.info("Agent access stamp: \(outcome.linesFolded, privacy: .public) log lines read, \(outcome.written, privacy: .public) transcripts stamped, \(outcome.pending, privacy: .public) still owed")
        return outcome
    }
}

extension AgentAccessStamp {
    /// How many meetings the log says an agent read whose transcript does not say so yet, as of the last pass: the
    /// recording is not in the recordings folder (another folder, a drive that is away, deleted), was still being
    /// written, or could not be written. What Settings → Agents shows. Blocks on the file: call it off the main thread.
    public static func owed(in stateFile: URL) -> Int { loadState(stateFile).pending }
}

extension AgentAccessLog {
    /// The log's last read, from its last `tailBytes`: what Settings → Agents shows. nil when there is no log, or no
    /// line in its tail that the server wrote. Blocks on the file: call it off the main thread.
    public static func lastRead(in file: URL, tailBytes: Int = 64 * 1024) -> AgentAccessStamp.LoggedRead? {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else { return nil }
        let size = Int64(info.st_size)
        let start = max(0, size - Int64(tailBytes))
        var buffer = [UInt8](repeating: 0, count: Int(size - start))
        let got = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off_t(start)) }
        guard got > 0 else { return nil }
        // Newest first. A last piece with no line end is a line being written; the first piece may be the end of a line
        // that starts before the tail: neither parses, both are passed over.
        for line in buffer[0..<got].split(separator: 0x0A).reversed() {
            if let read = AgentAccessStamp.read(line: Data(line)) { return read }
        }
        return nil
    }
}
