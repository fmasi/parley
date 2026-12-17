import Testing
@testable import TranscriberCore

/// Whether this launch is the MCP server (#152): decided from the arguments before any app object exists. Only
/// `Parley mcp` is: nothing LaunchServices, Xcode or a CLI subcommand passes may start a server.
@Suite struct LaunchModeTests {

    private let executable = "/Applications/Parley.app/Contents/MacOS/Parley"

    @Test func mcpAloneIsTheServer() {
        #expect(LaunchMode.decide([executable, "mcp"]) == .mcp)
    }

    /// Xcode's scheme arguments and the like come after the first: the first decides.
    @Test func laterArgumentsDoNotChangeIt() {
        #expect(LaunchMode.decide([executable, "mcp", "-NSDocumentRevisionsDebugMode", "YES"]) == .mcp)
    }

    @Test(arguments: [
        [String](),
        ["/Applications/Parley.app/Contents/MacOS/Parley"],
        ["/Applications/Parley.app/Contents/MacOS/Parley", "-psn_0_123456"],
        ["/Applications/Parley.app/Contents/MacOS/Parley", "transcribe", "mcp"],
        ["/Applications/Parley.app/Contents/MacOS/Parley", "rename", "mcp.json"],
        ["/Applications/Parley.app/Contents/MacOS/Parley", "MCP"],
        ["/Applications/Parley.app/Contents/MacOS/Parley", " mcp"],
        ["/Applications/Parley.app/Contents/MacOS/Parley", "mcp "],
        ["/Applications/Parley.app/Contents/MacOS/Parley", "--mcp"],
        ["/Applications/Parley.app/Contents/MacOS/Parley", "mcp-server"],
        ["/Applications/Parley.app/Contents/MacOS/Parley", ""],
        ["mcp"],
    ])
    func anythingElseIsTheApp(_ arguments: [String]) {
        #expect(LaunchMode.decide(arguments) == .app)
    }

    /// `mcp` is the entry point's, not a CLI subcommand (those run inside `TranscriberApp.init()`, after the coordinator
    /// and the XPC client exist), but the usage text still lists it.
    @Test func mcpIsListedInTheUsageButIsNoCLISubcommand() {
        #expect(!CLIParser.subcommands.contains(LaunchMode.mcpArgument))
        #expect(CLIParser.ParseError.missingSubcommand.errorDescription?.contains("mcp") == true)
    }
}
