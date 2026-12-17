import Foundation
import Testing
@testable import TranscriberCore

/// Agent access in the record (#152, spec §4.7): every content read the access log records is folded into the
/// transcript it read, by the one writer of `metadata.disclosure`, under the transcript's lock, and nothing ever
/// un-says it. Synthetic transcripts written by the real writer; the log lines by the real `AgentAccessLog`; every
/// path in a temporary folder.
@Suite struct AgentAccessStampTests {

    // MARK: - A library on disk, a log and a stamper

    final class Bed: @unchecked Sendable {
        let folder: URL
        let data: URL
        let root: URL
        let logFile: URL
        let stateFile: URL
        private let lock = NSLock()
        private var _idle: [Bool] = []
        private var _inFlight: Set<String> = []
        private var _reads: [String] = []
        private var _replaces: [String] = []
        private var _failReplace = false
        private var _locked: [Bool] = []
        private var _idleAsked = 0

        init() throws {
            folder = try LibraryFixture.temporaryFolder("agent-stamp")
            data = folder.appendingPathComponent("data", isDirectory: true)
            root = folder.appendingPathComponent("recordings", isDirectory: true)
            try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            logFile = AgentAccessLog.file(in: data)
            stateFile = AgentAccessStamp.stateFile(in: data)
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        /// The answers `isIdle` gives, in order; the last one repeats (idle when none was set).
        var idleAnswers: [Bool] {
            get { lock.withLock { _idle } }
            set { lock.withLock { _idle = newValue } }
        }
        var inFlight: Set<String> {
            get { lock.withLock { _inFlight } }
            set { lock.withLock { _inFlight = newValue } }
        }
        var failReplace: Bool {
            get { lock.withLock { _failReplace } }
            set { lock.withLock { _failReplace = newValue } }
        }
        /// Transcripts read and replaced through the stamp's file seam, by file name.
        var reads: [String] { lock.withLock { _reads } }
        var replaces: [String] { lock.withLock { _replaces } }
        /// Whether the transcript's lock was held at each file call.
        var lockedAtEachCall: [Bool] { lock.withLock { _locked } }
        var idleAsked: Int { lock.withLock { _idleAsked } }
        func forget() { lock.withLock { _reads = []; _replaces = []; _locked = [] } }

        struct Refused: Error {}

        var environment: AgentAccessStamper.Environment {
            var environment = AgentAccessStamper.Environment(
                logFile: logFile, stateFile: stateFile,
                root: { [root] in root },
                isIdle: { [self] in
                    lock.withLock {
                        _idleAsked += 1
                        guard let first = _idle.first else { return true }
                        if _idle.count > 1 { _idle.removeFirst() }
                        return first
                    }
                },
                isInFlight: { [self] url in lock.withLock { _inFlight.contains(url.lastPathComponent) } })
            environment.io = TranscriptDisclosure.IO(
                read: { [self] url in
                    lock.withLock { _reads.append(url.lastPathComponent); _locked.append(TranscriptWrites.isInUse(url)) }
                    return try Data(contentsOf: url)
                },
                replace: { [self] url, data in
                    let refuse = lock.withLock { () -> Bool in
                        _locked.append(TranscriptWrites.isInUse(url))
                        if !_failReplace { _replaces.append(url.lastPathComponent) }
                        return _failReplace
                    }
                    if refuse { throw Refused() }
                    try DurableFile.replace(url, with: data)
                })
            environment.reads = FolderReads(label: "test.agent-stamp-reads.\(UUID().uuidString)")
            return environment
        }

        func stamper() -> AgentAccessStamper { AgentAccessStamper(environment) }

        // MARK: Transcripts

        @discardableResult
        func transcript(_ key: String, disclosure: [String: Any]?? = .none) throws -> URL {
            let url = try LibraryFixture.key(key).transcript(in: root)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            var json = LibraryFixture.transcript([LibraryFixture.line("Ana", "the budget is approved", at: 0)],
                                                 recordedAt: Date(timeIntervalSince1970: 1_797_000_000))
            if case .some(let block) = disclosure {
                var metadata = json["metadata"] as? [String: Any] ?? [:]
                metadata["disclosure"] = block
                json["metadata"] = metadata
            }
            try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]).write(to: url)
            return url
        }

        func disclosure(_ url: URL) throws -> [String: Any]? {
            let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            return (json["metadata"] as? [String: Any])?["disclosure"] as? [String: Any]
        }

        func agentAccess(_ url: URL) throws -> [String: Any]? { try disclosure(url)?["agent_access"] as? [String: Any] }

        // MARK: The log

        func logRead(_ kind: AgentAccessEntry.Kind, of keys: [String], by client: String? = "Claude Desktop",
                     at: Date = AgentAccessStampTests.firstRead) throws {
            try AgentAccessLog(file: logFile).append(AgentAccessEntry(
                at: at, client: .init(reportedName: client, reportedVersion: "1.2"), protocolVersion: "2025-06-18",
                tool: "get_transcript", kind: kind, meetings: try keys.map(LibraryFixture.key), lines: 3, hits: 0))
        }

