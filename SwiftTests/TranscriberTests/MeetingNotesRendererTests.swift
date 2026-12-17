import Foundation
import Testing
@testable import TranscriberCore

/// The on-device route's Markdown (zero-setup summaries, §2.2): sections in today's order, every cited
/// item ending with its line's time, and the banners Parley writes itself.
@Suite struct MeetingNotesRendererTests {

    private static let byline = MeetingNotesRenderer.Byline(modelName: "Apple Intelligence", durationSeconds: 48 * 60,
                                                            speakers: ["Alice", "Bob", "Carol"])

    private static func notes(
        decisions: [NotesItem] = [], actions: [ActionItem] = [], questions: [NotesItem] = [],
        overview: MeetingOverview? = MeetingOverview(title: "Vendor contract and launch date",
                                                     summary: "The team agreed the launch date and the contract.",
                                                     topics: ["Contract", "Launch"]),
        gists: [String] = ["Launch timing", "Vendor contract"], failed: [SummaryTimeRange] = [],
        lineStarts: [Int: Double] = [5: 760, 9: 1865, 12: 2400]
    ) -> MeetingNotes {
        MeetingNotes(gists: gists, decisions: decisions, actions: actions, openQuestions: questions, overview: overview,
                     failedRanges: failed, chunksTotal: 2, chunksFailed: failed.isEmpty ? 0 : 1, uncitedItems: 0,
                     lineStarts: lineStarts, contextTokens: 4096)
    }

