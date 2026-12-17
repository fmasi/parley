import Foundation
import NaturalLanguage

/// A stretch of the meeting, in seconds from its start.
public struct SummaryTimeRange: Equatable, Sendable {
    public let start: Double
    public let end: Double

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }
}

/// What the on-device route found in a meeting: cited items in meeting order, the chunks' gists, the
/// overview, and what could not be summarised (zero-setup summaries §4.4, §4.6).
public struct MeetingNotes: Equatable, Sendable {
    /// Each chunk's gist points, in meeting order.
    public var gists: [String]
    public var decisions: [NotesItem]
    public var actions: [ActionItem]
    public var openQuestions: [NotesItem]
    /// nil when the reduce failed, or there was nothing to summarise.
    public var overview: MeetingOverview?
    /// The time ranges of the chunks the model could not summarise.
    public var failedRanges: [SummaryTimeRange]
    public var chunksTotal: Int
    public var chunksFailed: Int
    /// Items left out because none of their citations lay in their chunk.
    public var uncitedItems: Int
    /// Each line number's start time, for the renderer.
    public var lineStarts: [Int: Double]
    public var contextTokens: Int

    public init(gists: [String], decisions: [NotesItem], actions: [ActionItem], openQuestions: [NotesItem],
                overview: MeetingOverview?, failedRanges: [SummaryTimeRange], chunksTotal: Int, chunksFailed: Int,
                uncitedItems: Int, lineStarts: [Int: Double], contextTokens: Int) {
        self.gists = gists
        self.decisions = decisions
        self.actions = actions
        self.openQuestions = openQuestions
        self.overview = overview
        self.failedRanges = failedRanges
        self.chunksTotal = chunksTotal
        self.chunksFailed = chunksFailed
        self.uncitedItems = uncitedItems
        self.lineStarts = lineStarts
        self.contextTokens = contextTokens
    }

    /// Part of the meeting could not be summarised: the file says which part.
    public var partial: Bool { !failedRanges.isEmpty }
    /// The model read the meeting and found nothing to note: no point, decision, action item or question.
    /// No overview is asked for then: a title or a summary written from an empty prompt would be invented.
    public var nothingToNote: Bool {
        gists.isEmpty && decisions.isEmpty && actions.isEmpty && openQuestions.isEmpty
    }
    /// There was something to summarise, but no overview could be written.
    public var overviewFailed: Bool { overview == nil && chunksTotal > 0 && !nothingToNote }
}

/// Why an on-device summary was not written.
public enum OnDeviceSummaryError: Error, Equatable, Sendable {
    /// The model cannot run on this Mac now (Apple Intelligence off, not ready, not eligible, old macOS).
    case unavailable(OnDeviceModelAvailability)
    /// The meeting's language (code, when known) is one the model does not summarise. Final.
    case unsupportedLanguage(String?)
    /// The model was busy or missing; worth trying later.
    case transient(OnDeviceModelFailure)
    /// Chunks holding half the meeting's speech or more could not be summarised: no file.
    case mostlyFailed

    public var isTransient: Bool {
        if case .transient = self { return true }
        return false
    }
}

/// Map-reduce over a small on-device model (zero-setup summaries §4.4, §4.6).
///
/// **Map**: one guided call per chunk, strictly one at a time, each prompt carrying the previous chunk's
/// gist. **Validate and merge**, in code: citations must lie in the chunk (an item left with none is not
/// listed, and counted), an owner must be a speaker of the meeting (else Unassigned), text is one line
/// that cannot open a section, and items whose words overlap by `duplicateOverlap` merge with both
/// citations. The model never rewrites a cited item. **Reduce**: one guided call over the gists and item
/// texts, never the transcript, for the title, summary and topics; gists too long for it are reduced in
/// groups first.
///
/// Healing in the run: a context overflow splits the chunk (`maxSplitDepth` levels); a guardrail, refusal
/// or undecodable reply goes once more through the plain-text format; rate limits wait `retryDelays`, then
/// the job fails as transient, as it does at once when the model's assets are missing; an unsupported
/// language is final, checked before the first call too. Chunks holding half the speech or more failed:
/// no summary. Cancellation ends the run with `CancellationError` and no result.
public struct MapReduceSummarizer: Sendable {
    public typealias Sleep = @Sendable (Duration) async throws -> Void

