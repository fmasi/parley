import Foundation
import Testing
@testable import TranscriberCore

/// The Meetings window's detail pane (#152, spec §4.5): always the record on disk, never the cache — read off the main
/// thread on the window's own bounded folder reader — and what the pane shows of it.
@Suite struct MeetingDetailTests {
    private typealias F = LibraryFixture
    private let gb = Locale(identifier: "en_GB")
    private let utc = TimeZone(identifier: "UTC")!
    private let weekly = "2026-12-16/140000-weekly"

    private func reader(_ folder: FakeLibraryFolder, reads: FolderReads? = nil, seconds: Double = 10) -> MeetingDetailReader {
        MeetingDetailReader(folder: folder, reads: reads ?? FolderReads(label: "eu.fmasi.parley.library-window-reads.test"),
                            seconds: seconds, calendar: F.utc)
    }

    private func lines() -> [LabeledSegment] {
        [F.line("Ana", "the budget is approved", at: 0), F.line("Marc", "noise", at: 2, source: "local", filtered: true),
         F.line("Marc", "thanks", at: 4, source: "local")]
    }

    // MARK: - Reading

    @Test func theDetailIsTheTranscriptAndSummaryOnDisk() async throws {
        let folder = FakeLibraryFolder()
        try folder.put("2026-12-16/140000-weekly.json", transcript: lines())
        folder.put("2026-12-16/140000-weekly-summary.md", text: "# Weekly\nApproved.")
        guard case .loaded(let content) = await reader(folder).load(try F.key(weekly), in: FakeLibraryFolder.root) else {
            Issue.record("expected the meeting")
            return
        }
        #expect(content.record.lines.map(\.text) == ["the budget is approved", "thanks"])
        #expect(content.record.hiddenLineCount == 1)
        #expect(content.summary == "# Weekly\nApproved.")
        #expect(content.source == folder.stamp(of: try F.key(weekly).transcript(in: FakeLibraryFolder.root)))
        #expect(content.summarySource == folder.stamp(of: try F.key(weekly).summary(in: FakeLibraryFolder.root)))
    }

    @Test func aMeetingWithNoSummaryIsLoadedWithout() async throws {
        let folder = FakeLibraryFolder()
        try folder.put("2026-12-16/140000-weekly.json", transcript: lines())
        guard case .loaded(let content) = await reader(folder).load(try F.key(weekly), in: FakeLibraryFolder.root) else {
            Issue.record("expected the meeting")
            return
        }
        #expect(content.summary == nil && content.summarySource == nil)
    }

    @Test func aGoneOrBrokenTranscriptIsSaidSo() async throws {
        let folder = FakeLibraryFolder()
        #expect(await reader(folder).load(try F.key(weekly), in: FakeLibraryFolder.root) == .gone)
        folder.put("2026-12-16/140000-weekly.json", text: "not json")
        #expect(await reader(folder).load(try F.key(weekly), in: FakeLibraryFolder.root) == .unreadable(.notJSON))
        folder.put("2026-12-16/140000-weekly.json", text: "{\"metadata\": {}}")
        #expect(await reader(folder).load(try F.key(weekly), in: FakeLibraryFolder.root) == .unreadable(.notATranscript))
    }

    @Test func aTranscriptThatChangesUnderTheReadIsReadAgain() async throws {
        let folder = FakeLibraryFolder()
        try folder.put("2026-12-16/140000-weekly.json", transcript: lines())
        let changes = Counter()
        folder.beforeContents = { path in
            // Rewritten once, while the first read is under way: the second read is whole.
            if path.hasSuffix(".json"), changes.value == 0 { changes.increment(); try? folder.put("2026-12-16/140000-weekly.json", transcript: [F.line("Ana", "rewritten", at: 0)]) }
        }
        guard case .loaded(let content) = await reader(folder).load(try F.key(weekly), in: FakeLibraryFolder.root) else {
            Issue.record("read again once it held still")
            return
        }
        #expect(content.record.lines.map(\.text) == ["rewritten"])
    }

    @Test func aTranscriptTooLargeToReadIsNeverRead() async throws {
        let folder = FakeLibraryFolder()
        try folder.put("2026-12-16/140000-weekly.json", transcript: lines())
        folder.claimSize("2026-12-16/140000-weekly.json", LibraryFolderReads.maximumTranscriptBytes + 1)
        #expect(await reader(folder).load(try F.key(weekly), in: FakeLibraryFolder.root) == .unreadable(.unreadable))
    }

    @Test func aTranscriptThatKeepsChangingIsNotShownHalfRead() async throws {
        let folder = FakeLibraryFolder()
        try folder.put("2026-12-16/140000-weekly.json", transcript: lines())
        folder.beforeContents = { path in
            if path.hasSuffix(".json") { try? folder.put("2026-12-16/140000-weekly.json", transcript: [F.line("Ana", "again", at: 0)]) }
        }
        #expect(await reader(folder).load(try F.key(weekly), in: FakeLibraryFolder.root) == .changing)
    }

