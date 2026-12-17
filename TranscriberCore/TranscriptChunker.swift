import Foundation

/// One transcript line as the on-device model sees it: `[n] Speaker: text`, `n` counting from 1 over the
/// meeting. A line too long for one chunk is cut between sentences into pieces that keep its number and
/// share its time.
public struct NumberedLine: Equatable, Sendable {
    public let number: Int
    public let speaker: String
    public let text: String
    public let start: Double
    public let end: Double

    public init(number: Int, speaker: String, text: String, start: Double, end: Double) {
        self.number = number
        self.speaker = speaker
        self.text = text
        self.start = start
        self.end = end
    }

    /// Seconds of speech; 0 for a line with no usable time.
    public var seconds: Double {
        let s = end - start
        return s.isFinite && s > 0 ? s : 0
    }
}

/// The lines one map call reads.
public struct TranscriptChunk: Equatable, Sendable {
    public let lines: [NumberedLine]

    public init(lines: [NumberedLine]) { self.lines = lines }

    /// The prompt's view of the chunk: one rendered line per line.
    public var text: String { TranscriptChunker.text(of: lines) }
    public var spokenSeconds: Double { lines.reduce(0) { $0 + $1.seconds } }
    public var startSeconds: Double { lines.map(\.start).filter(\.isFinite).min() ?? 0 }
    public var endSeconds: Double { lines.map(\.end).filter(\.isFinite).max() ?? 0 }
}

/// Splits a meeting into chunks the on-device model's context holds (zero-setup summaries §4.3).
///
/// A turn (a run of lines by one speaker) is never cut unless it alone is over the budget; then it is cut
/// between lines, and a line over the budget between sentences (between words as a last resort). No
/// overlap between chunks. Sizes are estimated at `estimateCharsPerToken`, then each chunk is counted once
/// and trailing turns dropped until it fits, `maxTrimRounds` counts at most; the first exact count refines
/// the ratio for the rest. Where the OS cannot count, `uncountedCharsPerToken` is the estimate.
public enum TranscriptChunker {
    /// Tokens kept for the model's reply.
    public static let outputReserveTokens = 700
    /// Share of the window kept free beside instructions, schema and reply (the previous gist lives here).
    public static let marginShare = 0.08
    public static let estimateCharsPerToken = 3.0
    public static let uncountedCharsPerToken = 2.5
    /// A refined ratio is never taken below this: no tokenizer spends a token on less than a character.
    static let minimumCharsPerToken = 1.0
    public static let maxTrimRounds = 3
    /// Never budget less than this, however small the window: a chunk must hold a line.
    public static let minimumBudget = 200

    /// Tokens left for transcript lines: the window less the instructions and schema (`fixedTokens`),
    /// the reply's reserve and the margin.
    public static func budget(contextTokens: Int, fixedTokens: Int) -> Int {
        let margin = Int((Double(contextTokens) * marginShare).rounded(.up))
        return max(minimumBudget, contextTokens - fixedTokens - outputReserveTokens - margin)
    }

    /// The visible segments as numbered lines, in order.
    public static func numberedLines(_ segments: [SummarySegment]) -> [NumberedLine] {
        segments.enumerated().map { i, seg in
            NumberedLine(number: i + 1, speaker: seg.speaker, text: seg.text, start: seg.start, end: seg.end)
        }
    }

    public static func render(_ line: NumberedLine) -> String { "[\(line.number)] \(line.speaker): \(line.text)" }

    static func text(of lines: [NumberedLine]) -> String { lines.map(render).joined(separator: "\n") }

    /// Runs of consecutive lines by one speaker.
    static func turns(_ lines: [NumberedLine]) -> [[NumberedLine]] {
        var out: [[NumberedLine]] = []
        for line in lines {
            if let last = out.last?.last, last.speaker == line.speaker {
                out[out.count - 1].append(line)
            } else {
                out.append([line])
            }
        }
        return out
    }

    static func estimate(_ lines: [NumberedLine], ratio: Double) -> Int {
        Int((Double(text(of: lines).count) / ratio).rounded(.up))
    }