    public static let retryDelays: [Duration] = [.seconds(5), .seconds(15), .seconds(45)]
    public static let maxSplitDepth = 2
    public static let maxReduceDepth = 2
    /// Word overlap (Jaccard over `EchoTextNormalizer.words`) at which two items are one.
    public static let duplicateOverlap = 0.8
    /// Tokens the guided-generation schema takes in the prompt.
    public static let schemaTokenAllowance = 320
    /// The previous chunk's gist, as carried into the next map prompt, is cut to this many characters.
    public static let carriedGistCharacters = 200
    public static let maxTopics = 5
    /// Characters of the transcript the language recogniser reads when the transcript names no language.
    static let languageSampleCharacters = 2000
    /// Half the meeting's speech failed or more: no summary.
    static let failedShareLimit = 0.5

    let model: any OnDeviceNotesModel
    let sleep: Sleep

    public init(model: any OnDeviceNotesModel, sleep: @escaping Sleep = { try await Task.sleep(for: $0) }) {
        self.model = model
        self.sleep = sleep
    }

    /// The notes of a meeting's visible segments. `language` is the transcript's, when it records one;
    /// otherwise it is recognised from the text.
    public func summarize(segments: [SummarySegment], language: Locale.Language?) async throws -> MeetingNotes {
        let availability = model.availability
        guard availability == .available else { throw OnDeviceSummaryError.unavailable(availability) }
        let spoken = language ?? Self.recognisedLanguage(segments)
        if let spoken, !model.supports(spoken) {
            throw OnDeviceSummaryError.unsupportedLanguage(spoken.languageCode?.identifier)
        }
        let run = Run(model: model, sleep: sleep, languageCode: spoken?.languageCode?.identifier,
                      speakers: Self.speakers(segments))

        let lines = TranscriptChunker.numberedLines(segments)
        var lineStarts: [Int: Double] = [:]
        for line in lines { lineStarts[line.number] = line.start }
        let contextTokens = model.contextTokens
        guard !lines.isEmpty else {
            return MeetingNotes(gists: [], decisions: [], actions: [], openQuestions: [], overview: nil, failedRanges: [],
                                chunksTotal: 0, chunksFailed: 0, uncitedItems: 0, lineStarts: [:], contextTokens: contextTokens)
        }

        let instructionTokens = await model.countTokens(Self.mapInstructions)
            ?? Self.estimate(Self.mapInstructions)
        let budget = TranscriptChunker.budget(contextTokens: contextTokens,
                                              fixedTokens: instructionTokens + Self.schemaTokenAllowance)
        let model = self.model
        let chunks = await TranscriptChunker.chunk(lines, budget: budget, countTokens: { await model.countTokens($0) })

        // Map, one chunk at a time.
        var found = Validated()
        var failedPieces: [[NumberedLine]] = []
        var chunksFailed = 0
        var previousGist: String?
        for chunk in chunks {
            let result = try await run.map(chunk.lines, previousGist: previousGist, depth: 0)
            found.append(result.notes)
            if !result.failed.isEmpty {
                chunksFailed += 1
                failedPieces.append(contentsOf: result.failed)
            }
            if !result.notes.gist.isEmpty {
                previousGist = String(result.notes.gist.joined(separator: "; ").prefix(Self.carriedGistCharacters))
            }
        }

        let totalSeconds = lines.reduce(0) { $0 + $1.seconds }
        let failedSeconds = failedPieces.joined().reduce(0) { $0 + $1.seconds }
        let failedShare = totalSeconds > 0 ? failedSeconds / totalSeconds : Double(chunksFailed) / Double(chunks.count)
        if failedShare >= Self.failedShareLimit { throw OnDeviceSummaryError.mostlyFailed }

        let decisions = Self.merged(found.decisions)
        let questions = Self.merged(found.questions)
        let actions = Self.mergedActions(found.actions)
        let nothingToNote = found.gist.isEmpty && decisions.isEmpty && actions.isEmpty && questions.isEmpty
        let overview = nothingToNote ? nil
            : try await run.reduce(gists: found.gist, decisions: decisions, actions: actions,
                                   questions: questions, contextTokens: contextTokens)

        return MeetingNotes(gists: found.gist, decisions: decisions, actions: actions, openQuestions: questions,
                            overview: overview, failedRanges: Self.ranges(failedPieces), chunksTotal: chunks.count,
                            chunksFailed: chunksFailed, uncitedItems: found.uncited, lineStarts: lineStarts,
                            contextTokens: contextTokens)
    }

