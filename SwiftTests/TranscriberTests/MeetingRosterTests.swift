import Foundation
import Testing
@testable import TranscriberCore

/// Who the calendar invite says is on the call (#408): the roster, the event it comes from, and what the rename dialog
/// does with it. Synthetic names only.
struct MeetingRosterTests {
    typealias Attendee = MeetingRoster.Attendee

    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func event(_ attendees: [Attendee], organizer: Attendee? = nil, title: String? = "weekly sync",
                       from: TimeInterval = -300, to: TimeInterval = 3300, allDay: Bool = false,
                       declinedByMe: Bool = false) -> MeetingRoster.Event {
        MeetingRoster.Event(title: title, start: start.addingTimeInterval(from), end: start.addingTimeInterval(to),
                            isAllDay: allDay, declinedByMe: declinedByMe, attendees: attendees, organizer: organizer)
    }

    private let me = Attendee(name: "Pat Example", identity: "mailto:pat@example.test", isCurrentUser: true)
    private let ana = Attendee(name: "Ana Sample", identity: "mailto:ana@example.test")
    private let ben = Attendee(name: "Ben Sample", identity: "mailto:ben@example.test")

    // MARK: - The roster

    @Test func theOtherSideIsEveryGuestButTheUser() throws {
        let roster = try #require(MeetingRoster.make(from: event([me, ana, ben])))
        #expect(roster.me == "Pat Example")
        #expect(roster.others == ["Ana Sample", "Ben Sample"])
        #expect(roster.othersCount == 2)
        #expect(roster.leftOut == 0)
    }

    @Test func anEventWithNobodyElseGivesNoRoster() {
        #expect(MeetingRoster.make(from: event([])) == nil)
        #expect(MeetingRoster.make(from: event([me])) == nil)
        #expect(MeetingRoster.make(from: event([me], organizer: me)) == nil)
    }

    @Test func theOrganizerCountsOnceWhenAlsoAnAttendee() throws {
        let roster = try #require(MeetingRoster.make(from: event([me, ana], organizer: ana)))
        #expect(roster.othersCount == 1)
        #expect(roster.others == ["Ana Sample"])
        // An organizer who is not among the attendees is a guest too.
        let withOrganizer = try #require(MeetingRoster.make(from: event([me, ana], organizer: ben)))
        #expect(withOrganizer.othersCount == 2)
        #expect(withOrganizer.others == ["Ana Sample", "Ben Sample"])
    }

    @Test func declinedRoomsGroupsAndNonParticipantsAreLeftOut() throws {
        let declined = Attendee(name: "Cleo Sample", response: .declined)
        let room = Attendee(name: "Room 4.01", kind: .room)
        let resource = Attendee(name: "Projector", kind: .resource)
        let group = Attendee(name: "Team list", kind: .group)
        let fyi = Attendee(name: "Dan Sample", role: .nonParticipant)
        let roster = try #require(MeetingRoster.make(from: event([me, ana, declined, room, resource, group, fyi])))
        #expect(roster.othersCount == 1)
        #expect(roster.others == ["Ana Sample"])
        #expect(roster.leftOut == 5)
    }

    @Test func pendingTentativeOptionalAndUnknownKindStillCount() throws {
        let pending = Attendee(name: "Cleo Sample", response: .pending)
        let tentative = Attendee(name: "Dan Sample", response: .tentative, role: .optional)
        let unknown = Attendee(name: "Eve Sample", kind: .unknown, response: .unknown)
        let roster = try #require(MeetingRoster.make(from: event([me, pending, tentative, unknown])))
        #expect(roster.othersCount == 3)
    }

    @Test func noteTakersAreLeftOutButNamesThatOnlyContainAMarkerAreNot() throws {
        let bots = ["Fireflies.ai Notetaker", "Read.ai meeting notes", "tl;dv recorder", "Ana's Note Taker", "Zoom Bot",
                    "Otter.ai", "Gong Recorder"].map { Attendee(name: $0) }
        let people = ["Abbott Sample", "Lee Gong", "Robotham Sample"].map { Attendee(name: $0) }
        let roster = try #require(MeetingRoster.make(from: event([me] + bots + people)))
        #expect(roster.others == ["Abbott Sample", "Lee Gong", "Robotham Sample"])
        #expect(roster.othersCount == 3)
        #expect(roster.leftOut == bots.count)
    }

