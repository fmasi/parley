import Foundation
import Testing
@testable import TranscriberCore

/// Speaker memory's config keys and the thresholds they resolve to (#68, spec §4.6).
@Suite struct SpeakerMemoryPolicyTests {

    private static let calibrated = SpeakerMemoryCalibration(
        auto: 0.72, suggest: 0.48, consistency: 0.55, autoMinRecordings: 2, report: "test"
    )

    private static func decode(_ json: String) throws -> Config {
        let base = """
        {"recording_directory":"/tmp","silence_timeout_minutes":5,"silence_detection_enabled":true,
         "output_format":"txt","launch_on_startup":true,"suppress_capture_warning":false
        """
        return try JSONDecoder().decode(Config.self, from: Data((base + json + "}").utf8))
    }

    // MARK: - Config keys

    @Test func defaultsAreOffAndOnSave() {
        let config = Config.default
        #expect(config.speakerMemory == .off)
        #expect(config.speakerMemoryApply == .onSave)
        #expect(config.speakerMemoryAutoThreshold == nil)
        #expect(config.speakerMemorySuggestThreshold == nil)
        #expect(config.speakerMemoryMargin == nil)
        #expect(config.speakerMemoryAutoMinRecordings == nil)
        #expect(Config().speakerMemory == .off)
    }

    @Test func aMissingKeyDecodesAsOffAndOnSave() throws {
        let config = try Self.decode("")
        #expect(config.speakerMemory == .off)
        #expect(config.speakerMemoryApply == .onSave)
    }

    @Test func onDecodesAsOn() throws {
        #expect(try Self.decode(#", "speaker_memory": "on""#).speakerMemory == .on)
    }

    @Test func anUnknownModeReadsAsOff() throws {
        #expect(try Self.decode(#", "speaker_memory": "maybe""#).speakerMemory == .off)
    }

    @Test func atFinishIsReadButNotActedOnBeforePREOrUnknownIsOnSave() throws {
        let atFinish = try Self.decode(#", "speaker_memory_apply": "at_finish""#)
        #expect(atFinish.speakerMemoryApply == .atFinish)
        #expect(atFinish.resolvedSpeakerMemoryApply == .onSave)
        #expect(try Self.decode(#", "speaker_memory_apply": "later""#).speakerMemoryApply == .onSave)
    }

    @Test func theOverridesDecodeAndRoundTrip() throws {
        let config = try Self.decode("""
        , "speaker_memory": "on", "speaker_memory_auto_threshold": 0.8, "speaker_memory_suggest_threshold": 0.6,
          "speaker_memory_margin": 0.2, "speaker_memory_auto_min_recordings": 3
        """)
        #expect(config.speakerMemoryAutoThreshold == 0.8)
        #expect(config.speakerMemorySuggestThreshold == 0.6)
        #expect(config.speakerMemoryMargin == 0.2)
        #expect(config.speakerMemoryAutoMinRecordings == 3)
        let again = try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(config))
        #expect(again == config)
    }

    // MARK: - Resolution

    @Test func uncalibratedResolvesToTheProvisionalValuesAndCannotRecognise() {
        let policy = SpeakerMemoryPolicy.resolve(.default, calibration: nil)
        #expect(policy.auto == SpeakerMemoryPolicy.provisionalAuto)
        #expect(policy.suggest == SpeakerMemoryPolicy.provisionalSuggest)
        #expect(policy.margin == SpeakerMemoryPolicy.defaultMargin)
        #expect(policy.consistency == SpeakerMemoryPolicy.provisionalConsistency)
        #expect(policy.autoMinRecordings == SpeakerMemoryPolicy.provisionalAutoMinRecordings)
        #expect(policy.canRecognise == false)
    }

    @Test func theShippedBuildHasNoCalibrationYet() {
        // Spec §3: until the calibration report is merged the matcher cannot return "recognised".
        #expect(SpeakerMemoryPolicy.calibration == nil)
        #expect(SpeakerMemoryPolicy.resolve(.default).canRecognise == false)
    }

