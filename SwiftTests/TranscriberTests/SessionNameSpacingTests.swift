import Foundation
import Testing
@testable import TranscriberCore

/// Double spaces in recording names (owner feedback on 0.13.0-beta.1): a calendar title "ana / ben sync" lost its
/// `/` to `sanitizeFilename` and left "ana  ben sync". A NEW name has its runs of whitespace collapsed and its ends
/// trimmed wherever a name is sanitized — a recording's start, a rename (and the late calendar title, which is one), an
/// import. Files already on disk are not renamed; the Meetings window and the picker show their names collapsed.
@Suite struct SessionNameSpacingTests {
    private let title = "ana / ben sync"

    @Test func sanitizingCollapsesRunsOfWhitespaceAndTrims() {
        #expect(sanitizeFilename(title) == "ana ben sync")
        #expect(sanitizeFilename("  a \t b\n\nc  ") == "a b c")
        #expect(sanitizeFilename(" / ") == "")
        #expect(sanitizeFilename("a/b") == "ab", "a separator between two words is still removed, not spaced")
    }

    @Test func aNewRecordingsNameHasOneSpaceBetweenWords() {
        #expect(RecordingCoordinator.startNaming(sessionName: title, now: Date()).sanitized == "ana ben sync")
        #expect(RecordingCoordinator.startNaming(sessionName: " / ", now: Date()).sanitized == "", "nothing left: the bare time")
    }

    /// A rename — the dialog's, the name typed during a recording, a late calendar title — all go through `newSessionId`.
    @Test func aRenameHasOneSpaceBetweenWords() {
        #expect(SessionRenamer.newSessionId(oldId: "093000", name: title) == "093000-ana ben sync")
        #expect(SessionRenamer.newSessionId(oldId: "093000-old", name: "a  b") == "093000-a b")
    }

    @Test func anImportHasOneSpaceBetweenWords() {
        #expect(ImportPlan.recordingName(fileName: "ana / ben  sync.m4a", mode: .singleStream) == "ana ben sync")
        // `segmentSafe` collapses too, whatever reaches it: a trailing `-N` made ` N` never leaves two spaces.
        #expect(ImportPlan.segmentSafe("a  b-2") == "a b 2")
        #expect(ImportPlan.segmentSafe("  a \t b  ") == "a b")
    }

    /// Files already on disk keep their names: Save in the rename dialog with the name as it was (double space and all) is
    /// no rename.
    @Test func anExistingNameLeftAsItWasIsNotRenamed() {
        #expect(SessionRenamer.newSessionId(oldId: "093000-ana  ben", name: "ana  ben") == "093000-ana  ben")
        #expect(SessionRenamer.newSessionId(oldId: "093000-ana  ben ", name: "ana  ben ") == "093000-ana  ben ")
        // Changed by the user, it is a new name, sanitized as any.
        #expect(SessionRenamer.newSessionId(oldId: "093000-ana  ben", name: "ana ben") == "093000-ana ben")
    }

    @Test func theWindowAndThePickerShowAnOldNameWithOneSpace() throws {
        #expect(collapsingWhitespace("ana  ben sync") == "ana ben sync")
        #expect(collapsingWhitespace("  x  ") == "x")
        #expect(LibraryWindowText.shownTitle("ana  ben") == "ana ben")
        let record = try LibraryFixture.record("2026-12-16/140000-ana  ben sync", [LibraryFixture.line("Ana", "hi", at: 0)])
        let content = MeetingDetailContent(record: record, source: SourceStamp(size: 1, modifiedNanoseconds: 1), summary: nil,
                                           summarySource: nil, timeline: LibraryPlaybackTimeline(metadata: nil))
        #expect(MeetingDetailPresentation.make(content, indexed: nil).title == "ana ben sync")
        #expect(record.key.sessionId == "140000-ana  ben sync", "the file keeps its name")
    }
}
