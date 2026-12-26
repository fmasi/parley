import Foundation

/// Who the calendar says is on a call (#408, option 1): the invite's guests, read from EventKit when the rename dialog
/// opens, never stored. It aims two things the user still decides: the other side's re-detect count starts at the people
/// the invite lists there (never below the voices found, never once a re-detect stated a count), and the invite's names
/// are offered on the speaker cards as buttons, never filled in. An invite is not a list of who joined: people decline
/// in person, forward it, or join uninvited, so every line that uses it says it comes from the invite.
///
/// Nothing here leaves the Mac or reaches a file: the roster lives in the dialog's memory only. Names are `.private` in
/// logs; only counts are `.public` (`summary`).
public struct MeetingRoster: Equatable, Sendable {
    /// One guest as EventKit holds it, mapped by the app (`EKParticipant` cannot be built in a test).
    public struct Attendee: Equatable, Sendable {
        public enum Kind: Equatable, Sendable { case person, room, resource, group, unknown }
        public enum Response: Equatable, Sendable { case accepted, tentative, pending, declined, unknown }
        public enum Role: Equatable, Sendable { case required, optional, chair, nonParticipant, unknown }

        /// The name as the calendar holds it; nil or empty when it has none.
        public let name: String?
        /// An opaque identity for telling the organizer and the same guest apart (the participant's URL); used for
        /// that only, in memory, never shown, logged or kept.
        public let identity: String?
        public let isCurrentUser: Bool
        public let kind: Kind
        public let response: Response
        public let role: Role

        public init(name: String?, identity: String? = nil, isCurrentUser: Bool = false, kind: Kind = .person,
                    response: Response = .accepted, role: Role = .required) {
            self.name = name
            self.identity = identity
            self.isCurrentUser = isCurrentUser
            self.kind = kind
            self.response = response
            self.role = role
        }
    }

    /// One calendar event as the roster needs it.
    public struct Event: Equatable, Sendable {
        public let title: String?
        public let start: Date
        public let end: Date
        public let isAllDay: Bool
        /// The user declined the event (their own attendee entry says so).
        public let declinedByMe: Bool
        /// The event was cancelled (`EKEvent.status == .canceled`): it stays in the calendar, nobody meets.
        public let isCancelled: Bool
        public let attendees: [Attendee]
        public let organizer: Attendee?

        public init(title: String?, start: Date, end: Date, isAllDay: Bool = false, declinedByMe: Bool = false,
                    isCancelled: Bool = false, attendees: [Attendee], organizer: Attendee? = nil) {
            self.title = title
            self.start = start
            self.end = end
            self.isAllDay = isAllDay
            self.declinedByMe = declinedByMe
            self.isCancelled = isCancelled
            self.attendees = attendees
            self.organizer = organizer
        }
    }

    /// The user's own name on the invite, when one guest is marked as them and has a name.
    public let me: String?
    /// The other side's named guests, in invite order, each once (folded), emails and note-takers left out.
    public let others: [String]
    /// The people the invite lists on the other side, named or not. When no guest is marked as the user (invited
    /// through a group or an alias), one of the people is taken to be them: the count is then one less, never more.
    public let othersCount: Int
    /// Guests left out of the count: declined, note-takers, rooms and resources, groups, not participants, and an
    /// organizer who is not among the attendees (offered by name, not counted: organizers often only send the invite).
    public let leftOut: Int
    /// Whether a guest is marked as the user. When none is, the user is taken to be among the people listed, so the
    /// broadcast limit is on everyone listed.
    public let userOnInvite: Bool

    /// The most people on the other side the roster aims a count or offers names for (#408). Above it the invite is a
    /// broadcast (an all-hands, a webinar), not a list of who will speak: nothing is offered.
    public static let maxOthers = 10

    public init(me: String?, others: [String], othersCount: Int, leftOut: Int, userOnInvite: Bool = true) {
        self.me = me
        self.others = others
        self.othersCount = othersCount
        self.leftOut = leftOut
        self.userOnInvite = userOnInvite
    }

    /// Whether the invite is small enough to aim a count and offer names: at most `maxOthers` on the other side, or, with
    /// no guest marked as the user, at most `maxOthers` people listed.
    public var isUsable: Bool {
        othersCount >= 1 && (userOnInvite ? othersCount : othersCount + 1) <= Self.maxOthers
    }

    /// For the unified log: counts only, never a name (`.public`).
    public var summary: String {
        var text = "\(othersCount) other \(othersCount == 1 ? "person" : "people") on the invite (\(others.count) named), "
            + "\(leftOut) left out, own name \(me == nil ? "not known" : "known")"
        if !isUsable { text += "; too many to offer anything" }
        return text
    }

    // MARK: - Building