    @Test func theProvisionalPlaceholdersAreTheSpecs() {
        #expect(SpeakerMemoryPolicy.provisionalAuto == 0.70)
        #expect(SpeakerMemoryPolicy.provisionalSuggest == 0.50)
        #expect(SpeakerMemoryPolicy.defaultMargin == 0.10)
        #expect(SpeakerMemoryPolicy.provisionalConsistency == 0.50)
        #expect(SpeakerMemoryPolicy.provisionalAutoMinRecordings == 1)
    }

    @Test func calibratedResolvesToTheCalibratedValuesAndCanRecognise() {
        let policy = SpeakerMemoryPolicy.resolve(.default, calibration: Self.calibrated)
        #expect(policy.auto == 0.72)
        #expect(policy.suggest == 0.48)
        #expect(policy.consistency == 0.55)
        #expect(policy.autoMinRecordings == 2)
        #expect(policy.canRecognise)
    }

    @Test func aStricterAutoIsUsed() {
        var config = Config.default
        config.speakerMemoryAutoThreshold = 0.9
        #expect(SpeakerMemoryPolicy.resolve(config, calibration: Self.calibrated).auto == 0.9)
    }

    @Test func autoIsNeverMoreThanTheAllowanceBelowCalibrated() {
        var config = Config.default
        config.speakerMemoryAutoThreshold = 0.4
        let policy = SpeakerMemoryPolicy.resolve(config, calibration: Self.calibrated)
        #expect(abs(policy.auto - 0.67) < 1e-9)
        config.speakerMemoryAutoThreshold = 0.68
        #expect(SpeakerMemoryPolicy.resolve(config, calibration: Self.calibrated).auto == 0.68)
    }

    @Test func aNonFiniteAutoIsIgnored() {
        var config = Config.default
        config.speakerMemoryAutoThreshold = .nan
        #expect(SpeakerMemoryPolicy.resolve(config, calibration: Self.calibrated).auto == 0.72)
    }

    @Test func suggestIsClampedBetweenTheFloorAndAuto() {
        var config = Config.default
        config.speakerMemorySuggestThreshold = 0.6
        #expect(SpeakerMemoryPolicy.resolve(config, calibration: Self.calibrated).suggest == 0.6)
        config.speakerMemorySuggestThreshold = 0.1
        #expect(SpeakerMemoryPolicy.resolve(config, calibration: Self.calibrated).suggest == SpeakerMemoryPolicy.suggestFloor)
        config.speakerMemorySuggestThreshold = 0.95
        #expect(SpeakerMemoryPolicy.resolve(config, calibration: Self.calibrated).suggest == 0.72)
        config.speakerMemorySuggestThreshold = .infinity
        #expect(SpeakerMemoryPolicy.resolve(config, calibration: Self.calibrated).suggest == 0.48)
    }

    @Test func autoIsNeverBelowSuggestWhenBothAreLowered() {
        var config = Config.default
        config.speakerMemoryAutoThreshold = 0.0
        config.speakerMemorySuggestThreshold = 0.9
        let policy = SpeakerMemoryPolicy.resolve(config, calibration: Self.calibrated)
        #expect(policy.suggest <= policy.auto)
        #expect(abs(policy.auto - 0.67) < 1e-9)
    }

    @Test func marginIsClampedBetweenTheDefaultAndOne() {
        var config = Config.default
        config.speakerMemoryMargin = 0.2
        #expect(SpeakerMemoryPolicy.resolve(config).margin == 0.2)
        for low in [-0.1, 0.05, Double.nan, -Double.infinity] {
            config.speakerMemoryMargin = low
            #expect(SpeakerMemoryPolicy.resolve(config).margin == SpeakerMemoryPolicy.defaultMargin)
        }
        config.speakerMemoryMargin = 1.5
        #expect(SpeakerMemoryPolicy.resolve(config).margin == 1)
    }

