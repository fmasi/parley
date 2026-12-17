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

    /// The `summary` block Settings saves (the contract PR 2's Save calls; today's Save writes nil when its
    /// toggle is off, which would drop the endpoint the route moved away from). `edited` is the block as
    /// the form holds it; `endpointWanted` is the form's "summarise with my endpoint" toggle.
    ///
    /// - Enabled only when the endpoint is wanted, typed, and the route is the endpoint's (`summaryModel`
    ///   nil or `.ownEndpoint`): an older build reads only this block, so it must never send transcripts
    ///   for a user who chose Apple Intelligence or Off.
    /// - Otherwise kept, disabled: the endpoint, model and config-only keys (`request_timeout_seconds`)
    ///   survive, so switching back to the endpoint needs no retyping.
    /// - nil only when nothing was typed: no endpoint and no model.
    public static func savedSummaryConfig(_ edited: SummaryConfig, summaryModel: SummaryModelChoice?,
                                          endpointWanted: Bool) -> SummaryConfig? {
        let endpoint = edited.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = edited.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !endpoint.isEmpty || !model.isEmpty else { return nil }
        var out = edited
        let endpointRoute = summaryModel == nil || summaryModel == .ownEndpoint
        out.enabled = endpointWanted && endpointRoute && !endpoint.isEmpty
        return out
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
