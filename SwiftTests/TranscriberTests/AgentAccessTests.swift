import Foundation
import Testing
@testable import TranscriberCore

/// Agent access (#152): the gate that reads `agent_access` from config.json for the MCP process (fail closed), the
/// access log every read is written to before anything is returned, and the copy and snippets of Settings → Agents.
@Suite struct AgentAccessTests {

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("agent-access-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - The gate

    @Test func onlyReadOpensTheGate() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = dir.appendingPathComponent("config.json")
        let gate = AgentAccessGate(configFile: config)
        #expect(gate.mode() == .off, "no config: off")
        for (text, expected) in [(#"{"agent_access": "read"}"#, AgentAccessMode.read),
                                 (#"{"agent_access": "off"}"#, .off), (#"{"agent_access": "READ"}"#, .off),
                                 (#"{"agent_access": true}"#, .off), (#"{"engine": "fluidAudio"}"#, .off),
                                 ("not json", .off), (#"["read"]"#, .off)] {
            try Data(text.utf8).write(to: config)
            // A new size or time: the gate reads the file again.
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(Double.random(in: 1...1e6))],
                                                  ofItemAtPath: config.path)
            #expect(AgentAccessGate(configFile: config).mode() == expected, "\(text)")
            #expect(gate.mode() == expected, "\(text), read again by the long-lived gate")
        }
    }

    @Test func aConfigThatGoesAwayClosesTheGate() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = dir.appendingPathComponent("config.json")
        try Data(#"{"agent_access": "read"}"#.utf8).write(to: config)
        let gate = AgentAccessGate(configFile: config)
        #expect(gate.mode() == .read)
        try FileManager.default.removeItem(at: config)
        #expect(gate.mode() == .off)
    }

    @Test func anOversizedConfigIsNotRead() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = dir.appendingPathComponent("config.json")
        let padding = String(repeating: " ", count: AgentAccessGate.maxConfigBytes)
        try Data(#"{"agent_access": "read"}\#(padding)"#.utf8).write(to: config)
        #expect(AgentAccessGate(configFile: config).mode() == .off)
    }

    // MARK: - The log

    private func entry(_ kind: AgentAccessEntry.Kind = .transcript, client: String? = "Claude Desktop") -> AgentAccessEntry {
        AgentAccessEntry(at: Date(timeIntervalSince1970: 1_796_200_000),
                         client: AgentAccessEntry.Client(reportedName: client, reportedVersion: "1.2"),
                         protocolVersion: "2026-07-28", tool: "get_transcript", kind: kind,
                         meetings: [MCPFixtures.budgetKey], lines: 3, hits: 0)
    }

    @Test func eachReadIsOneJSONLineInAPrivateFile() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = AgentAccessLog(file: dir.appendingPathComponent(AgentAccessLog.fileName))
        try log.append(entry())
        try log.append(entry(.metadata))
        let text = try String(contentsOf: log.file, encoding: .utf8)
        let lines = text.split(separator: "\n")
        #expect(lines.count == 2)
        #expect(text.hasSuffix("\n"))
        let first = try #require(try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        #expect(Set(first.keys) == ["at", "client", "protocol", "tool", "kind", "meetings", "lines", "hits"])
        #expect(first["at"] as? String == "2026-12-02T08:26:40Z")
        #expect(first["client"] as? [String: String] == ["name": "Claude Desktop", "version": "1.2"])
        #expect(first["protocol"] as? String == "2026-07-28")
        #expect(first["kind"] as? String == "transcript")
        #expect(first["meetings"] as? [String] == [MCPFixtures.budgetKey.rawValue])
        #expect(first["lines"] as? Int == 3)
        let mode = try FileManager.default.attributesOfItem(atPath: log.file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func aLooseFileIsMadePrivateAgain() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(AgentAccessLog.fileName)
        FileManager.default.createFile(atPath: file.path, contents: Data(), attributes: [.posixPermissions: 0o644])
        try AgentAccessLog(file: file).append(entry())
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
    }

    @Test func aLogThatCannotBeWrittenThrows() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        // Its folder does not exist: the log never creates Application Support (no legacy migration in the MCP process).
        #expect(throws: (any Error).self) {
            try AgentAccessLog(file: dir.appendingPathComponent("missing/agent-access.jsonl")).append(entry())
        }
        // A folder where the file should be.
        let blocked = dir.appendingPathComponent(AgentAccessLog.fileName)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        #expect(throws: (any Error).self) { try AgentAccessLog(file: blocked).append(entry()) }
        // A symbolic link is never followed.
        let target = dir.appendingPathComponent("elsewhere.jsonl")
        FileManager.default.createFile(atPath: target.path, contents: Data())
        let link = dir.appendingPathComponent("link.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(throws: (any Error).self) { try AgentAccessLog(file: link).append(entry()) }
        #expect(try Data(contentsOf: target).isEmpty)
    }

    /// A line a crash or a full disk left without its newline is closed first: the next line is never glued to it.
    @Test func aTornLastLineIsClosedBeforeTheNext() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(AgentAccessLog.fileName)
        FileManager.default.createFile(atPath: file.path, contents: Data(#"{"at":"2026-12-01T00:00:00Z","kin"#.utf8),
                                       attributes: [.posixPermissions: 0o600])
        try AgentAccessLog(file: file).append(entry())
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
        try #require(lines.count == 3)
        #expect(lines[0] == #"{"at":"2026-12-01T00:00:00Z","kin"#)
        #expect((try? JSONSerialization.jsonObject(with: Data(lines[1].utf8))) is [String: Any])
        #expect(lines[2].isEmpty)
    }

    @Test func aCleanLogGetsNoBlankLine() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = AgentAccessLog(file: dir.appendingPathComponent(AgentAccessLog.fileName))
        try log.append(entry())
        try log.append(entry())
        #expect(!(try String(contentsOf: log.file, encoding: .utf8)).contains("\n\n"))
        #expect(!(try String(contentsOf: log.file, encoding: .utf8)).hasPrefix("\n"))
    }