    @Test func autoMinRecordingsIsNeverBelowTheCalibratedValue() {
        var config = Config.default
        config.speakerMemoryAutoMinRecordings = 3
        #expect(SpeakerMemoryPolicy.resolve(config, calibration: Self.calibrated).autoMinRecordings == 3)
        config.speakerMemoryAutoMinRecordings = 1
        #expect(SpeakerMemoryPolicy.resolve(config, calibration: Self.calibrated).autoMinRecordings == 2)
        config.speakerMemoryAutoMinRecordings = 0
        #expect(SpeakerMemoryPolicy.resolve(config, calibration: nil).autoMinRecordings == 1)
    }

    @Test func overriddenKeysNamesEveryValueNotUsedAsWritten() {
        var config = Config.default
        #expect(SpeakerMemoryPolicy.overriddenKeys(config, calibration: Self.calibrated).isEmpty)
        config.speakerMemoryAutoThreshold = 0.9
        config.speakerMemorySuggestThreshold = 0.6
        config.speakerMemoryMargin = 0.2
        config.speakerMemoryAutoMinRecordings = 3
        #expect(SpeakerMemoryPolicy.overriddenKeys(config, calibration: Self.calibrated).isEmpty)

        config.speakerMemoryAutoThreshold = 0.1
        #expect(SpeakerMemoryPolicy.overriddenKeys(config, calibration: Self.calibrated) == ["speaker_memory_auto_threshold"])
        config.speakerMemoryAutoThreshold = nil
        config.speakerMemorySuggestThreshold = 0.1
        #expect(SpeakerMemoryPolicy.overriddenKeys(config, calibration: Self.calibrated) == ["speaker_memory_suggest_threshold"])
        config.speakerMemorySuggestThreshold = nil
        config.speakerMemoryMargin = -1
        #expect(SpeakerMemoryPolicy.overriddenKeys(config, calibration: Self.calibrated) == ["speaker_memory_margin"])
        config.speakerMemoryMargin = nil
        config.speakerMemoryAutoMinRecordings = 1
        #expect(SpeakerMemoryPolicy.overriddenKeys(config, calibration: Self.calibrated) == ["speaker_memory_auto_min_recordings"])
    }

    // MARK: - The learning gate

    private static let model = VoiceprintModelIdentity(provider: "p", revision: "r", digest: "d", dimension: 4, recipe: 1)

    private static func print(seconds: Double = 30, consistency: Double = 0.8, vector: [Float] = [1, 0, 0, 0]) -> CandidatePrint {
        CandidatePrint(row: SpeakerRow(track: "remote", label: "Remote Speaker 1"), vector: vector,
                       seconds: seconds, consistency: consistency, model: model)
    }

    @Test func aCleanPrintOfTwentySecondsIsLearnable() {
        #expect(SpeakerMemoryPolicy.isLearnable(Self.print(seconds: 20)))
    }

    @Test func tooLittleSpeechIsNotLearnable() {
        #expect(!SpeakerMemoryPolicy.isLearnable(Self.print(seconds: 19.9)))
    }

    @Test func anImpurePrintIsNotLearnable() {
        #expect(!SpeakerMemoryPolicy.isLearnable(Self.print(consistency: 0.49)))
        #expect(!SpeakerMemoryPolicy.isLearnable(Self.print(consistency: 0.54), calibration: Self.calibrated))
    }

    @Test func aVectorWithNoDirectionOrTheWrongLengthIsNotLearnable() {
        #expect(!SpeakerMemoryPolicy.isLearnable(Self.print(vector: [0, 0, 0, 0])))
        #expect(!SpeakerMemoryPolicy.isLearnable(Self.print(vector: [1, .nan, 0, 0])))
        #expect(!SpeakerMemoryPolicy.isLearnable(Self.print(vector: [1, 0, 0])))
    }
}
