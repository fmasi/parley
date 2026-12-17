import Foundation

/// Speaker memory on or off (`speaker_memory`, #68). Unknown values read as off, as `mic_echo_cancel`:
/// a typo must never turn on the keeping of biometric data.
public enum SpeakerMemoryMode: String, Codable, Equatable, Sendable {
    case off
    case on

    public init(from decoder: Decoder) throws {
        self = SpeakerMemoryMode(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .off
    }
}

/// When recognised names are applied (`speaker_memory_apply`). `atFinish` is reserved for PR E
/// (spec §10): read and written back, never acted on before it (`Config.resolvedSpeakerMemoryApply`).
/// Unknown values read as `onSave`.
public enum SpeakerMemoryApply: String, Codable, Equatable, Sendable {
    case onSave = "on_save"
    case atFinish = "at_finish"

    public init(from decoder: Decoder) throws {
        self = SpeakerMemoryApply(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .onSave
    }
}

extension Config {
    /// What the app does: only `.onSave` exists until PR E lands.
    public var resolvedSpeakerMemoryApply: SpeakerMemoryApply { .onSave }
}

/// The constants the calibration report sets (spec §6). Lands with the report, in PR B.
public struct SpeakerMemoryCalibration: Equatable, Sendable {
    public let auto: Double
    public let suggest: Double
    public let consistency: Double
    public let autoMinRecordings: Int
    /// The report that measured them (`docs/benchmarks/…`).
    public let report: String

    public init(auto: Double, suggest: Double, consistency: Double, autoMinRecordings: Int, report: String) {
        self.auto = auto
        self.suggest = suggest
        self.consistency = consistency
        self.autoMinRecordings = autoMinRecordings
        self.report = report
    }
}

/// The matcher's thresholds and the store's caps (#68, spec §3, §4.2, §4.6).
///
/// Every threshold here is **provisional** until the calibration report (spec §6) sets
/// `calibration`. While it is nil, `canRecognise` is false: the matcher can suggest, never
/// recognise. A config override can make a threshold stricter, never meaningfully weaker.
public struct SpeakerMemoryPolicy: Equatable, Sendable {

    /// nil until the calibration report is merged (PR B). Nothing is recognised until then.
    public static let calibration: SpeakerMemoryCalibration? = nil

    // MARK: Provisional values (spec §3, §4.3), replaced by `calibration`

    public static let provisionalAuto = 0.70
    public static let provisionalSuggest = 0.50
    public static let defaultMargin = 0.10
    public static let provisionalConsistency = 0.50
    public static let provisionalAutoMinRecordings = 1

    // MARK: Fixed rules

    /// `speaker_memory_suggest_threshold` is never below this.
    public static let suggestFloor = 0.30
    /// `speaker_memory_auto_threshold` is never more than this below the calibrated value.
    public static let autoAllowanceBelowCalibrated = 0.05
    /// Clean speech a candidate needs to be suggested, to be recognised, and a print to be learned.
    public static let minimumSecondsToSuggest = 10.0
    public static let minimumSecondsToRecognise = 20.0
    public static let minimumSecondsToLearn = 20.0
    /// Store caps (spec §4.2): prints per person, people in all.
    public static let maxPrintsPerPerson = 8
    public static let maxPeople = 500
    /// Name buttons on a "Sounds like:" row.
    public static let maxSuggestions = 3
    /// Days the print of a speaker nobody has named yet is kept (`speaker_memory_pending_days`).
    public static let defaultPendingDays = 30
    /// What `speaker_memory_pending_days` is clamped to: a print is kept at least a day (the rename
    /// dialog usually opens within minutes), and an unnamed voice never longer than a year.
    public static let pendingDaysRange = 1...365
    /// Unnamed prints the store holds at most, the oldest dropped first: about 3 MB of the store's file.
    public static let maxPendingPrints = 2_000

    // MARK: Resolved values

    public let auto: Double
    public let suggest: Double
    public let margin: Double
    public let consistency: Double
    public let autoMinRecordings: Int
    /// False until a calibration exists: the matcher's "recognised" tier is off.
    public let canRecognise: Bool

    public init(auto: Double, suggest: Double, margin: Double, consistency: Double, autoMinRecordings: Int, canRecognise: Bool) {
        self.auto = auto
        self.suggest = suggest
        self.margin = margin
        self.consistency = consistency
        self.autoMinRecordings = autoMinRecordings
        self.canRecognise = canRecognise
    }

