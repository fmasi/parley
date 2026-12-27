@preconcurrency import EventKit
import TranscriberCore
import os

/// Deliberately NOT main-actor: `events(matching:)` is a synchronous EventKit query over a
/// 12-hour, all-calendars predicate, and can take seconds with Exchange/Google accounts (#197).
/// `currentEventTitle` runs the whole lookup on a background dispatch queue (not `Task.detached`
/// — a multi-second *synchronous* call there would tie up one of Swift's limited cooperative
/// thread-pool threads for its whole duration; `withCheckedContinuation` + `DispatchQueue` keeps
/// the caller merely suspended, same pattern as `LaunchAgentManager.runLaunchctl`) so a caller on
/// the main actor — e.g. the naming panel opening on Start Recording — is never blocked on it.
final class CalendarService {
    /// Which path asked (#358), logged `.public` beside the outcome: the next real call then says which lookup named it.
    enum Purpose: String {
        case islandOffer = "island offer"
        case afterQuickStart = "after a one-click start"
        case namingPanel = "naming panel"
        /// The roster of the meeting a recording was of (#408).
        case renameDialog = "rename dialog"
    }

    func currentEventTitle(
        lookaheadMinutes: Int = 10,
        from calendars: [EKCalendar]? = nil,
        purpose: Purpose = .namingPanel
    ) async -> String? {
        // EKCalendar's thread-safety is unspecified by Apple, so don't hand the objects themselves
        // across the queue hop — capture just their (Sendable) identifiers and re-resolve against
        // the fresh, same-thread store below instead.
        let calendarIDs = calendars?.map(\.calendarIdentifier)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                // A fresh store per lookup, not a retained property: avoids sharing an EKEventStore
                // across actor/thread boundaries. EKEventStore() isn't actually cheap (Apple's docs
                // warn it's a Core Data stack init, ~50-200ms on Exchange-heavy accounts) — this
                // trades that per-call overhead for correctness, since the lookup only runs once per
                // Start Recording, not on a hot path.
                // TODO: if Exchange/LDAP accounts regress (Apple's docs also discourage creating
                // multiple EKEventStore instances at all, not just sharing one across threads),
                // replace this with a dedicated actor holding one retained store instead.
                // Without full access EventKit answers with no events at all — read as "no meeting" before #358, so a
                // missing permission and an empty calendar looked the same.
                let status = EKEventStore.authorizationStatus(for: .event)
                guard CalendarEventPicker.canRead(status) else {
                    Self.log(CalendarEventPicker.noAccess(status), purpose: purpose)
                    continuation.resume(returning: nil)
                    return
                }
                let store = EKEventStore()
                let calendars = calendarIDs.map { ids in ids.compactMap { store.calendar(withIdentifier: $0) } }
                let now = Date()
                // The predicate window must include both the lookback for in-progress events and
                // the lookahead for imminent ones. EventKit needs at least a few hours back to
                // surface events that started earlier in the day.
                let lookahead = max(lookaheadMinutes, 0)
                let predicate = store.predicateForEvents(
                    withStart: now.addingTimeInterval(-TimeInterval(CalendarEventPicker.lookbackHours) * 3600),
                    end: now.addingTimeInterval(TimeInterval(lookahead) * 60 + 60),
                    calendars: calendars
                )
                let events = store.events(matching: predicate)

                // Filter out declined events before handing to the picker.
                let notDeclined = events.filter { event in
                    guard let attendees = event.attendees else { return true }
                    let selfAttendee = attendees.first { $0.isCurrentUser }
                    guard let me = selfAttendee else { return true }
                    return me.participantStatus != .declined
                }

                let pick = CalendarEventPicker.pick(
                    from: notDeclined,
                    declinedCount: events.count - notDeclined.count,
                    now: now,
                    lookaheadMinutes: lookahead
                )
                Self.log(pick, purpose: purpose)
                continuation.resume(returning: pick.event?.title)
            }
        }
    }

    /// Who the invite of the meeting a recording was of lists (#408): the event `MeetingRoster.pick` chooses for the
    /// recording's start, read when the rename dialog opens and never kept. nil without full calendar access (the same
    /// rule and log line as the naming lookup, #358), with no event, or with nobody else on it. Same queue hop as
    /// `currentEventTitle`. One `.notice` line: counts `.public`, the title `.private`, never a guest's name.
    func roster(for window: DateInterval, sessionName: String?) async -> MeetingRoster? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let status = EKEventStore.authorizationStatus(for: .event)
                guard CalendarEventPicker.canRead(status) else {
                    Self.log(CalendarEventPicker.noAccess(status), purpose: .renameDialog)
                    continuation.resume(returning: nil)
                    return
                }
                let store = EKEventStore()
                // Every event that can overlap the recording: from the naming lookup's lookback before its start to its end.
                let predicate = store.predicateForEvents(
                    withStart: window.start.addingTimeInterval(-TimeInterval(CalendarEventPicker.lookbackHours) * 3600),
                    end: window.end,
                    calendars: nil
                )
                let events = store.events(matching: predicate).map(Self.rosterEvent)
                let event = MeetingRoster.pick(from: events, window: window, sessionName: sessionName)
                let roster = event.flatMap(MeetingRoster.make(from:))
                let found = "\(events.count) event\(events.count == 1 ? "" : "s") in the window"
                if let event {
                    Logger.state.notice("""
                        Calendar roster (\(Purpose.renameDialog.rawValue, privacy: .public)): \(found, privacy: .public), \
                        chose “\(event.title ?? "", privacy: .private)” — \
                        \(roster?.summary ?? "nobody else on the invite", privacy: .public)
                        """)
                } else {
                    Logger.state.notice("""
                        Calendar roster (\(Purpose.renameDialog.rawValue, privacy: .public)): \(found, privacy: .public), \
                        no one event covered the recording
                        """)
                }
                continuation.resume(returning: roster)
            }
        }
    }

    /// What the roster needs of an event, on the queue that read it: names, response, kind and role, whether the user
    /// declined, whether it was cancelled. The participant's URL only tells the organizer from a guest; it goes no further than `MeetingRoster.make`.
    private static func rosterEvent(_ event: EKEvent) -> MeetingRoster.Event {
        let attendees = (event.attendees ?? []).map(attendee)
        let declinedByMe = event.attendees?.first(where: \.isCurrentUser)?.participantStatus == .declined
        return MeetingRoster.Event(
            title: event.title, start: event.startDate, end: event.endDate, isAllDay: event.isAllDay,
            declinedByMe: declinedByMe, isCancelled: event.status == .canceled, attendees: attendees,
            organizer: event.organizer.map(attendee))
    }

    private static func attendee(_ participant: EKParticipant) -> MeetingRoster.Attendee {
        let kind: MeetingRoster.Attendee.Kind
        switch participant.participantType {
        case .person: kind = .person
        case .room: kind = .room
        case .resource: kind = .resource
        case .group: kind = .group
        default: kind = .unknown
        }
        let response: MeetingRoster.Attendee.Response
        switch participant.participantStatus {
        case .accepted: response = .accepted
        case .tentative: response = .tentative
        case .pending: response = .pending
        case .declined: response = .declined
        default: response = .unknown
        }
        let role: MeetingRoster.Attendee.Role
        switch participant.participantRole {
        case .required: role = .required
        case .optional: role = .optional
        case .chair: role = .chair
        case .nonParticipant: role = .nonParticipant
        default: role = .unknown
        }
        // `url` is imported non-optional, but EventKit hands back participants without one: read through KVC, which
        // answers nil instead of trapping (gotcha 128).
        let url = participant.value(forKey: "URL") as? URL
        return MeetingRoster.Attendee(name: participant.name, identity: url?.absoluteString,
                                      isCurrentUser: participant.isCurrentUser, kind: kind, response: response, role: role)
    }

    /// One line per lookup (#358): whether an event was found and why not, in counts (`.public`); the title `.private`.
    /// `.notice`, not `.info`: info lines are not kept in the log store, and this one is read after the call.
    private static func log(_ pick: CalendarEventPicker.Pick, purpose: Purpose) {
        if let title = pick.event?.title {
            Logger.state.notice("""
                Calendar lookup (\(purpose.rawValue, privacy: .public)): \(pick.summary, privacy: .public) — \
                “\(title, privacy: .private)”
                """)
        } else {
            Logger.state.notice("Calendar lookup (\(purpose.rawValue, privacy: .public)): \(pick.summary, privacy: .public)")
        }
    }
}
