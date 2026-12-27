import Foundation
import Testing

/// What the MCP server's process may not do (#152), checked in its sources (the test target cannot link the app, so a
/// source scan, as `RecordLogPrivacyTests` does): no network at all, and — the server is started by an agent, beside a
/// running Parley — never the single-instance lock, the LaunchAgent, capture, the app's coordinator, the config manager
/// (it migrates the Keychain), the data folder's migration, Sparkle or any window.
@Suite struct MCPSourceGuardTests {

    private static var root: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private static func source(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// Comments are prose: they may name what the code must not do.
    private static func code(_ path: String) throws -> String {
        try source(path).split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> Substring in
                guard let comment = line.range(of: "//") else { return line }
                return line[..<comment.lowerBound]
            }
            .joined(separator: "\n")
    }

    static let serverSources = [
        "TranscriberCore/MCPServer.swift", "TranscriberCore/MCPTools.swift", "TranscriberCore/MCPLineFramer.swift",
        "TranscriberCore/AgentAccessGate.swift", "TranscriberCore/AgentAccessLog.swift",
        "TranscriberApp/Services/MCPCommand.swift", "TranscriberApp/ParleyMain.swift",
    ]

    /// What the server's process runs besides its own sources — the index's read side — and the app's half of agent
    /// access (the stamp and its service): no network anywhere along the path a meeting's text takes.
    static let readPathSources = [
        "TranscriberCore/LibraryReader.swift", "TranscriberCore/LibraryDatabase.swift", "TranscriberCore/LibraryDatabase+Reading.swift",
        "TranscriberCore/LibrarySearch.swift", "TranscriberCore/LibrarySearchQuery.swift",
        "TranscriberCore/AgentAccessStamp.swift", "TranscriberCore/TranscriptDisclosure.swift",
        "TranscriberApp/Services/AgentAccessStampService.swift",
    ]

    @Test(arguments: serverSources + readPathSources)
    func theServerOpensNoNetwork(_ path: String) throws {
        let code = try Self.code(path)
        for forbidden in ["import Network", "URLSession", "NWListener", "NWConnection", "socket(", "bind(", "listen(",
                          "connect(", "CFSocket", "NSURLConnection", "URLRequest"] {
            #expect(!code.contains(forbidden), "\(path) names \(forbidden)")
        }
    }

