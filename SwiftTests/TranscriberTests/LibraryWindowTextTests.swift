import Foundation
import Testing
@testable import TranscriberCore

/// The Meetings window's words (#152, spec §3 "Copy for key states"): every string the window shows is built here, so
/// it is pinned here — the honest ones above all: a folder that is not reachable is never "No meetings".
@Suite struct LibraryWindowTextTests {
    private typealias T = LibraryWindowText
    private let gb = Locale(identifier: "en_GB")
    private let utc = TimeZone(identifier: "UTC")!

    private func person(_ label: String, named: Bool = true) -> MeetingRecord.Person {
        MeetingRecord.Person(label: label, isNamed: named, source: "remote", seconds: 10)
    }

    @Test func theMenuRowAndTheWindowHaveTheirNames() {
        #expect(T.menuTitle == "Meetings…")
        #expect(T.menuIcon == "text.book.closed")
        #expect(T.windowTitle == "Meetings")
    }

    @Test func anEmptyLibraryInvitesTheFirstRecording() {
        #expect(T.emptyTitle == "No meetings yet.")
        #expect(T.emptyBody == "Recordings you make appear here with their transcript and summary.")
        #expect(T.openRecordingsFolder == "Open Recordings Folder")
    }

    @Test func theFirstBuildSaysHowFarItIs() {
        #expect(T.firstBuildTitle(read: 120, of: 214) == "Reading your recordings… 120 of 214.")
        #expect(T.firstBuildTitle(read: 0, of: nil) == "Reading your recordings…", "before the first listing, no count")
        #expect(T.firstBuildTitle(read: 3, of: 2) == "Reading your recordings…", "a count that does not add up is not shown")
        #expect(T.firstBuildBody == "You can browse now. Search covers what has been read so far.")
    }