    public static func chunk(_ lines: [NumberedLine], budget: Int,
                             countTokens: (String) async -> Int?) async -> [TranscriptChunk] {
        var queue = turns(lines)[...]
        var ratio = estimateCharsPerToken
        var counting = true
        var refined = false
        var chunks: [TranscriptChunk] = []

        func fits(_ units: [[NumberedLine]], _ r: Double) -> Bool { estimate(units.flatMap { $0 }, ratio: r) <= budget }

        while !queue.isEmpty {
            // Fill by estimate. A turn alone over the budget is cut into pieces that fit.
            var units: [[NumberedLine]] = []
            while let next = queue.first {
                if fits(units + [next], ratio) {
                    units.append(next)
                    queue.removeFirst()
                } else if units.isEmpty {
                    let pieces = split(next, budget: budget, ratio: ratio)
                    queue.removeFirst()
                    if pieces.count <= 1 {
                        units.append(next)   // cannot be cut: a single word over the budget
                    } else {
                        queue = (pieces + queue)[...]
                    }
                } else {
                    break
                }
            }

            // Verify by count: drop trailing turns (or cut a lone one) until it fits.
            var rounds = 0
            while counting && rounds < maxTrimRounds {
                rounds += 1
                let chunkText = text(of: units.flatMap { $0 })
                guard let exact = await countTokens(chunkText) else {
                    counting = false
                    ratio = uncountedCharsPerToken
                    while units.count > 1 && !fits(units, ratio) { queue = ([units.removeLast()] + queue)[...] }
                    if !fits(units, ratio), let lone = units.first {
                        let pieces = split(lone, budget: budget, ratio: ratio)
                        if pieces.count > 1 { units = [pieces[0]]; queue = (Array(pieces.dropFirst()) + queue)[...] }
                    }
                    break
                }
                let measured = max(minimumCharsPerToken, Double(chunkText.count) / Double(max(exact, 1)))
                if !refined { ratio = measured; refined = true }
                if exact <= budget { break }
                if units.count > 1 {
                    repeat { queue = ([units.removeLast()] + queue)[...] } while units.count > 1 && !fits(units, measured)
                } else {
                    let pieces = split(units[0], budget: budget, ratio: measured)
                    guard pieces.count > 1 else { break }
                    units = [pieces[0]]
                    queue = (Array(pieces.dropFirst()) + queue)[...]
                }
            }
            chunks.append(TranscriptChunk(lines: units.flatMap { $0 }))
        }
        return chunks
    }

    /// One unit (a turn, or part of one) cut into pieces of at most `budget` estimated tokens: between
    /// lines, and a line over the budget between sentences, then words. One piece back means it cannot be cut.
    static func split(_ unit: [NumberedLine], budget: Int, ratio: Double) -> [[NumberedLine]] {
        let lines = unit.flatMap { line in
            estimate([line], ratio: ratio) <= budget ? [line] : splitLine(line, budget: budget, ratio: ratio)
        }
        var out: [[NumberedLine]] = []
        for line in lines {
            if let last = out.last, estimate(last + [line], ratio: ratio) <= budget {
                out[out.count - 1].append(line)
            } else {
                out.append([line])
            }
        }
        return out
    }

    /// A line cut between sentences (words for a sentence that alone is over the budget), packed greedily.
    /// Each piece keeps the line's number and takes its share of the line's time by length.
    static func splitLine(_ line: NumberedLine, budget: Int, ratio: Double) -> [NumberedLine] {
        let prefix = render(NumberedLine(number: line.number, speaker: line.speaker, text: "", start: 0, end: 0)).count
        let capacity = max(1, Int(Double(budget) * ratio) - prefix)
        // Sentences, then words, then, for text with no spaces (Chinese, Japanese) or a word longer than a
        // chunk, runs of characters. Each run but the last fills a piece, so no run is joined to another.
        var atoms: [String] = []
        for sentence in sentences(line.text) {
            if sentence.count <= capacity {
                atoms.append(sentence)
                continue
            }
            for word in sentence.split(separator: " ").map(String.init) {
                var rest = Substring(word)
                while rest.count > capacity {
                    atoms.append(String(rest.prefix(capacity)))
                    rest = rest.dropFirst(capacity)
                }
                atoms.append(String(rest))
            }
        }
        var texts: [String] = []
        for atom in atoms {
            if let last = texts.last, last.count + 1 + atom.count <= capacity {
                texts[texts.count - 1] = last + " " + atom
            } else {
                texts.append(atom)
            }
        }
        guard texts.count > 1 else { return [line] }
        let total = Double(texts.reduce(0) { $0 + $1.count })
        var offset = 0.0
        let span = line.end - line.start
        return texts.map { piece in
            let from = line.start + span * offset / total
            offset += Double(piece.count)
            return NumberedLine(number: line.number, speaker: line.speaker, text: piece,
                                start: from, end: line.start + span * offset / total)
        }
    }

    /// `text`'s sentences, each with its closing punctuation, split on whitespace after `.`, `!`, `?` or `…`.
    static func sentences(_ text: String) -> [String] {
        var out: [String] = []
        var current = ""
        var previous: Character?
        for ch in text {
            if ch.isWhitespace, let p = previous, ".!?…".contains(p) {
                if !current.isEmpty { out.append(current) }
                current = ""
            } else if !(ch.isWhitespace && current.isEmpty) {
                current.append(ch)
            }
            previous = ch
        }
        if !current.isEmpty { out.append(current) }
        return out
    }
}
