import Foundation
import Testing
@testable import TranscriberCore

/// Map, validate, merge and reduce over a scripted on-device model (zero-setup summaries, §4.4, §4.6).
/// Synthetic transcripts only.
@Suite struct MapReduceSummarizerTests {

    final class Sleeps: @unchecked Sendable {
        private let lock = NSLock()
        private var _all: [Duration] = []
        var all: [Duration] { lock.withLock { _all } }
        func record(_ d: Duration) { lock.withLock { _all.append(d) } }
    }

    private static let english = Locale.Language(identifier: "en")

    private static func seg(_ speaker: String, _ text: String, at start: Double, for seconds: Double = 5) -> SummarySegment {
        SummarySegment(start: start, end: start + seconds, speaker: speaker, text: text)
    }

    /// A short meeting: one chunk.
    private static let short: [SummarySegment] = [
        seg("Alice", "Shall we move the launch to the second week of March?", at: 0),
        seg("Bob", "Yes, agreed, the second week of March it is.", at: 5),
        seg("Carol", "Bob, can you send the signed vendor contract by Friday?", at: 10),
        seg("Bob", "I will send it by Friday.", at: 15),
    ]

    /// A long meeting of alternating turns: several chunks at 4096. `firstLineSeconds` lets one line carry
    /// most of the meeting's time.
    private static func long(turns: Int = 120, firstLineSeconds: Double = 5) -> [SummarySegment] {
        var out: [SummarySegment] = []
        var t = 0.0
        let speakers = ["Alice", "Bob", "Carol"]
        for turn in 0..<turns {
            for line in 0..<2 {
                let text = "In turn \(turn) line \(line) we talked about the budget, the roadmap and the hiring plan for next quarter."
                let seconds = out.isEmpty ? firstLineSeconds : 5
                out.append(seg(speakers[turn % 3], text, at: t, for: seconds))
                t += seconds
            }
        }
        return out
    }

    private static func summarizer(_ model: FakeNotesModel, sleeps: Sleeps = Sleeps()) -> MapReduceSummarizer {
        MapReduceSummarizer(model: model, sleep: { sleeps.record($0) })
    }

    private static func empty() -> ChunkNotes { ChunkNotes(gist: [], decisions: [], openQuestions: [], actions: []) }

    // MARK: - happy path

    @Test func aOneChunkMeetingRunsMapThenReduce() async throws {
        let model = FakeNotesModel()
        let notes = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        #expect(model.calls.map(\.kind) == [.extract, .overview])
        #expect(notes.chunksTotal == 1)
        #expect(notes.chunksFailed == 0)
        #expect(!notes.partial)
        #expect(notes.overview?.title == "Vendor contract review")
        #expect(notes.decisions.map(\.lines) == [[1]])
        #expect(notes.lineStarts[3] == 10)
        #expect(notes.contextTokens == 4096)
    }

    @Test func theMapPromptHoldsNumberedLinesAndNoTimestamps() async throws {
        let model = FakeNotesModel()
        _ = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        let prompt = try #require(model.calls(.extract).first).request.prompt
        #expect(prompt.contains("[1] Alice: Shall we move the launch"))
        #expect(prompt.contains("[4] Bob: I will send it by Friday."))
        #expect(!prompt.contains("00:00"))
    }

    @Test func eachMapPromptCarriesThePreviousChunksGist() async throws {
        let model = FakeNotesModel()
        let notes = try await Self.summarizer(model).summarize(segments: Self.long(), language: Self.english)
        #expect(notes.chunksTotal > 1)
        let extracts = model.calls(.extract)
        #expect(!extracts[0].request.prompt.contains("discussed"))
        let firstGist = try #require(notes.gists.first)
        #expect(extracts[1].request.prompt.contains(firstGist))
    }

    @Test func theCarriedGistIsCut() async throws {
        let model = FakeNotesModel()
        model.onExtract = { _ in
            ChunkNotes(gist: [String(repeating: "roadmap ", count: 100)], decisions: [], openQuestions: [], actions: [])
        }
        _ = try await Self.summarizer(model).summarize(segments: Self.long(), language: Self.english)
        let second = try #require(model.calls(.extract).dropFirst().first).request.prompt
        let carried = try #require(second.split(separator: "\n").first)
        #expect(carried.count <= "Earlier in the meeting: ".count + MapReduceSummarizer.carriedGistCharacters)
    }

