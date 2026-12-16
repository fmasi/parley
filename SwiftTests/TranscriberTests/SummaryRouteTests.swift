import Foundation
import Testing
@testable import TranscriberCore

/// Which summary route a config asks for (zero-setup summaries, §3): `SummaryRoute.resolve` is the only
/// place that decides, and an install from before the `summary_model` key behaves exactly as it did.
@Suite struct SummaryRouteTests {

    private static let endpointBlock = SummaryConfig(enabled: true, provider: .lmstudio,
                                                     endpoint: "http://localhost:1234/api/v1/chat", model: "m")

    private static func decode(_ json: String) throws -> Config {
        try JSONDecoder().decode(Config.self, from: Data(json.utf8))
    }

    /// The required keys of an old config.json, with `extra` spliced in.
    private static func configJSON(_ extra: String = "") -> String {
        """
        {"recording_directory": "/tmp/r", "silence_timeout_minutes": 5, "silence_detection_enabled": true,
         "output_format": "txt", "launch_on_startup": true, "suppress_capture_warning": false\(extra)}
        """
    }

    // MARK: - resolve

    @Test func absentKeyWithAnEnabledEndpointKeepsTodaysEndpointRoute() {
        let config = Config(summary: Self.endpointBlock)
        #expect(config.summaryModel == nil)
        #expect(SummaryRoute.resolve(config) == .endpoint(Self.endpointBlock))
    }

    @Test func absentKeyWithNoSummaryBlockIsOff() {
        #expect(SummaryRoute.resolve(Config()) == .off)
    }

    @Test func absentKeyWithADisabledEndpointIsOff() {
        var block = Self.endpointBlock
        block.enabled = false
        #expect(SummaryRoute.resolve(Config(summary: block)) == .off)
    }

    @Test func absentKeyWithAnEmptyEndpointIsOff() {
        var block = Self.endpointBlock
        block.endpoint = ""
        #expect(SummaryRoute.resolve(Config(summary: block)) == .off)
    }

    @Test func ownEndpointUsesTheSameTestAsAnAbsentKey() {
        var config = Config(summary: Self.endpointBlock)
        config.summaryModel = .ownEndpoint
        #expect(SummaryRoute.resolve(config) == .endpoint(Self.endpointBlock))
        config.summary?.enabled = false
        #expect(SummaryRoute.resolve(config) == .off)
        config.summary = nil
        #expect(SummaryRoute.resolve(config) == .off)
    }

    @Test func appleIntelligenceIsOnDeviceEvenWithAnEnabledEndpoint() {
        var config = Config(summary: Self.endpointBlock)
        config.summaryModel = .appleIntelligence
        #expect(SummaryRoute.resolve(config) == .onDevice)
    }

    @Test func offIsOffEvenWithAnEnabledEndpoint() {
        var config = Config(summary: Self.endpointBlock)
        config.summaryModel = .off
        #expect(SummaryRoute.resolve(config) == .off)
    }

    // MARK: - choosing

    @Test func choosingAppleIntelligenceDisablesTheEndpointBlockAndKeepsIt() {
        let chosen = SummaryRoute.choosing(.appleIntelligence, in: Config(summary: Self.endpointBlock))
        #expect(chosen.summaryModel == .appleIntelligence)
        #expect(chosen.summary?.enabled == false)
        #expect(chosen.summary?.endpoint == Self.endpointBlock.endpoint)
        #expect(chosen.summary?.model == Self.endpointBlock.model)
        #expect(SummaryRoute.resolve(chosen) == .onDevice)
    }

    @Test func choosingOffAlsoDisablesTheEndpointBlock() {
        let chosen = SummaryRoute.choosing(.off, in: Config(summary: Self.endpointBlock))
        #expect(chosen.summary?.enabled == false)
        #expect(SummaryRoute.resolve(chosen) == .off)
    }