    /// The roster an event's guests give; nil when it lists nobody on the other side (a block in the user's own
    /// calendar, a call with no guests).
    public static func make(from event: Event) -> MeetingRoster? {
        var seen = Set<String>()
        var people: [Attendee] = []
        var leftOut = 0
        for guest in event.attendees where seen.insert(dedupeKey(guest) ?? UUID().uuidString).inserted {
            if counts(guest) { people.append(guest) } else { leftOut += 1 }
        }
        // The organizer is often among the attendees too (then seen above). One who is not counts only as the user: an
        // organizer who is someone else often only sends the invite, so their name is offered but not counted.
        var namedOnly: [Attendee] = []
        if let organizer = event.organizer, seen.insert(dedupeKey(organizer) ?? UUID().uuidString).inserted {
            if counts(organizer) && organizer.isCurrentUser {
                people.append(organizer)
            } else {
                leftOut += 1
                if counts(organizer) { namedOnly.append(organizer) }
            }
        }
        let mine = people.first(where: \.isCurrentUser)
        let otherPeople = people.filter { !$0.isCurrentUser }
        // No guest marked as the user, who is recording, so is presumably one of them: one fewer, never one more.
        let othersCount = mine == nil ? max(0, people.count - 1) : otherPeople.count
        guard othersCount > 0 else { return nil }
        var named: [String] = []
        var namedFolds = Set<String>()
        let myName = mine.flatMap { displayName($0.name) }
        for guest in otherPeople + namedOnly {
            guard let name = displayName(guest.name), namedFolds.insert(fold(name)).inserted else { continue }
            // The user's own name is never offered for the other side.
            if let myName, fold(myName) == fold(name) { continue }
            named.append(name)
        }
        return MeetingRoster(me: myName, others: named, othersCount: othersCount, leftOut: leftOut,
                             userOnInvite: mine != nil)
    }

    /// What tells two entries for one guest apart: a `mailto:` address is the guest; any other URL (a placeholder some
    /// accounts give every guest) only together with the name; no URL, the name. nil when there is neither (never
    /// merged with anyone).
    static func dedupeKey(_ guest: Attendee) -> String? {
        let name = displayName(guest.name).map(fold)
        if let identity = guest.identity?.lowercased(), identity.hasPrefix("mailto:") {
            let address = identity.dropFirst("mailto:".count)
            if let at = address.firstIndex(of: "@"), at != address.startIndex, address.index(after: at) != address.endIndex {
                return "mail:" + address
            }
        }
        guard let name else { return nil }
        return "name:" + (guest.identity?.lowercased() ?? "") + "|" + name
    }

    /// Whether a guest counts as a person expected on the call.
    static func counts(_ guest: Attendee) -> Bool {
        guard guest.kind == .person || guest.kind == .unknown else { return false }
        guard guest.role != .nonParticipant, guest.response != .declined else { return false }
        return !isNoteTaker(guest.name)
    }

    /// Markers of a meeting note-taker or recording bot in a guest's name (#408: "bots and note-takers in the roster are
    /// excluded from the count"). Matched folded, as words or phrases, so a person whose name merely contains one is not
    /// taken for a bot ("Abbott" is no "bot"). Only markers no person's name is made of: a surname such as Gong is a
    /// person unless the phrase says recorder.
    static let noteTakerMarkers = [
        "notetaker", "note taker", "note-taker", "meeting recorder", "gong recorder",
        "fireflies", "fireflies.ai", "otter.ai", "read.ai", "tl;dv", "tldv", "meetgeek", "avoma", "circleback",
    ]

    /// "Bot" is a surname too (Dutch): a bot only beside a word that names what it does or whose it is.
    static let botContext = [
        "meeting", "notes", "note", "recorder", "recording", "transcript", "transcription", "assistant", "ai",
        "zoom", "teams", "meet", "webex", "otter", "fathom", "fireflies", "gong", "notetaker",
    ]

    static func isNoteTaker(_ name: String?) -> Bool {
        guard let name, !name.isEmpty else { return false }
        // Words: letters, digits and the marker punctuation ("read.ai", "tl;dv") kept, everything else a break.
        let folded = " " + fold(name).map { $0.isLetter || $0.isNumber || ".;-".contains($0) ? String($0) : " " }
            .joined().split(separator: " ").joined(separator: " ") + " "
        if noteTakerMarkers.contains(where: { folded.contains(" \($0) ") }) { return true }
        return folded.contains(" bot ") && botContext.contains { folded.contains(" \($0) ") }
    }

