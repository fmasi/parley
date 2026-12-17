import Testing
import Foundation
@testable import TranscriberCore

struct ConfigTests {

    // MARK: - Defaults

    @Test func defaultValues() {
        let config = Config.default
        #expect(config.recordingDirectory.hasSuffix("/Documents/Recordings"))
        #expect(config.silenceTimeoutMinutes == 5)
        #expect(config.silenceDetectionEnabled == true)
        #expect(config.outputFormat == "txt")
        #expect(config.launchOnStartup == true)
        #expect(config.suppressCaptureWarning == false)
        #expect(config.engine == .resolvedDefault)
        // §11.1 (owner decision 2026-09-24): new installs record with the Core Audio tap.
        #expect(config.systemAudioSource == .coreAudioTap)
    }

    @Test func newFieldsRoundTrip() throws {
        var config = Config.default
        config.engine = .fluidAudio
        config.systemAudioSource = .coreAudioTap
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(Config.self, from: data)
        #expect(decoded.engine == .fluidAudio)
        #expect(decoded.systemAudioSource == .coreAudioTap)
    }

    @Test func systemAudioSourceRawValues() throws {
        // The raw values cross the XPC boundary as strings — pin them so a rename can't silently
        // desync the app (encoder) and helper (SystemAudioSource(rawValue:)).
        #expect(SystemAudioSource.screenCaptureKit.rawValue == "sck")
        #expect(SystemAudioSource.coreAudioTap.rawValue == "core_audio_tap")
        #expect(SystemAudioSource(rawValue: "core_audio_tap") == .coreAudioTap)
        #expect(SystemAudioSource(rawValue: "nonsense") == nil)
    }

    @Test func newFieldsSnakeCaseKeys() throws {
        let config = Config.default
        let data = try JSONEncoder().encode(config)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        #expect(json["engine"] != nil)
    }

    @Test func decodesLegacyConfigWithoutNewFields() throws {
        let json = """
        {"recording_directory":"/tmp","silence_timeout_minutes":5,"silence_detection_enabled":true,\
        "output_format":"txt","launch_on_startup":true,\
        "suppress_capture_warning":false}
        """
        let config = try JSONDecoder().decode(Config.self, from: Data(json.utf8))
        #expect(config.engine == .resolvedDefault)
        // A config written before #103 has no system_audio_source key — must default to SCK, not throw.
        #expect(config.systemAudioSource == .screenCaptureKit)
    }

    /// §11.2 review fix 1: unlike `system_audio_source`, a missing `engine` key follows the
    /// CURRENT default (FluidAudio), not whatever shipped when the config was written — on
    /// macOS 26+ the old default (SpeechAnalyzer) produces blank transcripts (#223), so pinning
    /// a legacy config to it would pin a total-loss bug. Pins intent; may pass immediately.
    @Test func decodesLegacyMissingEngineKeyToTheCurrentDefaultNotThePriorOne() throws {
        let json = """
        {"recording_directory":"/tmp","silence_timeout_minutes":5,"silence_detection_enabled":true,\
        "output_format":"txt","launch_on_startup":true,\
        "suppress_capture_warning":false}
        """
        let config = try JSONDecoder().decode(Config.self, from: Data(json.utf8))
        #expect(config.engine == .fluidAudio)
    }

    /// §11.2 review fix 1: an explicit engine choice is never overridden by the default flip —
    /// only a MISSING key follows the current default. Pins intent; may pass immediately.
    @Test func decodesExplicitSpeechAnalyzerEngineUnaffectedByTheDefaultFlip() throws {
        let json = """
        {"recording_directory":"/tmp","silence_timeout_minutes":5,"silence_detection_enabled":true,\
        "output_format":"txt","launch_on_startup":true,\
        "suppress_capture_warning":false,"engine":"speech_analyzer"}
        """
        let config = try JSONDecoder().decode(Config.self, from: Data(json.utf8))
        #expect(config.engine == .speechAnalyzer)
    }

