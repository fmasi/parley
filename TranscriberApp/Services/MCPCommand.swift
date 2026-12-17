import Foundation
import Darwin
import TranscriberCore
import os

/// `Parley mcp` (#152): the MCP server's process, started by an AI agent over stdio. It runs before any app object
/// exists (`ParleyMain`) and never returns into the app.
///
/// What it does NOT do, on purpose: build an `NSApplication`, a window or a coordinator; connect to the capture helper;
/// start Sparkle; load the config manager (it migrates the Keychain on every load); resolve the data directory (that
/// migrates a legacy folder); open the single-instance lock (so it can neither be refused by a running Parley nor
/// keep one from starting); touch the LaunchAgent; open any socket. It reads only Parley's data folder: `config.json`'s
/// one key (the gate), the recovery sentinel (is a recording in progress), the library index, and appends to the
/// access log.
enum MCPCommand {

    /// How many lines the reader may run ahead of the answers. Past it the reader waits, the pipe fills and the client
    /// waits: a flood of requests never grows the server's memory.
    static let maxQueuedLines = 16

    /// One line to stderr, for a person reading the client's log. `write(2)` with its result ignored: stderr may be a
    /// pipe nobody reads any more, and a FileHandle write there raises (an abort, SIGPIPE being ignored).
    private static func say(_ text: String) {
        var bytes = Array(text.utf8)
        _ = Darwin.write(STDERR_FILENO, &bytes, bytes.count)
    }

    static func run() -> Never {
        // A client that goes away mid-answer is an EPIPE on write, never a signal that kills the process.
        signal(SIGPIPE, SIG_IGN)
        // fds 0–2 open before any duplicate is made: a client that starts the server with one closed would otherwise
        // get it handed out again (the protocol duplicate landing on fd 2 would send the start line into the stream).
        for fd in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] where fcntl(fd, F_GETFD) < 0 {
            let null = open("/dev/null", fd == STDIN_FILENO ? O_RDONLY : O_WRONLY)
            if null >= 0, null != fd {
                dup2(null, fd)
                close(null)
            }
        }
        // stdout carries protocol messages only: keep a private duplicate (fd 3 or above) for them and point fd 1 at
        // stderr, so a stray write from any library can never corrupt the stream.
        let protocolOut = fcntl(STDOUT_FILENO, F_DUPFD_CLOEXEC, 3)
        guard protocolOut >= 0, dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else {
            say("Parley MCP server: could not set up stdout\n")
            exit(1)
        }

        let dataDirectory = AppPaths.unmigratedDataDirectory
        let gate = AgentAccessGate(configFile: dataDirectory.appendingPathComponent("config.json", isDirectory: false))
        let server = MCPServer(MCPServer.Environment(
            // The library index, read-only, opened for each call and closed (`LibraryReader`): a rebuild, a schema change
            // or an app update under a long-lived server is seen at the next call. The server never creates, migrates
            // or deletes it, and never reads the recordings folder. Every content read it returns is logged first and
            // folded into its transcript by the app (`AgentAccessStamp`).
            library: { LibraryReader(url: LibraryDatabase.url(in: dataDirectory), perCall: true) },
            gate: gate,
            log: AgentAccessLog(file: AgentAccessLog.file(in: dataDirectory)),
            now: { Date() },
            recordingInProgressSince: { RecordingSentinel.read(directory: dataDirectory)?.startedAt },
            fenceID: { MCPServer.randomFenceID() },
            serverVersion: AppVersion.version,
            calendar: MCPTools.dayCalendar(timeZone: .current)
        ))

        let access = gate.mode() == .read ? "on" : "off (turn it on in Parley → Settings → Agents)"
        say("Parley MCP server \(AppVersion.version): stdio, read-only, agent access \(access)\n")
        Logger.library.info("MCP server started (agent access \(gate.mode().rawValue, privacy: .public))")

        let slots = DispatchSemaphore(value: maxQueuedLines)
        let events = AsyncStream<MCPLineFramer.Event> { continuation in
            let reader = Thread {
                var framer = MCPLineFramer()
                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                while true {
                    let count = buffer.withUnsafeMutableBytes { read(STDIN_FILENO, $0.baseAddress, $0.count) }
                    if count > 0 {
                        for event in framer.feed(Data(buffer[0..<count])) {
                            slots.wait()
                            continuation.yield(event)
                        }
                    } else if count < 0, errno == EINTR {
                        continue
                    } else {
                        for event in framer.finish() {
                            slots.wait()
                            continuation.yield(event)
                        }
                        break
                    }
                }
                continuation.finish()
            }
            reader.name = "eu.fmasi.parley.mcp-stdin"
            reader.start()
        }

        Task {
            // In order, one at a time: an answer is written before the next line is read.
            for await event in events {
                defer { slots.signal() }
                let answer: Data?
                switch event {
                case .line(let line): answer = await server.handle(line)
                case .tooLong: answer = MCPServer.oversizedRequestReply()
                }
                guard let answer else { continue }
                guard writeLine(answer, to: protocolOut) else {
                    Logger.library.info("MCP server: the client closed its end")
                    exit(0)
                }
            }
            Logger.library.info("MCP server: end of input, exiting")
            exit(0)
        }
        dispatchMain()
    }

    /// One message and its newline, all of it; false when the client is gone.
    private static func writeLine(_ message: Data, to fd: Int32) -> Bool {
        var bytes = message
        bytes.append(0x0A)
        return bytes.withUnsafeBytes { raw -> Bool in
            guard var cursor = raw.baseAddress else { return false }
            var left = raw.count
            while left > 0 {
                let written = Darwin.write(fd, cursor, left)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                cursor += written
                left -= written
            }
            return true
        }
    }
}