    @Test func anUnnamedGuestCountsButIsNeverOffered() throws {
        let unnamed = Attendee(name: nil, identity: "mailto:x@example.test")
        let email = Attendee(name: "cleo@example.test", identity: "mailto:cleo@example.test")
        let mailto = Attendee(name: "mailto:dan@example.test")
        let roster = try #require(MeetingRoster.make(from: event([me, unnamed, email, mailto, ana])))
        #expect(roster.othersCount == 4)
        #expect(roster.others == ["Ana Sample"])
    }

    @Test func namesAreTidiedAndOfferedOnce() throws {
        let messy = Attendee(name: "  Ana \n  Sample\u{0007} ", identity: "a")
        let again = Attendee(name: "ána sample", identity: "b")
        let long = Attendee(name: String(repeating: "x", count: 100), identity: "c")
        let roster = try #require(MeetingRoster.make(from: event([me, messy, again, long])))
        #expect(roster.others == ["Ana Sample", String(repeating: "x", count: 64)])
        // Two entries, one name: two people for the count (two guests can share a name), one button.
        #expect(roster.othersCount == 3)
    }

    @Test func theUsersOwnNameIsNeverOfferedForTheOtherSide() throws {
        let twin = Attendee(name: "Pat Example", identity: "mailto:pat@other.test")
        let roster = try #require(MeetingRoster.make(from: event([me, twin, ana])))
        #expect(roster.others == ["Ana Sample"])
    }

    @Test func withNoGuestMarkedAsTheUserOneOfThemIsTakenToBeThem() throws {
        // Invited through a group or an alias: EventKit marks nobody as the current user.
        let roster = try #require(MeetingRoster.make(from: event([ana, ben])))
        #expect(roster.me == nil)
        #expect(roster.othersCount == 1)
        #expect(roster.others == ["Ana Sample", "Ben Sample"])
        #expect(MeetingRoster.make(from: event([ana])) == nil)
    }

    @Test func aBroadcastInviteIsNotUsable() throws {
        let crowd = (1...11).map { Attendee(name: "Guest \($0)", identity: "g\($0)") }
        let roster = try #require(MeetingRoster.make(from: event([me] + crowd)))
        #expect(roster.othersCount == 11)
        #expect(!roster.isUsable)
        let ten = try #require(MeetingRoster.make(from: event([me] + crowd.prefix(10))))
        #expect(ten.isUsable)
    }

    @Test func theSummaryHoldsCountsNeverNames() throws {
        let roster = try #require(MeetingRoster.make(from: event([me, ana, ben])))
        #expect(!roster.summary.contains("Ana"))
        #expect(!roster.summary.contains("Pat"))
        #expect(roster.summary.contains("2 other people"))
    }

    // MARK: - Which event

    private var window: DateInterval { DateInterval(start: start, duration: 3600) }

    @Test func theEventInProgressAtTheStartThatStartedLastIsChosen() {
        let early = event([me, ana], title: "early", from: -3600, to: 1800)
        let later = event([me, ben], title: "later", from: -600, to: 1800)
        #expect(MeetingRoster.pick(from: [early, later], window: window, sessionName: nil)?.title == "later")
    }

    @Test func anEventStartingWithinTheLookaheadIsChosenWhenNoneIsInProgress() {
        let soon = event([me, ana], title: "soon", from: 300, to: 3600)
        let tooLate = event([me, ben], title: "too late", from: 11 * 60, to: 3600)
        #expect(MeetingRoster.pick(from: [tooLate, soon], window: window, sessionName: nil)?.title == "soon")
        #expect(MeetingRoster.pick(from: [tooLate], window: window, sessionName: nil) == nil)
    }

