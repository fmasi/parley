import TranscriberCore

/// The executable's one entry point (#152). `Parley mcp` is the MCP server an AI agent starts: decided from the arguments
/// before any app object exists, so it builds no `NSApplication`, no coordinator, no XPC client and never touches the
/// single-instance lock or the LaunchAgent. Every other launch — Finder, the LaunchAgent, Sparkle, a CLI subcommand — is
/// the app, exactly as before (`TranscriberApp.init` routes the CLI subcommands).
@main
enum ParleyMain {
    static func main() {
        if LaunchMode.decide(CommandLine.arguments) == .mcp {
            MCPCommand.run()
        }
        TranscriberApp.main()
    }
}
