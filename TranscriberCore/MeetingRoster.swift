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
        public let attendees: [Attendee]
        public let organizer: Attendee?

        public init(title: String?, start: Date, end: Date, isAllDay: Bool = false, declinedByMe: Bool = false,
                    attendees: [Attendee], organizer: Attendee? = nil) {
            self.title = title
            self.start = start
            self.end = end
            self.isAllDay = isAllDay
            self.declinedByMe = declinedByMe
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
    /// Guests left out of the count: declined, note-takers, rooms and resources, groups, not participants.
    public let leftOut: Int

    /// The most people on the other side the roster aims a count or offers names for (#408). Above it the invite is a
    /// broadcast (an all-hands, a webinar), not a list of who will speak: nothing is offered.
    public static let maxOthers = 10
    /// How long after the recording started an event may start and still be its meeting — the naming lookup's own
    /// lookahead (`CalendarService.currentEventTitle`'s default).
    public static let lookaheadMinutes = 10

    public init(me: String?, others: [String], othersCount: Int, leftOut: Int) {
        self.me = me
        self.others = others
        self.othersCount = othersCount
        self.leftOut = leftOut
    }

    /// Whether the invite is small enough to aim a count and offer names.
    public var isUsable: Bool { othersCount >= 1 && othersCount <= Self.maxOthers }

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
        for guest in event.attendees + [event.organizer].compactMap({ $0 }) {
            // The organizer is often among the attendees too: once per identity, else once per name.
            let key = guest.identity.map { "id:" + $0.lowercased() } ?? displayName(guest.name).map { "name:" + fold($0) }
            if let key {
                guard seen.insert(key).inserted else { continue }
            }
            guard counts(guest) else {
                leftOut += 1
                continue
            }
            people.append(guest)
        }
        let mine = people.first(where: \.isCurrentUser)
        let otherPeople = people.filter { !$0.isCurrentUser }
        // No guest marked as the user, who is recording, so is presumably one of them: one fewer, never one more.
        let othersCount = mine == nil ? max(0, people.count - 1) : otherPeople.count
        guard othersCount > 0 else { return nil }
        var named: [String] = []
        var namedFolds = Set<String>()
        let myName = mine.flatMap { displayName($0.name) }
        for guest in otherPeople {
            guard let name = displayName(guest.name), namedFolds.insert(fold(name)).inserted else { continue }
            if let myName, fold(myName) == fold(name) { continue }
            named.append(name)
        }
        return MeetingRoster(me: myName, others: named, othersCount: othersCount, leftOut: leftOut)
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
        "notetaker", "note taker", "note-taker", "bot", "meeting recorder", "gong recorder",
        "fireflies", "fireflies.ai", "otter.ai", "read.ai", "tl;dv", "tldv", "meetgeek", "avoma", "circleback",
    ]

    static func isNoteTaker(_ name: String?) -> Bool {
        guard let name, !name.isEmpty else { return false }
        // Words: letters, digits and the marker punctuation ("read.ai", "tl;dv") kept, everything else a break.
        let folded = " " + fold(name).map { $0.isLetter || $0.isNumber || ".;-".contains($0) ? String($0) : " " }
            .joined().split(separator: " ").joined(separator: " ") + " "
        return noteTakerMarkers.contains { folded.contains(" \($0) ") }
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

    /// The meeting a recording was of: among the events the user has not declined and that are not all-day, one whose
    /// title the recording is named after first (the naming lookup chose it); else the naming lookup's own rule at the
    /// recording's start (`CalendarEventPicker`): the one in progress that started last, else the earliest that starts
    /// within `lookaheadMinutes`. nil when none fits.
    public static func pick(from events: [Event], window: DateInterval, sessionName: String?) -> Event? {
        let start = window.start
        let lookaheadEnd = start.addingTimeInterval(TimeInterval(lookaheadMinutes) * 60)
        let fitting = events.filter { event in
            guard !event.isAllDay, !event.declinedByMe, event.end > event.start else { return false }
            let inProgress = event.start <= start && event.end > start
            let upcoming = event.start > start && event.start <= lookaheadEnd
            return inProgress || upcoming
        }
        if let named = sessionName.map(fold), !named.isEmpty,
           let titled = fitting.first(where: { event in
               // The recording's name is the title sanitized and fitted to a file name: a prefix of it, folded.
               guard let title = event.title else { return false }
               let folded = fold(sanitizeFilename(title))
               return !folded.isEmpty && folded.hasPrefix(named)
           }) {
            return titled
        }
        if let inProgress = fitting.filter({ $0.start <= start }).max(by: { $0.start < $1.start }) { return inProgress }
        return fitting.min(by: { $0.start < $1.start })
    }
}

/// What the rename dialog does with a roster (#408), pure: the re-detect count it starts from, the line that says why,
/// and the names a card offers.
public enum RosterHints {
    /// The count the other side's stepper starts from: the people the invite lists there when that is more than the
    /// voices found (an invite cannot say who stayed away, so never fewer), within the stepper's 1…20. The mic's side
    /// starts where it did: the invite cannot say who shares the user's microphone. Not once a re-detect stated a count
    /// on the channel (`stated`): the user's own answer stands.
    public static func countPrefill(track: String, detected: Int, roster: MeetingRoster?, stated: Bool) -> Int {
        guard let raised = raisedCount(track: track, detected: detected, roster: roster, stated: stated) else {
            return detected
        }
        return raised
    }

    /// Under the other side's row when the invite raised the count: where the number comes from, and that it is only a
    /// start. nil when it did not.
    public static func countNote(track: String, detected: Int, roster: MeetingRoster?, stated: Bool) -> String? {
        guard let raised = raisedCount(track: track, detected: detected, roster: roster, stated: stated) else { return nil }
        return "The calendar invite lists \(raised) other \(raised == 1 ? "person" : "people"), so the count starts at "
            + "\(raised). Not everyone invited joins: lower it if fewer spoke."
    }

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