    // MARK: - Prompts

    static let mapInstructions = """
    You take notes on part of a meeting from its numbered transcript lines. Use only what these lines say. \
    A decision is something the speakers agreed on, not a proposal or an intention. An action item is a task \
    someone took on; phrase it as what they will do. An open question is something left unresolved. Cite the \
    numbers of the lines each item comes from. Write names exactly as the transcript writes them. Leave a \
    list empty when there is nothing for it. Write in the language of the transcript.
    """

    /// The plain-text fallback's format: one record per line, parsed by `parsePlain`.
    static let plainFormat = """
    Answer with one record per line and nothing else:
    GIST | what this part was about
    DECISION | what was agreed | people | line numbers
    ACTION | owner | task | deadline | line numbers
    QUESTION | what is unresolved | people | line numbers
    Separate several people or line numbers with commas, and leave a field empty when it is not known. \
    Answer NONE when there is nothing to note.
    """

    static let reduceInstructions = """
    You write the overview of a meeting from the notes taken on it. Give a title of 3 to 8 words naming what \
    the meeting was about, a summary of 2 to 3 sentences, and up to 5 topics. Use only what the notes say. \
    Write in the language of the notes.
    """

    static func mapPrompt(_ lines: [NumberedLine], previousGist: String?) -> String {
        let earlier = previousGist.map { "Earlier in the meeting: \($0)\n\n" } ?? ""
        return earlier + "Transcript lines:\n" + TranscriptChunker.text(of: lines)
    }

    static func reducePrompt(points: [String], decisions: [NotesItem], actions: [ActionItem], questions: [NotesItem]) -> String {
        var parts = ["Points discussed, in order:\n" + points.map { "- \($0)" }.joined(separator: "\n")]
        if !decisions.isEmpty { parts.append("Decisions:\n" + decisions.map { "- \($0.text)" }.joined(separator: "\n")) }
        if !actions.isEmpty {
            parts.append("Action items:\n" + actions.map { "- \($0.owner ?? "Unassigned"): \($0.task)" }.joined(separator: "\n"))
        }
        if !questions.isEmpty { parts.append("Open questions:\n" + questions.map { "- \($0.text)" }.joined(separator: "\n")) }
        return parts.joined(separator: "\n\n")
    }

    /// Tokens a reduce prompt may take: the context, less the instructions, the schema and the reply.
    static func reduceBudget(contextTokens: Int) -> Int {
        TranscriptChunker.budget(contextTokens: contextTokens,
                                 fixedTokens: estimate(reduceInstructions) + schemaTokenAllowance)
    }

    /// The share of the reduce budget the decisions, action items and questions may take in the final
    /// prompt; the rest is the points'. The items reach the file from the notes, not from the overview,
    /// so the ones left out of the prompt are lost to the title and summary only.
    static let reduceItemShare = 0.5