    @Test func noResultsQuotesTheQueryAndSaysWhatWasSearched() {
        #expect(T.noResults(query: "budget", read: nil, of: nil) == "No meetings match “budget”.")
        #expect(T.noResults(query: "budget", read: 120, of: 214)
                == "No meetings match “budget” in the 120 of 214 recordings read so far.")
    }

    @Test func aFolderThatDoesNotAnswerIsNeverNoMeetings() {
        let checked = Date(timeIntervalSince1970: 1_797_430_920)   // 16 Dec 2026, 14:22 UTC
        #expect(T.folderNotAnsweringTitle == "The recordings folder isn’t answering.")
        #expect(T.folderNotAnsweringBody(lastRead: checked, locale: gb, timeZone: utc)
                == "Showing what Parley last read on 16 Dec at 14:22. Transcripts and audio can’t be opened until it is back.")
        #expect(T.folderNotAnsweringBody(lastRead: nil, locale: gb, timeZone: utc)
                == "Transcripts and audio can’t be opened until it is back.")
        #expect(T.folderMissingTitle == "The recordings folder can’t be found.")
        #expect(T.unreachableFooter(meetings: 214) == "214 meetings · recordings folder not reachable")
        #expect(T.unreachableEmpty == "Recordings folder not reachable. Nothing was read from it yet.")
        for text in [T.folderNotAnsweringTitle, T.folderMissingTitle, T.unreachableEmpty, T.unreachableFooter(meetings: 0)] {
            #expect(!text.contains("No meetings"))
        }
    }

    @Test func unreadableAndSkippedFilesAreCountedInWords() {
        #expect(T.unreadable(1) == "1 recording couldn’t be read and isn’t searchable.")
        #expect(T.unreadable(3) == "3 recordings couldn’t be read and aren’t searchable.")
        #expect(T.skipped(1) == "1 file in the recordings folder isn’t named like a recording, so it was skipped.")
        #expect(T.skipped(2) == "2 files in the recordings folder aren’t named like a recording, so they were skipped.")
        #expect(T.failureReason(.unreadable) == "Couldn’t be read.")
        #expect(T.failureReason(.notJSON) == "Not a transcript: the file isn’t JSON.")
        #expect(T.failureReason(.notATranscript) == "Not a transcript: it holds no lines.")
        #expect(T.failureReason(.partlyRead) == "Too long: only its first lines are searchable.")
        #expect(T.skippedReason == "Skipped: not named like a recording (HHMMSS-name.json).")
    }

    @Test func theFooterCountsAndSaysWhenItIsPaused() {
        #expect(T.upToDateFooter(meetings: 214) == "214 meetings · up to date")
        #expect(T.upToDateFooter(meetings: 1) == "1 meeting · up to date")
        #expect(T.notSearchableFooter(meetings: 10, unread: 2) == "10 meetings · 2 not searchable")
        #expect(T.buildingFooter(meetings: 120, unread: 94) == "120 meetings · reading 94 more")
        #expect(T.pausedFooter(.recording, unread: 3) == "Updating paused while Parley records · 3 recordings to read")
        #expect(T.pausedFooter(.recording, unread: 1) == "Updating paused while Parley records · 1 recording to read")
        #expect(T.pausedFooter(.transcribing, unread: 0) == "Updating paused while Parley transcribes")
        #expect(T.pausedEmpty(.recording) == "Your meetings appear here once Parley has read them. Updating is paused while Parley records.")
    }

    @Test func theRecordingInProgressRowAndPlaybackWhileRecording() {
        #expect(T.recordingNow(since: Date(timeIntervalSince1970: 0), now: Date(timeIntervalSince1970: 761)) == "Recording now · 12:41")
        #expect(T.transcribingNow == "Transcribing the last recording")
        #expect(T.inProgressDetail == "It appears here when it finishes.")
        #expect(T.playOffWhileRecording == "Playback is off while Parley records or transcribes, so it can’t end up in a recording.")
        #expect(T.playUnsupportedFormat == "Playing from a line isn’t supported for this older recording format.")
        #expect(T.playbackFailed == "This audio couldn’t be played.")
    }

    @Test func searchStatesHaveHonestCopy() {
        #expect(T.searchUnavailable
                == "Search isn’t available on this Mac (the system database has no full-text search). The list still works.")
        #expect(T.searchTookTooLong == "That search took too long. Add words, or use longer ones, to narrow it.")
        #expect(T.moreResults(50) == "Showing the first 50 meetings that match. Add words to narrow the search.")
    }

    @Test func theDetailSaysWhatItHides() {
        #expect(T.noSummary == "No summary for this meeting.")
        #expect(T.hiddenLines(0) == nil)
        #expect(T.hiddenLines(1) == "1 line hidden: echo, noise, repeats")
        #expect(T.hiddenLines(12) == "12 lines hidden: echo, noise, repeats")
        #expect(T.changedSinceRead == "This recording changed since Parley last read it. Updating…")
        #expect(T.detailNotAnswering == "This recording can’t be opened until the recordings folder answers again.")
        #expect(T.detailGone == "This recording is no longer in the recordings folder.")
    }

    @Test func peopleAreNamedFirstThenCounted() {
        #expect(T.people([]) == "No speech")
        #expect(T.people([person("Remote Speaker 1", named: false)]) == "1 speaker")
        #expect(T.people([person("Remote Speaker 1", named: false), person("Local Speaker 1", named: false), person("Remote Speaker 2", named: false)])
                == "3 speakers")
        #expect(T.people([person("Ana"), person("Marc")]) == "Ana, Marc")
        #expect(T.people([person("Remote Speaker 1", named: false), person("Ana"), person("Marc"), person("Lea")])
                == "Ana, Marc +2", "named people come first; everyone else is counted")
        #expect(T.people([person("Ana"), person("Remote Speaker 3", named: false)]) == "Ana +1")
    }

    @Test func durationsReadLikeAMeeting() {
        #expect(T.duration(0) == "under 1 min")
        #expect(T.duration(59) == "under 1 min")
        #expect(T.duration(60) == "1 min")
        #expect(T.duration(42 * 60 + 29) == "42 min")
        #expect(T.duration(3_600) == "1 h 00 min")
        #expect(T.duration(3_900) == "1 h 05 min")
        #expect(T.duration(.nan) == "under 1 min")
    }

    @Test func datesAndTimesFollowTheLocale() {
        let date = Date(timeIntervalSince1970: 1_797_430_920)   // Wed 16 Dec 2026, 14:22 UTC
        #expect(T.monthTitle(day: "2026-12-16", locale: gb) == "December 2026")
        #expect(T.monthTitle(day: "not-a-day", locale: gb) == "not-a-day")
        #expect(T.rowDate(date, locale: gb, timeZone: utc) == "Wed, 16 Dec 2026 · 14:22")
        #expect(T.rowDate(nil, locale: gb, timeZone: utc) == "Date unknown")
        #expect(T.detailDate(date, locale: gb, timeZone: utc) == "Wednesday, 16 December 2026 at 14:22")
        #expect(T.lineTime(754) == "12:34")
        #expect(T.lineTime(3_723) == "1:02:03")
        #expect(T.lineTime(-3) == "00:00")
    }
}