    /// The thresholds `config` asks for, clamped (spec §4.6):
    /// - auto: never below the calibrated value minus `autoAllowanceBelowCalibrated`;
    /// - suggest: within `suggestFloor`…auto (so auto is never below suggest);
    /// - margin: `defaultMargin`…1 (NaN: the default);
    /// - auto min recordings: never below the calibrated value.
    /// A non-finite override is ignored. Silent: `ConfigManager.load` logs `overriddenKeys` once.
    public static func resolve(
        _ config: Config, calibration: SpeakerMemoryCalibration? = SpeakerMemoryPolicy.calibration
    ) -> SpeakerMemoryPolicy {
        let baseAuto = calibration?.auto ?? provisionalAuto
        let baseSuggest = calibration?.suggest ?? provisionalSuggest
        let baseMinRecordings = calibration?.autoMinRecordings ?? provisionalAutoMinRecordings

        let auto = max(finite(config.speakerMemoryAutoThreshold) ?? baseAuto, baseAuto - autoAllowanceBelowCalibrated)
        let suggest = min(max(finite(config.speakerMemorySuggestThreshold) ?? baseSuggest, suggestFloor), auto)
        let margin = config.speakerMemoryMargin.flatMap { $0.isNaN ? nil : min(max($0, defaultMargin), 1) } ?? defaultMargin
        let minRecordings = max(config.speakerMemoryAutoMinRecordings ?? baseMinRecordings, baseMinRecordings)

        return SpeakerMemoryPolicy(
            auto: auto, suggest: suggest, margin: margin,
            consistency: calibration?.consistency ?? provisionalConsistency,
            autoMinRecordings: minRecordings,
            canRecognise: calibration != nil
        )
    }

    /// How long an unnamed speaker's print is kept: `speaker_memory_pending_days`, clamped.
    public static func pendingDays(_ config: Config) -> Int {
        min(max(config.speakerMemoryPendingDays ?? defaultPendingDays, pendingDaysRange.lowerBound), pendingDaysRange.upperBound)
    }

    /// The same as seconds, for the store.
    public static func pendingLifetime(_ config: Config) -> TimeInterval {
        TimeInterval(pendingDays(config)) * 86_400
    }

    /// The config keys whose value `resolve` did not use as written, for one warning at load.
    public static func overriddenKeys(
        _ config: Config, calibration: SpeakerMemoryCalibration? = SpeakerMemoryPolicy.calibration
    ) -> [String] {
        let policy = resolve(config, calibration: calibration)
        var keys: [String] = []
        if let value = config.speakerMemoryAutoThreshold, value != policy.auto {
            keys.append(Config.CodingKeys.speakerMemoryAutoThreshold.rawValue)
        }
        if let value = config.speakerMemorySuggestThreshold, value != policy.suggest {
            keys.append(Config.CodingKeys.speakerMemorySuggestThreshold.rawValue)
        }
        if let value = config.speakerMemoryMargin, value != policy.margin {
            keys.append(Config.CodingKeys.speakerMemoryMargin.rawValue)
        }
        if let value = config.speakerMemoryAutoMinRecordings, value != policy.autoMinRecordings {
            keys.append(Config.CodingKeys.speakerMemoryAutoMinRecordings.rawValue)
        }
        if let value = config.speakerMemoryPendingDays, value != pendingDays(config) {
            keys.append(Config.CodingKeys.speakerMemoryPendingDays.rawValue)
        }
        return keys
    }

    /// Whether a print may be stored (spec §2.3, §4.3): a usable vector of the model's length, at least
    /// `minimumSecondsToLearn` of speech, and consistent enough to be one voice. The store applies it
    /// to every print it is handed, whatever the caller checked.
    public static func isLearnable(
        _ print: CandidatePrint, calibration: SpeakerMemoryCalibration? = SpeakerMemoryPolicy.calibration
    ) -> Bool {
        guard print.vector.count == print.model.dimension, VoiceprintMath.normalised(print.vector) != nil else { return false }
        guard print.seconds >= minimumSecondsToLearn else { return false }
        return print.consistency >= (calibration?.consistency ?? provisionalConsistency)
    }

    private static func finite(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return value
    }
}
