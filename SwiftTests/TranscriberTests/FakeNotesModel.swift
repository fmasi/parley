import Foundation
@testable import TranscriberCore

/// A scripted `OnDeviceNotesModel` (zero-setup summaries, §5): no FoundationModels, no Apple
/// Intelligence. Each call kind runs its script; every call is recorded, with the most calls ever in
/// flight at once.
final class FakeNotesModel: OnDeviceNotesModel, @unchecked Sendable {
    enum CallKind: Equatable { case extract, extractPlain, overview }
    struct Call { let kind: CallKind; let request: NotesRequest }

    private let lock = NSLock()
    private var _calls: [Call] = []
    private var inFlight = 0
    private var _maxInFlight = 0

    var availability: OnDeviceModelAvailability = .available
    var contextTokens: Int = 4096
    /// Language codes the model supports; nil = every language.
    var supportedLanguages: Set<String>? = nil
    /// Characters per token for `countTokens`; nil answers nil (an OS before 26.4).
    var charsPerToken: Double? = 3.36
    /// How long each call takes, so overlapping calls would be seen.
    var callDelay: Duration = .zero

    var onExtract: (NotesRequest) throws -> ChunkNotes = { FakeNotesModel.citeEveryLine($0) }
    var onExtractPlain: (NotesRequest) throws -> String = { _ in "NONE" }
    var onOverview: (NotesRequest) throws -> MeetingOverview = { _ in
        MeetingOverview(title: "Vendor contract review", summary: "The team reviewed the vendor contract.", topics: ["Contract"])
    }

    var calls: [Call] { lock.withLock { _calls } }
    var maxInFlight: Int { lock.withLock { _maxInFlight } }
    func calls(_ kind: CallKind) -> [Call] { calls.filter { $0.kind == kind } }

    func supports(_ language: Locale.Language) -> Bool {
        guard let supportedLanguages else { return true }
        return supportedLanguages.contains(language.languageCode?.identifier ?? "")
    }

    func countTokens(_ text: String) async -> Int? {
        guard let charsPerToken else { return nil }
        return Int((Double(text.count) / charsPerToken).rounded(.up))
    }

    func extract(_ request: NotesRequest) async throws -> ChunkNotes {
        try await run(.extract, request) { try self.onExtract(request) }
    }

    func extractPlain(_ request: NotesRequest) async throws -> String {
        try await run(.extractPlain, request) { try self.onExtractPlain(request) }
    }

    func overview(_ request: NotesRequest) async throws -> MeetingOverview {
        try await run(.overview, request) { try self.onOverview(request) }
    }

    private func run<T>(_ kind: CallKind, _ request: NotesRequest, _ body: () throws -> T) async throws -> T {
        lock.withLock {
            _calls.append(Call(kind: kind, request: request))
            inFlight += 1
            _maxInFlight = max(_maxInFlight, inFlight)
        }
        defer { lock.withLock { inFlight -= 1 } }
        if callDelay > .zero { try await Task.sleep(for: callDelay) }
        return try body()
    }

    // MARK: - Script helpers

    /// The `[n]` line numbers a map prompt holds, in order.
    static func lineNumbers(in prompt: String) -> [Int] {
        prompt.split(separator: "\n").compactMap { line -> Int? in
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return nil }
            return Int(line[line.index(after: line.startIndex)..<close])
        }
    }

    /// One gist and one decision citing the chunk's first line.
    static func citeEveryLine(_ request: NotesRequest) -> ChunkNotes {
        let lines = lineNumbers(in: request.prompt)
        guard let first = lines.first else { return ChunkNotes(gist: [], decisions: [], openQuestions: [], actions: []) }
        return ChunkNotes(gist: ["Lines \(first)–\(lines.last!) discussed"],
                          decisions: [NotesItem(text: "Decision at line \(first)", people: [], lines: [first])],
                          openQuestions: [], actions: [])
    }
}
