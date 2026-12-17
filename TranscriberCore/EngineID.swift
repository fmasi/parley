import Foundation

public struct EngineDescriptor: Sendable {
    public let displayName: String
    public let description: String
    public let requiresModelDownload: Bool
    public let approximateSizeMB: Int
    public let minimumMacOS: String
    /// §11.2: whether this engine can be trusted end-to-end today. `false` is labelled in
    /// `displayName`, never hidden from `availableEngines` — the picker still lists it.
    public var isUsableEndToEnd: Bool = true

    public var isAvailableOnThisOS: Bool {
        let parts = minimumMacOS.split(separator: ".")
        guard let requiredMajor = parts.first.flatMap({ Int($0) }) else { return true }
        let requiredMinor = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
        let current = ProcessInfo.processInfo.operatingSystemVersion
        if current.majorVersion != requiredMajor {
            return current.majorVersion > requiredMajor
        }
        return current.minorVersion >= requiredMinor
    }

    func named(_ displayName: String, _ description: String) -> EngineDescriptor {
        EngineDescriptor(displayName: displayName, description: description,
                         requiresModelDownload: requiresModelDownload, approximateSizeMB: approximateSizeMB,
                         minimumMacOS: minimumMacOS, isUsableEndToEnd: isUsableEndToEnd)
    }
}

public enum EngineID: String, Codable, CaseIterable, Sendable, Identifiable {
    case speechAnalyzer = "speech_analyzer"
    case fluidAudio = "fluid_audio"

    public var id: String { rawValue }

    // §11.2 owner decision 2026-09-24; Apple Speech goes back to default when #223 lands
    public static let `default`: EngineID = .fluidAudio

    /// The default engine, falling back if the preferred default is unavailable on this OS.
    public static var resolvedDefault: EngineID {
        if EngineID.default.descriptor.isAvailableOnThisOS {
            return .default
        }
        return .fluidAudio
    }

    /// All engines available on the current OS version.
    public static var availableEngines: [EngineID] {
        allCases.filter { $0.descriptor.isAvailableOnThisOS }
    }

    /// Its size, OS floor and usability come from `ModelCatalog`, the one copy of those numbers.
    public var descriptor: EngineDescriptor {
        let model = ModelCatalog.model(for: self)
        let base = EngineDescriptor(
            displayName: "", description: "",
            requiresModelDownload: (model?.downloadBytes ?? 0) > 0,
            approximateSizeMB: Int((model?.downloadBytes ?? 0) / 1_000_000),
            minimumMacOS: model?.minOS.description ?? "15.0",
            isUsableEndToEnd: model?.usableEndToEnd ?? false
        )
        switch self {
        case .speechAnalyzer:
            return base.named(
                "Apple Speech — not yet usable (#223)",
                "Apple's on-device model. Produces blank transcripts on the live chunk path until it gets a language setting (#223). No download. Requires macOS 26."
            )
        case .fluidAudio:
            return base.named(
                "FluidAudio (recommended)",
                "Fastest engine, best accuracy for European languages. Downloads ~500MB on first use. macOS 15+."
            )
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self = EngineID(rawValue: raw) ?? .resolvedDefault
    }
}
