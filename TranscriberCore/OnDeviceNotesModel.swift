import Foundation

/// The seam between the summary core and an on-device language model (zero-setup summaries §4.1). It
/// imports no FoundationModels: the Apple adapter (PR 2) is the only file that does, and the core is
/// tested with a scripted fake. A bundled model would conform here too.
public protocol OnDeviceNotesModel: Sendable {
    var availability: OnDeviceModelAvailability { get }
    /// The model's context window in tokens, read at run time (4096 on macOS 26.0–26.3, 8192 measured on 27).
    var contextTokens: Int { get }
    func supports(_ language: Locale.Language) -> Bool
    /// Exact token count, or nil where the OS cannot count (before macOS 26.4).
    func countTokens(_ text: String) async -> Int?
    /// Map: the notes one chunk's lines hold, by guided generation.
    func extract(_ request: NotesRequest) async throws -> ChunkNotes
    /// Map fallback after a guardrail, refusal or undecodable reply: plain text in
    /// `MapReduceSummarizer.plainFormat`, parsed in code.
    func extractPlain(_ request: NotesRequest) async throws -> String
    /// Reduce: title, summary and topics from the chunks' gists and items, by guided generation.
    func overview(_ request: NotesRequest) async throws -> MeetingOverview
}

public enum OnDeviceModelAvailability: Equatable, Sendable {
    case available
    case unavailable(OnDeviceModelUnavailableReason)
    /// This macOS has no on-device model API (before macOS 26).
    case needsNewerOS
}

public enum OnDeviceModelUnavailableReason: String, Equatable, Sendable {
    case deviceNotEligible
    case appleIntelligenceNotEnabled
    case modelNotReady
}

/// One model call: the instructions, the prompt, and the cap on the reply.
public struct NotesRequest: Equatable, Sendable {
    public let instructions: String
    public let prompt: String
    public let maximumResponseTokens: Int

    public init(instructions: String, prompt: String, maximumResponseTokens: Int) {
        self.instructions = instructions
        self.prompt = prompt
        self.maximumResponseTokens = maximumResponseTokens
    }
}

/// A decision or an open question, with the meeting line numbers (`[n]`) it came from.
public struct NotesItem: Equatable, Sendable {
    public var text: String
    public var people: [String]
    public var lines: [Int]

    public init(text: String, people: [String], lines: [Int]) {
        self.text = text
        self.people = people
        self.lines = lines
    }
}

public struct ActionItem: Equatable, Sendable {
    /// One of the meeting's speaker labels; nil reads "Unassigned".
    public var owner: String?
    public var task: String
    public var deadline: String?
    public var lines: [Int]

    public init(owner: String?, task: String, deadline: String?, lines: [Int]) {
        self.owner = owner
        self.task = task
        self.deadline = deadline
        self.lines = lines
    }
}

/// What one chunk's lines say.
public struct ChunkNotes: Equatable, Sendable {
    /// Up to three short points on what the chunk was about.
    public var gist: [String]
    public var decisions: [NotesItem]
    public var openQuestions: [NotesItem]
    public var actions: [ActionItem]

    public init(gist: [String], decisions: [NotesItem], openQuestions: [NotesItem], actions: [ActionItem]) {
        self.gist = gist
        self.decisions = decisions
        self.openQuestions = openQuestions
        self.actions = actions
    }
}

public struct MeetingOverview: Equatable, Sendable {
    public var title: String
    public var summary: String
    public var topics: [String]

    public init(title: String, summary: String, topics: [String]) {
        self.title = title
        self.summary = summary
        self.topics = topics
    }
}

/// An on-device model call's failure, whichever SDK threw it (zero-setup summaries §1, §4.6).
public enum OnDeviceModelFailure: Error, Equatable, Sendable, CaseIterable {
    case contextExceeded
    case guardrail
    case refusal
    /// The reply could not be decoded into the guided type (an output cut at the token limit lands here).
    case undecodable
    case rateLimited
    case assetsUnavailable
    case unsupportedLanguage
    case concurrent
    case other

    /// Worth trying again later: the model was busy or missing, not the meeting.
    public var isTransient: Bool {
        switch self {
        case .rateLimited, .concurrent, .assetsUnavailable: return true
        default: return false
        }
    }

    /// The failure an SDK error is, by its enum case name. macOS 26's `LanguageModelSession.GenerationError`
    /// and macOS 27's `LanguageModelError`, `SystemLanguageModel.Error` and `LanguageModelSession.Error`
    /// are read alike, so the 26 SDK (CI's) never has to name a 27 type.
    public static func classify(caseName: String) -> OnDeviceModelFailure {
        caseNames[caseName] ?? .other
    }

    /// `classify(caseName:)` for any error: an `OnDeviceModelFailure` is itself; otherwise its case name is
    /// read through `Mirror` (a case with a payload) or its description (a case without one).
    public static func classify(_ error: Error) -> OnDeviceModelFailure {
        if let failure = error as? OnDeviceModelFailure { return failure }
        let name = Mirror(reflecting: error).children.first?.label ?? String(describing: error)
        return classify(caseName: name)
    }

    /// Every case name of both SDKs' error families that means something here; any other is `.other`.
    static let caseNames: [String: OnDeviceModelFailure] = [
        // macOS 26: LanguageModelSession.GenerationError
        "exceededContextWindowSize": .contextExceeded,
        "assetsUnavailable": .assetsUnavailable,
        "guardrailViolation": .guardrail,
        "unsupportedGuide": .undecodable,
        "unsupportedLanguageOrLocale": .unsupportedLanguage,
        "decodingFailure": .undecodable,
        "rateLimited": .rateLimited,
        "concurrentRequests": .concurrent,
        "refusal": .refusal,
        // macOS 27: LanguageModelError (+ the names it shares above), SystemLanguageModel.Error,
        // LanguageModelSession.Error. `timeout`, `unsupportedCapability`, `unsupportedTranscriptContent`
        // and `transcriptMutationWhileResponding` are `.other`: the chunk fails, the job goes on.
        "contextSizeExceeded": .contextExceeded,
        "unsupportedGenerationGuide": .undecodable,
    ]
}
