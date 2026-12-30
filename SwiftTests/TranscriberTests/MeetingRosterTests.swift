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
                       declinedByMe: Bool = false, cancelled: Bool = false) -> MeetingRoster.Event {
        MeetingRoster.Event(title: title, start: start.addingTimeInterval(from), end: start.addingTimeInterval(to),
                            isAllDay: allDay, declinedByMe: declinedByMe, isCancelled: cancelled,
                            attendees: attendees, organizer: organizer)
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
        // An organizer who is not among the attendees often only sent the invite: offered by name, not counted.
        let withOrganizer = try #require(MeetingRoster.make(from: event([me, ana], organizer: ben)))
        #expect(withOrganizer.othersCount == 1)
        #expect(withOrganizer.others == ["Ana Sample", "Ben Sample"])
        #expect(withOrganizer.leftOut == 1)
        // The user as the organizer, not among the attendees, is the user.
        let mine = try #require(MeetingRoster.make(from: event([ana, ben], organizer: me)))
        #expect(mine.me == "Pat Example")
        #expect(mine.othersCount == 2)
        #expect(mine.userOnInvite)
    }

    @Test func withNoAddressEntriesAreMatchedByName() throws {
        // Identity nil on both: the organizer listed among the attendees is one person.
        let anaNoURL = Attendee(name: "Ana Sample")
        let roster = try #require(MeetingRoster.make(from: event([me, anaNoURL, ben], organizer: Attendee(name: "ana sample"))))
        #expect(roster.othersCount == 2)
        #expect(roster.leftOut == 0)
    }

    @Test func aPlaceholderURLSharedByGuestsDoesNotMergeThem() throws {
        // Some accounts give every guest the same non-mail URL: it says nothing about who they are.
        let a = Attendee(name: "Ana Sample", identity: "invalid:nomail")
        let b = Attendee(name: "Ben Sample", identity: "invalid:nomail")
        let roster = try #require(MeetingRoster.make(from: event([me, a, b])))
        #expect(roster.othersCount == 2)
        #expect(roster.others == ["Ana Sample", "Ben Sample"])
        // A mailto: without an address is no address either.
        let c = Attendee(name: "Cleo Sample", identity: "mailto:")
        let d = Attendee(name: "Dan Sample", identity: "mailto:")
        #expect(try #require(MeetingRoster.make(from: event([me, c, d]))).othersCount == 2)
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
                    "Otter.ai", "Gong Recorder", "Meeting Bot"].map { Attendee(name: $0) }
        let people = ["Abbott Sample", "Lee Gong", "Robotham Sample", "Jan Bot"].map { Attendee(name: $0) }
        let roster = try #require(MeetingRoster.make(from: event([me] + bots + people)))
        #expect(roster.others == ["Abbott Sample", "Lee Gong", "Robotham Sample", "Jan Bot"])
        #expect(roster.othersCount == 4)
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
        // With no guest marked as the user, the limit is on everyone listed.
        let tenListed = try #require(MeetingRoster.make(from: event(Array(crowd.prefix(10)))))
        #expect(tenListed.othersCount == 9)
        #expect(tenListed.isUsable)
        let elevenListed = try #require(MeetingRoster.make(from: event(crowd)))
        #expect(elevenListed.othersCount == 10)
        #expect(!elevenListed.isUsable)
    }

    @Test func theSummaryHoldsCountsNeverNames() throws {
        let roster = try #require(MeetingRoster.make(from: event([me, ana, ben])))
        #expect(!roster.summary.contains("Ana"))
        #expect(!roster.summary.contains("Pat"))
        #expect(roster.summary.contains("2 other people"))
    }

    // MARK: - Which event

    private var window: DateInterval { DateInterval(start: start, duration: 3600) }

    @Test func theEventCoveringTheRecordingIsChosenNotTheOneInProgressAtItsStart() {
        // Recording 09:58–10:28; a 09:00–10:00 standup and a 10:00–10:30 one-to-one.
        let window = DateInterval(start: start, duration: 30 * 60)
        let standup = event([me, ana, ben], title: "standup", from: -58 * 60, to: 2 * 60)
        let oneToOne = event([me, ana], title: "one to one", from: 2 * 60, to: 32 * 60)
        #expect(MeetingRoster.pick(from: [standup, oneToOne], window: window, sessionName: nil)?.title == "one to one")
        #expect(MeetingRoster.pick(from: [standup], window: window, sessionName: nil) == nil)
    }

    @Test func aRecordingSpanningTwoMeetingsIsNoOnesMeeting() {
        // 60 minutes over two 30-minute meetings, neither named nor the user's alone.
        let first = event([me, ana], title: "first", from: 0, to: 1800)
        let second = event([me, ben], title: "second", from: 1800, to: 3600)
        #expect(MeetingRoster.pick(from: [first, second], window: window, sessionName: nil) == nil)
        #expect(MeetingRoster.pick(from: [first, second], window: window, sessionName: "standup") == nil)
    }

    @Test func ofTwoCoveringEventsTheOneTheUserIsAGuestOfIsChosen() {
        let shared = event([ana, ben], title: "a colleague's block", from: -600, to: 3600)
        let mine = event([me, ana], title: "mine", from: 0, to: 3600)
        #expect(MeetingRoster.pick(from: [shared, mine], window: window, sessionName: nil)?.title == "mine")
        let organized = event([ana], organizer: me, title: "organized", from: 0, to: 3600)
        #expect(MeetingRoster.pick(from: [shared, organized], window: window, sessionName: nil)?.title == "organized")
    }

    @Test func anEndedAllDayCancelledOrDeclinedEventIsNeverChosen() {
        let ended = event([me, ana], from: -3600, to: 0)
        let allDay = event([me, ana], from: -3600, to: 7200, allDay: true)
        let declined = event([me, ana], from: -300, to: 3000, declinedByMe: true)
        let cancelled = event([me, ana], from: -300, to: 3000, cancelled: true)
        #expect(MeetingRoster.pick(from: [ended, allDay, declined, cancelled], window: window, sessionName: nil) == nil)
    }

    @Test func ofTwoCoveringEventsTheOneTheRecordingIsNamedAfterWins() {
        let named = event([me, ana], title: "Ana / Ben: review", from: -600, to: 3600)
        let other = event([me, ben], title: "other", from: 0, to: 3600)
        #expect(MeetingRoster.pick(from: [named, other], window: window, sessionName: "ana ben review")?.title
                == "Ana / Ben: review")
        // Exact, not a prefix: "ana" names neither.
        #expect(MeetingRoster.pick(from: [named, other], window: window, sessionName: "ana") == nil)
        // A name that matches no title, or none: neither is chosen.
        #expect(MeetingRoster.pick(from: [named, other], window: window, sessionName: "standup") == nil)
        #expect(MeetingRoster.pick(from: [named, other], window: window, sessionName: "") == nil)
    }

    @Test func aTitleFittedToTheFileNameLimitStillMatches() {
        let long = String(repeating: "planning ", count: 40)
        let id = SessionRenamer.newSessionId(oldId: "000000", name: long)
        let name = String(id.dropFirst(7))
        #expect(name.count < long.count)
        let named = event([me, ana], title: long, from: -600, to: 3600)
        let other = event([me, ben], title: "other", from: 0, to: 3600)
        #expect(MeetingRoster.pick(from: [named, other], window: window, sessionName: name)?.title == long)
    }

    @Test func anEventMustCoverAQuarterOfTheRecording() {
        let brief = event([me, ana], title: "brief", from: 50 * 60, to: 64 * 60)   // 10 of 60 minutes
        #expect(MeetingRoster.pick(from: [brief], window: window, sessionName: nil) == nil)
        let enough = event([me, ana], title: "enough", from: 45 * 60, to: 75 * 60) // 15 of 60
        #expect(MeetingRoster.pick(from: [enough], window: window, sessionName: nil)?.title == "enough")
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

    @Test func theInviteOffersItsCountWhenItListsMore() {
        #expect(RosterHints.inviteCount(track: "remote", detected: 2, roster: roster(others: 4), stated: false) == 4)
        #expect(RosterHints.countNote(4) == "The calendar invite lists 4 other people. Not everyone invited joins.")
        #expect(RosterHints.countNote(1) == "The calendar invite lists 1 other person. Not everyone invited joins.")
        #expect(RosterHints.countButton(4) == "Invite lists 4: use 4")
    }

    @Test func neverFewerThanTheVoicesFound() {
        #expect(RosterHints.inviteCount(track: "remote", detected: 3, roster: roster(others: 2), stated: false) == nil)
        #expect(RosterHints.inviteCount(track: "remote", detected: 3, roster: roster(others: 3), stated: false) == nil)
    }

    @Test func theMicsSideIsLeftAsFound() {
        #expect(RosterHints.inviteCount(track: "local", detected: 1, roster: roster(others: 4), stated: false) == nil)
    }

    @Test func aCountAReDetectStatedStands() {
        #expect(RosterHints.inviteCount(track: "remote", detected: 2, roster: roster(others: 4), stated: true) == nil)
    }

    @Test func noRosterOrABroadcastOffersNoCount() {
        #expect(RosterHints.inviteCount(track: "remote", detected: 2, roster: nil, stated: false) == nil)
        #expect(RosterHints.inviteCount(track: "remote", detected: 2, roster: roster(others: 11), stated: false) == nil)
        #expect(RosterHints.inviteCount(track: "remote", detected: 0, roster: roster(others: 1), stated: false) == 1)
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