    /// What the log asks of the file system, recorded: writes may be short, syncs may fail.
    final class RecordingIO: @unchecked Sendable {
        let lock = NSLock()
        var chunk = Int.max
        var writes = 0
        var fullSyncs = 0, plainSyncs = 0
        var fullSyncFails = false, plainSyncFails = false, writeReturnsZero = false

        var io: AgentAccessLog.IO {
            AgentAccessLog.IO(
                write: { fd, pointer, count in
                    self.lock.withLock { self.writes += 1 }
                    if self.writeReturnsZero {
                        // A writer that spins on a zero return is caught by the count below, not by a hung test.
                        if self.lock.withLock({ self.writes }) > 50 {
                            errno = EIO
                            return -1
                        }
                        return 0
                    }
                    return Darwin.write(fd, pointer, min(count, self.chunk))
                },
                fullSync: { _ in self.lock.withLock { self.fullSyncs += 1 }; return self.fullSyncFails ? -1 : 0 },
                sync: { _ in self.lock.withLock { self.plainSyncs += 1 }; return self.plainSyncFails ? -1 : 0 })
        }
    }

    @Test func aShortWriteIsFinished() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let recorder = RecordingIO()
        recorder.chunk = 7
        let log = AgentAccessLog(file: dir.appendingPathComponent(AgentAccessLog.fileName), io: recorder.io)
        try log.append(entry())
        #expect(recorder.writes > 5)
        let text = try String(contentsOf: log.file, encoding: .utf8)
        #expect(text.hasSuffix("\n"))
        #expect((try? JSONSerialization.jsonObject(with: Data(text.dropLast().utf8))) is [String: Any])
    }

    /// Two servers (two agents) append at once, each line in small pieces: every line stays whole, none interleaved.
    @Test func concurrentWritersNeverInterleave() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(AgentAccessLog.fileName)
        let recorder = RecordingIO()
        recorder.chunk = 5
        let failures = MCPHarness.Counter()
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            let log = AgentAccessLog(file: file, io: recorder.io)
            for _ in 0..<15 {
                do { try log.append(entry(.metadata)) } catch { failures.increment() }
            }
        }
        #expect(failures.value == 0)
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 120)
        #expect(lines.allSatisfy { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) is [String: Any] })
    }

    @Test func aWriteThatMakesNoProgressThrows() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let recorder = RecordingIO()
        recorder.writeReturnsZero = true
        #expect(throws: (any Error).self) {
            try AgentAccessLog(file: dir.appendingPathComponent(AgentAccessLog.fileName), io: recorder.io).append(entry())
        }
        #expect(recorder.writes < 10, "never spins")
    }

    /// Content reaches the disk itself (F_FULLFSYNC), as ChunkSession's writes do; plain fsync only where the volume
    /// refuses it; a log line that cannot be synced is a failed read.
    @Test func contentIsFullySyncedAndAListingIsNot() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let recorder = RecordingIO()
        let log = AgentAccessLog(file: dir.appendingPathComponent(AgentAccessLog.fileName), io: recorder.io)
        try log.append(entry(.transcript))
        #expect(recorder.fullSyncs == 1 && recorder.plainSyncs == 0)
        try log.append(entry(.metadata))
        #expect(recorder.fullSyncs == 1 && recorder.plainSyncs == 0)
        recorder.fullSyncFails = true
        try log.append(entry(.excerpt))
        #expect(recorder.fullSyncs == 2 && recorder.plainSyncs == 1, "falls back to fsync")
        recorder.plainSyncFails = true
        #expect(throws: (any Error).self) { try log.append(entry(.summary)) }
    }

    @Test func theSystemIOUsesFullFsync() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("probe")
        FileManager.default.createFile(atPath: file.path, contents: Data("x".utf8))
        let fd = open(file.path, O_WRONLY)
        defer { close(fd) }
        #expect(AgentAccessLog.IO.system.fullSync(fd) == 0, "F_FULLFSYNC on the temporary volume")
    }

    @Test func theClientNameIsTrimmedToSixtyFourPrintableCharacters() {
        #expect(AgentAccessEntry.Client(reportedName: "  Claude\u{0}\n Desktop\u{7} ", reportedVersion: nil).name == "Claude Desktop")
        #expect(AgentAccessEntry.Client(reportedName: String(repeating: "x", count: 100), reportedVersion: nil).name?.count == 64)
        #expect(AgentAccessEntry.Client(reportedName: "\u{1B}\u{200B}", reportedVersion: nil).name == nil)
        #expect(AgentAccessEntry.Client(reportedName: nil, reportedVersion: "1").name == nil)
        #expect(AgentAccessEntry.Client(reportedName: "a", reportedVersion: String(repeating: "9", count: 80)).version?.count == 64)
    }

    @Test func onlyMetadataIsNotContent() {
        #expect(!AgentAccessEntry.Kind.metadata.isContent)
        #expect(AgentAccessEntry.Kind.excerpt.isContent)
        #expect(AgentAccessEntry.Kind.summary.isContent)
        #expect(AgentAccessEntry.Kind.transcript.isContent)
    }

    // MARK: - Settings → Agents

    @Test func theSnippetsNameTheInstalledApp() {
        let path = "/Applications/Parley.app/Contents/MacOS/Parley"
        guard case .ready(let snippets) = AgentAccessSetup.snippets(executablePath: path, home: "/Users/someone") else {
            Issue.record("an app in /Applications is ready")
            return
        }
        #expect(snippets.claudeDesktop
                == #"{"mcpServers": {"parley": {"command": "/Applications/Parley.app/Contents/MacOS/Parley", "args": ["mcp"]}}}"#)
        #expect(snippets.claudeCode == "claude mcp add --scope user parley -- /Applications/Parley.app/Contents/MacOS/Parley mcp")
        #expect(snippets.command == path)
        #expect(snippets.argument == "mcp")
    }

    @Test func anAppInTheUsersApplicationsFolderIsQuotedForTheShell() {
        let path = "/Users/Jo Smith/Applications/Parley.app/Contents/MacOS/Parley"
        guard case .ready(let snippets) = AgentAccessSetup.snippets(executablePath: path, home: "/Users/Jo Smith") else {
            Issue.record("~/Applications is an install location")
            return
        }
        #expect(snippets.claudeCode == "claude mcp add --scope user parley -- '/Users/Jo Smith/Applications/Parley.app/Contents/MacOS/Parley' mcp")
        #expect(snippets.claudeDesktop.contains(#""command": "/Users/Jo Smith/Applications/Parley.app/Contents/MacOS/Parley""#))
    }

    @Test(arguments: [
        "/private/var/folders/xy/T/AppTranslocation/ABC/d/Parley.app/Contents/MacOS/Parley",
        "/Users/someone/Git/Transcriber/dist/Parley.app/Contents/MacOS/Parley",
        "/Users/someone/Git/Transcriber/.build/debug/Parley",
        "/Applications/Parley",
        "/Applications/../tmp/Parley.app/Contents/MacOS/Parley",
        "/Volumes/Parley/Parley.app/Contents/MacOS/Parley",
        "",
    ])
    func anywhereElseAsksToMoveTheAppFirst(_ path: String) {
        #expect(AgentAccessSetup.snippets(executablePath: path, home: "/Users/someone") == .needsMove)
    }

    @Test func noExecutablePathAsksToMoveTheAppFirst() {
        #expect(AgentAccessSetup.snippets(executablePath: nil, home: "/Users/someone") == .needsMove)
    }

    @Test func theCopySaysWhatTurningItOnMeans() {
        #expect(AgentAccessSetup.offCaption == "Off. No agent can search or read your meetings through Parley.")
        #expect(AgentAccessSetup.onCaption == "On. Agents can search and read. They can't change anything.")
        #expect(AgentAccessSetup.confirmMessage.contains("runs in the cloud"))
        #expect(AgentAccessSetup.confirmMessage.contains("access log"))
        #expect(AgentAccessSetup.confirmMessage.contains("transmitted"))
    }

    /// The MCP process uses the data folder's path only: resolving `AppPaths.dataDirectory` would move a legacy folder.
    @Test func theUnmigratedDataDirectoryIsThePreferredPath() {
        #expect(AppPaths.unmigratedDataDirectory == AppPaths.defaultPreferredDirectory())
        #expect(AppPaths.unmigratedDataDirectory.lastPathComponent == "Parley")
    }
}
