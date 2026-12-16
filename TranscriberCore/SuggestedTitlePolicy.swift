import Foundation

/// Whether a summary's suggested title becomes the recording's name (zero-setup summaries §4.5; owner
/// question 1, the recommended answer). Pure; every rule is one named piece below, so changing the answer
/// is changing one of them.
///
/// - **Which names**: only an empty name, or the app's own default — a one-click start's "<App> call"
///   (`RecordingLauncher`), for an app in `MeetingApps`, compared trimmed. The caller says where the name
///   came from (`NameOrigin`): a name the user typed or a calendar title is never replaced, even one that
///   reads "Zoom call", nor is a name applied at the finish (#358) or one the rename dialog's Save gave.
/// - **The setting**: `summary_names_recordings` on.
/// - **Which titles**: one trimmed line of at most `maxLength` characters, not a bare generic word, and
///   grounded: at least half of its words of `groundedWordLength`+ letters occur in the transcript.
public enum SuggestedTitlePolicy {
    public static let maxLength = 60
    static let groundedWordLength = 4
    static let minGroundedShare = 0.5
    /// Titles that name nothing about the meeting, compared lowercased without closing punctuation.
    static let genericTitles: Set<String> = [
        "meeting", "call", "sync", "chat", "discussion", "conversation", "catch up", "catch-up", "check-in",
        "untitled", "summary", "notes", "meeting notes", "meeting summary", "recording", "untitled meeting",
    ]

    /// Where the recording's current name came from.
    public enum NameOrigin: Sendable {
        /// Typed by the user: in the naming panel, the menu, the island or the rename dialog.
        case typed
        /// A calendar event's title.
        case calendar
        /// Parley's own default: a one-click start's "<App> call", or no name at all.
        case appDefault
    }

    /// The title to name the recording with, or nil to leave its name as it is.
    public static func adopt(currentName: String, nameOrigin: NameOrigin, suggested: String, namedInDialog: Bool,
                             transcriptWords: Set<String>, setting: SummaryNamingMode) -> String? {
        guard setting == .on, !namedInDialog, isReplaceable(currentName, origin: nameOrigin) else { return nil }
        return usableTitle(suggested, transcriptWords: transcriptWords)
    }

    /// An empty name, or exactly "<App> call" for an app Parley offers to record.
    static func isReplaceable(_ name: String, origin: NameOrigin) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        return origin == .appDefault && MeetingApps.supportedDisplayNames.contains { trimmed == "\($0) call" }
    }

    /// `suggested` trimmed, when it is one line, short, specific and grounded; else nil.
    static func usableTitle(_ suggested: String, transcriptWords: Set<String>) -> String? {
        let title = suggested.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.contains(where: \.isNewline), title.count <= maxLength else { return nil }
        let bare = title.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        guard !genericTitles.contains(bare) else { return nil }
        let long = EchoTextNormalizer.words(title).filter { $0.filter(\.isLetter).count >= groundedWordLength }
        // No word long enough to check against the transcript (an empty title included): it cannot be
        // shown to come from the meeting.
        guard !long.isEmpty else { return nil }
        let grounded = long.filter(transcriptWords.contains).count
        return Double(grounded) >= Double(long.count) * minGroundedShare ? title : nil
    }

    /// The transcript's words in the form titles are checked in.
    public static func transcriptWords(_ segments: [SummarySegment]) -> Set<String> {
        Set(segments.flatMap { EchoTextNormalizer.words($0.text) })
    }
}