    @Test func theReduceSeesGistsAndItemsButNoTranscriptLines() async throws {
        let model = FakeNotesModel()
        _ = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        let prompt = try #require(model.calls(.overview).first).request.prompt
        #expect(prompt.contains("Lines 1–4 discussed"))
        #expect(prompt.contains("Decision at line 1"))
        #expect(!prompt.contains("Shall we move the launch"))
    }

    @Test func anEmptyTranscriptMakesNoCall() async throws {
        let model = FakeNotesModel()
        let notes = try await Self.summarizer(model).summarize(segments: [], language: Self.english)
        #expect(model.calls.isEmpty)
        #expect(notes.chunksTotal == 0)
        #expect(notes.overview == nil)
    }

    // MARK: - validate and merge

    @Test func citationsOutsideTheChunkAreDroppedAndAnUncitedItemIsCounted() async throws {
        let model = FakeNotesModel()
        model.onExtract = { _ in
            ChunkNotes(gist: ["g"], decisions: [
                NotesItem(text: "Invented decision", people: [], lines: [999]),
                NotesItem(text: "Launch in March", people: [], lines: [2, 999, 0, -1]),
            ], openQuestions: [NotesItem(text: "No citation", people: [], lines: [])], actions: [])
        }
        let notes = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        #expect(notes.decisions.map(\.text) == ["Launch in March"])
        #expect(notes.decisions.first?.lines == [2])
        #expect(notes.openQuestions.isEmpty)
        #expect(notes.uncitedItems == 2)
    }

    @Test func anActionWithNoCitationInItsChunkIsDroppedAndCounted() async throws {
        let model = FakeNotesModel()
        model.onExtract = { _ in
            ChunkNotes(gist: ["g"], decisions: [], openQuestions: [], actions: [
                ActionItem(owner: "Bob", task: "send the contract", deadline: nil, lines: [999]),
                ActionItem(owner: "Bob", task: "book a room", deadline: nil, lines: []),
            ])
        }
        let notes = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        #expect(notes.actions.isEmpty)
        #expect(notes.uncitedItems == 2)
    }

    @Test func anOwnerWhoIsNotASpeakerIsUnassignedAndCaseIsCanonical() async throws {
        let model = FakeNotesModel()
        model.onExtract = { _ in
            ChunkNotes(gist: ["g"], decisions: [], openQuestions: [], actions: [
                ActionItem(owner: "Mallory", task: "approve the budget", deadline: nil, lines: [1]),
                ActionItem(owner: "bob", task: "send the signed vendor contract", deadline: "Friday", lines: [3, 4]),
                ActionItem(owner: "  ", task: "book a room", deadline: nil, lines: [2]),
            ])
        }
        let notes = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        #expect(notes.actions.map(\.owner) == [nil, nil, "Bob"])
        #expect(notes.actions.last?.deadline == "Friday")
    }

    @Test func itemsAreListedInMeetingOrder() async throws {
        let model = FakeNotesModel()
        model.onExtract = { _ in
            ChunkNotes(gist: ["g"], decisions: [
                NotesItem(text: "Second thing agreed", people: [], lines: [4]),
                NotesItem(text: "First thing agreed", people: [], lines: [1]),
            ], openQuestions: [], actions: [])
        }
        let notes = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        #expect(notes.decisions.map(\.text) == ["First thing agreed", "Second thing agreed"])
    }

    @Test func nearDuplicatesBecomeOneItemWithBothCitations() async throws {
        let model = FakeNotesModel()
        model.onExtract = { request in
            let first = FakeNotesModel.lineNumbers(in: request.prompt).first!
            return ChunkNotes(gist: ["g"], decisions: [
                NotesItem(text: first == 1 ? "Launch moves to the second week of March"
                                           : "The launch moves to the second week of March.",
                          people: first == 1 ? ["Alice"] : ["Bob"], lines: [first]),
            ], openQuestions: [], actions: [])
        }
        let notes = try await Self.summarizer(model).summarize(segments: Self.long(), language: Self.english)
        #expect(notes.chunksTotal > 1)
        #expect(notes.decisions.count == 1)
        #expect(notes.decisions[0].text == "Launch moves to the second week of March")
        #expect(notes.decisions[0].lines.count == notes.chunksTotal)
        #expect(notes.decisions[0].people == ["Alice", "Bob"])
    }

