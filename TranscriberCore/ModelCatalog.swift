import Foundation

/// What a model is for. Each class has its own models, its own Recommended one and its own row in Setup.
public enum ModelClass: String, CaseIterable, Sendable {
    /// Speech to text, with the diarization and VAD models it needs.
    case transcription
    /// Meeting summaries.
    case summary
}

/// Every model Parley can list. The summary ids are the values of `summary_model` in config.json, so
/// they never change once shipped.
public enum ModelID: String, CaseIterable, Codable, Sendable {
    case cohereNano = "cohere_nano"
    case parakeetV3 = "parakeet_v3"
    case appleSpeech = "apple_speech"
    case appleIntelligence = "apple_intelligence"
    case ownEndpoint = "own_endpoint"
}

/// A macOS release, major and minor. Comparable, so OS floors are plain `<`.
public struct MacOSVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int

    public init(_ major: Int, _ minor: Int) {
        self.major = major
        self.minor = minor
    }

    /// "26.4" or "26"; nil when the major part is not a number.
    public init?(parsing text: String) {
        let parts = text.split(separator: ".")
        guard let first = parts.first, let major = Int(first) else { return nil }
        self.init(major, parts.count > 1 ? Int(parts[1]) ?? 0 : 0)
    }

    public static var current: MacOSVersion {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return MacOSVersion(v.majorVersion, v.minorVersion)
    }

    public var description: String { "\(major).\(minor)" }

    public static func < (a: MacOSVersion, b: MacOSVersion) -> Bool {
        (a.major, a.minor) < (b.major, b.minor)
    }
}

/// Who puts the model on this Mac.
public enum ModelSource: Equatable, Sendable {
    /// Parley downloads it (Setup or Manage Models), `bytes` in all, every part of it counted.
    case download(bytes: Int64)
    /// macOS owns it: Parley never downloads or deletes it.
    case managedByMacOS
    /// The user's own server (`summary` block). Nothing on this Mac.
    case endpoint
}

/// The five lines every model shows in the chooser, in this order (spec §2.1).
public struct ModelTraits: Equatable, Sendable {
    public struct Line: Equatable, Sendable {
        public let label: String
        public let value: String
    }

    public var accuracy: String
    public var speed: String
    public var languages: String
    public var memory: String
    public var disk: String

    public var lines: [Line] {
        [Line(label: "Accuracy", value: accuracy), Line(label: "Speed", value: speed),
         Line(label: "Languages", value: languages), Line(label: "Memory", value: memory),
         Line(label: "Disk", value: disk)]
    }
}

/// One row of the catalog. The `internal(set)` fields let a test describe a catalog as it will be
/// (Cohere shipped, a badge earned) without a second table.
public struct CatalogModel: Equatable, Sendable, Identifiable {
    public let id: ModelID
    public let modelClass: ModelClass
    public let name: String
    public internal(set) var source: ModelSource
    /// The smallest Mac, in GB of memory, this model is offered on.
    public internal(set) var minRAMGB: Int
    public internal(set) var minOS: MacOSVersion
    public internal(set) var needsAppleIntelligence: Bool
    /// Whether Parley can use it end to end today. `false` is listed greyed with a reason, never hidden.
    public internal(set) var usableEndToEnd: Bool
    /// Whether it may carry the Recommended badge. A model the user must configure (their endpoint), one
    /// kept only for coverage (Apple Speech), or one whose quality gate has not passed yet never does.
    public internal(set) var recommendable: Bool
    /// The transcription engine that runs it, for a speech model Parley has an engine for.
    public let engine: EngineID?
    public let traits: ModelTraits

    /// Bytes Parley downloads for it; 0 when Parley downloads nothing.
    public var downloadBytes: Int64 {
        if case .download(let bytes) = source { return bytes }
        return 0
    }
}

/// Reviewable data, like `MeetingApps`: every model of each class, in display order. The first model of a
/// class this Mac can run and that is `recommendable` is its Recommended one (`ModelFit`).
///
/// Adding, removing or reordering a model raises `revision`: the "New models available" prompt is shown
/// once per revision (spec §2.4).
public enum ModelCatalog {
    public static let revision = 1