    @Test func memberWiseInit() {
        let config = Config(
            recordingDirectory: "/tmp/test",
            silenceTimeoutMinutes: 10,
            silenceDetectionEnabled: false,
            outputFormat: "srt",
            launchOnStartup: false,
            suppressCaptureWarning: true,
            engine: .fluidAudio
        )
        #expect(config.recordingDirectory == "/tmp/test")
        #expect(config.silenceTimeoutMinutes == 10)
        #expect(config.silenceDetectionEnabled == false)
        #expect(config.outputFormat == "srt")
        #expect(config.launchOnStartup == false)
        #expect(config.suppressCaptureWarning == true)
        #expect(config.engine == .fluidAudio)
    }

    // MARK: - Codable round-trip

    @Test func encodeDecodeRoundTrip() throws {
        let original = Config(
            recordingDirectory: "/tmp/recordings",
            silenceTimeoutMinutes: 3,
            silenceDetectionEnabled: false,
            outputFormat: "json",
            launchOnStartup: false,
            suppressCaptureWarning: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(original)
        let decoded = try JSONDecoder().decode(Config.self, from: data)
        #expect(decoded == original)
    }

    @Test func snakeCaseKeys() throws {
        let config = Config.default
        let data = try JSONEncoder().encode(config)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        #expect(json["recording_directory"] != nil)
        #expect(json["silence_timeout_minutes"] != nil)
        #expect(json["silence_detection_enabled"] != nil)
        #expect(json["output_format"] != nil)
        #expect(json["launch_on_startup"] != nil)
        #expect(json["suppress_capture_warning"] != nil)
        #expect(json["engine"] != nil)
        // camelCase keys should NOT be present
        #expect(json["recordingDirectory"] == nil)
        #expect(json["silenceTimeoutMinutes"] == nil)
    }

    @Test func decodesFromSnakeCaseJSON() throws {
        let json = """
        {
            "recording_directory": "/custom/path",
            "silence_timeout_minutes": 8,
            "silence_detection_enabled": false,
            "output_format": "srt",
            "launch_on_startup": false,
            "suppress_capture_warning": true,
            "engine": "fluid_audio"
        }
        """.data(using: .utf8)!
        let config = try JSONDecoder().decode(Config.self, from: json)
        #expect(config.recordingDirectory == "/custom/path")
        #expect(config.silenceTimeoutMinutes == 8)
        #expect(config.outputFormat == "srt")
        #expect(config.engine == .fluidAudio)
    }

    // MARK: - Equatable

    @Test func equalityForIdenticalConfigs() {
        let a = Config.default
        let b = Config.default
        #expect(a == b)
    }

    @Test func inequalityWhenFieldsDiffer() {
        var modified = Config.default
        modified.outputFormat = "srt"
        #expect(modified != Config.default)
    }

    // MARK: - lastMicrophoneDeviceId

    @Test func lastMicrophoneDeviceIdRoundTrips() throws {
        var config = Config.default
        config.lastMicrophoneDeviceId = "AppleUSBAudioEngine:Logitech:C920:1234"

        let encoder = JSONEncoder()
        let data = try encoder.encode(config)
        let decoded = try JSONDecoder().decode(Config.self, from: data)

        #expect(decoded.lastMicrophoneDeviceId == "AppleUSBAudioEngine:Logitech:C920:1234")
    }

    @Test func lastMicrophoneDeviceIdDefaultsToNil() {
        let config = Config.default
        #expect(config.lastMicrophoneDeviceId == nil)
    }

    @Test func configDecodesWithoutLastMicrophoneDeviceId() throws {
        // Existing config.json files won't have this field — must still decode
        let json = """
        {"recording_directory":"/tmp","silence_timeout_minutes":5,"silence_detection_enabled":true,\
        "output_format":"txt","launch_on_startup":true,"log_level":"info",\
        "suppress_capture_warning":false}
        """
        let config = try JSONDecoder().decode(Config.self, from: Data(json.utf8))
        #expect(config.lastMicrophoneDeviceId == nil)
    }

    // MARK: - vadSpeechThreshold

    @Test func vadSpeechThresholdDefaultsToNil() {
        let config = Config.default
        #expect(config.vadSpeechThreshold == nil)
    }

    @Test func vadSpeechThresholdRoundTrips() throws {
        var config = Config.default
        config.vadSpeechThreshold = 0.7
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(Config.self, from: data)
        #expect(decoded.vadSpeechThreshold == 0.7)
    }

    @Test func missingVadSpeechThresholdDecodesToNil() throws {
        let json = """
        {"recording_directory":"/tmp","silence_timeout_minutes":5,"silence_detection_enabled":true,"output_format":"txt","launch_on_startup":true,"suppress_capture_warning":false}
        """
        let config = try JSONDecoder().decode(Config.self, from: Data(json.utf8))
        #expect(config.vadSpeechThreshold == nil)
    }

    // MARK: - Archive fields

    @Test func archiveBitrateDefaultsTo64() {
        let config = Config.default
        #expect(config.archiveBitrateKbps == 64)
    }

    @Test func audioArchiveLimitDefaultsTo15() {
        let config = Config.default
        #expect(config.audioArchiveLimitHours == 15)
    }

    @Test func archiveFieldsRoundTrip() throws {
        var config = Config.default
        config.archiveBitrateKbps = 128
        config.audioArchiveLimitHours = 24
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(Config.self, from: data)
        #expect(decoded.archiveBitrateKbps == 128)
        #expect(decoded.audioArchiveLimitHours == 24)
    }

    @Test func archiveFieldsSnakeCaseKeys() throws {
        let config = Config.default
        let data = try JSONEncoder().encode(config)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        #expect(json["archive_bitrate_kbps"] != nil)
        #expect(json["audio_archive_limit_hours"] != nil)
    }

    @Test func decodesLegacyConfigWithoutArchiveFields() throws {
        let json = """
        {"recording_directory":"/tmp","silence_timeout_minutes":5,"silence_detection_enabled":true,\
        "output_format":"txt","launch_on_startup":true,\
        "suppress_capture_warning":false}
        """
        let config = try JSONDecoder().decode(Config.self, from: Data(json.utf8))
        #expect(config.archiveBitrateKbps == 64)
        #expect(config.audioArchiveLimitHours == 15)
    }

    // MARK: - chunkDurationMinutes

    @Test func chunkDurationMinutesDefault() {
        let config = Config.default
        #expect(config.chunkDurationMinutes == 30)
    }

    @Test func chunkDurationMinutesClampedToMinimum() {
        let config = Config(chunkDurationMinutes: 3)
        #expect(config.validatedChunkDuration == 10)
    }

    @Test func chunkDurationMinutesAboveMinimum() {
        let config = Config(chunkDurationMinutes: 15)
        #expect(config.validatedChunkDuration == 15)
    }

    // MARK: - chunkProcessingQos

    @Test func chunkProcessingQosDefault() {
        let config = Config.default
        #expect(config.chunkProcessingQos == "utility")
    }

    @Test func chunkProcessingQosValidValues() {
        let cases: [(String, DispatchQoS.QoSClass)] = [
            ("userInteractive", .userInteractive),
            ("userInitiated", .userInitiated),
            ("utility", .utility),
            ("background", .background),
        ]
        for (raw, expected) in cases {
            let config = Config(chunkProcessingQos: raw)
            #expect(config.resolvedQos == expected, "Expected \(expected) for '\(raw)'")
        }
    }

    @Test func chunkProcessingQosInvalidFallsBackToUtility() {
        let config = Config(chunkProcessingQos: "nonsense")
        #expect(config.resolvedQos == .utility)
    }

    // MARK: - chunk fields round-trip

    @Test func chunkConfigRoundTripsJSON() throws {
        var config = Config.default
        config.chunkDurationMinutes = 45
        config.chunkProcessingQos = "background"
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(Config.self, from: data)
        #expect(decoded.chunkDurationMinutes == 45)
        #expect(decoded.chunkProcessingQos == "background")
    }

    @Test func chunkConfigMissingFieldsUseDefaults() throws {
        let json = """
        {"recording_directory":"/tmp","silence_timeout_minutes":5,"silence_detection_enabled":true,\
        "output_format":"txt","launch_on_startup":true,\
        "suppress_capture_warning":false}
        """
        let config = try JSONDecoder().decode(Config.self, from: Data(json.utf8))
        #expect(config.chunkDurationMinutes == 30)
        #expect(config.chunkProcessingQos == "utility")
    }

    @Test func deprecatedSampleRateFieldIsIgnored() throws {
        let json = """
        {"recording_directory":"/tmp","silence_timeout_minutes":5,"silence_detection_enabled":true,\
        "output_format":"txt","launch_on_startup":true,\
        "suppress_capture_warning":false,"sample_rate":44100}
        """
        let config = try JSONDecoder().decode(Config.self, from: Data(json.utf8))
        #expect(config.archiveBitrateKbps == 64)
    }

    // MARK: - Engine

    @Test func decodesUnknownEngineToDefault() throws {
        let json = """
        {"recording_directory":"/tmp","silence_timeout_minutes":5,"silence_detection_enabled":true,\
        "output_format":"txt","launch_on_startup":true,\
        "suppress_capture_warning":false,"engine":"some_future_engine"}
        """
        let config = try JSONDecoder().decode(Config.self, from: Data(json.utf8))
        #expect(config.engine == .resolvedDefault)
    }

    // MARK: - Summary config

    @Test func summaryConfigDefaultsToNil() {
        let config = Config.default
        #expect(config.summary == nil)
    }

    @Test func summaryConfigRoundTrips() throws {
        var config = Config.default
        config.summary = SummaryConfig(
            enabled: true,
            endpoint: "https://api.openai.com/v1",
            model: "gpt-4o-mini"
        )
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(Config.self, from: data)
        #expect(decoded.summary?.enabled == true)
        #expect(decoded.summary?.endpoint == "https://api.openai.com/v1")
        #expect(decoded.summary?.model == "gpt-4o-mini")
    }

    // #48: `SummaryConfig` no longer has an `apiKey` field at all — the key lives in the
    // Keychain (`SummaryAPIKeyStore`), never in config.json. Pin the negative: even a
    // freshly-encoded config must not contain an `api_key` key, so a future regression that
    // re-adds a plaintext field to `SummaryConfig` fails this test instead of shipping quietly.
    @Test func summaryConfigNeverWritesAPIKeyToJSON() throws {
        var config = Config.default
        config.summary = SummaryConfig(
            enabled: true,
            endpoint: "http://localhost:11434/v1",
            model: "llama3"
        )
        let data = try JSONEncoder().encode(config)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let summaryJSON = json["summary"] as? [String: Any]
        #expect(summaryJSON != nil)
        #expect(summaryJSON?["api_key"] == nil)
    }

    // A config.json written by a pre-#48 build still has a plaintext `api_key` on disk until
    // `ConfigManager` migrates it away (ConfigManagerTests). `SummaryConfig` itself must decode
    // that file without crashing or leaking the value anywhere — it's simply an unknown key to
    // this decoder.
    @Test func decodesLegacySummaryConfigWithPlaintextAPIKeyWithoutCrashing() throws {
        let json = """
        {"enabled":true,"provider":"openai","endpoint":"https://api.openai.com/v1",\
        "api_key":"sk-legacy-plaintext","model":"gpt-4o-mini"}
        """
        let config = try JSONDecoder().decode(SummaryConfig.self, from: Data(json.utf8))
        #expect(config.enabled == true)
        #expect(config.endpoint == "https://api.openai.com/v1")
        #expect(config.model == "gpt-4o-mini")
    }

    @Test func decodesLegacyConfigWithoutSummary() throws {
        let json = """
        {"recording_directory":"/tmp","silence_timeout_minutes":5,"silence_detection_enabled":true,\
        "output_format":"txt","launch_on_startup":true,\
        "suppress_capture_warning":false}
        """
        let config = try JSONDecoder().decode(Config.self, from: Data(json.utf8))
        #expect(config.summary == nil)
    }

    // MARK: - modelUpdateCheckEnabled

    @Test func decodingConfigWithoutUpdateCheckFlagDefaultsToFalse() throws {
        let json = """
        {
          "recording_directory": "/tmp/Recordings",
          "silence_timeout_minutes": 5,
          "silence_detection_enabled": true,
          "output_format": "txt",
          "launch_on_startup": true,
          "suppress_capture_warning": false,
          "engine": "fluid_audio",
          "archive_bitrate_kbps": 64,
          "audio_archive_limit_hours": 15,
          "chunk_duration_minutes": 30
        }
        """.data(using: .utf8)!
        let cfg = try JSONDecoder().decode(Config.self, from: json)
        #expect(cfg.modelUpdateCheckEnabled == false)
    }

    @Test func decodingConfigWithUpdateCheckFlagTrueRoundTrips() throws {
        var cfg = Config.default
        cfg.modelUpdateCheckEnabled = true
        let data = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(Config.self, from: data)
        #expect(decoded.modelUpdateCheckEnabled == true)
    }

    // MARK: - calendarLookaheadMinutes

    @Test func decodingConfigWithoutCalendarLookaheadDefaultsTo10() throws {
        let json = """
        {
          "recording_directory": "/tmp/Recordings",
          "silence_timeout_minutes": 5,
          "silence_detection_enabled": true,
          "output_format": "txt",
          "launch_on_startup": true,
          "suppress_capture_warning": false,
          "engine": "fluid_audio",
          "archive_bitrate_kbps": 64,
          "audio_archive_limit_hours": 15,
          "chunk_duration_minutes": 30
        }
        """.data(using: .utf8)!
        let cfg = try JSONDecoder().decode(Config.self, from: json)
        #expect(cfg.calendarLookaheadMinutes == 10)
    }

    @Test func calendarLookaheadCustomValueRoundTrips() throws {
        var cfg = Config.default
        cfg.calendarLookaheadMinutes = 5
        let data = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(Config.self, from: data)
        #expect(decoded.calendarLookaheadMinutes == 5)
    }

    // MARK: - meetingSensing (#118)

    @Test func meetingSensingDefaultsToPromptAndRoundTrips() throws {
        #expect(Config.default.meetingSensing == .prompt)
        var config = Config.default
        config.meetingSensing = .off
        let data = try JSONEncoder().encode(config)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(json.contains("\"meeting_sensing\":\"off\""))
        #expect(try JSONDecoder().decode(Config.self, from: data).meetingSensing == .off)
    }

    @Test func meetingSensingMissingKeyDecodesAsPrompt() throws {
        // A config.json written before this key existed: default ON (D6).
        let legacy = """
        {"recording_directory":"/tmp/r","silence_timeout_minutes":5,"silence_detection_enabled":true,
         "output_format":"txt","launch_on_startup":true,"suppress_capture_warning":false}
        """.data(using: .utf8)!
        #expect(try JSONDecoder().decode(Config.self, from: legacy).meetingSensing == .prompt)
    }

    // MARK: - meetingSensingIgnoredApps

    @Test func ignoredAppsDefaultToEmptyAndRoundTrip() throws {
        #expect(Config.default.meetingSensingIgnoredApps == [])
        var config = Config.default
        config.meetingSensingIgnoredApps = ["us.zoom.xos", "com.example.retired"]
        let data = try JSONEncoder().encode(config)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(json.contains("\"meeting_sensing_ignored_apps\":[\"us.zoom.xos\",\"com.example.retired\"]"))
        // An id no family has is kept, not dropped.
        #expect(try JSONDecoder().decode(Config.self, from: data).meetingSensingIgnoredApps
                == ["us.zoom.xos", "com.example.retired"])
    }

