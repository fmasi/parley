import Foundation

/// Every string speaker memory shows (#68, spec §2), as `EchoNotice` does for the echo check, so the
/// copy is tested and the views only place it.
///
/// Honest about the dormant state: while `SpeakerMemoryPolicy.calibration` is nil nothing is
/// recognised (the matcher cannot return the tier), so every screen that could read as "Parley names
/// people by voice" says that it only suggests, for now. No percentage, no score, anywhere: confidence
/// is the tier (spec §2.2). Names are the user's own, shown back to them; nothing here is logged.
public enum SpeakerMemoryNotice {

    // MARK: - The opt-in (spec §2.1)

    public static let consentTitle = "Remember these voices?"

    /// The spec's sheet, word for word, and — while nothing can be recognised — one sentence saying so.
    public static func consentMessage(canRecognise: Bool = SpeakerMemoryPolicy.calibration != nil) -> String {
        var paragraphs = [
            "Parley can keep a voice print of each person you name and recognise them in later recordings.",
            "A voice print is biometric data. It stays on this Mac, encrypted. It is never put in a transcript, a summary, a log or a backup. You can forget one person or everyone in Settings.",
            "Tell the people you record, as you do for the recording itself.",
        ]
        if !canRecognise { paragraphs.insert(dormantSentence, at: 1) }
        return paragraphs.joined(separator: "\n\n")
    }

    /// The default button: Return after Save must never opt in by accident.
    public static let consentDecline = "Not Now"
    public static let consentAccept = "Remember Voices"

    /// While no calibration is merged: what Parley does with a voice it has heard before.
    public static let dormantSentence = "For now Parley only suggests the names of voices it has heard before; it doesn’t fill in a name by itself."

    // MARK: - The rename dialog (spec §2.2)

    public static let checking = "Checking the voices Parley knows…"
    public static let tookTooLong = "Known voices weren’t checked (it took too long)."
    public static let couldNotOpen = "Known voices weren’t checked: saved voices could not be opened. See Settings → Voices."
    public static let recognised = "Recognised by voice"
    public static let soundsLike = "Sounds like:"
    public static let thisIsMe = "This is me"
    public static let echoNotRemembered = "Not remembered: this looks like the other side’s voice."
    public static let audioGone = "This recording’s audio is gone, so Parley can’t check or learn its voices."

    public static func notButton(_ name: String) -> String { "Not \(name)" }

    /// After "Not Anna": the person is suggest-only until a Save confirms them again (spec §2.3).
    public static func heldNote(_ name: String) -> String {
        "Parley will only suggest \(name) until you confirm this voice again."
    }

    /// Spec §5: the names were saved, the voices were not.
    public static let learningFailedTitle = "Voices not saved"
    public static let learningFailedBody = "Parley couldn’t save the voices you named. See Settings → Voices."

    // MARK: - Settings → Voices (spec §2.4)

    public static let sectionTitle = "Voices"
    public static let toggle = "Remember the voices of people I name"
    public static let toggleHelp = "Voice prints are biometric data. They stay on this Mac, encrypted, and are left out of backups. Turning this off stops recognising and learning; saved voices stay until you forget them."
    public static let savePrompt = "Save to apply."
    public static let noVoices = "No voices saved."
    public static let youBadge = "You"
    public static let rename = "Rename…"
    public static let forget = "Forget"
    public static let forgetEveryone = "Forget Everyone…"
    public static let loading = "Opening saved voices…"
    public static let notAnswering = "Saved voices didn’t answer. Close Settings and try again."

    public static func recordings(_ count: Int) -> String {
        count == 1 ? "Learned from 1 recording" : "Learned from \(count) recordings"
    }

    public static func lastHeard(_ date: Date?, calendar: Calendar = .current, locale: Locale = .current) -> String? {
        guard let date else { return nil }
        let style = Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        return "Last heard \(date.formatted(style))"
    }

    /// One row's detail line: recordings, then last heard.
    public static func rowDetail(recordings count: Int, lastHeard date: Date?, calendar: Calendar = .current, locale: Locale = .current) -> String {
        [recordings(count), lastHeard(date, calendar: calendar, locale: locale)].compactMap { $0 }.joined(separator: " · ")
    }

    public static let modelChanged = "Parley’s voice model changed. Each saved person needs naming once more."
    public static let unreadable = "Saved voices could not be opened. Forget everyone to start again."
    public static let full = "500 people saved: forget some to add more."

