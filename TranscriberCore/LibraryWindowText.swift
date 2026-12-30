import Foundation

/// Every word the Meetings window shows (#152, spec §3 "Copy for key states"), in one place so the tests pin them. The
/// honest ones matter most: a recordings folder that is not reachable is never "No meetings", an index paused while
/// Parley records says it is paused, a file the library cannot key is listed as skipped. Names no path except the
/// recordings folder's own, shown where the user chose it.
public enum LibraryWindowText {
    public static let windowTitle = "Meetings"
    public static let menuTitle = "Meetings…"
    public static let menuIcon = "text.book.closed"
    public static let searchPrompt = "Search meetings"
    public static let selectPrompt = "Select a meeting to read it."

    // MARK: - The list

    public static let emptyTitle = "No meetings yet."
    public static let emptyBody = "Recordings you make appear here with their transcript and summary."
    public static let openRecordingsFolder = "Open Recordings Folder"

    /// "Reading your recordings… 120 of 214." — the count only when it adds up.
    public static func notReadYet(_ count: Int) -> String {
        count == 1 ? "1 recording hasn’t been read yet." : "\(count) recordings haven’t been read yet."
    }

    public static func firstBuildTitle(read: Int, of total: Int?) -> String {
        guard let total, total > 0, read <= total else { return "Reading your recordings…" }
        return "Reading your recordings… \(read) of \(total)."
    }

    public static let firstBuildBody = "You can browse now. Search covers what has been read so far."

    public static func pausedEmpty(_ pause: LibraryPause) -> String {
        "Your meetings appear here once Parley has read them. Updating is paused while Parley \(pause.verb)."
    }

    public static let unreachableEmpty = "Recordings folder not reachable. Nothing was read from it yet."

    public static func noneReadable(_ count: Int) -> String {
        count == 1 ? "The one recording in the folder couldn’t be read." : "None of the \(count) recordings in the folder could be read."
    }

    public static let indexNewer = "This index was written by a newer Parley. Quit Parley and open it again."

    public static func noResults(query: String, read: Int?, of total: Int?) -> String {
        if let read, let total, total > 0, read <= total {
            return "No meetings match “\(query)” in the \(read) of \(total) recordings read so far."
        }
        return "No meetings match “\(query)”."
    }

    public static func moreResults(_ shown: Int) -> String {
        "Showing the first \(shown) meetings that match. Add words to narrow the search."
    }

    public static let searchUnavailable =
        "Search isn’t available on this Mac (the system database has no full-text search). The list still works."
    public static let searchTookTooLong = "That search took too long. Add words, or use longer ones, to narrow it."
    /// The full check of the folder waits for a cooler Mac (`LibraryBanner.fullCheckDeferred`).
    public static let fullCheckDeferred =
        "The Mac is hot, so the full check of the recordings folder waits (10 minutes at most). New recordings appear; files changed outside Parley may not yet."

    // MARK: - Banners

    public static let folderNotAnsweringTitle = "The recordings folder isn’t answering."

    /// What the window still shows, and when Parley last read the folder.
    public static func folderNotAnsweringBody(lastRead: Date?, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        let after = "Transcripts and audio can’t be opened until it is back."
        guard let lastRead else { return after }
        let day = formatter("dMMM", locale: locale, timeZone: timeZone).string(from: lastRead)
        let time = formatter("jmm", locale: locale, timeZone: timeZone).string(from: lastRead)
        return "Showing what Parley last read on \(day) at \(time). \(after)"
    }

    public static let tryAgain = "Try Again"
    public static let folderMissingTitle = "The recordings folder can’t be found."
    public static let openSettings = "Open Settings…"
    public static let show = "Show…"

    public static func unreadable(_ count: Int) -> String {
        count == 1 ? "1 recording couldn’t be read and isn’t searchable."
            : "\(count) recordings couldn’t be read and aren’t searchable."
    }

    public static func skipped(_ count: Int) -> String {
        count == 1 ? "1 file in the recordings folder isn’t named like a recording, so it was skipped."
            : "\(count) files in the recordings folder aren’t named like a recording, so they were skipped."
    }

    public static func failureReason(_ reason: LibraryFailure.Reason) -> String {
        switch reason {
        case .unreadable: return "Couldn’t be read."
        case .notJSON: return "Not a transcript: the file isn’t JSON."
        case .notATranscript: return "Not a transcript: it holds no lines."
        case .partlyRead: return "Too long: only its first lines are searchable."
        }
    }

    public static let skippedReason = "Skipped: not named like a recording (HHMMSS-name.json)."
    public static let problemsTitle = "Recordings Parley couldn’t read"

    // MARK: - Footer