    public static let all: [CatalogModel] = [
        // Owner decision 2026-12-16: the default speech engine for new installs, so first. Parley has no
        // engine for it yet (vocabulary spec L2), so it is listed as not usable and Parakeet is Recommended
        // until it lands. 14 languages; 560 MB of models plus the shared diarization and VAD models.
        CatalogModel(
            id: .cohereNano, modelClass: .transcription, name: "Cohere Transcribe 2.0 Nano",
            source: .download(bytes: 585_000_000), minRAMGB: 8, minOS: MacOSVersion(15, 0),
            needsAppleIntelligence: false, usableEndToEnd: false, recommendable: true, engine: nil,
            traits: ModelTraits(
                accuracy: "Not measured in Parley yet",
                speed: "Not measured in Parley yet",
                languages: "14, including Japanese, Chinese, Korean, Arabic and Vietnamese; detects the language",
                memory: "About 0.5 GB while transcribing",
                disk: "About 590 MB")),
        // Parakeet with its diarization and VAD models: one download, one size (473 + 21 + 3 MB measured).
        CatalogModel(
            id: .parakeetV3, modelClass: .transcription, name: "Parakeet",
            source: .download(bytes: 500_000_000), minRAMGB: 8, minOS: MacOSVersion(15, 0),
            needsAppleIntelligence: false, usableEndToEnd: true, recommendable: true, engine: .fluidAudio,
            traits: ModelTraits(
                accuracy: "Best for European languages",
                speed: "Fastest: about a minute per hour of meeting",
                languages: "25 European languages",
                memory: "About 1.5 GB while transcribing",
                disk: "About 500 MB")),
        // Kept only for language coverage (owner decision 2026-12-16): blank on the chunk path until #223.
        CatalogModel(
            id: .appleSpeech, modelClass: .transcription, name: "Apple Speech",
            source: .managedByMacOS, minRAMGB: 8, minOS: MacOSVersion(26, 0),
            needsAppleIntelligence: false, usableEndToEnd: false, recommendable: false, engine: .speechAnalyzer,
            traits: ModelTraits(
                accuracy: "Not usable in Parley yet (#223)",
                speed: "Not measured in Parley yet",
                languages: "The languages macOS offers, one per recording",
                memory: "Managed by macOS",
                disk: "No download")),
        // §7: Recommended only once the summary eval gates pass (M2 turns the badge on).
        CatalogModel(
            id: .appleIntelligence, modelClass: .summary, name: "Apple Intelligence",
            source: .managedByMacOS, minRAMGB: 8, minOS: MacOSVersion(26, 0),
            needsAppleIntelligence: true, usableEndToEnd: true, recommendable: false, engine: nil,
            traits: ModelTraits(
                accuracy: "Good for summaries, decisions and action items",
                speed: "A few minutes per hour of meeting",
                languages: "The languages Apple Intelligence supports",
                memory: "Managed by macOS",
                disk: "No download")),
        CatalogModel(
            id: .ownEndpoint, modelClass: .summary, name: "Your own model",
            source: .endpoint, minRAMGB: 0, minOS: MacOSVersion(15, 0),
            needsAppleIntelligence: false, usableEndToEnd: true, recommendable: false, engine: nil,
            traits: ModelTraits(
                accuracy: "Depends on the model you choose",
                speed: "Depends on your server",
                languages: "Depends on the model you choose",
                memory: "On your server, or in LM Studio or Ollama on this Mac",
                disk: "No download by Parley")),
    ]

    public static func models(of modelClass: ModelClass) -> [CatalogModel] {
        all.filter { $0.modelClass == modelClass }
    }

    /// Every `ModelID` has exactly one row (`ModelCatalogTests`).
    public static func model(_ id: ModelID) -> CatalogModel {
        guard let model = all.first(where: { $0.id == id }) else {
            preconditionFailure("ModelCatalog has no row for \(id.rawValue)")
        }
        return model
    }

    /// The catalog row of a transcription engine.
    public static func model(for engine: EngineID) -> CatalogModel? {
        all.first { $0.engine == engine }
    }
}
