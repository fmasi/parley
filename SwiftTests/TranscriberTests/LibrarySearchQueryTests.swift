import Foundation
import Testing
@testable import TranscriberCore

/// The search grammar of the Meetings window and the MCP server (#152), as text only: words are ANDed, `"a phrase"`,
/// `OR`, a trailing `*` is a prefix. Every term reaches FTS5 inside double quotes, so FTS syntax typed by a person or
/// sent by an agent does nothing.
@Suite struct LibrarySearchQueryTests {

    private func terms(_ text: String, prefixLastWord: Bool = false) -> [[String]] {
        LibrarySearchQuery(text, prefixLastWord: prefixLastWord).units.map { $0.terms.map(\.fts) }
    }

    @Test func wordsAreUnitsThatMustAllMatch() {
        #expect(terms("budget rollout") == [["\"budget\""], ["\"rollout\""]])
        #expect(terms("  budget \t\n rollout  ") == [["\"budget\""], ["\"rollout\""]])
        #expect(LibrarySearchQuery("budget").units.first?.terms.first == LibrarySearchQuery.Term(text: "budget", isPrefix: false))
    }

    @Test func aQuotedPhraseIsOneTerm() {
        #expect(terms("\"vendor contract\" signed") == [["\"vendor contract\""], ["\"signed\""]])
        #expect(terms("\"never closed") == [["\"never closed\""]], "a quote left open runs to the end")
        #expect(terms("a\"b c\"d") == [["\"a\""], ["\"b c\""], ["\"d\""]])
    }

    @Test func orJoinsItsNeighboursIntoOneUnit() {
        #expect(terms("rollout OR launch budget") == [["\"rollout\"", "\"launch\""], ["\"budget\""]])
        #expect(terms("a OR b OR \"c d\"") == [["\"a\"", "\"b\"", "\"c d\""]])
        #expect(terms("OR budget OR") == [["\"budget\""]], "an OR with nothing on one side joins nothing")
        #expect(terms("budget OR OR rollout") == [["\"budget\"", "\"rollout\""]])
        #expect(terms("this or that") == [["\"this\""], ["\"or\""], ["\"that\""]], "only OR in capitals is the operator")
        #expect(terms("\"OR\" a") == [["\"OR\""], ["\"a\""]], "quoted, it is a word")
    }

    @Test func aTrailingStarIsAPrefix() {
        #expect(terms("decid*") == [["\"decid\"*"]])
        #expect(terms("\"annual budg\"*") == [["\"annual budg\"*"]])
        #expect(terms("a*b") == [["\"a*b\""]], "a star inside a word is only a character FTS ignores")
        #expect(terms("budget**") == [["\"budget\"*"]])
    }

    /// One letter is not a prefix: `a*` would walk every word that starts with a (the index holds prefixes of two and
    /// three letters). It is searched as the word it is.
    @Test func aPrefixNeedsTwoCharacters() {
        #expect(terms("a*") == [["\"a\""]])
        #expect(terms("ab*") == [["\"ab\"*"]])
        #expect(terms("é*") == [["\"é\""]])
        #expect(terms("\"vendor c\"*") == [["\"vendor c\""]], "the word the star is on")
        #expect(terms("\"vendor co\"*") == [["\"vendor co\"*"]])
        #expect(terms("budget r", prefixLastWord: true) == [["\"budget\""], ["\"r\""]], "typing: one letter in")
        #expect(terms("budget ro", prefixLastWord: true) == [["\"budget\""], ["\"ro\"*"]])
        #expect(terms("x-*") == [["\"x-\""]], "punctuation is not a letter of the prefix")
        #expect(LibrarySearchQuery.Term(text: "a", isPrefix: true).isPrefix == false, "however the term is made")
    }

    /// The window's search-as-you-type: the word under the cursor is a prefix, a finished one is not.
    @Test func theWordBeingTypedIsAPrefix() {
        #expect(terms("budget roll", prefixLastWord: true) == [["\"budget\""], ["\"roll\"*"]])
        #expect(terms("budget roll ", prefixLastWord: true) == [["\"budget\""], ["\"roll\""]], "a space ends the word")
        #expect(terms("\"vendor contract\"", prefixLastWord: true) == [["\"vendor contract\""]], "a closed phrase is finished")
        #expect(terms("budget roll") == [["\"budget\""], ["\"roll\""]], "the MCP server never asks for it")
    }

    /// FTS5 syntax in the text is data: column filters, NEAR, NOT, AND, a caret, parentheses, stars and quotes.
    @Test func ftsSyntaxInTheTextIsInert() {
        #expect(terms("title:budget") == [["\"title:budget\""]])
        #expect(terms("NEAR(a b) AND NOT c") == [["\"NEAR(a\""], ["\"b)\""], ["\"AND\""], ["\"NOT\""], ["\"c\""]])
        #expect(terms("^budget -rollout +x") == [["\"^budget\""], ["\"-rollout\""], ["\"+x\""]])
        #expect(terms("say \"\"hi\"\"") == [["\"say\""], ["\"hi\""]])
        for term in LibrarySearchQuery("a\"b\" \"c\"\"d\" e\"").units.flatMap(\.terms) {
            let inner = term.fts.dropFirst().dropLast(term.isPrefix ? 2 : 1)
            #expect(!inner.contains("\""), "\(term.fts)")
        }
    }

    /// A term with no letter or digit would be an empty FTS phrase: it is dropped, and a query of only such is empty.
    @Test func aTermWithNothingToMatchIsDropped() {
        #expect(terms("budget : * - \"\" \"...\"") == [["\"budget\""]])
        #expect(LibrarySearchQuery("  ").isEmpty)
        #expect(LibrarySearchQuery("* \"\" OR ()").isEmpty)
        #expect(!LibrarySearchQuery("x").isEmpty)
    }

    /// Chinese, Japanese and Thai are written without spaces, so the tokenizer sees a sentence as one word: a term
    /// holding such characters is matched as a substring instead.
    @Test func aTermInAScriptWithoutSpacesIsMatchedBySubstring() {
        for text in ["予算", "かいぎ", "カイギ", "งบประมาณ", "budget予算"] {
            #expect(LibrarySearchQuery(text).units.first?.terms.first?.isSubstring == true, "\(text)")
        }
        for text in ["budget", "café", "Łukasz", "бюджет", "예산", "2026"] {
            #expect(LibrarySearchQuery(text).units.first?.terms.first?.isSubstring == false, "\(text)")
        }
    }
}
