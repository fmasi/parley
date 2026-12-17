import Testing
import Foundation
@testable import TranscriberCore

/// `agent_access` (#152): whether AI agents on this Mac may read the meetings through Parley's MCP server. Off unless
/// the file says exactly `"read"`; a value this build does not know, or of the wrong type, is off and never stops the
/// rest of config.json from loading.
@Suite struct AgentAccessConfigTests {

    private func decode(_ extra: String) throws -> Config {
        let json = """
        {"recording_directory": "/tmp/r", "silence_timeout_minutes": 5, "silence_detection_enabled": true,
         "output_format": "txt", "launch_on_startup": true, "suppress_capture_warning": false\(extra)}
        """
        return try JSONDecoder().decode(Config.self, from: Data(json.utf8))
    }

    @Test func itIsOffByDefault() throws {
        #expect(Config.default.agentAccess == .off)
        #expect(Config().agentAccess == .off)
        #expect(try decode("").agentAccess == .off)
    }

    @Test func readTurnsItOn() throws {
        #expect(try decode(#", "agent_access": "read""#).agentAccess == .read)
        #expect(try decode(#", "agent_access": "off""#).agentAccess == .off)
    }

    @Test(arguments: [#""write""#, #""READ""#, #"" read""#, #""""#, "true", "1", "null", #"["read"]"#, #"{"mode": "read"}"#])
    func anythingElseIsOffAndTheRestStillLoads(_ value: String) throws {
        let config = try decode(#", "agent_access": "# + value + #", "meeting_sensing": "off""#)
        #expect(config.agentAccess == .off)
        #expect(config.meetingSensing == .off, "the keys around it are still read")
        #expect(config.recordingDirectory == "/tmp/r")
    }

    /// The MCP process reads the one key from the raw file, never through `ConfigManager` (no Keychain migration): the
    /// same tolerant rule as the decode.
    @Test func theRawReaderAgreesWithTheDecode() throws {
        for value in [#""read""#, #""off""#, #""write""#, #""READ""#, "true", "1", "null", #"["read"]"#, #"{"mode": "read"}"#] {
            let data = Data(("{\"agent_access\": " + value + #", "meeting_sensing": "off"}"#).utf8)
            #expect(AgentAccessMode(configJSON: data) == (try decode(#", "agent_access": "# + value)).agentAccess, "\(value)")
        }
        #expect(AgentAccessMode(configJSON: Data(#"{"agent_access": "read"}"#.utf8)) == .read)
        for broken in ["", "{", "not json", #"["agent_access", "read"]"#, #""read""#, #"{"other": "read"}"#, #"{"summary": {"agent_access": "read"}}"#] {
            #expect(AgentAccessMode(configJSON: Data(broken.utf8)) == .off, "\(broken)")
        }
    }

    @Test func itRoundTripsUnderItsKey() throws {
        var config = Config.default
        config.agentAccess = .read
        let data = try JSONEncoder().encode(config)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["agent_access"] as? String == "read")
        #expect(try JSONDecoder().decode(Config.self, from: data).agentAccess == .read)
    }
}