    /// The longest prefix of each list, decisions first, then action items, then questions, whose reduce
    /// prompt (with no points) fits `budget`.
    static func itemsFitting(decisions: [NotesItem], actions: [ActionItem], questions: [NotesItem],
                             budget: Int) -> (decisions: [NotesItem], actions: [ActionItem], questions: [NotesItem]) {
        var d: [NotesItem] = [], a: [ActionItem] = [], q: [NotesItem] = []
        func fits() -> Bool { estimate(reducePrompt(points: [], decisions: d, actions: a, questions: q)) <= budget }
        for item in decisions { d.append(item); if !fits() { d.removeLast(); break } }
        for item in actions { a.append(item); if !fits() { a.removeLast(); break } }
        for item in questions { q.append(item); if !fits() { q.removeLast(); break } }
        return (d, a, q)
    }

    /// Tokens `text` may take, estimated conservatively (where the OS cannot count).
    static func estimate(_ text: String) -> Int {
        Int((Double(text.count) / TranscriptChunker.uncountedCharsPerToken).rounded(.up))
    }

    // MARK: - Plain-text fallback

    /// The notes in a plain-text reply, or nil when it holds no record (a refusal sentence, say).
    /// Lines that are not records are ignored; `NONE` is a record of nothing.
    static func parsePlain(_ reply: String) -> ChunkNotes? {
        var notes = ChunkNotes(gist: [], decisions: [], openQuestions: [], actions: [])
        var records = 0
        for raw in reply.split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("- ") || line.hasPrefix("* ") { line.removeFirst(2) }
            let fields = line.split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            switch (fields.first?.uppercased(), fields.count) {
            case ("NONE"?, 1):
                records += 1
            case ("GIST"?, 2):
                notes.gist.append(fields[1]); records += 1
            case ("DECISION"?, 4):
                notes.decisions.append(NotesItem(text: fields[1], people: list(fields[2]), lines: numbers(fields[3])))
                records += 1
            case ("QUESTION"?, 4):
                notes.openQuestions.append(NotesItem(text: fields[1], people: list(fields[2]), lines: numbers(fields[3])))
                records += 1
            case ("ACTION"?, 5):
                notes.actions.append(ActionItem(owner: fields[1].isEmpty ? nil : fields[1], task: fields[2],
                                                deadline: fields[3].isEmpty ? nil : fields[3], lines: numbers(fields[4])))
                records += 1
            default:
                continue
            }
        }
        return records > 0 ? notes : nil
    }

    private static func list(_ field: String) -> [String] {
        field.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static func numbers(_ field: String) -> [Int] {
        field.split(whereSeparator: { $0 == "," || $0.isWhitespace })
            .compactMap { Int($0.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))) }
    }

    // MARK: - Validate and merge

    /// One chunk's notes, validated.
    struct Validated {
        var gist: [String] = []
        var decisions: [NotesItem] = []
        var questions: [NotesItem] = []
        var actions: [ActionItem] = []
        var uncited = 0

        mutating func append(_ other: Validated) {
            gist += other.gist
            decisions += other.decisions
            questions += other.questions
            actions += other.actions
            uncited += other.uncited
        }
    }

    static func validate(_ notes: ChunkNotes, lines: [NumberedLine], speakers: [String]) -> Validated {
        let allowed = Set(lines.map(\.number))
        var out = Validated()
        var uncited = 0
        func cited(_ numbers: [Int]) -> [Int] { Array(Set(numbers.filter(allowed.contains))).sorted() }
        func item(_ raw: NotesItem) -> NotesItem? {
            let text = NotesText.oneLine(raw.text)
            guard !text.isEmpty else { return nil }
            let lines = cited(raw.lines)
            guard !lines.isEmpty else { uncited += 1; return nil }
            // Only the meeting's own speakers, named as the transcript names them: never a name invented.
            var people: [String] = []
            for name in raw.people.compactMap({ speaker($0, in: speakers) }) where !people.contains(name) { people.append(name) }
            return NotesItem(text: text, people: people, lines: lines)
        }
        out.gist = notes.gist.map(NotesText.oneLine).filter { !$0.isEmpty }
        out.decisions = notes.decisions.compactMap(item)
        out.questions = notes.openQuestions.compactMap(item)
        out.actions = notes.actions.compactMap { raw in
            let task = NotesText.oneLine(raw.task)
            guard !task.isEmpty else { return nil }
            let lines = cited(raw.lines)
            guard !lines.isEmpty else { uncited += 1; return nil }
            let deadline = raw.deadline.map(NotesText.oneLine).flatMap { $0.isEmpty ? nil : $0 }
            return ActionItem(owner: speaker(raw.owner, in: speakers), task: task, deadline: deadline, lines: lines)
        }
        out.uncited = uncited
        return out
    }

    /// The meeting's speaker label `owner` names (case aside), or nil: an owner the meeting does not have
    /// is Unassigned, never invented.
    static func speaker(_ owner: String?, in speakers: [String]) -> String? {
        guard let owner else { return nil }
        let name = NotesText.oneLine(owner)
        return speakers.first { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// The people of the meeting: speakers of the visible lines, the unattributed labels left out.
    static func speakers(_ segments: [SummarySegment]) -> [String] {
        var seen = Set<String>()
        return segments.map(\.speaker).filter { !$0.isEmpty && !TranscriptMerger.isUnknown($0) && seen.insert($0).inserted }
    }

    static func overlap(_ a: Set<String>, _ b: Set<String>) -> Double {
        let union = a.union(b)
        guard !union.isEmpty else { return 0 }
        return Double(a.intersection(b).count) / Double(union.count)
    }

    /// Items in meeting order (by first citation), near-duplicates made one with both citations.
    static func merged(_ items: [NotesItem]) -> [NotesItem] {
        var out: [NotesItem] = []
        var words: [Set<String>] = []
        for item in inMeetingOrder(items, lines: \.lines) {
            let w = Set(EchoTextNormalizer.words(item.text))
            if let i = words.indices.first(where: { overlap(words[$0], w) >= duplicateOverlap }) {
                out[i].lines = Array(Set(out[i].lines + item.lines)).sorted()
                for person in item.people where !out[i].people.contains(person) { out[i].people.append(person) }
            } else {
                out.append(item)
                words.append(w)
            }
        }
        return out
    }

    /// `merged` for action items: two tasks are one only when their owners do not differ, so one
    /// person's task never swallows another's.
    static func mergedActions(_ items: [ActionItem]) -> [ActionItem] {
        var out: [ActionItem] = []
        var words: [Set<String>] = []
        for item in inMeetingOrder(items, lines: \.lines) {
            let w = Set(EchoTextNormalizer.words(item.task))
            let match = words.indices.first { i in
                overlap(words[i], w) >= duplicateOverlap
                    && (out[i].owner == nil || item.owner == nil || out[i].owner == item.owner)
            }
            if let i = match {
                out[i].lines = Array(Set(out[i].lines + item.lines)).sorted()
                out[i].owner = out[i].owner ?? item.owner
                out[i].deadline = out[i].deadline ?? item.deadline
            } else {
                out.append(item)
                words.append(w)
            }
        }
        return out
    }

    private static func inMeetingOrder<T>(_ items: [T], lines: KeyPath<T, [Int]>) -> [T] {
        items.enumerated().sorted { a, b in
            let la = a.element[keyPath: lines].first ?? .max, lb = b.element[keyPath: lines].first ?? .max
            return la != lb ? la < lb : a.offset < b.offset
        }.map(\.element)
    }

    /// The failed pieces' time ranges, consecutive pieces joined.
    static func ranges(_ pieces: [[NumberedLine]]) -> [SummaryTimeRange] {
        var out: [SummaryTimeRange] = []
        var lastNumber: Int?
        for piece in pieces {
            let chunk = TranscriptChunk(lines: piece)
            let range = SummaryTimeRange(start: chunk.startSeconds, end: chunk.endSeconds)
            if let lastNumber, let first = piece.first?.number, first <= lastNumber + 1, let previous = out.last {
                out[out.count - 1] = SummaryTimeRange(start: previous.start, end: max(previous.end, range.end))
            } else {
                out.append(range)
            }
            lastNumber = piece.last?.number
        }
        return out
    }

    // MARK: - Language

    /// The dominant language of the transcript's first `languageSampleCharacters`, or nil when unclear.
    static func recognisedLanguage(_ segments: [SummarySegment]) -> Locale.Language? {
        var sample = ""
        for seg in segments where sample.count < languageSampleCharacters { sample += seg.text + "\n" }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(String(sample.prefix(languageSampleCharacters)))
        guard let language = recognizer.dominantLanguage, language != .undetermined else { return nil }
        return Locale.Language(identifier: language.rawValue)
    }
}

// MARK: - One run

/// The calls of one summary, with the failure ladder (§4.6).
private struct Run {
    let model: any OnDeviceNotesModel
    let sleep: MapReduceSummarizer.Sleep
    let languageCode: String?
    let speakers: [String]

    struct Mapped {
        var notes = MapReduceSummarizer.Validated()
        var failed: [[NumberedLine]] = []
    }

    /// One chunk, or part of one after an overflow.
    func map(_ lines: [NumberedLine], previousGist: String?, depth: Int) async throws -> Mapped {
        let prompt = MapReduceSummarizer.mapPrompt(lines, previousGist: previousGist)
        let reply = TranscriptChunker.outputReserveTokens
        do {
            let notes = try await call {
                try await model.extract(NotesRequest(instructions: MapReduceSummarizer.mapInstructions, prompt: prompt,
                                                     maximumResponseTokens: reply))
            }
            return Mapped(notes: MapReduceSummarizer.validate(notes, lines: lines, speakers: speakers))
        } catch let failure as OnDeviceModelFailure {
            switch failure {
            case .contextExceeded:
                guard depth < MapReduceSummarizer.maxSplitDepth, let (first, second) = Self.halves(lines) else {
                    return Mapped(failed: [lines])
                }
                var result = try await map(first, previousGist: previousGist, depth: depth + 1)
                let rest = try await map(second, previousGist: previousGist, depth: depth + 1)
                result.notes.append(rest.notes)
                result.failed += rest.failed
                return result
            case .guardrail, .refusal, .undecodable:
                do {
                    let text = try await call {
                        try await model.extractPlain(NotesRequest(
                            instructions: MapReduceSummarizer.mapInstructions + "\n\n" + MapReduceSummarizer.plainFormat,
                            prompt: prompt, maximumResponseTokens: reply))
                    }
                    guard let notes = MapReduceSummarizer.parsePlain(text) else { return Mapped(failed: [lines]) }
                    return Mapped(notes: MapReduceSummarizer.validate(notes, lines: lines, speakers: speakers))
                } catch is OnDeviceModelFailure {
                    return Mapped(failed: [lines])
                }
            default:
                return Mapped(failed: [lines])
            }
        }
    }

    /// The overview. nil when the model could not write it; a job-level failure still throws.
    func reduce(gists: [String], decisions: [NotesItem], actions: [ActionItem], questions: [NotesItem],
                contextTokens: Int) async throws -> MeetingOverview? {
        let budget = MapReduceSummarizer.reduceBudget(contextTokens: contextTokens)
        // The items take at most their share of the final prompt; the points are reduced into the rest.
        let items = MapReduceSummarizer.itemsFitting(
            decisions: decisions, actions: actions, questions: questions,
            budget: Int(Double(budget) * MapReduceSummarizer.reduceItemShare))
        func prompt(_ points: [String]) -> String {
            MapReduceSummarizer.reducePrompt(points: points, decisions: items.decisions, actions: items.actions,
                                             questions: items.questions)
        }
        var points = gists
        var depth = 0
        while MapReduceSummarizer.estimate(prompt(points)) > budget, depth < MapReduceSummarizer.maxReduceDepth, points.count > 1 {
            depth += 1
            var next: [String] = []
            for group in Self.groups(points, budget: budget) {
                let groupPrompt = MapReduceSummarizer.reducePrompt(points: group, decisions: [], actions: [], questions: [])
                guard let partial = try await overview(groupPrompt) else { return nil }
                if !partial.summary.isEmpty { next.append(partial.summary) }
            }
            points = next
        }
        // Still over after the deepest reduce: the points that fit, in order; one point too long, cut.
        while MapReduceSummarizer.estimate(prompt(points)) > budget, points.count > 1 { points.removeLast() }
        if let only = points.first, points.count == 1 {
            let over = MapReduceSummarizer.estimate(prompt(points)) - budget
            if over > 0 {
                let cut = Int((Double(over) * TranscriptChunker.uncountedCharsPerToken).rounded(.up)) + 1
                points = [String(only.prefix(max(0, only.count - cut)))]
            }
        }
        return try await overview(prompt(points))
    }

    private func overview(_ prompt: String) async throws -> MeetingOverview? {
        do {
            let raw = try await call {
                try await model.overview(NotesRequest(instructions: MapReduceSummarizer.reduceInstructions, prompt: prompt,
                                                      maximumResponseTokens: TranscriptChunker.outputReserveTokens))
            }
            return MeetingOverview(
                title: NotesText.oneLine(raw.title), summary: NotesText.oneLine(raw.summary),
                topics: Array(raw.topics.map(NotesText.oneLine).filter { !$0.isEmpty }.prefix(MapReduceSummarizer.maxTopics))
            )
        } catch is OnDeviceModelFailure {
            return nil
        }
    }

    /// One model call. Rate limits wait and retry; then, and for missing assets at once, the job fails as
    /// transient. An unsupported language ends the job. Any other failure is thrown as an
    /// `OnDeviceModelFailure` for the caller's ladder. Cancellation is never mistaken for a failure.
    private func call<T>(_ operation: () async throws -> T) async throws -> T {
        var delays = MapReduceSummarizer.retryDelays[...]
        while true {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                let failure = OnDeviceModelFailure.classify(error)
                switch failure {
                case .rateLimited, .concurrent:
                    guard let delay = delays.popFirst() else { throw OnDeviceSummaryError.transient(failure) }
                    try await sleep(delay)
                case .assetsUnavailable:
                    throw OnDeviceSummaryError.transient(failure)
                case .unsupportedLanguage:
                    throw OnDeviceSummaryError.unsupportedLanguage(languageCode)
                default:
                    throw failure
                }
            }
        }
    }

    /// `lines` in two halves of about equal length: between turns, else between lines; nil for one line.
    static func halves(_ lines: [NumberedLine]) -> ([NumberedLine], [NumberedLine])? {
        let turns = TranscriptChunker.turns(lines)
        let units = turns.count > 1 ? turns : lines.map { [$0] }
        guard units.count > 1 else { return nil }
        let sizes = units.map { TranscriptChunker.text(of: $0).count }
        let half = Double(sizes.reduce(0, +)) / 2
        var best = 1, bestDistance = Double.infinity, running = 0
        for cut in 1..<units.count {
            running += sizes[cut - 1]
            let distance = abs(Double(running) - half)
            if distance < bestDistance { best = cut; bestDistance = distance }
        }
        return (units[..<best].flatMap { $0 }, units[best...].flatMap { $0 })
    }

    /// Gist points in consecutive groups whose reduce prompt fits `budget`.
    static func groups(_ points: [String], budget: Int) -> [[String]] {
        var out: [[String]] = []
        for point in points {
            if let last = out.last,
               MapReduceSummarizer.estimate(MapReduceSummarizer.reducePrompt(points: last + [point], decisions: [], actions: [], questions: [])) <= budget {
                out[out.count - 1].append(point)
            } else {
                out.append([point])
            }
        }
        return out
    }
}
