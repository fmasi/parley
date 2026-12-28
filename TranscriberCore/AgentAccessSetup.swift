import Foundation

/// Settings → Agents (#152): the copy, and the snippets that connect an MCP client to `Parley mcp`. Pure, so the words
/// the user agrees to are tested, and a snippet is only ever offered for an install an agent can keep launching.
public enum AgentAccessSetup {

    public static let toggleTitle = "Let AI agents on this Mac read your meetings"
    public static let offCaption = "Off. No agent can search or read your meetings through Parley."
    public static let onCaption = "On. Agents can search and read. They can't change anything."

    public static let confirmTitle = "Let agents read your meetings?"
    public static let confirmMessage = """
        An agent you connect (Claude Desktop, Claude Code or another MCP client) will be able to search and read every \
        transcript and summary in your recordings folder, and the screenshots taken in your meetings. It can't change anything. Parley itself sends nothing and opens \
        no network port. But what the agent reads goes to its AI model, and with most agents that model runs in the cloud. \
        Parley writes every read to its access log and marks each transcript an agent read as transmitted.
        """
    public static let confirmButton = "Turn On"

    public static let moveFirst = "Move Parley to Applications first. Agents start Parley from where it is installed, and this copy isn't in an Applications folder."
    public static let otherClients = "Other MCP clients: the command below with the argument mcp, stdio transport."
    public static let savePrompt = "Save to apply. Agents see the change on their next request."

    public static let noReadYet = "No agent has read your meetings yet."
    public static let accessLogCaption = "Every read an agent makes is written here first. Parley then marks the transcript it read as transmitted."

    /// What Settings → Agents says while the log holds reads no transcript says yet (`AgentAccessStamp.owed`); nil when
    /// there is none. A recording outside the recordings folder stays owed for as long as it is: said, not hidden.
    public static func owed(_ count: Int) -> String? {
        guard count > 0 else { return nil }
        return count == 1
            ? "1 meeting an agent read is not marked in its transcript yet: its recording is not in the recordings folder, or is still being written. The access log has the read."
            : "\(count) meetings an agent read are not marked in their transcripts yet: their recordings are not in the recordings folder, or are still being written. The access log has the reads."
    }

    /// "Last read: Claude Desktop, today 14:02 · 3 meetings" — the access log's last line (`AgentAccessLog.lastRead`):
    /// who, when, and how many meetings that read returned. The client is named as it reported itself.
    public static func lastRead(_ read: AgentAccessStamp.LoggedRead?, now: Date, calendar: Calendar = .current,
                                locale: Locale = .current) -> String {
        guard let read else { return noReadYet }
        let client = read.client == AgentAccessStamp.unknownClient ? "a client that gave no name" : read.client
        let zone = calendar.timeZone
        let day: String
        if calendar.isDate(read.at, inSameDayAs: now) {
            day = "today"
        } else if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(read.at, inSameDayAs: yesterday) {
            day = "yesterday"
        } else {
            let sameYear = calendar.component(.year, from: read.at) == calendar.component(.year, from: now)
            day = LibraryWindowText.formatter(sameYear ? "dMMM" : "dMMMyyyy", locale: locale, timeZone: zone).string(from: read.at)
        }
        let time = LibraryWindowText.formatter("jmm", locale: locale, timeZone: zone).string(from: read.at)
        var line = "Last read: \(client), \(day) \(time)"
        if !read.meetings.isEmpty {
            line += " · \(read.meetings.count) \(read.meetings.count == 1 ? "meeting" : "meetings")"
        }
        return line
    }

    /// What an agent is configured with.
    public struct Snippets: Equatable, Sendable {
        /// For `claude_desktop_config.json`.
        public let claudeDesktop: String
        /// A Terminal command.
        public let claudeCode: String
        public let command: String
        public let argument: String
    }

    public enum Offer: Equatable, Sendable {
        case ready(Snippets)
        /// Running from a place an agent should not be pointed at (a translocated copy, a build folder, a disk image).
        case needsMove
    }

    /// The snippets for the running executable (`Bundle.main.executablePath`), when it is an app installed in
    /// `/Applications` or `<home>/Applications`; `.needsMove` otherwise.
    public static func snippets(executablePath: String?, home: String) -> Offer {
        guard let path = executablePath, isInstalled(path, home: home) else { return .needsMove }
        let quotedJSON = (try? JSONSerialization.data(withJSONObject: [path], options: [.withoutEscapingSlashes]))
            .map { String(decoding: $0.dropFirst().dropLast(), as: UTF8.self) } ?? "\"\(path)\""
        let desktop = #"{"mcpServers": {"parley": {"command": \#(quotedJSON), "args": ["\#(LaunchMode.mcpArgument)"]}}}"#
        let code = "claude mcp add --scope user parley -- \(shellQuoted(path)) \(LaunchMode.mcpArgument)"
        return .ready(Snippets(claudeDesktop: desktop, claudeCode: code, command: path, argument: LaunchMode.mcpArgument))
    }

    /// `<Applications>/<Name>.app/Contents/MacOS/<executable>`, the path already standard (no `..`, no `.`).
    static func isInstalled(_ path: String, home: String) -> Bool {
        guard !path.isEmpty, (path as NSString).standardizingPath == path, !path.contains("/AppTranslocation/") else { return false }
        let roots = ["/Applications/", (home as NSString).appendingPathComponent("Applications") + "/"]
        guard let root = roots.first(where: { path.hasPrefix($0) }) else { return false }
        let inside = path.dropFirst(root.count).split(separator: "/", omittingEmptySubsequences: false)
        guard let bundle = inside.firstIndex(where: { $0.hasSuffix(".app") && $0.count > 4 }),
              inside.count == bundle + 4, inside[bundle + 1] == "Contents", inside[bundle + 2] == "MacOS",
              !inside[bundle + 3].isEmpty
        else { return false }
        return true
    }

    /// The path as one shell word: bare when it holds only safe characters, single-quoted otherwise.
    static func shellQuoted(_ path: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-+")
        if path.unicodeScalars.allSatisfy(safe.contains) { return path }
        return "'" + path.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }
}
