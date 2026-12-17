import Foundation
import Testing
@testable import TranscriberCore

/// When the summary's suggested title may name a recording (zero-setup summaries, §4.5, owner question 1):
/// only an empty or a one-click "<App> call" name, never one the user or the calendar gave, and only a
/// title the transcript backs.
@Suite struct SuggestedTitlePolicyTests {

    private static let words = SuggestedTitlePolicy.transcriptWords([
        SummarySegment(start: 0, end: 5, speaker: "Alice", text: "The vendor contract needs signing before the launch."),
        SummarySegment(start: 5, end: 9, speaker: "Bob", text: "Then the launch date moves to March."),
    ])

    private static func adopt(_ current: String, _ suggested: String = "Vendor contract and launch date",
                              origin: SuggestedTitlePolicy.NameOrigin = .appDefault,
                              namedInDialog: Bool = false, setting: SummaryNamingMode = .on) -> String? {
        SuggestedTitlePolicy.adopt(currentName: current, nameOrigin: origin, suggested: suggested,
                                   namedInDialog: namedInDialog, transcriptWords: words, setting: setting)
    }

    @Test(arguments: [SuggestedTitlePolicy.NameOrigin.typed, .calendar])
    func aTypedOrCalendarNameThatReadsLikeTheDefaultIsKept(origin: SuggestedTitlePolicy.NameOrigin) {
        #expect(Self.adopt("Zoom call", origin: origin) == nil)
    }

    @Test func theAppDefaultIsComparedTrimmed() {
        #expect(Self.adopt("  Zoom call ", origin: .appDefault) == "Vendor contract and launch date")
    }

    @Test(arguments: [SuggestedTitlePolicy.NameOrigin.typed, .calendar, .appDefault])
    func anEmptyNameIsNamedWhateverItsOrigin(origin: SuggestedTitlePolicy.NameOrigin) {
        #expect(Self.adopt(" ", origin: origin) == "Vendor contract and launch date")
    }

    // MARK: - which names may be replaced

    @Test func anEmptyNameIsNamed() {
        #expect(Self.adopt("") == "Vendor contract and launch date")
        #expect(Self.adopt("   ") == "Vendor contract and launch date")
    }

    @Test func everyOneClickAppCallNameIsNamed() {
        for app in MeetingApps.supportedDisplayNames {
            #expect(Self.adopt("\(app) call") == "Vendor contract and launch date", "\(app) call")
        }
    }

    @Test(arguments: ["Weekly sync with Bob", "Zoom call with Bob", "zoom call", "Call", "FaceTime call", "Zoom  call", "Zoom call."])
    func aTypedOrCalendarNameIsKept(name: String) {
        #expect(Self.adopt(name) == nil)
    }

    @Test func aNameGivenInTheDialogIsKept() {
        #expect(Self.adopt("", namedInDialog: true) == nil)
        #expect(Self.adopt("Zoom call", namedInDialog: true) == nil)
    }

    @Test func theSettingOffNamesNothing() {
        #expect(Self.adopt("", setting: .off) == nil)
    }

    // MARK: - which titles may be used

    @Test func theTitleIsTrimmed() {
        #expect(Self.adopt("", "  Vendor contract and launch date \n") == "Vendor contract and launch date")
    }

    @Test(arguments: ["Meeting", "call", "Sync.", "Untitled", "Meeting notes"])
    func aBareGenericTitleIsRejected(title: String) {
        #expect(Self.adopt("", title) == nil)
    }

    @Test(arguments: ["Meeting", "Call", "Meeting notes", "Catch-up"])
    func aGenericTitleIsRejectedEvenWhenTheTranscriptSaysIt(title: String) {
        let words = SuggestedTitlePolicy.transcriptWords([
            SummarySegment(start: 0, end: 5, speaker: "Alice", text: "This meeting is a call to catch up; take notes."),
        ])
        #expect(SuggestedTitlePolicy.adopt(currentName: "", nameOrigin: .appDefault, suggested: title, namedInDialog: false,
                                           transcriptWords: words, setting: .on) == nil)
    }

    @Test func anUngroundedTitleIsRejected() {
        #expect(Self.adopt("", "Quarterly hiring freeze discussion") == nil)
    }

    @Test func aTitleHalfGroundedIsAccepted() {
        // "vendor", "launch" occur; "budget", "review" do not: half of the 4+ letter words, accepted.
        #expect(Self.adopt("", "Vendor launch budget review") == "Vendor launch budget review")
    }

    @Test func aTitleWithNoLongWordCannotBeGroundedAndIsRejected() {
        #expect(Self.adopt("", "Q3 OKR") == nil)
    }

    @Test func anOverLongTitleIsRejected() {
        let long = "Vendor contract and launch date and the vendor contract and launch date"
        #expect(long.count > SuggestedTitlePolicy.maxLength)
        #expect(Self.adopt("", long) == nil)
    }

    @Test func aMultiLineTitleIsRejected() {
        #expect(Self.adopt("", "Vendor contract\nand launch date") == nil)
    }

    @Test func anEmptyTitleIsRejected() {
        #expect(Self.adopt("", "  ") == nil)
    }
}