        /// Bytes straight into the log, as a crash, an editor or another program would leave them.
        func logRaw(_ text: String) throws {
            if !FileManager.default.fileExists(atPath: logFile.path) { FileManager.default.createFile(atPath: logFile.path, contents: nil) }
            let handle = try FileHandle(forWritingTo: logFile)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
        }
    }

    static let firstRead = Date(timeIntervalSince1970: 1_797_430_931)   // 2026-12-16T14:22:11Z
    static let weekly = "2026-12-16/140211-weekly"
    static let budget = "2026-12-15/093000-budget"

    // MARK: - What a content read leaves in the record

    @Test func aContentReadIsStampedIntoItsTranscript() async throws {
        let bed = try Bed()
        let url = try bed.transcript(Self.weekly)
        try bed.logRead(.excerpt, of: [Self.weekly])

        let outcome = try #require(await bed.stamper().request(verifyAll: false))
        #expect(outcome.linesFolded == 1 && outcome.written == 1 && outcome.pending == 0 && outcome.stopped == nil)

        let block = try #require(try bed.disclosure(url))
        #expect(block["transcript_transmitted"] as? Bool == true, "Parley cannot see past the agent: a content read counts as transmitted")
        #expect(block["transcript_transmitted_to"] as? [String] == ["agent (Claude Desktop)"])
        #expect(block["summary_generated"] as? Bool == false, "what the block already said stays")
        let access = try #require(block["agent_access"] as? [String: Any])
        #expect(access["first_at"] as? String == "2026-12-16T14:22:11Z")
        #expect(access["clients"] as? [String] == ["Claude Desktop"])
        #expect(access["kinds"] as? [String] == ["excerpt"])
    }

    @Test(arguments: [AgentAccessEntry.Kind.excerpt, .summary, .transcript])
    func everyContentKindIsStamped(_ kind: AgentAccessEntry.Kind) async throws {
        let bed = try Bed()
        let url = try bed.transcript(Self.weekly)
        try bed.logRead(kind, of: [Self.weekly])
        await bed.stamper().request(verifyAll: false)
        #expect(try bed.agentAccess(url)?["kinds"] as? [String] == [kind.rawValue])
        #expect(try bed.disclosure(url)?["transcript_transmitted"] as? Bool == true)
    }

    /// A listing — names, dates, people — is logged, not stamped: it is not transcript text.
    @Test func aListingDoesNotStamp() async throws {
        let bed = try Bed()
        let url = try bed.transcript(Self.weekly)
        let before = try Data(contentsOf: url)
        try bed.logRead(.metadata, of: [Self.weekly])

        let outcome = try #require(await bed.stamper().request(verifyAll: true))
        #expect(outcome.linesFolded == 1 && outcome.written == 0 && outcome.pending == 0)
        #expect(try Data(contentsOf: url) == before)
        #expect(bed.reads.isEmpty && bed.replaces.isEmpty, "the transcript is not even opened")
        #expect(try bed.disclosure(url)?["transcript_transmitted"] as? Bool == false)
    }

    /// One search read ten meetings: each of them says so.
    @Test func everyMeetingOfAReadIsStamped() async throws {
        let bed = try Bed()
        let weekly = try bed.transcript(Self.weekly), budget = try bed.transcript(Self.budget)
        let untouched = try bed.transcript("2026-12-14/100000-other")
        try bed.logRead(.excerpt, of: [Self.weekly, Self.budget])
        let outcome = try #require(await bed.stamper().request(verifyAll: false))
        #expect(outcome.written == 2)
        #expect(try bed.agentAccess(weekly) != nil && bed.agentAccess(budget) != nil)
        #expect(try bed.agentAccess(untouched) == nil)
        #expect(try bed.disclosure(untouched)?["transcript_transmitted"] as? Bool == false, "a meeting no agent read is not marked")
    }

    /// A transcript written before the disclosure block existed gains only what is known: that an agent read it.
    @Test func aTranscriptWithNoDisclosureGainsOnlyWhatIsKnown() async throws {
        let bed = try Bed()
        let url = try bed.transcript(Self.weekly, disclosure: .some(nil))
        #expect(try bed.disclosure(url) == nil)
        try bed.logRead(.transcript, of: [Self.weekly])
        await bed.stamper().request(verifyAll: false)
        let block = try #require(try bed.disclosure(url))
        #expect(Set(block.keys) == ["transcript_transmitted", "transcript_transmitted_to", "agent_access"],
                "nothing is claimed about a summary")
    }

    // MARK: - Once per new fact, and idempotent

    @Test func theFoldIsIdempotent() async throws {
        let bed = try Bed()
        let url = try bed.transcript(Self.weekly)
        try bed.logRead(.excerpt, of: [Self.weekly])
        let stamper = bed.stamper()
        await stamper.request(verifyAll: false)
        let stamped = try Data(contentsOf: url)
        let stampedAt = try #require(SourceStamp.read(path: url.path))
        bed.forget()

        for verifyAll in [false, true] {
            let again = try #require(await stamper.request(verifyAll: verifyAll))
            #expect(again.written == 0 && again.pending == 0 && again.linesFolded == 0)
        }
        #expect(bed.replaces.isEmpty)
        #expect(bed.reads.isEmpty, "a transcript whose file did not move is not read again")
        #expect(SourceStamp.read(path: url.path) == stampedAt)

        // Without what it remembers, the log is folded from its first line: every transcript is looked at, none rewritten.
        try FileManager.default.removeItem(at: bed.stateFile)
        let fresh = try #require(await bed.stamper().request(verifyAll: false))
        #expect(fresh.linesFolded == 1 && fresh.written == 0 && fresh.pending == 0)
        #expect(bed.reads == [url.lastPathComponent] && bed.replaces.isEmpty)
        #expect(try Data(contentsOf: url) == stamped)
    }

    /// A transcript is rewritten once per new client or kind, not once per read.
    @Test func aTranscriptIsRewrittenOncePerClientAndKind() async throws {
        let bed = try Bed()
        let url = try bed.transcript(Self.weekly)
        let stamper = bed.stamper()
        for minute in 0..<5 {
            try bed.logRead(.excerpt, of: [Self.weekly], at: Self.firstRead.addingTimeInterval(Double(minute) * 60))
        }
        #expect(try #require(await stamper.request(verifyAll: false)).written == 1)
        #expect(bed.replaces.count == 1, "five reads of one kind by one client: one rewrite")

        try bed.logRead(.excerpt, of: [Self.weekly], at: Self.firstRead.addingTimeInterval(3_600))
        #expect(try #require(await stamper.request(verifyAll: false)).written == 0, "nothing new to say")
        #expect(bed.replaces.count == 1)

        try bed.logRead(.transcript, of: [Self.weekly], at: Self.firstRead.addingTimeInterval(7_200))
        #expect(try #require(await stamper.request(verifyAll: false)).written == 1)
        try bed.logRead(.transcript, of: [Self.weekly], by: "Claude Code", at: Self.firstRead.addingTimeInterval(9_000))
        #expect(try #require(await stamper.request(verifyAll: false)).written == 1)
        #expect(bed.replaces.count == 3)

        let block = try #require(try bed.disclosure(url))
        let access = try #require(block["agent_access"] as? [String: Any])
        #expect(access["clients"] as? [String] == ["Claude Desktop", "Claude Code"])
        #expect(access["kinds"] as? [String] == ["excerpt", "transcript"])
        #expect(access["first_at"] as? String == "2026-12-16T14:22:11Z", "the first read stays the first")
        #expect(block["transcript_transmitted_to"] as? [String] == ["agent (Claude Desktop)", "agent (Claude Code)"])
    }

    // MARK: - Never un-said

    static let earlier: [String: Any] = [
        "summary_generated": true, "summary_endpoint": "remote (api.example.com)",
        "transcript_transmitted": true, "transcript_transmitted_to": ["remote (api.example.com)", "agent (Old Client)"],
        "agent_access": ["first_at": "2026-11-01T09:00:00Z", "clients": ["Old Client"], "kinds": ["transcript"],
                         "from_a_later_parley": 7] as [String: Any],
        "a_key_this_build_does_not_know": ["kept": true],
    ]

    @Test func aLaterReadNeverRemovesOrWeakensAnEarlierStamp() async throws {
        let bed = try Bed()
        let url = try bed.transcript(Self.weekly, disclosure: Self.earlier)
        try bed.logRead(.excerpt, of: [Self.weekly], by: "Claude Code")
        await bed.stamper().request(verifyAll: false)

        let block = try #require(try bed.disclosure(url))
        #expect(block["summary_generated"] as? Bool == true)
        #expect(block["summary_endpoint"] as? String == "remote (api.example.com)")
        #expect(block["transcript_transmitted"] as? Bool == true)
        #expect(block["transcript_transmitted_to"] as? [String] == ["remote (api.example.com)", "agent (Old Client)", "agent (Claude Code)"])
        #expect((block["a_key_this_build_does_not_know"] as? [String: Any])?["kept"] as? Bool == true)
        let access = try #require(block["agent_access"] as? [String: Any])
        #expect(access["first_at"] as? String == "2026-11-01T09:00:00Z", "a later read never moves the first one")
        #expect(access["clients"] as? [String] == ["Old Client", "Claude Code"])
        #expect(access["kinds"] as? [String] == ["transcript", "excerpt"])
        #expect(access["from_a_later_parley"] as? Int == 7)
    }

    /// The other writer of the block: a summary made after an agent read must not make the transcript read "airgapped"
    /// again, nor drop who read it.
    @Test func aSummaryStampNeverRemovesAnAgentRead() async throws {
        let bed = try Bed()
        let url = try bed.transcript(Self.weekly)
        try bed.logRead(.transcript, of: [Self.weekly])
        await bed.stamper().request(verifyAll: false)

        for disclosure in [SummaryDisclosure.attempted(endpoint: "http://127.0.0.1:1234"), .generated(endpoint: "http://127.0.0.1:1234"),
                           .airgapped] {
            try MeetingSummarizer.stampDisclosure(disclosure, into: url)
            let block = try #require(try bed.disclosure(url))
            #expect(block["transcript_transmitted"] as? Bool == true, "a local summary never un-says an agent's read")
            #expect(block["transcript_transmitted_to"] as? [String] == ["agent (Claude Desktop)"])
            #expect((block["agent_access"] as? [String: Any])?["clients"] as? [String] == ["Claude Desktop"])
        }
        let block = try #require(try bed.disclosure(url))
        #expect(block["summary_generated"] as? Bool == true && block["summary_endpoint"] as? String == "local (127.0.0.1:1234)")
    }

    /// Whatever the block held and whatever is added, the result says at least what it said before.
    @Test func mergingOnlyEverAdds() throws {
        let blocks: [[String: Any]?] = [
            nil, [:], SummaryDisclosure.airgapped.asMetadataDictionary(),
            SummaryDisclosure.generated(endpoint: "https://api.example.com/v1").asMetadataDictionary(), Self.earlier,
            ["transcript_transmitted": true, "summary_endpoint": "remote (old.example.com)"],   // before the host list existed
            ["transcript_transmitted": true],   // transmitted, with no host on record
            ["agent_access": ["clients": ["A", 3, "B"], "kinds": "transcript", "first_at": "not a date"] as [String: Any]],
        ]
        let late = TranscriptDisclosure.AgentReads(firstAt: Date(timeIntervalSince1970: 1_900_000_000), clients: ["Late"], kinds: ["summary"])
        let early = TranscriptDisclosure.AgentReads(firstAt: Date(timeIntervalSince1970: 1_000_000_000), clients: ["Early"], kinds: ["excerpt"])
        let additions: [TranscriptDisclosure.Addition] = [
            .init(), .init(agent: late), .init(agent: early), .init(summary: .airgapped),
            .init(summary: .attempted(endpoint: "http://localhost:1234")), .init(summary: .generated(endpoint: "https://llm.example.org")),
            .init(summary: .airgapped, agent: late),
        ]
        func strings(_ raw: Any?) -> [String] { (raw as? [Any])?.compactMap { $0 as? String } ?? [] }
        for block in blocks {
            for first in additions {
                for second in additions {
                    let once = TranscriptDisclosure.merged(block, adding: first)
                    let twice = TranscriptDisclosure.merged(once, adding: second)
                    for (before, after) in [(block ?? [:], once), (once, twice)] {
                        let label = "\(before) + … = \(after)"
                        for key in before.keys { #expect(after[key] != nil || key == "summary_endpoint", "\(key) dropped: \(label)") }
                        if before["transcript_transmitted"] as? Bool == true { #expect(after["transcript_transmitted"] as? Bool == true, "\(label)") }
                        if before["summary_generated"] as? Bool == true { #expect(after["summary_generated"] as? Bool == true, "\(label)") }
                        let hostsKept = Set(strings(after["transcript_transmitted_to"])).isSuperset(of: strings(before["transcript_transmitted_to"]))
                        #expect(hostsKept, "\(label)")
                        let was = before["agent_access"] as? [String: Any] ?? [:], now = after["agent_access"] as? [String: Any] ?? [:]
                        let clientsKept = Set(strings(now["clients"])).isSuperset(of: strings(was["clients"]))
                        let kindsKept = Set(strings(now["kinds"])).isSuperset(of: strings(was["kinds"]))
                        #expect(clientsKept && kindsKept, "\(label)")
                        if let text = was["first_at"] as? String, let then = AgentAccessDates.date(text) {
                            let first = (now["first_at"] as? String).flatMap { AgentAccessDates.date($0) }
                            #expect(first != nil && first! <= then, "\(label)")
                        }
                        if before["agent_access"] != nil { #expect(after["agent_access"] != nil, "\(label)") }
                    }
                    // Said twice is said once.
                    #expect(NSDictionary(dictionary: TranscriptDisclosure.merged(once, adding: first)).isEqual(to: once))
                    if first.agent != nil {
                        #expect(once["transcript_transmitted"] as? Bool == true)
                        #expect(strings(once["transcript_transmitted_to"]).contains("agent (\(first.agent!.clients[0]))"))
                    }
                }
            }
        }
    }

    /// An agent's read is a transmission whether or not anything names the client.
    @Test func anAgentReadAloneMarksTheTranscriptTransmitted() {
        let reads = TranscriptDisclosure.AgentReads(firstAt: Self.firstRead, clients: [], kinds: ["transcript"])
        let block = TranscriptDisclosure.merged(SummaryDisclosure.airgapped.asMetadataDictionary(), adding: .init(agent: reads))
        #expect(block["transcript_transmitted"] as? Bool == true)
        #expect((block["agent_access"] as? [String: Any])?["kinds"] as? [String] == ["transcript"])
    }

    /// A transcript written again since it was stamped — re-transcribed, finished a second time, restored from a backup —
    /// is seen at the next launch or return to idle, and says it again.
    @Test func aTranscriptWrittenAgainIsStampedAgain() async throws {
        let bed = try Bed()
        let url = try bed.transcript(Self.weekly)
        try bed.logRead(.transcript, of: [Self.weekly])
        let stamper = bed.stamper()
        await stamper.request(verifyAll: false)
        #expect(try bed.agentAccess(url) != nil)

        try bed.transcript(Self.weekly)   // a fresh transcript at the same path: "airgapped" again
        #expect(try bed.agentAccess(url) == nil)
        let checked = try #require(await stamper.request(verifyAll: true))
        #expect(checked.written == 1 && checked.pending == 0)
        let block = try #require(try bed.disclosure(url))
        #expect(block["transcript_transmitted"] as? Bool == true)
        #expect((block["agent_access"] as? [String: Any])?["first_at"] as? String == "2026-12-16T14:22:11Z")
    }

    /// The log is the authority, and a log somebody removed does not un-say what it said: the next log is folded from
    /// its first line, on top of what was already folded.
    @Test func aRemovedOrReplacedLogDoesNotUnSay() async throws {
        let bed = try Bed()
        let weekly = try bed.transcript(Self.weekly), budget = try bed.transcript(Self.budget)
        try bed.logRead(.transcript, of: [Self.weekly])
        try bed.logRead(.transcript, of: [Self.weekly], at: Self.firstRead.addingTimeInterval(60))
        let stamper = bed.stamper()
        await stamper.request(verifyAll: false)

        try FileManager.default.removeItem(at: bed.logFile)
        #expect(try #require(await stamper.request(verifyAll: true)).pending == 0)
        try bed.logRead(.summary, of: [Self.budget], by: "Claude Code")   // a new, shorter log
        let outcome = try #require(await stamper.request(verifyAll: false))
        #expect(outcome.linesFolded == 1 && outcome.written == 1)
        #expect(try bed.agentAccess(budget)?["clients"] as? [String] == ["Claude Code"])

        try bed.transcript(Self.weekly)   // written again: what the removed log said is still owed to it
        await stamper.request(verifyAll: true)
        #expect(try bed.agentAccess(weekly)?["clients"] as? [String] == ["Claude Desktop"])
    }

    // MARK: - One writer, under the lock

    @Test func theStampIsWrittenUnderTheTranscriptsLock() async throws {
        let bed = try Bed()
        try bed.transcript(Self.weekly)
        try bed.logRead(.excerpt, of: [Self.weekly])
        await bed.stamper().request(verifyAll: false)
        #expect(bed.replaces.count == 1)
        #expect(!bed.lockedAtEachCall.isEmpty && bed.lockedAtEachCall.allSatisfy { $0 }, "every read and the replace run inside TranscriptWrites.exclusive")
    }

    /// The summary's stamp is the block's other writer: it waits for the transcript's lock like every rewrite.
    @Test func theSummaryStampWaitsForTheTranscriptsLock() throws {
        let bed = try Bed()
        let url = try bed.transcript(Self.weekly)
        let holding = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            TranscriptWrites.exclusive(url) {
                holding.signal()
                release.wait()
            }
        }
        holding.wait()
        Thread.detachNewThread {
            try? MeetingSummarizer.stampDisclosure(.generated(endpoint: "https://api.example.com/v1"), into: url)
            done.signal()
        }
        #expect(done.wait(timeout: .now() + 0.3) == .timedOut, "the stamp does not run while another writer holds the transcript")
        #expect(try bed.disclosure(url)?["summary_generated"] as? Bool == false)
        release.signal()
        #expect(done.wait(timeout: .now() + 10) == .success)
        #expect(try bed.disclosure(url)?["summary_generated"] as? Bool == true)
    }

    /// Nothing but assembly and the one writer sets a transcript's disclosure.
    @Test func theDisclosureBlockHasOneWriter() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var writers: [String] = []
        for folder in ["TranscriberCore", "TranscriberApp", "AudioCaptureHelper"] {
            let files = FileManager.default.enumerator(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil)
            while let file = files?.nextObject() as? URL {
                guard file.pathExtension == "swift" else { continue }
                let code = try String(contentsOf: file, encoding: .utf8)
                if code.range(of: #"\["disclosure"\]\s*=[^=]"#, options: .regularExpression) != nil { writers.append(file.lastPathComponent) }
            }
        }
        #expect(writers.sorted() == ["TranscriptAssembler.swift", "TranscriptDisclosure.swift"])
        let writer = try String(contentsOf: root.appendingPathComponent("TranscriberCore/TranscriptDisclosure.swift"), encoding: .utf8)
        #expect(writer.contains("try TranscriptWrites.exclusive(transcript) {"))
        let summarizer = try String(contentsOf: root.appendingPathComponent("TranscriberCore/MeetingSummarizer.swift"), encoding: .utf8)
        #expect(summarizer.contains("try TranscriptDisclosure.add(TranscriptDisclosure.Addition(summary: disclosure), to: transcriptPath)"))
    }

    @Test func aWriteThatFailsStaysOwed() async throws {
        let bed = try Bed()
        let url = try bed.transcript(Self.weekly)
        let before = try Data(contentsOf: url)
        try bed.logRead(.excerpt, of: [Self.weekly])
        bed.failReplace = true
        let stamper = bed.stamper()
        let failed = try #require(await stamper.request(verifyAll: false))
        #expect(failed.written == 0 && failed.pending == 1)
        #expect(try Data(contentsOf: url) == before)

        bed.failReplace = false
        let retried = try #require(await stamper.request(verifyAll: false))
        #expect(retried.linesFolded == 0 && retried.written == 1 && retried.pending == 0, "owed until it is written, with no new log line")
        #expect(try bed.agentAccess(url) != nil)
    }

    // MARK: - Only while idle, never a session in flight

    @Test func nothingIsStampedWhileParleyIsNotIdle() async throws {
        let bed = try Bed()
        let url = try bed.transcript(Self.weekly)
        let before = try Data(contentsOf: url)
        try bed.logRead(.transcript, of: [Self.weekly])
        bed.idleAnswers = [false]
        let stamper = bed.stamper()
        let outcome = try #require(await stamper.request(verifyAll: true))
        #expect(outcome.stopped == .notIdle && outcome.written == 0 && outcome.linesFolded == 0)
        #expect(try Data(contentsOf: url) == before)
        #expect(!FileManager.default.fileExists(atPath: bed.stateFile.path), "not even the log is read while Parley records")

        bed.idleAnswers = [true]
        #expect(try #require(await stamper.request(verifyAll: true)).written == 1, "the return to idle stamps it")
    }

    /// A recording that starts during a pass: the pass stops before its next write.
    @Test func aPassStopsWhenParleyStopsBeingIdle() async throws {
        let bed = try Bed()
        try bed.transcript(Self.weekly)
        try bed.transcript(Self.budget)
        try bed.logRead(.transcript, of: [Self.weekly, Self.budget])
        bed.idleAnswers = [true, true, false]   // the pass's start, the first write, then a recording started
        let stamper = bed.stamper()
        let outcome = try #require(await stamper.request(verifyAll: false))
        #expect(outcome.stopped == .notIdle && outcome.written == 1 && outcome.pending == 1)
        #expect(bed.replaces.count == 1)

        bed.idleAnswers = [true]
        let after = try #require(await stamper.request(verifyAll: false))
        #expect(after.written == 1 && after.pending == 0)
    }

    @Test func aSessionInFlightIsLeftUntilItIsDone() async throws {
        let bed = try Bed()
        let weekly = try bed.transcript(Self.weekly), budget = try bed.transcript(Self.budget)
        let before = try Data(contentsOf: weekly)
        try bed.logRead(.transcript, of: [Self.weekly, Self.budget])
        bed.inFlight = [weekly.lastPathComponent]
        let stamper = bed.stamper()
        let outcome = try #require(await stamper.request(verifyAll: false))
        #expect(outcome.written == 1 && outcome.pending == 1 && outcome.stopped == nil)
        #expect(try Data(contentsOf: weekly) == before, "a transcript the pipeline may still write is not touched")
        #expect(!bed.reads.contains(weekly.lastPathComponent))
        #expect(try bed.agentAccess(budget) != nil)

        bed.inFlight = []
        #expect(try #require(await stamper.request(verifyAll: false)).written == 1)
        #expect(try bed.agentAccess(weekly) != nil)
    }

    /// A pass asked for while one runs queues ONE more behind it; it never runs beside it.
    @Test(.timeLimit(.minutes(1))) func requestsDuringAPassQueueOneMore() async throws {
        let bed = try Bed()
        let entered = AsyncStream<Void>.makeStream()
        let gate = Gate()
        var environment = bed.environment
        environment.isIdle = {
            entered.continuation.yield()
            await gate.wait()
            return true
        }
        let stamper = AgentAccessStamper(environment)
        let first = Task { await stamper.request(verifyAll: false) }
        var iterator = entered.stream.makeAsyncIterator()
        await iterator.next()   // the first pass is inside, waiting
        // A request that ran beside it would wait at the gate too: it is let through after a while, to fail here
        // instead of hanging the suite.
        let rescue = Task {
            try await Task.sleep(for: .seconds(5))
            await gate.open()
        }
        let during = [await stamper.request(verifyAll: false), await stamper.request(verifyAll: true),
                      await stamper.request(verifyAll: false)]
        rescue.cancel()
        #expect(during == [nil, nil, nil], "each returns at once: queued, not run")
        await gate.open()
        #expect(await first.value != nil)
        await iterator.next()   // the one queued pass ran
        entered.continuation.finish()
        var more = 0
        while await iterator.next() != nil { more += 1 }
        #expect(more == 0, "three requests during a pass are one more pass")
    }

    actor Gate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func open() {
            isOpen = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }

    /// A recordings folder that does not answer ends the pass; nothing waits on it for ever, and the read stays owed.
    @Test func aFolderThatDoesNotAnswerEndsThePass() async throws {
        let bed = try Bed()
        try bed.transcript(Self.weekly)
        try bed.logRead(.transcript, of: [Self.weekly])
        let hang = DispatchSemaphore(value: 0)
        defer { hang.signal() }
        var environment = bed.environment
        environment.reads = FolderReads(label: "test.agent-stamp-hang.\(UUID().uuidString)", beforeEachRead: { label in
            if label == "agent stamp: find" { hang.wait() }
        })
        environment.seconds = 0.3
        let outcome = try #require(await AgentAccessStamper(environment).request(verifyAll: false))
        #expect(outcome.stopped == .folderNotAnswering && outcome.written == 0 && outcome.pending == 1)
    }

    // MARK: - A transcript written while Parley runs

    /// A later writer dropped the stamp (a transcript written again from scratch). The write itself asks: that
    /// transcript's day folder is checked at once, not at the next launch.
    @Test func aStampDroppedByALaterWriteIsPutBackWhenThatTranscriptIsWritten() async throws {
        let bed = try Bed()
        let weekly = try bed.transcript(Self.weekly), budget = try bed.transcript(Self.budget)
        try bed.logRead(.transcript, of: [Self.weekly, Self.budget])
        let stamper = bed.stamper()
        #expect(try #require(await stamper.request(verifyAll: false)).written == 2)
        try bed.transcript(Self.weekly)
        try bed.transcript(Self.budget)   // both written again: neither says it now
        bed.forget()

        // New lines in the log are not a reason to look at a transcript already stamped.
        #expect(try #require(await stamper.request(verifyAll: false)).written == 0)
        #expect(bed.reads.isEmpty)

        let outcome = try #require(await stamper.transcriptWritten(weekly))
        #expect(outcome.written == 1 && outcome.pending == 0)
        #expect(try bed.agentAccess(weekly)?["clients"] as? [String] == ["Claude Desktop"])
        #expect(try bed.agentAccess(budget) == nil && !bed.reads.contains(budget.lastPathComponent), "only the day that was written is looked at")
        // Its own write is such a write too: it finds nothing more to do, and ends there.
        bed.forget()
        #expect(try #require(await stamper.transcriptWritten(weekly)).written == 0)
        #expect(bed.reads.isEmpty && bed.replaces.isEmpty)
    }

    /// A session renamed and written in one go: the write names the new file, the entry the old id. Same day, so found.
    @Test func aWriteUnderAnotherNameOfThatDayIsChecked() async throws {
        let bed = try Bed()
        let weekly = try bed.transcript(Self.weekly)
        try bed.logRead(.transcript, of: [Self.weekly])
        let stamper = bed.stamper()
        await stamper.request(verifyAll: false)
        try FileManager.default.removeItem(at: weekly)
        let renamed = try bed.transcript("2026-12-16/140211-budget-review")   // written without the stamp
        #expect(try #require(await stamper.transcriptWritten(renamed)).written == 1)
        #expect(try bed.agentAccess(renamed) != nil)
    }

    /// Only a transcript in a day folder is a reason to look.
    @Test func aWriteThatIsNotATranscriptInADayFolderAsksForNothing() async throws {
        let bed = try Bed()
        try bed.transcript(Self.weekly)
        try bed.logRead(.transcript, of: [Self.weekly])
        let stamper = bed.stamper()
        #expect(await stamper.transcriptWritten(bed.root.appendingPathComponent("notes.json")) == nil)
        #expect(await stamper.transcriptWritten(bed.root.appendingPathComponent("2026-12-16/140211-weekly-summary.md")) == nil)
        #expect(await stamper.transcriptWritten(bed.folder.appendingPathComponent("elsewhere/x.json")) == nil)
        #expect(bed.idleAsked == 0 && !FileManager.default.fileExists(atPath: bed.stateFile.path), "no pass ran")
        #expect(AgentAccessStamper.day(ofTranscript: bed.root.appendingPathComponent("2026-12-16/140211-weekly.json")) == "2026-12-16")
    }

    /// Writes that arrive during a pass queue ONE pass that covers all their days.
    @Test(.timeLimit(.minutes(1))) func writesDuringAPassAreCheckedTogetherAfterIt() async throws {
        let bed = try Bed()
        let weekly = try bed.transcript(Self.weekly), budget = try bed.transcript(Self.budget)
        try bed.logRead(.transcript, of: [Self.weekly, Self.budget])
        await bed.stamper().request(verifyAll: false)
        try bed.transcript(Self.weekly)
        try bed.transcript(Self.budget)

        let entered = AsyncStream<Void>.makeStream()
        let gate = Gate()
        var environment = bed.environment
        environment.isIdle = {
            entered.continuation.yield()
            await gate.wait()
            return true
        }
        let stamper = AgentAccessStamper(environment)
        let first = Task { await stamper.request(verifyAll: false) }
        var iterator = entered.stream.makeAsyncIterator()
        await iterator.next()   // the first pass is inside, waiting
        let rescue = Task {
            try await Task.sleep(for: .seconds(5))
            await gate.open()
        }
        let during = [await stamper.transcriptWritten(weekly), await stamper.transcriptWritten(budget)]
        rescue.cancel()
        #expect(during == [nil, nil])
        await gate.open()
        #expect(await first.value != nil)
        #expect(try bed.agentAccess(weekly) != nil && bed.agentAccess(budget) != nil, "the queued pass looked at both days")
    }

    /// A transcript left alone while its summary ran is stamped when that ends: the end is an event, not a wait.
    @Test func theEndOfATranscriptsUseTellsItsObservers() {
        let inUse = TranscriptsInUse()
        let ended = Ended()
        inUse.addEndObserver { ended.note($0) }
        let a = URL(fileURLWithPath: "/tmp/rec/2026-12-16/140211-weekly.json"), b = URL(fileURLWithPath: "/tmp/rec/2026-12-15/093000-budget.json")
        inUse.begin(a)
        inUse.begin(a)
        inUse.begin(b)
        inUse.end(a)
        #expect(ended.paths.isEmpty, "still in use once")
        inUse.end(a)
        #expect(ended.paths == [a.path])
        #expect(!inUse.contains(a), "the observer is told after it is free")
        inUse.end(b)
        inUse.end(b)   // an end too many tells nobody twice
        #expect(ended.paths == [a.path, b.path])
    }

    final class Ended: @unchecked Sendable {
        private let lock = NSLock()
        private var _paths: [String] = []
        var paths: [String] { lock.withLock { _paths } }
        func note(_ url: URL) { lock.withLock { _paths.append(url.path) } }
    }

    // MARK: - Which transcript

    /// The meeting was renamed since the agent read it: found by its day and start time, as the index answers.
    @Test func aRenamedSessionIsFoundByItsDayAndStartTime() async throws {
        let bed = try Bed()
        let renamed = try bed.transcript("2026-12-16/140211-budget-review")
        let other = try bed.transcript("2026-12-16/150000-weekly")
        try bed.logRead(.transcript, of: [Self.weekly])
        let outcome = try #require(await bed.stamper().request(verifyAll: false))
        #expect(outcome.written == 1 && outcome.pending == 0)
        #expect(try bed.agentAccess(renamed) != nil)
        #expect(try bed.agentAccess(other) == nil, "the same name at another time is another meeting")
    }

    /// Two recordings of that second, neither under the id: which was read is not known, so neither is written — and
    /// the read stays owed, never dropped.
    @Test func anAmbiguousRenameIsNeverGuessed() async throws {
        let bed = try Bed()
        let a = try bed.transcript("2026-12-16/140211-a"), b = try bed.transcript("2026-12-16/140211-b")
        try bed.logRead(.transcript, of: [Self.weekly])
        let outcome = try #require(await bed.stamper().request(verifyAll: false))
        #expect(outcome.written == 0 && outcome.pending == 1)
        #expect(try bed.agentAccess(a) == nil && bed.agentAccess(b) == nil)
    }

    @Test func aTranscriptThatIsNotThereStaysOwedUntilItIs() async throws {
        let bed = try Bed()
        try bed.logRead(.transcript, of: [Self.weekly])
        let stamper = bed.stamper()
        let outcome = try #require(await stamper.request(verifyAll: false))
        #expect(outcome.written == 0 && outcome.pending == 1 && outcome.stopped == nil)

        let url = try bed.transcript(Self.weekly)   // the drive is back
        let later = try #require(await stamper.request(verifyAll: false))
        #expect(later.linesFolded == 0 && later.written == 1 && later.pending == 0)
        #expect(try bed.agentAccess(url) != nil)
    }

    // MARK: - The log is a file anyone can edit

    /// A meeting id is only ever a recording's: nothing in the log can name another file to rewrite.
    @Test func anIdThatIsNotARecordingNamesNoFile() async throws {
        let bed = try Bed()
        let url = try bed.transcript(Self.weekly)
        let outside = bed.folder.appendingPathComponent("outside.json")
        try Data(#"{"metadata":{},"segments":[]}"#.utf8).write(to: outside)
        let before = try Data(contentsOf: outside)
        try bed.logRaw(#"{"at":"2026-12-16T14:22:11Z","client":{"name":"X"},"kind":"transcript","meetings":["../outside","2026-12-16/../../outside","2026-12-16/session","/etc/hosts",7,"\#(Self.weekly)"],"lines":1,"hits":0,"protocol":"2025-06-18","tool":"get_transcript"}"# + "\n")
        let outcome = try #require(await bed.stamper().request(verifyAll: false))
        #expect(outcome.written == 1 && outcome.pending == 0)
        #expect(try bed.agentAccess(url)?["clients"] as? [String] == ["X"])
        #expect(try Data(contentsOf: outside) == before)
        #expect(Set(AgentAccessStamp.loadState(bed.stateFile).meetings.keys) == [Self.weekly])
    }

    /// What Settings → Agents counts: the meetings the log says an agent read whose transcript does not say so yet.
    @Test func whatIsStillOwedIsCounted() async throws {
        let bed = try Bed()
        #expect(AgentAccessStamp.owed(in: bed.stateFile) == 0, "no file: nothing known to be owed")
        try bed.transcript(Self.weekly)
        try bed.logRead(.transcript, of: [Self.weekly, Self.budget])   // the second is in no folder Parley reads
        await bed.stamper().request(verifyAll: false)
        #expect(AgentAccessStamp.owed(in: bed.stateFile) == 1)
        try bed.transcript(Self.budget)
        await bed.stamper().request(verifyAll: false)
        #expect(AgentAccessStamp.owed(in: bed.stateFile) == 0)
    }

    /// The client's name is self-reported: printable, at most 64 characters, `unknown` when it gave none.
    @Test func aClientNameIsCleanedBeforeItReachesATranscript() async throws {
        let bed = try Bed()
        let weekly = try bed.transcript(Self.weekly), budget = try bed.transcript(Self.budget)
        let long = String(repeating: "n", count: 200)
        try bed.logRaw(#"{"at":"2026-12-16T14:22:11Z","client":{"name":"Evil\nClient\u0007​ \#(long)"},"kind":"transcript","meetings":["\#(Self.weekly)"]}"# + "\n")
        try bed.logRaw(#"{"at":"2026-12-16T14:22:11Z","client":{},"kind":"summary","meetings":["\#(Self.budget)"]}"# + "\n")
        await bed.stamper().request(verifyAll: false)

        let name = try #require((try bed.agentAccess(weekly)?["clients"] as? [String])?.first)
        #expect(name.count == 64 && name.hasPrefix("EvilClient n"))
        #expect(name.unicodeScalars.allSatisfy { $0.properties.generalCategory != .control && $0.properties.generalCategory != .format })
        #expect(try bed.agentAccess(budget)?["clients"] as? [String] == ["unknown"])
        #expect(try bed.disclosure(budget)?["transcript_transmitted_to"] as? [String] == ["agent (unknown)"])
    }

    /// A line still being written (no line end yet) waits; a line that is not the server's is passed over, and the
    /// lines around it still count.
    @Test func tornAndForeignLinesNeitherStampNorBlock() async throws {
        let bed = try Bed()
        let weekly = try bed.transcript(Self.weekly), budget = try bed.transcript(Self.budget)
        try bed.logRaw("not json at all\n{\"kind\":\"transcript\"}\n[1,2,3]\n")
        try bed.logRead(.transcript, of: [Self.budget])
        let line = #"{"at":"2026-12-16T14:22:11Z","client":{"name":"Claude Desktop"},"kind":"transcript","meetings":["\#(Self.weekly)"]}"#
        try bed.logRaw(line)   // no newline: the write is not finished
        let stamper = bed.stamper()
        let first = try #require(await stamper.request(verifyAll: false))
        #expect(first.linesFolded == 4 && first.written == 1)
        #expect(try bed.agentAccess(budget) != nil)
        #expect(try bed.agentAccess(weekly) == nil, "half a line is not a read yet")

        try bed.logRaw("\n")
        let second = try #require(await stamper.request(verifyAll: false))
        #expect(second.linesFolded == 1 && second.written == 1)
        #expect(try bed.agentAccess(weekly) != nil)
    }

    /// A log longer than one read is folded to its end, a line across two reads included.
    @Test func aLongLogIsFoldedToItsEnd() throws {
        let bed = try Bed()
        var keys: [String] = []
        for minute in 0..<40 {
            let key = String(format: "2026-12-16/14%02d00-m", minute)
            keys.append(key)
            try bed.logRead(.excerpt, of: [key], at: Self.firstRead.addingTimeInterval(Double(minute)))
        }
        var state = AgentAccessStamp.State()
        #expect(AgentAccessStamp.foldLog(bed.logFile, into: &state, chunkBytes: 300) == 40)
        #expect(Set(state.meetings.keys) == Set(keys))
        let logBytes = Int64(try Data(contentsOf: bed.logFile).count)
        #expect(state.log?.offset == logBytes)
        #expect(AgentAccessStamp.foldLog(bed.logFile, into: &state, chunkBytes: 300) == 0, "nothing is read twice")
    }

    /// A kind this build does not know is content (over-claiming is the safe direction); a kind that is not a word is
    /// not a line the server wrote.
    @Test func aKindThisBuildDoesNotKnowCountsAsContent() async throws {
        let bed = try Bed()
        let weekly = try bed.transcript(Self.weekly), budget = try bed.transcript(Self.budget)
        try bed.logRaw(#"{"at":"2026-12-16T14:22:11Z","client":{"name":"C"},"kind":"audio_clip","meetings":["\#(Self.weekly)"]}"# + "\n")
        try bed.logRaw(#"{"at":"2026-12-16T14:22:11Z","client":{"name":"C"},"kind":"Not A Kind\"}","meetings":["\#(Self.budget)"]}"# + "\n")
        await bed.stamper().request(verifyAll: false)
        #expect(try bed.agentAccess(weekly)?["kinds"] as? [String] == ["audio_clip"])
        #expect(try bed.agentAccess(budget) == nil)
    }

    // MARK: - What it remembers

    @Test func whatItRemembersIsPrivateAndLeavesNoTemporary() async throws {
        let bed = try Bed()
        try bed.transcript(Self.weekly)
        try bed.logRead(.transcript, of: [Self.weekly])
        await bed.stamper().request(verifyAll: false)
        let attributes = try FileManager.default.attributesOfItem(atPath: bed.stateFile.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: bed.data.path).sorted() == ["agent-access-stamps.json", "agent-access.jsonl"])
        let state = AgentAccessStamp.loadState(bed.stateFile)
        let logBytes = Int64(try Data(contentsOf: bed.logFile).count)
        #expect(state.meetings[Self.weekly]?.written != nil && state.log?.offset == logBytes)
    }

    /// A file of another version, or not JSON, is not trusted — not even for how far the log was read: the log is folded
    /// again from its first line.
    @Test func anUnreadableMemoryStartsOver() async throws {
        let bed = try Bed()
        let url = try bed.transcript(Self.weekly)
        try bed.logRead(.transcript, of: [Self.weekly])
        var info = stat()
        #expect(stat(bed.logFile.path, &info) == 0)
        func atTheEnd(version: Int) -> String {
            #"{"version":\#(version),"log":{"device":\#(info.st_dev),"inode":\#(info.st_ino),"offset":\#(info.st_size)},"meetings":{}}"#
        }
        for junk in ["{", atTheEnd(version: 99)] {
            try bed.transcript(Self.weekly)   // not stamped
            try Data(junk.utf8).write(to: bed.stateFile)
            let outcome = try #require(await bed.stamper().request(verifyAll: false))
            #expect(outcome.linesFolded == 1 && outcome.written == 1 && outcome.pending == 0)
            #expect(try bed.agentAccess(url) != nil)
        }
        // The same file at this build's version is believed: nothing new in the log, nothing to do.
        try bed.transcript(Self.weekly)
        try Data(atTheEnd(version: AgentAccessStamp.State.currentVersion).utf8).write(to: bed.stateFile)
        #expect(try #require(await bed.stamper().request(verifyAll: false)).linesFolded == 0)
    }
}