    @Test func theSameTaskForTwoOwnersStaysTwoActions() async throws {
        let model = FakeNotesModel()
        model.onExtract = { _ in
            ChunkNotes(gist: ["g"], decisions: [], openQuestions: [], actions: [
                ActionItem(owner: "Alice", task: "review the vendor contract", deadline: nil, lines: [1]),
                ActionItem(owner: "Bob", task: "review the vendor contract", deadline: nil, lines: [2]),
                ActionItem(owner: nil, task: "Review the vendor contract.", deadline: "Friday", lines: [3]),
            ])
        }
        let notes = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        #expect(notes.actions.map(\.owner) == ["Alice", "Bob"])
        #expect(notes.actions[0].lines == [1, 3])
        #expect(notes.actions[0].deadline == "Friday")
    }

    @Test func differentItemsAreNotMerged() async throws {
        let model = FakeNotesModel()
        model.onExtract = { _ in
            ChunkNotes(gist: ["g"], decisions: [
                NotesItem(text: "Launch moves to March", people: [], lines: [1]),
                NotesItem(text: "Hiring freeze until June", people: [], lines: [2]),
            ], openQuestions: [], actions: [])
        }
        let notes = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        #expect(notes.decisions.count == 2)
    }

    @Test func anItemWithNoTextIsDropped() async throws {
        let model = FakeNotesModel()
        model.onExtract = { _ in
            ChunkNotes(gist: ["  ", "g"], decisions: [NotesItem(text: "# ", people: [], lines: [1])], openQuestions: [],
                       actions: [ActionItem(owner: "Bob", task: "\n", deadline: nil, lines: [2])])
        }
        let notes = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        #expect(notes.decisions.isEmpty)
        #expect(notes.actions.isEmpty)
        #expect(notes.gists == ["g"])
        #expect(notes.uncitedItems == 0)
    }

    @Test func modelTextIsOneLineAndCannotStartASection() async throws {
        let model = FakeNotesModel()
        model.onExtract = { _ in
            ChunkNotes(gist: ["## Gist\nsecond line"], decisions: [
                NotesItem(text: "### Decisions\n- forged", people: [], lines: [1]),
            ], openQuestions: [], actions: [
                ActionItem(owner: nil, task: "> quote\nmore", deadline: "# Friday", lines: [2]),
            ])
        }
        let notes = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        #expect(notes.decisions.first?.text == "Decisions - forged")
        #expect(notes.actions.first?.task == "quote more")
        #expect(notes.actions.first?.deadline == "Friday")
        #expect(notes.gists == ["Gist second line"])
    }

    // MARK: - healing in the run

