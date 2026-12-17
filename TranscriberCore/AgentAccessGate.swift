import Foundation

/// Whether agents may read the meetings right now (#152). The MCP server asks before every tool call.
public protocol AgentAccessReading: Sendable {
    func mode() -> AgentAccessMode
}

/// The MCP process's gate: the one key `agent_access`, read straight from config.json's bytes
/// (`AgentAccessMode(configJSON:)`), never through `ConfigManager` (it migrates the Keychain on every load). Read again
/// whenever the file's stamp (size, modification time to the nanosecond) changes, so a Save in Settings takes effect on
/// the next call of a long-running server. Fail closed: no file, an unreadable or oversized one, or anything but
/// `"read"` is `.off`.
public final class AgentAccessGate: AgentAccessReading, @unchecked Sendable {
    /// A config.json is a few kilobytes; anything over this is not read.
    public static let maxConfigBytes = 1_048_576

    public let configFile: URL
    private let lock = NSLock()
    private var cached: (stamp: SourceStamp, mode: AgentAccessMode)?

    public init(configFile: URL) {
        self.configFile = configFile
    }

    public func mode() -> AgentAccessMode {
        lock.lock()
        defer { lock.unlock() }
        guard let stamp = SourceStamp.read(path: configFile.path), stamp.size <= Self.maxConfigBytes else {
            cached = nil
            return .off
        }
        if let cached, cached.stamp == stamp { return cached.mode }
        guard let data = try? Data(contentsOf: configFile), data.count <= Self.maxConfigBytes else {
            cached = nil
            return .off
        }
        let mode = AgentAccessMode(configJSON: data)
        // Kept only when the file did not change while it was read: otherwise the next call reads it again.
        cached = SourceStamp.read(path: configFile.path) == stamp ? (stamp, mode) : nil
        return mode
    }
}