    @Test(arguments: serverSources)
    func theServerTouchesNothingOfTheApp(_ path: String) throws {
        let code = try Self.code(path)
        for forbidden in ["SingleInstanceGuard", "instance.lock", "LaunchAgentManager", "launchctl", "AudioCaptureClient",
                          "RecordingCoordinator", "ConfigManager", "SPUStandardUpdaterController", "NSApplication",
                          "NSWindow", "NSPanel", "NSAlert", "UNUserNotificationCenter", "FluidAudio", "TranscriptWrites",
                          // The server never writes a transcript: the app stamps what the server logged.
                          "TranscriptDisclosure", "AgentAccessStamper", "DurableFile",
                          "write(to:", "removeItem", "moveItem", "createDirectory"] {
            #expect(!code.contains(forbidden), "\(path) names \(forbidden)")
        }
        #expect(code.range(of: #"AppPaths\.dataDirectory\b"#, options: .regularExpression) == nil,
                "\(path) resolves AppPaths.dataDirectory, which migrates a legacy folder")
    }

    /// The entry point decides before any app object exists: the server runs, and never returns into the app.
    @Test func theEntryPointDecidesBeforeTheAppStarts() throws {
        let main = try Self.code("TranscriberApp/ParleyMain.swift")
        #expect(main.contains("@main"))
        let decide = try #require(main.range(of: "LaunchMode.decide(CommandLine.arguments) == .mcp"))
        let server = try #require(main.range(of: "MCPCommand.run()"))
        let app = try #require(main.range(of: "TranscriberApp.main()"))
        #expect(decide.lowerBound < server.lowerBound && server.lowerBound < app.lowerBound)
        #expect(try Self.code("TranscriberApp/Services/MCPCommand.swift").contains("static func run() -> Never"))
        #expect(!(try Self.code("TranscriberApp/TranscriberApp.swift")).contains("@main"), "one entry point")
    }

    /// stdout carries only protocol messages: fd 1 is pointed at stderr, the protocol writes to a private duplicate at
    /// fd 3 or above. A closed fd 2 is filled with /dev/null first, or the duplicate could BE fd 2 and the start line
    /// would land in the protocol stream.
    @Test func strayOutputCannotReachTheProtocolStream() throws {
        let command = try Self.code("TranscriberApp/Services/MCPCommand.swift")
        let fill = try #require(command.range(of: "\"/dev/null\""))
        let duplicate = try #require(command.range(of: "fcntl(STDOUT_FILENO, F_DUPFD_CLOEXEC, 3)"))
        let swap = try #require(command.range(of: "dup2(STDERR_FILENO, STDOUT_FILENO)"))
        #expect(fill.lowerBound < duplicate.lowerBound && duplicate.lowerBound < swap.lowerBound)
        #expect(!command.contains("dup(STDOUT_FILENO)"))
        #expect(command.contains("signal(SIGPIPE, SIG_IGN)"))
        #expect(!command.contains("print("))
    }

    /// The reader never runs more than a bounded number of lines ahead of the answers: a client that floods stdin
    /// fills the pipe and waits, it never grows the server's memory.
    @Test func theRequestQueueIsBounded() throws {
        let command = try Self.code("TranscriberApp/Services/MCPCommand.swift")
        #expect(command.contains("DispatchSemaphore(value: maxQueuedLines)"))
        #expect(command.contains(".wait()") && command.contains(".signal()"))
    }

    /// Content reaches an agent only together with the stamp (the airgap rule: every content read is logged before it
    /// is returned AND stamped into the transcript). The server reads the real index — read-only, opened per call —
    /// and the app, at launch, starts the service that folds the log into the transcripts. Neither without the other.
    @Test func theRealLibraryIsWiredOnlyWithTheStamp() throws {
        let command = try Self.code("TranscriberApp/Services/MCPCommand.swift")
        #expect(command.contains("library: { LibraryReader(url: LibraryDatabase.url(in: dataDirectory), perCall: true) },"),
                "the server reads the library index, opened read-only for each call")
        #expect(!command.contains("throw MeetingLibraryError.indexMissing"))
        #expect(command.contains("let dataDirectory = AppPaths.unmigratedDataDirectory"))

        let stamp = try Self.code("TranscriberCore/AgentAccessStamp.swift")
        #expect(stamp.contains("TranscriptDisclosure.add(TranscriptDisclosure.Addition(agent: reads), to: transcript, io: io)"))
        let app = try Self.code("TranscriberApp/TranscriberApp.swift")
        #expect(app.contains("AgentAccessStampService.shared.start(appState: state, recording: c, configManager: cm)"),
                "the app folds agent reads into transcripts from launch on")
        let service = try Self.code("TranscriberApp/Services/AgentAccessStampService.swift")
        #expect(service.contains("AgentAccessStamper(AgentAccessStamper.Environment("))
        #expect(service.contains("request(verifyAll: true)"), "launch and every return to idle check every stamped transcript")
        #expect(service.contains("recording.isSessionInFlight(transcript: transcript)"))
        // A transcript written by anything else is looked at again at once, and one left alone while its summary ran
        // when that ends: events, as the library index listens (`TranscriptWrites.addObserver`).
        #expect(service.contains("TranscriptWrites.addObserver { file in"))
        #expect(service.contains("TranscriptsInUse.shared.addEndObserver { file in"))
        #expect(service.components(separatedBy: "await stamper.transcriptWritten(file)").count == 3)
        // Settings → Agents shows what is still owed, read off the main thread.
        let settings = try Self.source("TranscriberApp/Views/SettingsView.swift")
        #expect(settings.contains("AgentAccessSetup.owed(agentReadsOwed)"))
        #expect(settings.contains("agentReadsOwed = await Task.detached(priority: .userInitiated) { AgentAccessStamp.owed(in: stamps) }.value"))
        #expect(service.contains("LibraryPause(appState.phase, startInFlight: recording.isStartInFlight) == nil"))
        #expect(!service.contains("Timer") && !service.contains("asyncAfter") && !service.contains("Task.sleep"), "events only: no timer, no polling")
    }

    /// stderr may be a pipe nobody reads any more: a FileHandle write there raises (an abort, SIGPIPE being ignored),
    /// so the server writes to it with `write(2)` and ignores the result.
    @Test func stderrWritesCannotAbortTheServer() throws {
        let command = try Self.code("TranscriberApp/Services/MCPCommand.swift")
        #expect(!command.contains("FileHandle.standardError"))
        #expect(!command.contains("FileHandle.standardOutput"))
    }

    /// Dates are read on a Gregorian calendar in this Mac's zone, whatever calendar the Mac is set to.
    @Test func theServerReadsDatesOnAGregorianCalendar() throws {
        let command = try Self.code("TranscriberApp/Services/MCPCommand.swift")
        #expect(command.contains("calendar: MCPTools.dayCalendar(timeZone: .current)"))
        #expect(!command.contains("calendar: .current"))
    }

    /// The access log's content lines reach the disk itself, as `ChunkSession`'s writes do: `F_FULLFSYNC` (a plain
    /// `fsync` stops at the drive's cache), `fsync` only where the volume refuses it. No test can tell the two apart by
    /// their result, so the system seam is read.
    @Test func theAccessLogSyncsToTheDisk() throws {
        let log = try Self.code("TranscriberCore/AgentAccessLog.swift")
        #expect(log.contains("fullSync: { fcntl($0, F_FULLFSYNC) }"))
    }

    /// No write tool: the tool table holds only the seven read-only names.
    @Test func theToolTableHasNoWriteTool() throws {
        let tools = try Self.code("TranscriberCore/MCPTools.swift")
        for verb in ["\"set_", "\"update_", "\"delete_", "\"rename_", "\"write_", "\"create_", "\"add_", "\"remove_"] {
            #expect(!tools.contains(verb), "MCPTools names a tool starting \(verb)")
        }
    }
}