    public static func upToDateFooter(meetings: Int) -> String { "\(count(meetings)) · up to date" }
    public static func notSearchableFooter(meetings: Int, unread: Int) -> String { "\(count(meetings)) · \(unread) not searchable" }
    public static func buildingFooter(meetings: Int, unread: Int) -> String { "\(count(meetings)) · reading \(unread) more" }
    public static func unreachableFooter(meetings: Int) -> String { "\(count(meetings)) · recordings folder not reachable" }

    public static func pausedFooter(_ pause: LibraryPause, unread: Int) -> String {
        let paused = "Updating paused while Parley \(pause.verb)"
        guard unread > 0 else { return paused }
        return "\(paused) · \(unread) \(unread == 1 ? "recording" : "recordings") to read"
    }

    private static func count(_ meetings: Int) -> String { meetings == 1 ? "1 meeting" : "\(meetings) meetings" }

    // MARK: - In progress

    /// "Recording now · 12:41": the row at the top of the list while Parley records.
    public static func recordingNow(since: Date, now: Date) -> String { "Recording now · \(recordingTimerString(from: since, to: now))" }
    public static let transcribingNow = "Transcribing the last recording"
    public static let inProgressDetail = "It appears here when it finishes."

    // MARK: - The detail

    public static let noSummary = "No summary for this meeting."

    /// A name as the window shows it: runs of whitespace made one space (a file named before names were collapsed keeps
    /// "Ana  Ben"; the window shows "Ana Ben").
    public static func shownTitle(_ title: String) -> String { collapsingWhitespace(title) }

    // MARK: - Summarize / Regenerate (owner feedback, 0.13.0-beta.1)

    public static let summarize = "Summarize"
    public static let regenerate = "Regenerate Summary…"
    public static let summarizing = "Summarizing…"
    public static let summaryOff = "Summaries are off. Turn them on in Settings → Summary."
    public static let summaryNotSetUp = "No summary model is set up. Choose one in Settings → Summary."
    public static let summaryOnDeviceNotYet =
        "Apple Intelligence summaries aren’t in this version yet. To summarize now, choose your own endpoint in Settings → Summary."
    public static let summaryOffWhileBusy = "Summarizing waits until Parley has finished recording or transcribing."
    public static let summaryAnotherRunning = "Another meeting’s summary is being written. One at a time."
    public static let summaryInFlight = "This recording is still being finished or summarized. Try again in a moment."
    public static func summaryFailed(_ reason: String) -> String { "Summary failed: \(reason)" }
    /// Where the transcript goes, by host only, said before anything is sent.
    public static func summarySendsTo(_ host: String) -> String { "Sends this meeting’s transcript to \(host), your summary endpoint." }
    public static let summarySendsToEndpoint = "Sends this meeting’s transcript to your summary endpoint."
    public static func summaryOnThisMac(_ host: String) -> String { "Written by your model on this Mac (\(host))." }
    public static let regenerateTitle = "Regenerate this summary?"
    public static let regenerateMessage = "The current summary is kept beside the transcript, in a file named “…\(SummaryBackup.marker)<date>.md”."
    public static let regenerateAction = "Regenerate"
    /// The first Summarize to a remote host this transcript has not been sent to.
    public static func firstSendTitle(_ host: String?) -> String {
        host.map { "Send this transcript to \($0)?" } ?? "Send this transcript to your summary endpoint?"
    }
    public static let firstSendAction = "Send and Summarize"
    public static let summaryTab = "Summary"
    public static let transcriptTab = "Transcript"
    public static let changedSinceRead = "This recording changed since Parley last read it. Updating…"
    public static let detailNotAnswering = "This recording can’t be opened until the recordings folder answers again."
    public static let detailGone = "This recording is no longer in the recordings folder."
    public static let detailChanging = "This recording is being changed right now. Select it again in a moment."

    public static func detailUnreadable(_ reason: LibraryFailure.Reason) -> String {
        "This recording couldn’t be opened. \(failureReason(reason))"
    }

    /// "Read by an agent: Claude Desktop, first on 16 Dec 2026." — from the transcript's own `metadata.disclosure`
    /// (`MeetingRecord.disclosure`, as stored), when an agent read it over MCP (#152, spec §4.7). nil when the block
    /// names no agent: that means none folded in yet, never "no agent read it" (the access log is the authority). A
    /// client is named as it reported itself; one that gave no name is "a client that gave no name".
    public static func readByAgent(disclosure: String?, locale: Locale = .current, timeZone: TimeZone = .current) -> String? {
        guard let data = disclosure?.data(using: .utf8),
              let block = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let access = block["agent_access"] as? [String: Any]
        else { return nil }
        let clients = ((access["clients"] as? [Any]) ?? []).compactMap { $0 as? String }.filter { !$0.isEmpty }
            .map { $0 == AgentAccessStamp.unknownClient ? "a client that gave no name" : $0 }
        var line = "Read by an agent"
        if !clients.isEmpty { line += ": " + clients.joined(separator: ", ") }
        // Screenshots given to an agent (#209) are said beside the transcript.
        if block[TranscriptDisclosure.screenshotsTransmittedKey] as? Bool == true { line += " (transcript, screenshots)" }
        if let first = (access["first_at"] as? String).flatMap(AgentAccessDates.date) {
            line += ", first on " + formatter("dMMMyyyy", locale: locale, timeZone: timeZone).string(from: first)
        }
        return line + "."
    }