    public struct Confirmation: Equatable, Sendable {
        public let title: String
        public let message: String
        public let action: String
    }

    /// Rename onto a name already saved merges the two (spec §2.4: "after a confirm").
    public static func mergeConfirmation(from: String, into: String) -> Confirmation {
        Confirmation(
            title: "Merge \(from) into \(into)?",
            message: "\(into) is already saved. Both become one person, with the voices of both. This can’t be undone.",
            action: "Merge")
    }

    public static let forgetEveryoneConfirmation = Confirmation(
        title: "Forget everyone?",
        message: "Every saved voice is deleted from this Mac, with the key that protects them. Transcripts keep the names.",
        action: "Forget Everyone")

    public static let renameTitle = "Rename"
    public static let renameAction = "Rename"
    public static let invalidName = "Type a name, not a speaker label."
    public static let changeFailed = "Saved voices could not be changed. Nothing was changed."

    // MARK: - The back-fill (spec §4.9.5)

    public static let backfillTitle = "Learn from Earlier Recordings"
    public static let backfillCaption = "Saves the voices of the people you already named in past recordings, from their audio. It runs only while Parley is not recording or transcribing, and stops if a recording starts."
    public static let backfillNeedsOn = "Turn on Remember the voices and save first."
    public static let backfillStop = "Stop"
    /// Refused: a rename dialog holds the voice model (two copies would not fit on a small Mac).
    public static let backfillDialogOpen = "Close the Rename Speakers window first: it is using the voice model."
    /// A Save whose named rows could not be read from their audio now (Parley was busy).
    public static let notReadTitle = "Some voices not saved yet"
    public static func notReadBody(_ count: Int) -> String {
        let rows = count == 1 ? "1 speaker’s voice" : "\(count) speakers’ voices"
        return "The names are saved. \(rows) could not be read from the recording while Parley was busy; open Rename Speakers and save again later."
    }

    public static func backfillRunning(looked: Int, found: Int) -> String {
        found > 0 ? "Learning from earlier recordings… \(looked) of \(found)" : "Learning from earlier recordings…"
    }

    /// What a run did, said by why it ended and its counts. Counts only: no name, no recording.
    public static func backfillOutcome(_ outcome: SpeakerMemoryBackfill.Outcome) -> String {
        let learned = outcome.rowsLearned == 1 ? "1 voice saved" : "\(outcome.rowsLearned) voices saved"
        let done = outcome.done == 1 ? "1 recording read" : "\(outcome.done) recordings read"
        var parts = ["\(done), \(learned)."]
        if outcome.audioGone > 0 {
            parts.append(outcome.audioGone == 1 ? "1 recording’s audio is gone." : "\(outcome.audioGone) recordings’ audio is gone.")
        }
        if outcome.unreadable > 0 {
            parts.append(outcome.unreadable == 1 ? "1 transcript could not be read." : "\(outcome.unreadable) transcripts could not be read.")
        }
        switch outcome.stop {
        case .finished:
            return parts.joined(separator: " ")
        case .paused:
            return (["Stopped: Parley is recording or transcribing, or speakers are being named. Start again later; it goes on where it was."] + parts).joined(separator: " ")
        case .cancelled:
            return (["Stopped. Start again to go on where it was."] + parts).joined(separator: " ")
        case .off:
            return backfillNeedsOn
        case .storeUnreadable:
            return unreadable
        case .embedderUnavailable:
            return "The voice model is not on this Mac yet. Download the Parakeet model in the Engine section, then try again."
        case .folderNotAnswering:
            return (["Stopped: the recordings folder didn’t answer."] + parts).joined(separator: " ")
        }
    }
}

/// The opt-in sheet is asked once, ever (spec §2.1), as `MeetingDisclosure`: "Not now" is never asked
/// again; the toggle stays in Settings.
public enum SpeakerMemoryConsent {
    public static let askedKey = "speaker_memory_consent_asked"

    /// Ask now: speaker memory is off, the user is saving at least one real name, and nobody asked
    /// before. A pipeline label, an unattributed row or a blank field is not a name.
    public static func shouldAsk(mode: SpeakerMemoryMode, savedNames: some Sequence<String>, store: OneShotFlagStore) -> Bool {
        guard mode == .off, !store.bool(forKey: askedKey) else { return false }
        return savedNames.contains { VoiceprintStore.validName($0) != nil }
    }

    public static func markAsked(store: OneShotFlagStore) {
        store.set(true, forKey: askedKey)
    }
}