    @Test func aFolderThatDoesNotAnswerIsBoundedAndSaid() async throws {
        let folder = FakeLibraryFolder()
        try folder.put("2026-12-16/140000-weekly.json", transcript: lines())
        let hang = DispatchSemaphore(value: 0)
        let hung = FolderReads(label: "eu.fmasi.parley.library-window-reads.test-hang", beforeEachRead: { _ in hang.wait() })
        let reader = reader(folder, reads: hung, seconds: 0.2)
        #expect(await reader.load(try F.key(weekly), in: FakeLibraryFolder.root) == .notAnswering)
        #expect(await reader.probe(root: FakeLibraryFolder.root) == .notAnswering)
        for _ in 0..<4 { hang.signal() }
    }

    @Test func theRootIsProbedForPresentMissingOrNotListing() async throws {
        let folder = FakeLibraryFolder()
        #expect(await reader(folder).probe(root: FakeLibraryFolder.root) == .present)
        #expect(await reader(folder).probe(root: URL(fileURLWithPath: "/elsewhere", isDirectory: true)) == .missing)
        folder.setListable("", false)
        folder.put("marker", text: "")   // the folder is there (a file in it exists), it only does not list
        #expect(await reader(folder).probe(root: FakeLibraryFolder.root) == .notAnswering, "there but not listing is never 'can't be found'")
    }

    @MainActor @Test func theFolderIsReadOnTheWindowsOwnQueueNeverMain() async throws {
        let folder = FakeLibraryFolder()
        try folder.put("2026-12-16/140000-weekly.json", transcript: lines())
        _ = await MeetingDetailReader(folder: folder, calendar: F.utc).load(try F.key(weekly), in: FakeLibraryFolder.root)
        #expect(folder.callsOnMain == 0)
        #expect(folder.queueLabels.allSatisfy { $0.hasPrefix("eu.fmasi.parley.library-window-reads") }, "\(folder.queueLabels)")
    }

    // MARK: - What the pane shows

    private func content(summary: String? = nil, source: SourceStamp = SourceStamp(size: 1, modifiedNanoseconds: 1)) throws -> MeetingDetailContent {
        let record = try F.record(weekly, lines(), recordedAt: Date(timeIntervalSince1970: 1_797_430_920))
        return MeetingDetailContent(record: record, source: source, summary: summary,
                                    summarySource: summary.map { _ in SourceStamp(size: 2, modifiedNanoseconds: 2) },
                                    timeline: LibraryPlaybackTimeline(metadata: nil))
    }

    @Test func theSummaryComesFirstWhenThereIsOne() throws {
        let with = MeetingDetailPresentation.make(try content(summary: "Approved."), indexed: nil, locale: gb, timeZone: utc)
        #expect(with.initialTab == .summary)
        #expect(with.summary == "Approved.")
        let without = MeetingDetailPresentation.make(try content(), indexed: nil, locale: gb, timeZone: utc)
        #expect(without.initialTab == .transcript)
        #expect(without.summary == nil)
        #expect(without.summaryPlaceholder == LibraryWindowText.noSummary)
    }

    @Test func theHeaderSaysWhoWhenHowLongAndWhatIsHidden() throws {
        let shown = MeetingDetailPresentation.make(try content(), indexed: nil, locale: gb, timeZone: utc)
        #expect(shown.title == "weekly")
        #expect(shown.date == "Wednesday, 16 December 2026 at 14:22")
        #expect(shown.duration == "under 1 min")
        #expect(shown.people == "Ana, Marc")
        #expect(shown.hiddenLines == "1 line hidden: echo, noise, repeats")
        #expect(shown.quality == (try content()).record.qualityLine)
        #expect(shown.audioNotice == RecordingAudioAvailability(status: .notListed, redetectable: []).notice)
        #expect(shown.turns.map(\.speaker) == ["Ana", "Marc"])
    }

    @Test func aRecordingChangedSinceTheIndexReadItIsSaid() throws {
        let stamp = SourceStamp(size: 1, modifiedNanoseconds: 1)
        let shown = try content(source: stamp)
        let detail = MeetingDetail(shown.record, hasSummary: false, source: stamp, indexedAt: nil)
        #expect(!MeetingDetailPresentation.make(shown, indexed: .found(detail, renamedFrom: nil), locale: gb, timeZone: utc).changedSinceRead)
        let older = MeetingDetail(shown.record, hasSummary: false, source: SourceStamp(size: 1, modifiedNanoseconds: 0), indexedAt: nil)
        #expect(MeetingDetailPresentation.make(shown, indexed: .found(older, renamedFrom: nil), locale: gb, timeZone: utc).changedSinceRead)
        let summaryAppeared = try content(summary: "new", source: stamp)
        #expect(MeetingDetailPresentation.make(summaryAppeared, indexed: .found(detail, renamedFrom: nil), locale: gb, timeZone: utc).changedSinceRead,
                "a summary written since the index read it")
        #expect(MeetingDetailPresentation.make(shown, indexed: .notFound(shown.record.key), locale: gb, timeZone: utc).changedSinceRead,
                "on disk and not in the index yet")
        #expect(!MeetingDetailPresentation.make(shown, indexed: nil, locale: gb, timeZone: utc).changedSinceRead, "not known")
    }
}