    @Test func ignoredAppsMissingKeyDecodesAsEmpty() throws {
        let legacy = """
        {"recording_directory":"/tmp/r","silence_timeout_minutes":5,"silence_detection_enabled":true,
         "output_format":"txt","launch_on_startup":true,"suppress_capture_warning":false}
        """.data(using: .utf8)!
        #expect(try JSONDecoder().decode(Config.self, from: legacy).meetingSensingIgnoredApps == [])
    }

    @Test func ignoredAppsDecodeTolerantly() throws {
        func decode(_ value: String) throws -> Config {
            let json = """
            {"recording_directory":"/tmp/r","silence_timeout_minutes":5,"silence_detection_enabled":true,
             "output_format":"txt","launch_on_startup":true,"suppress_capture_warning":false,
             "meeting_sensing":"off","meeting_sensing_ignored_apps":\(value)}
            """
            return try JSONDecoder().decode(Config.self, from: Data(json.utf8))
        }
        // A non-string element is skipped, the strings around it kept.
        #expect(try decode(#"["us.zoom.xos", 3, null, {"a":1}, "com.google.Chrome"]"#).meetingSensingIgnoredApps
                == ["us.zoom.xos", "com.google.Chrome"])
        // Not an array at all: empty, and the rest of the config is still read.
        let wrong = try decode(#""us.zoom.xos""#)
        #expect(wrong.meetingSensingIgnoredApps == [])
        #expect(wrong.meetingSensing == .off)
        #expect(try decode("null").meetingSensingIgnoredApps == [])
    }