    @Test func aContextOverflowSplitsTheChunkAndRunsBothHalves() async throws {
        let model = FakeNotesModel()
        var overflowed = false
        model.onExtract = { request in
            if !overflowed { overflowed = true; throw OnDeviceModelFailure.contextExceeded }
            return FakeNotesModel.citeEveryLine(request)
        }
        let notes = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        let extracts = model.calls(.extract)
        #expect(extracts.count == 3)
        #expect(FakeNotesModel.lineNumbers(in: extracts[1].request.prompt)
                + FakeNotesModel.lineNumbers(in: extracts[2].request.prompt) == [1, 2, 3, 4])
        #expect(notes.chunksFailed == 0)
        #expect(notes.decisions.count == 2)
    }

    @Test func overflowSplittingStopsAtTwoLevels() async throws {
        let model = FakeNotesModel()
        model.onExtract = { _ in throw OnDeviceModelFailure.contextExceeded }
        let sixteen = (0..<16).map { Self.seg($0 % 2 == 0 ? "Alice" : "Bob", "Point \($0).", at: Double($0) * 5) }
        await #expect(throws: OnDeviceSummaryError.mostlyFailed) {
            _ = try await Self.summarizer(model).summarize(segments: sixteen, language: Self.english)
        }
        #expect(model.calls(.extract).count == 1 + 2 + 4)
    }

    @Test func anOverflowingSingleTurnIsSplitBetweenItsLines() async throws {
        let model = FakeNotesModel()
        var overflowed = false
        model.onExtract = { request in
            if !overflowed { overflowed = true; throw OnDeviceModelFailure.contextExceeded }
            return FakeNotesModel.citeEveryLine(request)
        }
        let monologue = (0..<4).map { Self.seg("Alice", "Point \($0).", at: Double($0) * 5) }
        let notes = try await Self.summarizer(model).summarize(segments: monologue, language: Self.english)
        #expect(model.calls(.extract).count == 3)
        #expect(notes.chunksFailed == 0)
    }

    @Test func aPlainFallbackThatAlsoFailsFailsOnlyItsChunk() async throws {
        let model = FakeNotesModel()
        let segments = Self.long()
        let lastLine = segments.count
        model.onExtract = { request in
            if FakeNotesModel.lineNumbers(in: request.prompt).contains(lastLine) { throw OnDeviceModelFailure.guardrail }
            return FakeNotesModel.citeEveryLine(request)
        }
        model.onExtractPlain = { _ in throw OnDeviceModelFailure.guardrail }
        let notes = try await Self.summarizer(model).summarize(segments: segments, language: Self.english)
        #expect(notes.chunksFailed == 1)
    }

    @Test func consecutiveFailedChunksMakeOneRange() async throws {
        let model = FakeNotesModel()
        let segments = Self.long(turns: 300)
        let from = segments.count * 4 / 5
        model.onExtract = { request in
            if FakeNotesModel.lineNumbers(in: request.prompt).contains(where: { $0 >= from }) { throw OnDeviceModelFailure.guardrail }
            return FakeNotesModel.citeEveryLine(request)
        }
        model.onExtractPlain = { _ in "Sorry." }
        let notes = try await Self.summarizer(model).summarize(segments: segments, language: Self.english)
        try #require(notes.chunksFailed >= 2)
        #expect(notes.failedRanges.count == 1)
        #expect(notes.failedRanges.first?.end == segments.last!.end)
    }

    @Test func aGuardrailFallsBackToPlainTextAndParses() async throws {
        let model = FakeNotesModel()
        model.onExtract = { _ in throw OnDeviceModelFailure.guardrail }
        model.onExtractPlain = { _ in
            """
            GIST | Launch timing and the vendor contract
            DECISION | Launch moves to the second week of March | Alice, Bob | 1, 2
            ACTION | Bob | send the signed vendor contract | Friday | 3
            QUESTION | Who signs for legal? | Carol | 4
            """
        }
        let notes = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        #expect(model.calls(.extractPlain).count == 1)
        #expect(notes.chunksFailed == 0)
        #expect(notes.gists == ["Launch timing and the vendor contract"])
        #expect(notes.decisions == [NotesItem(text: "Launch moves to the second week of March", people: ["Alice", "Bob"], lines: [1, 2])])
        #expect(notes.actions == [ActionItem(owner: "Bob", task: "send the signed vendor contract", deadline: "Friday", lines: [3])])
        #expect(notes.openQuestions.map(\.text) == ["Who signs for legal?"])
    }

    @Test(arguments: [OnDeviceModelFailure.refusal, .undecodable])
    func refusalsAndUndecodableRepliesAlsoFallBack(failure: OnDeviceModelFailure) async throws {
        let model = FakeNotesModel()
        model.onExtract = { _ in throw failure }
        model.onExtractPlain = { _ in "DECISION | Launch in March | Alice | 1" }
        let notes = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        #expect(notes.decisions.count == 1)
    }

    @Test func aPlainEmptyAnswerIsNotAFailure() async throws {
        let model = FakeNotesModel()
        model.onExtract = { _ in throw OnDeviceModelFailure.guardrail }
        model.onExtractPlain = { _ in "NONE" }
        let notes = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        #expect(notes.chunksFailed == 0)
        #expect(notes.decisions.isEmpty)
    }

    @Test func aRefusalSentenceFailsTheChunk() async throws {
        let model = FakeNotesModel()
        model.onExtract = { _ in throw OnDeviceModelFailure.refusal }
        model.onExtractPlain = { _ in "I'm sorry, but I can't help with that request." }
        await #expect(throws: OnDeviceSummaryError.mostlyFailed) {
            _ = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        }
    }

    @Test func aFailedChunkUnderHalfTheTimeIsPartialWithItsRange() async throws {
        let model = FakeNotesModel()
        let segments = Self.long()
        let lastLine = segments.count
        model.onExtract = { request in
            if FakeNotesModel.lineNumbers(in: request.prompt).contains(lastLine) { throw OnDeviceModelFailure.guardrail }
            return FakeNotesModel.citeEveryLine(request)
        }
        model.onExtractPlain = { _ in "Sorry." }
        let notes = try await Self.summarizer(model).summarize(segments: segments, language: Self.english)
        #expect(notes.partial)
        #expect(notes.chunksFailed == 1)
        #expect(notes.failedRanges.count == 1)
        #expect(notes.failedRanges.first?.end == segments.last!.end)
        #expect(notes.overview != nil)
    }

    @Test func failedChunksHoldingHalfTheTimeOrMoreFailTheJob() async throws {
        let model = FakeNotesModel()
        model.onExtract = { request in
            if FakeNotesModel.lineNumbers(in: request.prompt).contains(1) { throw OnDeviceModelFailure.guardrail }
            return FakeNotesModel.citeEveryLine(request)
        }
        model.onExtractPlain = { _ in "Sorry." }
        // Line 1 alone carries most of the meeting's time: one failed chunk out of many is still most of it.
        await #expect(throws: OnDeviceSummaryError.mostlyFailed) {
            _ = try await Self.summarizer(model).summarize(segments: Self.long(firstLineSeconds: 100_000), language: Self.english)
        }
    }

    @Test func rateLimitsWaitThenFailAsTransient() async throws {
        let model = FakeNotesModel()
        model.onExtract = { _ in throw OnDeviceModelFailure.rateLimited }
        let sleeps = Sleeps()
        await #expect(throws: OnDeviceSummaryError.transient(.rateLimited)) {
            _ = try await Self.summarizer(model, sleeps: sleeps).summarize(segments: Self.short, language: Self.english)
        }
        #expect(sleeps.all == [.seconds(5), .seconds(15), .seconds(45)])
        #expect(model.calls(.extract).count == 4)
        #expect(OnDeviceSummaryError.transient(.rateLimited).isTransient)
    }

    @Test func aRateLimitThatClearsCarriesOn() async throws {
        let model = FakeNotesModel()
        var failures = 2
        model.onExtract = { request in
            if failures > 0 { failures -= 1; throw OnDeviceModelFailure.concurrent }
            return FakeNotesModel.citeEveryLine(request)
        }
        let sleeps = Sleeps()
        let notes = try await Self.summarizer(model, sleeps: sleeps).summarize(segments: Self.short, language: Self.english)
        #expect(sleeps.all == [.seconds(5), .seconds(15)])
        #expect(notes.chunksFailed == 0)
    }

    @Test func missingAssetsFailTheJobAsTransientAtOnce() async throws {
        let model = FakeNotesModel()
        model.onExtract = { _ in throw OnDeviceModelFailure.assetsUnavailable }
        let sleeps = Sleeps()
        await #expect(throws: OnDeviceSummaryError.transient(.assetsUnavailable)) {
            _ = try await Self.summarizer(model, sleeps: sleeps).summarize(segments: Self.short, language: Self.english)
        }
        #expect(sleeps.all.isEmpty)
        #expect(model.calls.count == 1)
    }

    @Test func anUnsupportedLanguageMidRunIsFinal() async throws {
        let model = FakeNotesModel()
        model.onExtract = { _ in throw OnDeviceModelFailure.unsupportedLanguage }
        await #expect(throws: OnDeviceSummaryError.unsupportedLanguage("en")) {
            _ = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        }
        #expect(model.calls(.extractPlain).isEmpty)
        #expect(!OnDeviceSummaryError.unsupportedLanguage("en").isTransient)
    }

    @Test func anUnsupportedLanguageIsCaughtBeforeTheFirstCall() async throws {
        let model = FakeNotesModel()
        model.supportedLanguages = ["en"]
        await #expect(throws: OnDeviceSummaryError.unsupportedLanguage("pl")) {
            _ = try await Self.summarizer(model).summarize(segments: Self.short, language: Locale.Language(identifier: "pl"))
        }
        #expect(model.calls.isEmpty)
    }

    @Test func withoutALanguageTheTranscriptIsRecognised() async throws {
        let model = FakeNotesModel()
        model.supportedLanguages = ["en"]
        let german = [
            Self.seg("Anna", "Guten Morgen zusammen, wir sprechen heute über den neuen Vertrag mit dem Lieferanten.", at: 0),
            Self.seg("Bernd", "Ich habe den Entwurf gelesen und finde, dass wir die Lieferfristen noch einmal prüfen sollten.", at: 5),
            Self.seg("Anna", "Gut, dann schicke ich dir bis Freitag die überarbeitete Fassung des Vertrags.", at: 10),
        ]
        await #expect(throws: OnDeviceSummaryError.unsupportedLanguage("de")) {
            _ = try await Self.summarizer(model).summarize(segments: german, language: nil)
        }
        #expect(model.calls.isEmpty)
    }

    @Test func anUnavailableModelIsNeverCalled() async throws {
        let model = FakeNotesModel()
        model.availability = .unavailable(.appleIntelligenceNotEnabled)
        await #expect(throws: OnDeviceSummaryError.unavailable(.unavailable(.appleIntelligenceNotEnabled))) {
            _ = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        }
        #expect(model.calls.isEmpty)
    }

    // MARK: - reduce

    @Test func aFailedReduceKeepsTheCitedSectionsAndTheGists() async throws {
        let model = FakeNotesModel()
        model.onOverview = { _ in throw OnDeviceModelFailure.guardrail }
        let notes = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        #expect(notes.overview == nil)
        #expect(notes.overviewFailed)
        #expect(notes.decisions.count == 1)
        #expect(notes.gists == ["Lines 1–4 discussed"])
    }

    @Test func aRateLimitedReduceIsTransient() async throws {
        let model = FakeNotesModel()
        model.onOverview = { _ in throw OnDeviceModelFailure.rateLimited }
        await #expect(throws: OnDeviceSummaryError.transient(.rateLimited)) {
            _ = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        }
    }

    @Test func anOverviewIsCleanedToOneLineFields() async throws {
        let model = FakeNotesModel()
        model.onOverview = { _ in
            MeetingOverview(title: "# Vendor\ncontract", summary: "> They met.\nThey agreed.",
                            topics: ["- Budget", "", "Roadmap", "Hiring", "Office", "Travel", "Extra"])
        }
        let notes = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        #expect(notes.overview?.title == "Vendor contract")
        #expect(notes.overview?.summary == "They met. They agreed.")
        #expect(notes.overview?.topics == ["Budget", "Roadmap", "Hiring", "Office", "Travel"])
    }

    @Test func gistsTooLongForOneReduceAreReducedInGroupsFirst() async throws {
        let model = FakeNotesModel()
        model.contextTokens = 1600
        model.onExtract = { request in
            let n = FakeNotesModel.lineNumbers(in: request.prompt).first!
            let long = String(repeating: "budget roadmap hiring \(n) ", count: 12)
            return ChunkNotes(gist: [long, long, long], decisions: [], openQuestions: [], actions: [])
        }
        let notes = try await Self.summarizer(model).summarize(segments: Self.long(turns: 150), language: Self.english)
        #expect(model.calls(.overview).count > 1)
        #expect(notes.overview != nil)
        for call in model.calls(.overview) {
            #expect(call.request.prompt.count < 1600 * 3)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func groupReducingStopsAtTwoLevelsEvenWhenItDoesNotShrink() async throws {
        let model = FakeNotesModel()
        model.contextTokens = 1600
        let long = String(repeating: "budget roadmap hiring ", count: 12)
        model.onExtract = { _ in ChunkNotes(gist: [long, long, long], decisions: [], openQuestions: [], actions: []) }
        // Each group's summary is longer than two points together: grouping never shrinks the input.
        model.onOverview = { _ in MeetingOverview(title: "Budget", summary: long + long + long, topics: []) }
        _ = try await Self.summarizer(model).summarize(segments: Self.long(turns: 60), language: Self.english)
        let groupCalls = model.calls(.overview).count - 1
        let gists = model.calls(.extract).count * 3
        #expect(groupCalls <= gists * MapReduceSummarizer.maxReduceDepth)
    }

    @Test func aFailedGroupReduceFailsTheOverview() async throws {
        let model = FakeNotesModel()
        model.contextTokens = 1600
        model.onExtract = { request in
            let n = FakeNotesModel.lineNumbers(in: request.prompt).first!
            return ChunkNotes(gist: [String(repeating: "budget roadmap hiring \(n) ", count: 12)], decisions: [],
                              openQuestions: [], actions: [])
        }
        var first = true
        model.onOverview = { _ in
            if first { first = false; throw OnDeviceModelFailure.guardrail }
            return MeetingOverview(title: "Budget", summary: "Short.", topics: [])
        }
        let notes = try await Self.summarizer(model).summarize(segments: Self.long(turns: 150), language: Self.english)
        #expect(notes.overview == nil)
        #expect(model.calls(.overview).count == 1)
    }

    // MARK: - scheduling

    @Test func neverTwoCallsAtOnce() async throws {
        let model = FakeNotesModel()
        model.callDelay = .milliseconds(2)
        let notes = try await Self.summarizer(model).summarize(segments: Self.long(), language: Self.english)
        #expect(notes.chunksTotal > 1)
        #expect(model.maxInFlight == 1)
    }

    @Test func cancellationStopsTheRunWithoutAResult() async throws {
        let model = FakeNotesModel()
        model.callDelay = .milliseconds(200)
        let summarizer = Self.summarizer(model)
        let task = Task { try await summarizer.summarize(segments: Self.long(), language: Self.english) }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(model.calls.count == 1)
    }

    @Test func aRunCancelledBeforeItStartsCallsNothing() async throws {
        let model = FakeNotesModel()
        let summarizer = Self.summarizer(model)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await summarizer.summarize(segments: Self.short, language: Self.english)
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(model.calls.isEmpty)
    }

    @Test func aCancellationErrorFromTheModelIsNeverAChunkFailure() async throws {
        let model = FakeNotesModel()
        model.onExtract = { _ in throw CancellationError() }
        await #expect(throws: CancellationError.self) {
            _ = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        }
        #expect(model.calls.count == 1)
    }

    @Test func anyErrorThrownOnceTheRunIsCancelledReadsAsCancellation() async throws {
        let model = FakeNotesModel()
        model.onExtract = { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            throw URLError(.cancelled)
        }
        let summarizer = Self.summarizer(model)
        let task = Task { try await summarizer.summarize(segments: Self.short, language: Self.english) }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(model.calls.count == 1)
    }

    // MARK: - the provider seam

    @Test func aSummaryResponseCarriesNotesOnlyWhenGiven() async throws {
        #expect(SummaryResponse(markdown: "x", truncated: false).notes == nil)
        let notes = try await Self.summarizer(FakeNotesModel()).summarize(segments: Self.short, language: Self.english)
        #expect(SummaryResponse(markdown: "x", truncated: false, notes: notes).notes == notes)
    }

    // MARK: - review fixes

    @Test func aMeetingWithNothingToNoteSkipsTheReduce() async throws {
        let model = FakeNotesModel()
        model.onExtract = { _ in Self.empty() }
        let notes = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        #expect(model.calls(.overview).isEmpty)
        #expect(notes.overview == nil)
        #expect(!notes.overviewFailed)
    }

    enum ItemKind: CaseIterable { case decision, action, question }

    @Test(arguments: ItemKind.allCases)
    func everyReducePromptFitsItsBudgetWhenTheItemsAreMany(kind: ItemKind) async throws {
        let model = FakeNotesModel()
        model.contextTokens = 1600
        model.onExtract = { request in
            let n = FakeNotesModel.lineNumbers(in: request.prompt).first!
            let texts = (0..<4).map { k in (0..<12).map { "w\(n)x\(k)y\($0)" }.joined(separator: " ") }
            let items = texts.map { NotesItem(text: $0, people: [], lines: [n]) }
            switch kind {
            case .decision: return ChunkNotes(gist: ["part \(n)"], decisions: items, openQuestions: [], actions: [])
            case .question: return ChunkNotes(gist: ["part \(n)"], decisions: [], openQuestions: items, actions: [])
            case .action:
                let actions = texts.map { ActionItem(owner: "Bob", task: $0, deadline: nil, lines: [n]) }
                return ChunkNotes(gist: ["part \(n)"], decisions: [], openQuestions: [], actions: actions)
            }
        }
        let notes = try await Self.summarizer(model).summarize(segments: Self.long(turns: 150), language: Self.english)
        #expect(notes.decisions.count + notes.actions.count + notes.openQuestions.count > 20)
        let budget = MapReduceSummarizer.reduceBudget(contextTokens: 1600)
        #expect(!model.calls(.overview).isEmpty)
        for call in model.calls(.overview) {
            #expect(MapReduceSummarizer.estimate(call.request.prompt) <= budget)
        }
    }

    @Test func aPointTooLongForTheOverviewIsCutToFit() async throws {
        let model = FakeNotesModel()
        model.contextTokens = 1600
        let giant = (0..<1500).map { "word\($0)" }.joined(separator: " ")
        model.onExtract = { request in
            ChunkNotes(gist: [giant], decisions: [], openQuestions: [], actions: [])
        }
        let notes = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        let budget = MapReduceSummarizer.reduceBudget(contextTokens: 1600)
        let calls = model.calls(.overview)
        #expect(calls.count == 1)
        #expect(calls.allSatisfy { MapReduceSummarizer.estimate($0.request.prompt) <= budget })
        #expect(calls.first?.request.prompt.contains("word0 word1") == true)
        #expect(notes.overview != nil)
    }

    @Test func groupSummariesThatStayLongAreLeftOutUntilTheOverviewFits() async throws {
        let model = FakeNotesModel()
        model.contextTokens = 1600
        model.onExtract = { request in
            let n = FakeNotesModel.lineNumbers(in: request.prompt).first!
            return ChunkNotes(gist: ["part \(n) " + String(repeating: "detail ", count: 60)], decisions: [],
                              openQuestions: [], actions: [])
        }
        // Each group reduce answers as long as it was asked: reducing never makes the points shorter.
        model.onOverview = { request in
            MeetingOverview(title: "Budget review", summary: String(request.prompt.suffix(900)), topics: [])
        }
        _ = try await Self.summarizer(model).summarize(segments: Self.long(turns: 150), language: Self.english)
        let budget = MapReduceSummarizer.reduceBudget(contextTokens: 1600)
        let last = try #require(model.calls(.overview).last)
        #expect(MapReduceSummarizer.estimate(last.request.prompt) <= budget)
    }

    @Test func aPersonNamedTwiceIsListedOnce() async throws {
        let model = FakeNotesModel()
        model.onExtract = { _ in
            ChunkNotes(gist: ["g"], decisions: [NotesItem(text: "Launch in March", people: ["alice", "Alice", " ALICE "], lines: [1])],
                       openQuestions: [], actions: [])
        }
        let notes = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        #expect(notes.decisions.first?.people == ["Alice"])
    }

    /// The first chunk's line count, from a run that fails nothing (chunking does not depend on time).
    private static func firstChunkLines(_ segments: [SummarySegment]) async throws -> Int {
        let probe = FakeNotesModel()
        _ = try await Self.summarizer(probe).summarize(segments: segments, language: Self.english)
        return FakeNotesModel.lineNumbers(in: probe.calls(.extract)[0].request.prompt).count
    }

    /// `long()` with line 1 lasting so that the first chunk holds `half` of the meeting's time, plus `extra` seconds.
    private static func failingFirstChunk(extraSeconds: Double) async throws -> (FakeNotesModel, [SummarySegment]) {
        let n = Self.long().count
        let k = try await firstChunkLines(Self.long())
        // first + 5(k-1) = (first + 5(n-1)) / 2  ⇒  first = 5(n-1) − 10(k-1)
        let first = 5 * Double(n - 1) - 10 * Double(k - 1) + extraSeconds
        let model = FakeNotesModel()
        model.onExtract = { request in
            if FakeNotesModel.lineNumbers(in: request.prompt).contains(1) { throw OnDeviceModelFailure.guardrail }
            return FakeNotesModel.citeEveryLine(request)
        }
        model.onExtractPlain = { _ in "Sorry." }
        return (model, Self.long(firstLineSeconds: first))
    }

    @Test func exactlyHalfTheSpeechFailedFailsTheJob() async throws {
        let (model, segments) = try await Self.failingFirstChunk(extraSeconds: 0)
        await #expect(throws: OnDeviceSummaryError.mostlyFailed) {
            _ = try await Self.summarizer(model).summarize(segments: segments, language: Self.english)
        }
    }

    @Test func justUnderHalfIsPartial() async throws {
        let (model, segments) = try await Self.failingFirstChunk(extraSeconds: -2)
        let notes = try await Self.summarizer(model).summarize(segments: segments, language: Self.english)
        #expect(notes.partial)
    }

    @Test func peopleWhoAreNotSpeakersAreDropped() async throws {
        let model = FakeNotesModel()
        model.onExtract = { _ in
            ChunkNotes(gist: ["g"], decisions: [NotesItem(text: "Launch in March", people: ["alice", "Mallory", "Bob"], lines: [1])],
                       openQuestions: [], actions: [])
        }
        let notes = try await Self.summarizer(model).summarize(segments: Self.short, language: Self.english)
        #expect(notes.decisions.first?.people == ["Alice", "Bob"])
    }
}