    @Test func anEndedAllDayOrDeclinedEventIsNeverChosen() {
        let ended = event([me, ana], from: -3600, to: 0)
        let allDay = event([me, ana], from: -3600, to: 7200, allDay: true)
        let declined = event([me, ana], from: -300, to: 3000, declinedByMe: true)
        #expect(MeetingRoster.pick(from: [ended, allDay, declined], window: window, sessionName: nil) == nil)
    }

    @Test func theEventTheRecordingIsNamedAfterWinsOverTheRule() {
        let named = event([me, ana], title: "Ana / Ben: review", from: -3600, to: 1800)
        let later = event([me, ben], title: "other", from: -600, to: 1800)
        #expect(MeetingRoster.pick(from: [named, later], window: window, sessionName: "ana ben review")?.title
                == "Ana / Ben: review")
        // A name that matches no title: the rule decides.
        #expect(MeetingRoster.pick(from: [named, later], window: window, sessionName: "standup")?.title == "other")
        // An unnamed recording: the rule decides.
        #expect(MeetingRoster.pick(from: [named, later], window: window, sessionName: "")?.title == "other")
    }

    @Test func theNamedEventMustStillFitTheRecordingsStart() {
        let yesterday = event([me, ana], title: "weekly sync", from: -86_400, to: -82_800)
        #expect(MeetingRoster.pick(from: [yesterday], window: window, sessionName: "weekly sync") == nil)
    }

    // MARK: - The recording's span

    @Test func theWindowRunsFromRecordedAtToTheLastLine() throws {
        let json: [String: Any] = [
            "metadata": ["recorded_at": "2027-01-15T09:30:00Z"],
            "segments": [["end": 12.0], ["end": 1800.5], ["end": Double.nan]],
        ]
        let window = try #require(MeetingRoster.recordingWindow(json: json))
        #expect(window.start == ISO8601DateFormatter().date(from: "2027-01-15T09:30:00Z"))
        #expect(window.duration == 1800.5)
    }

    @Test func aShortOrEmptyRecordingStillSpansAMinute() throws {
        let json: [String: Any] = ["metadata": ["recorded_at": "2027-01-15T09:30:00Z"], "segments": []]
        #expect(try #require(MeetingRoster.recordingWindow(json: json)).duration == 60)
    }

    @Test func anImportOrATranscriptWithoutRecordedAtHasNoWindow() {
        #expect(MeetingRoster.recordingWindow(json: [
            "metadata": ["recorded_at": "2027-01-15T09:30:00Z", "import": ["source_name": "x.m4a"]],
        ]) == nil)
        #expect(MeetingRoster.recordingWindow(json: ["metadata": [String: Any]()]) == nil)
        #expect(MeetingRoster.recordingWindow(json: ["metadata": ["recorded_at": "not a date"]]) == nil)
        #expect(MeetingRoster.recordingWindow(json: [:]) == nil)
    }

    // MARK: - The count

    private func roster(others: Int) -> MeetingRoster {
        MeetingRoster(me: "Pat Example", others: (1...max(others, 1)).map { "Guest \($0)" }, othersCount: others, leftOut: 0)
    }

    @Test func theOtherSidesCountStartsAtTheInviteWhenItListsMore() {
        #expect(RosterHints.countPrefill(track: "remote", detected: 2, roster: roster(others: 4), stated: false) == 4)
        #expect(RosterHints.countNote(track: "remote", detected: 2, roster: roster(others: 4), stated: false)
                == "The calendar invite lists 4 other people, so the count starts at 4. Not everyone invited joins: "
                    + "lower it if fewer spoke.")
    }

    @Test func neverFewerThanTheVoicesFound() {
        #expect(RosterHints.countPrefill(track: "remote", detected: 3, roster: roster(others: 2), stated: false) == 3)
        #expect(RosterHints.countPrefill(track: "remote", detected: 3, roster: roster(others: 3), stated: false) == 3)
        #expect(RosterHints.countNote(track: "remote", detected: 3, roster: roster(others: 3), stated: false) == nil)
    }

    @Test func theMicsSideIsLeftAsFound() {
        #expect(RosterHints.countPrefill(track: "local", detected: 1, roster: roster(others: 4), stated: false) == 1)
        #expect(RosterHints.countNote(track: "local", detected: 1, roster: roster(others: 4), stated: false) == nil)
    }

    @Test func aCountAReDetectStatedStands() {
        #expect(RosterHints.countPrefill(track: "remote", detected: 2, roster: roster(others: 4), stated: true) == 2)
        #expect(RosterHints.countNote(track: "remote", detected: 2, roster: roster(others: 4), stated: true) == nil)
    }

    @Test func noRosterOrABroadcastChangesNothing() {
        #expect(RosterHints.countPrefill(track: "remote", detected: 2, roster: nil, stated: false) == 2)
        #expect(RosterHints.countPrefill(track: "remote", detected: 2, roster: roster(others: 11), stated: false) == 2)
        #expect(RosterHints.countNote(track: "remote", detected: 1, roster: roster(others: 1), stated: false) == nil)
    }

    @Test func theNoteCountsInTheRightNumber() {
        let one = MeetingRoster(me: nil, others: [], othersCount: 2, leftOut: 0)
        #expect(RosterHints.countNote(track: "remote", detected: 1, roster: one, stated: false)?
            .hasPrefix("The calendar invite lists 2 other people") == true)
        let note = RosterHints.countNote(track: "remote", detected: 0, roster: MeetingRoster(
            me: nil, others: [], othersCount: 1, leftOut: 0), stated: false)
        #expect(note?.hasPrefix("The calendar invite lists 1 other person,") == true)
    }

    // MARK: - The names

    private let invite = MeetingRoster(me: "Pat Example", others: ["Ana Sample", "Ben Sample"], othersCount: 2, leftOut: 0)

    @Test func theOtherSidesCardsOfferTheGuestsAndTheMicsTheUser() {
        #expect(RosterHints.suggestions(forRow: "Remote Speaker 1", field: "Remote Speaker 1", track: "remote",
                                        roster: invite, fields: [], isEchoRow: false) == ["Ana Sample", "Ben Sample"])
        #expect(RosterHints.suggestions(forRow: "Local Speaker 1", field: "", track: "local",
                                        roster: invite, fields: [], isEchoRow: false) == ["Pat Example"])
    }

    @Test func aNameAlreadyInAFieldIsNotOfferedAgain() {
        #expect(RosterHints.suggestions(forRow: "Remote Speaker 2", field: "Remote Speaker 2", track: "remote",
                                        roster: invite, fields: ["ana sample ", "Remote Speaker 2"], isEchoRow: false)
                == ["Ben Sample"])
    }

    @Test func aNamedCardOffersNothing() {
        #expect(RosterHints.suggestions(forRow: "Remote Speaker 1", field: "Cleo", track: "remote",
                                        roster: invite, fields: ["Cleo"], isEchoRow: false).isEmpty)
    }

    @Test func anEchoVoiceOrTheUnattributedRowOffersNothing() {
        #expect(RosterHints.suggestions(forRow: "Local Speaker 2", field: "Local Speaker 2", track: "local",
                                        roster: invite, fields: [], isEchoRow: true).isEmpty)
        let unattributed = SpeakerAssignment.unattributedLabel(source: "remote")
        #expect(RosterHints.suggestions(forRow: unattributed, field: unattributed, track: "remote",
                                        roster: invite, fields: [], isEchoRow: false).isEmpty)
    }

    @Test func noRosterABroadcastOrNoOwnNameOffersNothing() {
        #expect(RosterHints.suggestions(forRow: "Remote Speaker 1", field: "", track: "remote",
                                        roster: nil, fields: [], isEchoRow: false).isEmpty)
        let crowd = MeetingRoster(me: "Pat Example", others: ["Ana Sample"], othersCount: 11, leftOut: 0)
        #expect(RosterHints.suggestions(forRow: "Remote Speaker 1", field: "", track: "remote",
                                        roster: crowd, fields: [], isEchoRow: false).isEmpty)
        let anonymous = MeetingRoster(me: nil, others: ["Ana Sample"], othersCount: 1, leftOut: 0)
        #expect(RosterHints.suggestions(forRow: "Local Speaker 1", field: "", track: "local",
                                        roster: anonymous, fields: [], isEchoRow: false).isEmpty)
    }
}