    /// v2 F3: the three capture knobs are optional, snake_case, and absent by default.
    @Test func captureKnobsRoundTripAndDefaultToNil() throws {
        var c = Config.default
        #expect(c.tapAutoStart == nil && c.remoteExactZeroSoftAlarmSeconds == nil && c.debugDropTapFrames == nil)
        c.tapAutoStart = false
        c.remoteExactZeroSoftAlarmSeconds = 300
        c.debugDropTapFrames = true
        let data = try JSONEncoder().encode(c)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["tap_auto_start"] as? Bool == false)
        #expect(json["remote_exact_zero_soft_alarm_seconds"] as? Int == 300)
        #expect(json["debug_drop_tap_frames"] as? Bool == true)
        #expect(try JSONDecoder().decode(Config.self, from: data) == c)
    }

    /// #247: `debug_skip_wav_sync` is optional, snake_case and absent by default, like the other
    /// capture knobs.
    @Test func debugSkipWavSyncRoundTripsAndDefaultsToNil() throws {
        var c = Config.default
        #expect(c.debugSkipWavSync == nil)
        let untouched = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(c)) as? [String: Any])
        #expect(untouched["debug_skip_wav_sync"] == nil, "an unset knob is not written")
        c.debugSkipWavSync = true
        let data = try JSONEncoder().encode(c)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["debug_skip_wav_sync"] as? Bool == true)
        #expect(try JSONDecoder().decode(Config.self, from: data) == c)
        c.debugSkipWavSync = false
        let off = try JSONEncoder().encode(c)
        #expect(try #require(JSONSerialization.jsonObject(with: off) as? [String: Any])["debug_skip_wav_sync"] as? Bool == false)
        #expect(try JSONDecoder().decode(Config.self, from: off).debugSkipWavSync == false)
    }

    /// §11.1 (owner decision 2026-09-24): new installs use the Core Audio tap; an existing config.json
    /// without the key was written by an SCK-era build and stays SCK (no silent change of a live setup).
    @Test func newInstallsDefaultToTheCoreAudioTapAndOldConfigsKeepSCK() throws {
        #expect(Config.default.systemAudioSource == .coreAudioTap)
        let legacy = Data(#"{"recording_directory":"/tmp/r","silence_timeout_minutes":5,"silence_detection_enabled":true,"output_format":"txt","launch_on_startup":true,"suppress_capture_warning":false}"#.utf8)
        #expect(try JSONDecoder().decode(Config.self, from: legacy).systemAudioSource == .screenCaptureKit)
        let explicit = Data(#"{"recording_directory":"/tmp/r","silence_timeout_minutes":5,"silence_detection_enabled":true,"output_format":"txt","launch_on_startup":true,"suppress_capture_warning":false,"system_audio_source":"sck"}"#.utf8)
        #expect(try JSONDecoder().decode(Config.self, from: explicit).systemAudioSource == .screenCaptureKit)
    }

}
