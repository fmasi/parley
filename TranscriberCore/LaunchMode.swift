import Foundation

/// What this launch of the Parley executable is (#152): the menu-bar app, or the MCP server an AI agent starts as
/// `Parley mcp`. Decided from the arguments before any app object exists — the server builds no `NSApplication`, no
/// coordinator, no XPC client and never touches the single-instance lock — so it is not a `CLIHandler` subcommand, which
/// runs inside `TranscriberApp.init()` after those exist.
public enum LaunchMode: Equatable, Sendable {
    case app
    case mcp

    /// The subcommand that starts the server.
    public static let mcpArgument = "mcp"

    /// `.mcp` only when the first argument after the executable is exactly `mcp`: case, spaces and dashes matter, so
    /// nothing LaunchServices injects (`-psn_…`), no CLI subcommand (`transcribe`, `rename`, …) and no file name ever
    /// starts a server. Arguments after it are left to the server (Xcode appends its scheme's).
    public static func decide(_ arguments: [String]) -> LaunchMode {
        arguments.count >= 2 && arguments[1] == mcpArgument ? .mcp : .app
    }
}