    /// A marked moment at its line (#209): "Marked 00:32:03".
    public static func marked(_ offsetSeconds: Double?) -> String {
        "Marked " + ScreenshotTime.string(offsetSeconds ?? 0)
    }

    /// A screenshot's caption: "Screenshot 3 · Zoom · 00:12:34", "whole display" for a display shot.
    public static func screenshotCaption(_ shot: MeetingScreenshot) -> String {
        var caption = "Screenshot \(shot.number) · \(shot.appDisplayName)"
        if let offset = shot.offsetSeconds { caption += " · " + ScreenshotTime.string(offset) }
        if shot.timeSource != "clock" { caption += " (time approximate)" }
        return caption
    }

    public static let screenshotMissing = "Screenshot missing"
    public static let screenshotChanged = "Screenshot changed since it was taken"
    public static let screenshotUnreadable = "Screenshot can't be read"
    public static let unplacedScreenshots = "Screenshots without a place in the transcript"

    public static func hiddenLines(_ count: Int) -> String? {
        guard count > 0 else { return nil }
        return "\(count) \(count == 1 ? "line" : "lines") hidden: echo, noise, repeats"
    }

    public static let play = "Play"
    public static let stop = "Stop"
    public static let rename = "Rename…"
    public static let revealInFinder = "Reveal in Finder"
    public static let playOffWhileRecording = "Playback is off while Parley records or transcribes, so it can’t end up in a recording."
    public static let playUnsupportedFormat = "Playing from a line isn’t supported for this older recording format."
    public static let playbackFailed = "This audio couldn’t be played."
    public static let noAudio = "This recording’s audio isn’t on disk."
    public static let noAudioHere = "There’s no audio on disk at this point of the recording."
    public static let audioNotAnswering = "The recording’s audio isn’t answering. Try again when the recordings folder is back."

    /// A list row's people: the named ones first, two at most, then how many more ("Ana, Marc +2"); with nobody named,
    /// how many spoke ("3 speakers").
    public static func people(_ people: [MeetingRecord.Person]) -> String {
        guard !people.isEmpty else { return "No speech" }
        let named = people.filter(\.isNamed).prefix(2).map(\.label)
        guard !named.isEmpty else { return people.count == 1 ? "1 speaker" : "\(people.count) speakers" }
        let more = people.count - named.count
        return named.joined(separator: ", ") + (more > 0 ? " +\(more)" : "")
    }

    /// "42 min", "1 h 05 min"; under a minute, "under 1 min".
    public static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 60 else { return "under 1 min" }
        let minutes = Int(seconds / 60)
        guard minutes >= 60 else { return "\(minutes) min" }
        return String(format: "%d h %02d min", minutes / 60, minutes % 60)
    }

    /// A line's time in the meeting, as the live timer shows time ("12:34", "1:02:03").
    public static func lineTime(_ seconds: Double) -> String {
        let seconds = seconds.isFinite ? seconds : 0
        return recordingTimerString(from: Date(timeIntervalSince1970: 0), to: Date(timeIntervalSince1970: seconds))
    }

    /// A month section's title, from a day folder's name ("2026-12-16" → "December 2026"); the name itself when it is
    /// not a date.
    public static func monthTitle(day: String, locale: Locale = .current) -> String {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        guard parts.count >= 2, let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: 1)) else { return day }
        return formatter("MMMMyyyy", locale: locale, timeZone: calendar.timeZone).string(from: date)
    }

    /// A row's date and time ("Wed 16 Dec 2026 · 14:22").
    public static func rowDate(_ date: Date?, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        guard let date else { return "Date unknown" }
        return formatter("EEEdMMMyyyy", locale: locale, timeZone: timeZone).string(from: date)
            + " · " + formatter("jmm", locale: locale, timeZone: timeZone).string(from: date)
    }

    /// The detail header's date ("Wednesday 16 December 2026 at 14:22").
    public static func detailDate(_ date: Date?, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        guard let date else { return "Date unknown" }
        return formatter("EEEEdMMMMyyyy", locale: locale, timeZone: timeZone).string(from: date)
            + " at " + formatter("jmm", locale: locale, timeZone: timeZone).string(from: date)
    }

    static func formatter(_ template: String, locale: Locale, timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter
    }
}