    @Test func choosingOwnEndpointEnablesTheKeptBlock() {
        let away = SummaryRoute.choosing(.appleIntelligence, in: Config(summary: Self.endpointBlock))
        let back = SummaryRoute.choosing(.ownEndpoint, in: away)
        #expect(back.summaryModel == .ownEndpoint)
        #expect(back.summary?.enabled == true)
        #expect(SummaryRoute.resolve(back) == .endpoint(Self.endpointBlock))
    }

    @Test func choosingAnythingWithoutABlockLeavesNoBlock() {
        #expect(SummaryRoute.choosing(.appleIntelligence, in: Config()).summary == nil)
        #expect(SummaryRoute.choosing(.ownEndpoint, in: Config()).summary == nil)
        #expect(SummaryRoute.resolve(SummaryRoute.choosing(.ownEndpoint, in: Config())) == .off)
    }

    // MARK: - config keys

    @Test func anOldConfigDecodesUnchanged() throws {
        let config = try Self.decode(Self.configJSON(
            #", "summary": {"enabled": true, "provider": "lmstudio", "endpoint": "http://localhost:1234/api/v1/chat", "model": "m"}"#
        ))
        #expect(config.summaryModel == nil)
        #expect(config.summaryNamesRecordings == .on)
        #expect(config.modelsPromptSeen == 0)
        #expect(config.summary == Self.endpointBlock)
        #expect(SummaryRoute.resolve(config) == .endpoint(Self.endpointBlock))
    }

    @Test(arguments: [("apple_intelligence", SummaryModelChoice.appleIntelligence),
                      ("own_endpoint", .ownEndpoint), ("off", .off)])
    func summaryModelDecodesEachValue(raw: String, expected: SummaryModelChoice) throws {
        let config = try Self.decode(Self.configJSON(#", "summary_model": "\#(raw)""#))
        #expect(config.summaryModel == expected)
    }

    @Test func anUnknownSummaryModelReadsAsOff() throws {
        let config = try Self.decode(Self.configJSON(
            #", "summary_model": "bundled_7b", "summary": {"enabled": true, "endpoint": "http://localhost:1/v1", "model": "m"}"#
        ))
        #expect(config.summaryModel == .off)
        #expect(SummaryRoute.resolve(config) == .off)
    }

    @Test func namingDecodesOnOffAndUnknownReadsAsOff() throws {
        #expect(try Self.decode(Self.configJSON(#", "summary_names_recordings": "on""#)).summaryNamesRecordings == .on)
        #expect(try Self.decode(Self.configJSON(#", "summary_names_recordings": "off""#)).summaryNamesRecordings == .off)
        #expect(try Self.decode(Self.configJSON(#", "summary_names_recordings": "sometimes""#)).summaryNamesRecordings == .off)
    }

    @Test func modelsPromptSeenDecodes() throws {
        #expect(try Self.decode(Self.configJSON(#", "models_prompt_seen": 3"#)).modelsPromptSeen == 3)
    }

    @Test func theNewKeysRoundTrip() throws {
        var config = Config(summary: Self.endpointBlock)
        config.summaryModel = .appleIntelligence
        config.summaryNamesRecordings = .off
        config.modelsPromptSeen = 2
        let data = try JSONEncoder().encode(config)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["summary_model"] as? String == "apple_intelligence")
        #expect(json["summary_names_recordings"] as? String == "off")
        #expect(json["models_prompt_seen"] as? Int == 2)
        #expect(try JSONDecoder().decode(Config.self, from: data) == config)
    }

    @Test func defaultsNameRecordingsAndHaveNoModelChosen() {
        #expect(Config.default.summaryModel == nil)
        #expect(Config.default.summaryNamesRecordings == .on)
        #expect(Config.default.modelsPromptSeen == 0)
    }

    // MARK: - the summarizer goes through the route

    @Test func summarizeIfConfiguredSkipsWhenTheRouteIsOffDespiteAnEnabledEndpoint() async {
        var config = Config(summary: Self.endpointBlock)
        config.summaryModel = .off
        let outcome = await MeetingSummarizer.summarizeIfConfigured(
            transcriptPath: URL(fileURLWithPath: "/nonexistent/route-off.json"), config: config,
            keychain: FakeKeychainStore())
        #expect(outcome == .skipped)
    }
}