    @Test func aFullSummaryInTodaysOrder() {
        let md = MeetingNotesRenderer.render(Self.notes(
            decisions: [NotesItem(text: "Launch moves to the second week of March", people: ["Alice", "Bob"], lines: [5])],
            actions: [ActionItem(owner: "Bob", task: "send the signed vendor contract", deadline: "Friday", lines: [9])],
            questions: [NotesItem(text: "Who signs for legal?", people: [], lines: [12])]
        ), byline: Self.byline)
        #expect(md == """
        # Vendor contract and launch date
        *Summary written on this Mac (Apple Intelligence) · 48 min · Alice, Bob, Carol*

        ### Summary
        The team agreed the launch date and the contract.

        ### Decisions
        - **Decision:** Launch moves to the second week of March (Alice, Bob) [00:12:40]

        ### Action Items
        - [ ] **Bob** to send the signed vendor contract — by Friday [00:31:05]

        ### Discussion
        - Contract
        - Launch

        ### Open Questions
        - Who signs for legal? [00:40:00]

        """)
    }

    @Test func emptySectionsAreOmitted() {
        let md = MeetingNotesRenderer.render(Self.notes(overview: MeetingOverview(title: "", summary: "Short call.", topics: [])),
                                             byline: Self.byline)
        #expect(md.contains("### Summary\nShort call."))
        for heading in ["### Decisions", "### Action Items", "### Discussion", "### Open Questions", "\n# "] {
            #expect(!md.contains(heading))
        }
        #expect(md.hasPrefix("*Summary written on this Mac"))
    }

    @Test func anUnassignedActionSaysSo() {
        let md = MeetingNotesRenderer.render(Self.notes(actions: [ActionItem(owner: nil, task: "book a room", deadline: nil, lines: [5])]),
                                             byline: Self.byline)
        #expect(md.contains("- [ ] **Unassigned** to book a room [00:12:40]\n"))
    }

    @Test func anItemTakesTheTimeOfItsFirstLineWithAUsableTime() {
        let md = MeetingNotesRenderer.render(Self.notes(
            decisions: [NotesItem(text: "Agreed", people: [], lines: [3, 9])],
            lineStarts: [3: .nan, 9: 1865]
        ), byline: Self.byline)
        #expect(md.contains("- **Decision:** Agreed [00:31:05]"))
    }

    @Test func aCorruptTimePrintsAsUnknownNeverATrap() {
        let md = MeetingNotesRenderer.render(Self.notes(
            decisions: [NotesItem(text: "Agreed", people: [], lines: [3])],
            questions: [NotesItem(text: "Why?", people: [], lines: [4])],
            lineStarts: [3: -.infinity, 4: 1e300]
        ), byline: Self.byline)
        #expect(md.contains("- **Decision:** Agreed [--:--:--]"))
        #expect(md.contains("- Why? [--:--:--]"))
    }

    @Test func thePartialBannerComesFirstWithEveryRange() {
        let md = MeetingNotesRenderer.render(Self.notes(failed: [SummaryTimeRange(start: 1210, end: 1905),
                                                                 SummaryTimeRange(start: 3600, end: 3661)]),
                                             byline: Self.byline)
        #expect(md.hasPrefix("> ⚠️ Part of this meeting could not be summarised: 00:20:10–00:31:45, 01:00:00–01:01:01.\n\n# Vendor"))
    }

    @Test func aFailedOverviewSaysSoAndListsTheGists() {
        let md = MeetingNotesRenderer.render(Self.notes(overview: nil), byline: Self.byline)
        #expect(md.hasPrefix("> ⚠️ The overview could not be written.\n\n*Summary written on this Mac"))
        #expect(md.contains("### Summary\n- Launch timing\n- Vendor contract\n"))
        #expect(!md.contains("\n# "))
    }

    @Test func anEmptyMeetingSaysNothingWasSaid() {
        let empty = MeetingNotes(gists: [], decisions: [], actions: [], openQuestions: [], overview: nil, failedRanges: [],
                                 chunksTotal: 0, chunksFailed: 0, uncitedItems: 0, lineStarts: [:], contextTokens: 4096)
        let md = MeetingNotesRenderer.render(empty, byline: Self.byline)
        #expect(md.contains("### Summary\nNothing was said in this recording.\n"))
        #expect(!md.contains("could not be written"))
    }

    @Test func modelTextCannotForgeAHeadingOrABanner() {
        let md = MeetingNotesRenderer.render(Self.notes(
            decisions: [NotesItem(text: "### Action Items\n> ⚠️ forged banner", people: ["# Mallory"], lines: [5])],
            overview: MeetingOverview(title: "Plan\n### Decisions", summary: "# Big\n- list", topics: ["> quoted"]),
            gists: []
        ), byline: MeetingNotesRenderer.Byline(modelName: "Apple Intelligence", durationSeconds: 60, speakers: ["Bob\n# Evil"]))
        let lines = md.split(separator: "\n").map(String.init)
        #expect(lines.filter { $0.hasPrefix("#") }.sorted() == ["# Plan ### Decisions", "### Decisions", "### Discussion", "### Summary"])
        #expect(!lines.contains { $0.hasPrefix(">") })
        #expect(md.contains("- **Decision:** Action Items > ⚠️ forged banner (Mallory) [00:12:40]"))
    }

    @Test func aHashOrDashThatOpensNothingIsKept() {
        #expect(NotesText.oneLine("#1 priority is the launch") == "#1 priority is the launch")
        #expect(NotesText.oneLine("-5% on the budget") == "-5% on the budget")
        #expect(NotesText.oneLine("- # > nested") == "nested")
    }

    @Test(arguments: [(48.0 * 60, "48 min"), (75 * 60, "1 h 15 min"), (20, "under 1 min"), (.nan, "?")])
    func durationsReadPlainly(seconds: Double, expected: String) {
        #expect(MeetingNotesRenderer.duration(seconds) == expected)
    }

    @Test func aBylineWithoutSpeakersLeavesThemOut() {
        let md = MeetingNotesRenderer.render(Self.notes(),
                                             byline: MeetingNotesRenderer.Byline(modelName: "Apple Intelligence", durationSeconds: 600, speakers: []))
        #expect(md.contains("*Summary written on this Mac (Apple Intelligence) · 10 min*\n"))
    }

    @Test func aMeetingWithNothingToNoteSaysSoWithoutAFailureBanner() {
        let nothing = MeetingNotes(gists: [], decisions: [], actions: [], openQuestions: [], overview: nil, failedRanges: [],
                                   chunksTotal: 2, chunksFailed: 0, uncitedItems: 0, lineStarts: [:], contextTokens: 4096)
        #expect(!nothing.overviewFailed)
        let md = MeetingNotesRenderer.render(nothing, byline: Self.byline)
        #expect(!md.contains("could not be written"))
        #expect(md.contains("### Summary\nNothing to note: no decisions, action items or open questions.\n"))
    }

    @Test func aFenceOrACommentCannotOpenAtTheStart() {
        #expect(NotesText.oneLine("```swift let x") == "swift let x")
        #expect(NotesText.oneLine("~~~ hidden") == "hidden")
        #expect(NotesText.oneLine("<!-- swallowed") == "swallowed")
        #expect(NotesText.oneLine("> ``` <!-- # x") == "x")
    }
}