    /// The name to show for a guest: trimmed, one space between words, no control characters, at most 64 characters;
    /// nil when there is none or it is an email address (the calendar's fallback when it has no name) — an address is
    /// never offered as a name.
    static func displayName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let printable = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.map(Character.init))
        let name = collapsingWhitespace(printable)
        guard !name.isEmpty, !name.contains("@"), !name.lowercased().hasPrefix("mailto:") else { return nil }
        return String(name.prefix(64)).trimmingCharacters(in: .whitespaces)
    }

    /// Names compared trimmed, case- and diacritic-folded (as the voice-print store compares them).
    static func fold(_ name: String) -> String {
        collapsingWhitespace(name).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    // MARK: - Which event

    /// The span a transcript recorded: from `metadata.recorded_at` to its last line's end (at least a minute). nil for an
    /// imported file (its date is the import's or the file's, not a meeting's) or a transcript with no `recorded_at`.
    public static func recordingWindow(json: [String: Any]) -> DateInterval? {
        guard let metadata = json["metadata"] as? [String: Any], metadata["import"] == nil,
              let raw = metadata["recorded_at"] as? String, let start = MeetingSummarizer.parseISODate(raw)
        else { return nil }
        let lastEnd = (json["segments"] as? [Any] ?? []).compactMap { ($0 as? [String: Any])?["end"] as? Double }
            .filter(\.isFinite).max() ?? 0
        return DateInterval(start: start, duration: max(60, min(lastEnd, 24 * 3600)))
    }

    /// The meeting a recording was of, by how much of the recording each event covers: among the events that are not
    /// all-day, cancelled or declined by the user, those covering at least `minimumShare` of the recording. One: it. More:
    /// the one the recording is named after (its title gives exactly the recording's name), else the only one the user
    /// is a guest of; otherwise none — a recording that ran across two meetings is no one meeting's, and nothing is
    /// offered rather than the wrong invite.
    public static func pick(from events: [Event], window: DateInterval, sessionName: String?) -> Event? {
        let needed = window.duration * minimumShare
        let covering = events.filter { event in
            guard !event.isAllDay, !event.declinedByMe, !event.isCancelled, event.end > event.start else { return false }
            let overlap = min(event.end, window.end).timeIntervalSince(max(event.start, window.start))
            return overlap > 0 && overlap >= needed
        }
        guard covering.count > 1 else { return covering.first }
        if let named = sessionName.map(fold), !named.isEmpty {
            let titled = covering.filter { event in event.title.map { recordingName(forTitle: $0) == named } ?? false }
            if titled.count == 1 { return titled[0] }
        }
        let mine = covering.filter { $0.attendees.contains(where: \.isCurrentUser) || $0.organizer?.isCurrentUser == true }
        return mine.count == 1 ? mine[0] : nil
    }

    /// How much of the recording an event must cover to be its meeting.
    public static let minimumShare = 0.25

    /// The recording name a calendar title gives, folded: sanitized and fitted exactly as a recording's start names it
    /// (`SessionRenamer.newSessionId`).
    static func recordingName(forTitle title: String) -> String {
        let id = SessionRenamer.newSessionId(oldId: "000000", name: title)
        return fold(String(id.dropFirst(6).drop(while: { $0 == "-" })))
    }
}

/// What the rename dialog does with a roster (#408), pure: the re-detect count it starts from, the line that says why,
/// and the names a card offers.
public enum RosterHints {
    /// The count the invite offers for the other side's stepper, never set without a click (the dialog's "use N"
    /// button): the people the invite lists there when that is more than the voices found (an invite cannot say who
    /// stayed away, so never fewer), within the stepper's 1…20. Not on the mic's side (the invite cannot say who shares
    /// the user's microphone), nor once a re-detect stated a count on the channel (`stated`): the user's answer stands.
    public static func inviteCount(track: String, detected: Int, roster: MeetingRoster?, stated: Bool) -> Int? {
        raisedCount(track: track, detected: detected, roster: roster, stated: stated)
    }

    /// The line beside the "use N" button: where the number comes from, and that it is only a guess.
    public static func countNote(_ count: Int) -> String {
        "The calendar invite lists \(count) other \(count == 1 ? "person" : "people"). Not everyone invited joins."
    }

    /// The button that sets the stepper to the invite's count.
    public static func countButton(_ count: Int) -> String { "Invite lists \(count): use \(count)" }

    private static func raisedCount(track: String, detected: Int, roster: MeetingRoster?, stated: Bool) -> Int? {
        guard track == "remote", !stated, let roster, roster.isUsable else { return nil }
        let hint = min(roster.othersCount, 20)
        return hint > detected ? hint : nil
    }

    /// The invite's names a speaker card offers, never filled in: on the other side's cards the other side's guests, on
    /// the mic's the user's own name. Nothing on a card already named (its field holds anything but its pipeline label),
    /// an echo voice's card (the other side's voice through the loudspeakers, nobody on this side) or the channel's
    /// unattributed row, and no name already in a field of the dialog.
    ///
    /// - Parameters:
    ///   - row: the card's speaker label.
    ///   - field: what its name field holds now.
    ///   - fields: every name field of the dialog.
    public static func suggestions(forRow row: String, field: String, track: String, roster: MeetingRoster?,
                                   fields: [String], isEchoRow: Bool) -> [String] {
        guard let roster, roster.isUsable, !isEchoRow,
              row != SpeakerAssignment.unattributedLabel(source: track) else { return [] }
        let typed = field.trimmingCharacters(in: .whitespacesAndNewlines)
        guard typed.isEmpty || SpeakerNameCarryOver.isPipelineLabel(typed) else { return [] }
        let names: [String]
        switch track {
        case "remote": names = roster.others
        case "local": names = roster.me.map { [$0] } ?? []
        default: names = []
        }
        let taken = Set(fields.map(MeetingRoster.fold))
        return names.filter { !taken.contains(MeetingRoster.fold($0)) }
    }

    /// Above this many names a card offers them in a menu, not a row of buttons that would not fit the panel.
    public static let maxButtons = 3
}
