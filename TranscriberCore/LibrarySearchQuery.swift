import Foundation

/// The search grammar of the Meetings window and the MCP server (#152), as text only — one parser for both:
/// words are ANDed; `"a phrase"`; `OR` (in capitals) between two terms; a trailing `*` is a prefix.
///
/// Every term reaches FTS5 inside double quotes (`Term.fts`), so FTS syntax typed by a person or sent by an agent —
/// `NEAR`, `NOT`, `title:`, `^`, parentheses — is text, never an operator. A term with no letter or digit would be an
/// empty phrase and is dropped. No stemming: "decide" does not find "decided"; `decid*` does.
///
/// Chinese, Japanese, Thai and the other scripts written without spaces reach the tokenizer as one long word, so a term
/// holding such a character is matched as a substring instead (`Term.isSubstring`).
public struct LibrarySearchQuery: Equatable, Sendable {

    public struct Term: Equatable, Sendable {
        /// The word or phrase, as typed (case and accents are the tokenizer's to fold).
        public let text: String
        public let isPrefix: Bool

        /// A prefix of one letter is not a prefix (`minimumPrefixLength`): the term is then the word itself.
        public init(text: String, isPrefix: Bool) {
            self.text = text
            self.isPrefix = isPrefix && Self.lastWordLength(text) >= LibrarySearchQuery.minimumPrefixLength
        }

        /// Letters and digits of the word the star is on: the last one of the term.
        static func lastWordLength(_ text: String) -> Int {
            text.split(whereSeparator: { !($0.isLetter || $0.isNumber) }).last?.count ?? 0
        }

        /// Matched by substring, not by word: the term holds a character of a script written without spaces.
        public var isSubstring: Bool { text.unicodeScalars.contains(where: LibrarySearchQuery.isUnspacedScript) }

        /// The term as an FTS5 string: quoted, an inner quote doubled, `*` after the quote for a prefix.
        public var fts: String {
            "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"" + (isPrefix ? "*" : "")
        }
    }

    /// The shortest prefix searched as one. The index holds the prefixes of two and three letters (`prefix='2 3'`); `a*`
    /// would walk every word that starts with a, in every line of every meeting, for whoever sent it.
    public static let minimumPrefixLength = 2

    /// Terms of which one must match (`a OR b`); a plain word is a unit of one.
    public struct Unit: Equatable, Sendable {
        public let terms: [Term]
    }

    /// The units, all of which must match somewhere in a meeting.
    public let units: [Unit]

    public var isEmpty: Bool { units.isEmpty }

    /// Every term that goes to FTS5, ORed: the lines matching any unit, and what to highlight.
    var anyFTS: String? {
        let terms = units.flatMap(\.terms).filter { !$0.isSubstring }.map(\.fts)
        return terms.isEmpty ? nil : terms.joined(separator: " OR ")
    }

    /// `prefixLastWord`: the window's search-as-you-type — the word (or the open phrase) the text ends in is a prefix.
    public init(_ text: String, prefixLastWord: Bool = false) {
        enum Token { case term(Term), or }
        var tokens: [Token] = []
        /// Whether the last token is still being typed: a bare word or an unclosed phrase at the very end of the text.
        var lastIsOpen = false
        let characters = Array(text)
        var index = 0

        func isSeparator(_ character: Character) -> Bool {
            character.isWhitespace || character.unicodeScalars.contains { $0.properties.generalCategory == .control }
        }
        func hasSomethingToMatch(_ text: String) -> Bool { text.contains { $0.isLetter || $0.isNumber } }

        while index < characters.count {
            let character = characters[index]
            if isSeparator(character) {
                index += 1
                lastIsOpen = false
            } else if character == "\"" {
                index += 1
                var phrase = ""
                var closed = false
                while index < characters.count {
                    if characters[index] == "\"" { closed = true; index += 1; break }
                    phrase.append(isSeparator(characters[index]) ? " " : characters[index])
                    index += 1
                }
                var isPrefix = false
                while index < characters.count, characters[index] == "*" { isPrefix = true; index += 1 }
                phrase = phrase.split(separator: " ").joined(separator: " ")
                lastIsOpen = false
                guard hasSomethingToMatch(phrase) else { continue }
                tokens.append(.term(Term(text: phrase, isPrefix: isPrefix)))
                lastIsOpen = !closed
            } else {
                var word = ""
                while index < characters.count, !isSeparator(characters[index]), characters[index] != "\"" {
                    word.append(characters[index])
                    index += 1
                }
                lastIsOpen = false
                if word == "OR" { tokens.append(.or); continue }
                let isPrefix = word.hasSuffix("*")
                while word.hasSuffix("*") { word.removeLast() }
                guard hasSomethingToMatch(word) else { continue }
                tokens.append(.term(Term(text: word, isPrefix: isPrefix)))
                lastIsOpen = index == characters.count
            }
        }

        if prefixLastWord, lastIsOpen, case .term(let last)? = tokens.last {
            tokens[tokens.count - 1] = .term(Term(text: last.text, isPrefix: true))
        }

        var units: [[Term]] = []
        var joinNext = false
        for token in tokens {
            switch token {
            case .or:
                joinNext = !units.isEmpty
            case .term(let term):
                if joinNext, !units.isEmpty { units[units.count - 1].append(term) } else { units.append([term]) }
                joinNext = false
            }
        }
        self.units = units.map(Unit.init(terms:))
    }

    /// Scripts written without spaces between words: Chinese, Japanese (kana and kanji), Thai, Lao, Khmer, Burmese.
    /// Korean is written with spaces and is not one.
    static func isUnspacedScript(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0E00...0x0EFF,     // Thai, Lao
             0x1000...0x109F,     // Myanmar
             0x1780...0x17FF,     // Khmer
             0x2E80...0x2FDF,     // CJK radicals
             0x3040...0x30FF,     // Hiragana, Katakana
             0x3100...0x312F,     // Bopomofo
             0x31F0...0x31FF,     // Katakana extensions
             0x3400...0x4DBF,     // CJK extension A
             0x4E00...0x9FFF,     // CJK unified ideographs
             0xF900...0xFAFF,     // CJK compatibility ideographs
             0xFF66...0xFF9F,     // half-width Katakana
             0x20000...0x323AF:   // CJK extensions B and later
            return true
        default:
            return false
        }
    }
}
