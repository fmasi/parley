import Foundation
import Testing
@testable import TranscriberCore

/// Splitting a transcript into map chunks for the on-device model (zero-setup summaries, §4.3).
/// Synthetic transcripts only.
@Suite(.timeLimit(.minutes(1))) struct TranscriptChunkerTests {

    /// A token counter that charges `charsPerToken` and records every call.
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [String] = []
        let charsPerToken: Double?
        let fixedAnswer: Int?
        init(charsPerToken: Double?, fixedAnswer: Int? = nil) {
            self.charsPerToken = charsPerToken
            self.fixedAnswer = fixedAnswer
        }
        var calls: [String] { lock.withLock { _calls } }
        func count(_ text: String) -> Int? {
            lock.withLock { _calls.append(text) }
            if let fixedAnswer { return fixedAnswer }
            guard let charsPerToken else { return nil }
            return Int((Double(text.count) / charsPerToken).rounded(.up))
        }
    }

    private static func seg(_ speaker: String, _ text: String, at start: Double, for seconds: Double = 5) -> SummarySegment {
        SummarySegment(start: start, end: start + seconds, speaker: speaker, text: text)
    }

    /// `turns` turns alternating between Alice and Bob, `linesPerTurn` lines each, every line `words` words.
    private static func meeting(turns: Int, linesPerTurn: Int, words: Int = 12) -> [SummarySegment] {
        var out: [SummarySegment] = []
        var t = 0.0
        for turn in 0..<turns {
            let speaker = turn % 2 == 0 ? "Alice" : "Bob"
            for line in 0..<linesPerTurn {
                let text = (0..<words).map { "word\(turn)x\(line)y\($0)" }.joined(separator: " ")
                out.append(seg(speaker, text, at: t))
                t += 5
            }
        }
        return out
    }

    private static func chunk(_ segments: [SummarySegment], budget: Int, counter: Counter) async -> [TranscriptChunk] {
        await TranscriptChunker.chunk(TranscriptChunker.numberedLines(segments), budget: budget,
                                      countTokens: { counter.count($0) })
    }

    // MARK: - numbering and format

    @Test func linesAreNumberedFromOneWithoutGapsAndCarryNoTimestamps() {
        let lines = TranscriptChunker.numberedLines([
            Self.seg("Alice", "Hello there.", at: 0), Self.seg("Bob", "Hi.", at: 5), Self.seg("Alice", "Shall we start?", at: 10),
        ])
        #expect(lines.map(\.number) == [1, 2, 3])
        #expect(lines.map(TranscriptChunker.render) == ["[1] Alice: Hello there.", "[2] Bob: Hi.", "[3] Alice: Shall we start?"])
        #expect(lines[2].start == 10)
    }

    @Test func emptyTranscriptMakesNoChunkAndNoCount() async {
        let counter = Counter(charsPerToken: 3.36)
        #expect(await Self.chunk([], budget: 2600, counter: counter).isEmpty)
        #expect(counter.calls.isEmpty)
    }

    @Test func everyLineAppearsOnceInOrderAcrossChunks() async {
        let segments = Self.meeting(turns: 40, linesPerTurn: 3)
        let chunks = await Self.chunk(segments, budget: 600, counter: Counter(charsPerToken: 3.36))
        #expect(chunks.count > 1)
        #expect(chunks.flatMap(\.lines).map(\.number) == Array(1...segments.count))
    }

    // MARK: - turns

    @Test func chunksEndOnlyBetweenTurns() async {
        let segments = Self.meeting(turns: 30, linesPerTurn: 3)
        let chunks = await Self.chunk(segments, budget: 700, counter: Counter(charsPerToken: 3.36))
        #expect(chunks.count > 2)
        for (a, b) in zip(chunks, chunks.dropFirst()) {
            #expect(a.lines.last?.speaker != b.lines.first?.speaker, "a chunk ended inside a turn")
        }
    }

    @Test func anOversizedTurnIsSplitBetweenItsLinesWithLinesKeptWhole() async {
        let segments = Self.meeting(turns: 1, linesPerTurn: 30)
        let chunks = await Self.chunk(segments, budget: 400, counter: Counter(charsPerToken: 3.36))
        #expect(chunks.count > 1)
        #expect(chunks.flatMap(\.lines).map(\.text) == segments.map(\.text))
        for chunk in chunks { #expect(Double(chunk.text.count) / 3.36 <= 400) }
    }

    @Test func anOversizedLineIsSplitBetweenSentences() async {
        let sentence = "This sentence about the quarterly vendor review is moderately long."
        let text = Array(repeating: sentence, count: 60).joined(separator: " ")
        let chunks = await Self.chunk([Self.seg("Alice", text, at: 0, for: 600)], budget: 300,
                                      counter: Counter(charsPerToken: 3.36))
        #expect(chunks.count > 1)
        let pieces = chunks.flatMap(\.lines)
        #expect(Set(pieces.map(\.number)) == [1])
        for piece in pieces { #expect(piece.text.hasSuffix(".")) }
        #expect(pieces.map(\.text).joined(separator: " ") == text)
        // The pieces share the line's time between them.
        #expect(pieces.first?.start == 0)
        #expect(abs(pieces.map { $0.end - $0.start }.reduce(0, +) - 600) < 0.001)
    }

    // MARK: - budget and sizing

    @Test func budgetLeavesRoomForInstructionsSchemaOutputAndMargin() {
        let small = TranscriptChunker.budget(contextTokens: 4096, fixedTokens: 470)
        let large = TranscriptChunker.budget(contextTokens: 8192, fixedTokens: 470)
        #expect(small == 4096 - 470 - 700 - 328)
        #expect((2500...2700).contains(small))
        #expect((6300...6500).contains(large))
        #expect(TranscriptChunker.budget(contextTokens: 500, fixedTokens: 470) >= TranscriptChunker.minimumBudget)
    }

    @Test func aLargerWindowMakesFewerChunks() async {
        let segments = Self.meeting(turns: 120, linesPerTurn: 2)
        let at4096 = await Self.chunk(segments, budget: TranscriptChunker.budget(contextTokens: 4096, fixedTokens: 470),
                                      counter: Counter(charsPerToken: 3.36))
        let at8192 = await Self.chunk(segments, budget: TranscriptChunker.budget(contextTokens: 8192, fixedTokens: 470),
                                      counter: Counter(charsPerToken: 3.36))
        #expect(at8192.count < at4096.count)
    }

    @Test func everyChunkFitsWhenTheCounterIsExact() async {
        let counter = Counter(charsPerToken: 2.2)   // denser than the 3.0 estimate: trimming has to work
        let chunks = await Self.chunk(Self.meeting(turns: 60, linesPerTurn: 2), budget: 800, counter: counter)
        for chunk in chunks { #expect(counter.count(chunk.text)! <= 800) }
    }

    @Test func theFirstExactCountRefinesTheEstimateForTheRest() async {
        let counter = Counter(charsPerToken: 2.2)
        let chunks = await Self.chunk(Self.meeting(turns: 80, linesPerTurn: 2), budget: 800, counter: counter)
        #expect(chunks.count > 3)
        // The first chunk is trimmed; every later one fits at its first count.
        #expect(counter.calls.count <= chunks.count + TranscriptChunker.maxTrimRounds - 1)
    }

    @Test func aNilCounterIsAskedOnceThenTheConservativeEstimateRules() async {
        let counter = Counter(charsPerToken: nil)
        let chunks = await Self.chunk(Self.meeting(turns: 40, linesPerTurn: 2), budget: 600, counter: counter)
        #expect(counter.calls.count == 1)
        #expect(chunks.count > 1)
        for chunk in chunks { #expect(Double(chunk.text.count) / TranscriptChunker.uncountedCharsPerToken <= 600) }
    }

    @Test func trimmingStopsAfterThreeRoundsPerChunk() async {
        // A counter that always says "too big": without the bound this would trim forever.
        let counter = Counter(charsPerToken: nil, fixedAnswer: 1_000_000)
        let segments = Self.meeting(turns: 40, linesPerTurn: 1, words: 3)
        let chunks = await Self.chunk(segments, budget: 600, counter: counter)
        #expect(chunks.flatMap(\.lines).map(\.number) == Array(1...segments.count))
        #expect(counter.calls.count <= chunks.count * TranscriptChunker.maxTrimRounds)
    }

    @Test func spokenSecondsAndRangeComeFromTheLines() async {
        let chunks = await Self.chunk([Self.seg("Alice", "One.", at: 10, for: 4), Self.seg("Bob", "Two.", at: 20, for: 6)],
                                      budget: 2600, counter: Counter(charsPerToken: 3.36))
        #expect(chunks.count == 1)
        #expect(chunks[0].spokenSeconds == 10)
        #expect(chunks[0].startSeconds == 10)
        #expect(chunks[0].endSeconds == 26)
    }

    @Test func aLineWithNoSpacesIsCutByCharacters() async {
        let text = String(repeating: "会議の議事録を作成します", count: 200)
        let chunks = await Self.chunk([Self.seg("Aiko", text, at: 0, for: 300)], budget: 300, counter: Counter(charsPerToken: 3.36))
        #expect(chunks.count > 1)
        for chunk in chunks { #expect(Double(chunk.text.count) / 3.36 <= 300) }
        #expect(chunks.flatMap(\.lines).map(\.text).joined() == text)
    }
}
