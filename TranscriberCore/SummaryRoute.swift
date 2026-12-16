import Foundation

/// The summary model the user chose (`summary_model`, zero-setup summaries §3). Absent from config.json
/// on an install from before the key: then the `summary` block alone decides, as it always did.
/// An unknown value (a newer build's model) reads as `.off`: never a route this build cannot run.
public enum SummaryModelChoice: String, Codable, Equatable, Sendable, CaseIterable {
    case appleIntelligence = "apple_intelligence"
    case ownEndpoint = "own_endpoint"
    case off

    public init(from decoder: Decoder) throws {
        self = SummaryModelChoice(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .off
    }
}

/// Whether a summary's suggested title may name an unnamed recording (`summary_names_recordings`).
/// Default `.on`; an unknown value reads as `.off` (a rename is the action that needs consent).
public enum SummaryNamingMode: String, Codable, Equatable, Sendable {
    case on
    case off

    public init(from decoder: Decoder) throws {
        self = SummaryNamingMode(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .off
    }
}

/// Where a summary is written (zero-setup summaries §3). `resolve` is the only place that decides.
/// Nothing switches route at run time: a failed endpoint never falls back to the on-device model or the
/// reverse (#178), since the two write different artifacts and only one was chosen.
public enum SummaryRoute: Equatable, Sendable {
    /// The user's own endpoint (OpenAI-compatible or LM Studio), exactly as before the key existed.
    case endpoint(SummaryConfig)
    /// Apple's on-device model.
    case onDevice
    case off

    public static func resolve(_ config: Config) -> SummaryRoute {
        switch config.summaryModel {
        case nil, .ownEndpoint?:
            guard let summary = config.summary, summary.enabled, !summary.endpoint.isEmpty else { return .off }
            return .endpoint(summary)
        case .appleIntelligence?:
            return .onDevice
        case .off?:
            return .off
        }
    }

    /// `config` with `choice` made. Moving away from the endpoint also saves `summary.enabled = false`
    /// (endpoint and model kept), so an older build, which reads only the `summary` block, cannot resume
    /// sending transcripts to an endpoint the user moved away from. Choosing the endpoint turns it back on.
    public static func choosing(_ choice: SummaryModelChoice, in config: Config) -> Config {
        var out = config
        out.summaryModel = choice
        out.summary?.enabled = choice == .ownEndpoint
        return out
    }
}
