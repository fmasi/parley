import Foundation
import Testing
@testable import TranscriberCore

/// Summarize / Regenerate in the Meetings window (owner feedback on 0.13.0-beta.1): when it is offered, why not when it
/// is not (each reason names where to turn it on), where the transcript goes (host only), and what happens to the
/// summary a Regenerate replaces.
@Suite struct MeetingSummaryActionTests {
    private static let key = MeetingKey(rawValue: "2026-12-16/140000-weekly")!
    private static let other = MeetingKey(rawValue: "2026-12-16/150000-planning")!

    private static func config(_ endpoint: String? = "https://api.openai.com/v1", enabled: Bool = true,
                               model: SummaryModelChoice? = nil) -> Config {
        var config = Config.default
        config.summary = endpoint.map { SummaryConfig(enabled: enabled, endpoint: $0, model: "gpt") }
        config.summaryModel = model
        return config
    }

    // MARK: - Which route can summarize

    @Test func anEndpointRouteIsAvailableAndSaysWhereTheTranscriptGoesByHostOnly() {
        let token = "https://api.openai.com/v1/chat?key=SECRET123"
        #expect(MeetingSummaryAction.availability(config: Self.config(token)) == .available(.remote("api.openai.com")))
        #expect(MeetingSummaryAction.availability(config: Self.config("http://127.0.0.1:1234"))
            == .available(.thisMac("127.0.0.1:1234")))
        #expect(MeetingSummaryAction.availability(config: Self.config("http://localhost:1234", model: .ownEndpoint))
            == .available(.thisMac("localhost:1234")))
        // Not a URL: the destination is unknown, and nothing of the string is echoed (it may carry a token).
        #expect(MeetingSummaryAction.availability(config: Self.config("not a url SECRET")) == .available(.remote(nil)))
    }

    @Test func noRouteIsUnavailableWithAReasonThatNamesSettings() {
        let off = MeetingSummaryAction.availability(config: Self.config(model: .off))
        let disabled = MeetingSummaryAction.availability(config: Self.config(enabled: false))
        let none = MeetingSummaryAction.availability(config: Self.config(nil))
        let blank = MeetingSummaryAction.availability(config: Self.config("", model: .ownEndpoint))
        let onDevice = MeetingSummaryAction.availability(config: Self.config(model: .appleIntelligence))
        let noConfig = MeetingSummaryAction.availability(config: nil)
        #expect(off == .unavailable(LibraryWindowText.summaryOff))
        #expect(disabled == .unavailable(LibraryWindowText.summaryOff))
        #expect(none == .unavailable(LibraryWindowText.summaryNotSetUp))
        #expect(blank == .unavailable(LibraryWindowText.summaryNotSetUp))
        #expect(noConfig == .unavailable(LibraryWindowText.summaryNotSetUp))
        #expect(onDevice == .unavailable(LibraryWindowText.summaryOnDeviceNotYet))
        for reason in [LibraryWindowText.summaryOff, LibraryWindowText.summaryNotSetUp, LibraryWindowText.summaryOnDeviceNotYet] {
            #expect(reason.contains("Settings → Summary"), "\(reason)")
        }
    }

    /// The route is decided by `SummaryRoute.resolve` — one rule — so the button is never offered where the summarizer
    /// would skip, nor refused where it would run.
    @Test func availabilityAgreesWithTheRouteTheSummarizerTakes() {
        let configs = [Self.config(), Self.config(model: .off), Self.config(enabled: false), Self.config(nil),
                       Self.config(model: .appleIntelligence), Self.config("http://localhost:1", model: .ownEndpoint)]
        for config in configs {
            let available: Bool
            if case .available = MeetingSummaryAction.availability(config: config) { available = true } else { available = false }
            let runs: Bool
            if case .endpoint = SummaryRoute.resolve(config) { runs = true } else { runs = false }
            #expect(available == runs)
        }
    }

    // MARK: - The offer

    @Test func noSummaryOffersSummarizeAndASummaryOffersRegenerate() {
        let summarize = MeetingSummaryAction.offer(for: Self.key, hasSummary: false, availability: .available(.thisMac("localhost:1234")),
                                                   pause: nil, run: nil, inFlight: false)
        #expect(summarize.kind == .summarize)
        #expect(summarize.title == LibraryWindowText.summarize)
        #expect(summarize.isEnabled)
        #expect(summarize.confirmation == nil, "a first summary replaces nothing")
        let regenerate = MeetingSummaryAction.offer(for: Self.key, hasSummary: true, availability: .available(.thisMac("localhost:1234")),
                                                    pause: nil, run: nil, inFlight: false)
        #expect(regenerate.kind == .regenerate)
        #expect(regenerate.title == LibraryWindowText.regenerate)
        #expect(regenerate.isEnabled)
        #expect(regenerate.confirmation?.message.contains(SummaryBackup.marker) == true, "it says the old summary is kept")
    }

    /// Before the transcript is sent to a remote endpoint from the button, the button says where (host only).
    @Test func aRemoteEndpointIsNamedBeforeAnythingIsSent() {
        let remote = MeetingSummaryAction.offer(for: Self.key, hasSummary: false, availability: .available(.remote("api.openai.com")),
                                                pause: nil, run: nil, inFlight: false)
        #expect(remote.note == LibraryWindowText.summarySendsTo("api.openai.com"))
        #expect(remote.note?.contains("api.openai.com") == true)
        let unknown = MeetingSummaryAction.offer(for: Self.key, hasSummary: false, availability: .available(.remote(nil)),
                                                 pause: nil, run: nil, inFlight: false)
        #expect(unknown.note == LibraryWindowText.summarySendsToEndpoint)
        let regenerate = MeetingSummaryAction.offer(for: Self.key, hasSummary: true, availability: .available(.remote("api.openai.com")),
                                                    pause: nil, run: nil, inFlight: false)
        #expect(regenerate.confirmation?.message.contains("api.openai.com") == true)
        let local = MeetingSummaryAction.offer(for: Self.key, hasSummary: false, availability: .available(.thisMac("localhost:1234")),
                                               pause: nil, run: nil, inFlight: false)
        #expect(local.note == LibraryWindowText.summaryOnThisMac("localhost:1234"))
    }

    @Test func itIsRefusedWithAReasonNeverASilentNoOp() {
        let available = MeetingSummaryAction.Availability.available(.thisMac("localhost:1234"))
        let routeOff = MeetingSummaryAction.offer(for: Self.key, hasSummary: false, availability: .unavailable(LibraryWindowText.summaryOff),
                                                  pause: nil, run: nil, inFlight: false)
        #expect(!routeOff.isEnabled)
        #expect(routeOff.note == LibraryWindowText.summaryOff)
        #expect(routeOff.opensSettings)
        for pause in [LibraryPause.recording, .transcribing] {
            let paused = MeetingSummaryAction.offer(for: Self.key, hasSummary: false, availability: available, pause: pause, run: nil, inFlight: false)
            #expect(!paused.isEnabled)
            #expect(paused.note == LibraryWindowText.summaryOffWhileBusy)
            #expect(!paused.opensSettings)
        }
        let another = MeetingSummaryAction.offer(for: Self.key, hasSummary: false, availability: available,
                                                 pause: nil, run: MeetingSummaryRun(key: Self.other, state: .running), inFlight: false)
        #expect(!another.isEnabled, "one at a time")
        #expect(another.note == LibraryWindowText.summaryAnotherRunning)
        let inFlight = MeetingSummaryAction.offer(for: Self.key, hasSummary: false, availability: available, pause: nil, run: nil, inFlight: true)
        #expect(!inFlight.isEnabled, "its auto-summary or its rename is still running")
        #expect(inFlight.note == LibraryWindowText.summaryInFlight)
        // The route's reason comes first: waiting would not make it available.
        let both = MeetingSummaryAction.offer(for: Self.key, hasSummary: false, availability: .unavailable(LibraryWindowText.summaryOff),
                                              pause: .recording, run: nil, inFlight: false)
        #expect(both.note == LibraryWindowText.summaryOff)
    }

    @Test func theRunningMeetingSaysSoAndAFailureSaysWhy() {
        let available = MeetingSummaryAction.Availability.available(.thisMac("localhost:1234"))
        let running = MeetingSummaryAction.offer(for: Self.key, hasSummary: true, availability: available, pause: nil,
                                                 run: MeetingSummaryRun(key: Self.key, state: .running), inFlight: false)
        #expect(running.isRunning)
        #expect(!running.isEnabled)
        #expect(running.note == LibraryWindowText.summarizing)
        let failed = MeetingSummaryAction.offer(for: Self.key, hasSummary: false, availability: available, pause: nil,
                                                run: MeetingSummaryRun(key: Self.key, state: .failed("Couldn't reach the summary endpoint")),
                                                inFlight: false)
        #expect(failed.isEnabled, "try again")
        #expect(failed.failure == LibraryWindowText.summaryFailed("Couldn't reach the summary endpoint"))
        let elsewhere = MeetingSummaryAction.offer(for: Self.other, hasSummary: false, availability: available, pause: nil,
                                                   run: MeetingSummaryRun(key: Self.key, state: .failed("x")), inFlight: false)
        #expect(elsewhere.failure == nil, "another meeting's failure is not this one's")
        #expect(elsewhere.isEnabled, "a failed run holds nothing")
    }

    // MARK: - The summary a Regenerate replaces

    @Test func theBackupIsNamedAfterWhenTheOldSummaryWasWritten() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let written = calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 14, minute: 5, second: 9))!
        let name = SummaryBackup.name(forSessionId: "140000-weekly", writtenAt: written, timeZone: TimeZone(identifier: "UTC")!) { _ in false }
        #expect(name == "140000-weekly-summary.previous-20261216-140509.md")
        let taken: Set = ["140000-weekly-summary.previous-20261216-140509.md", "140000-weekly-summary.previous-20261216-140509-2.md"]
        let next = SummaryBackup.name(forSessionId: "140000-weekly", writtenAt: written, timeZone: TimeZone(identifier: "UTC")!) { taken.contains($0) }
        #expect(next == "140000-weekly-summary.previous-20261216-140509-3.md", "never over another backup")
    }

    /// The backup is one of the session's files to every reader that sorts the folder: `SessionRenamer` renames it with
    /// the session, and neither the picker, the library nor the index takes it for a transcript or a skipped file.
    @Test func theBackupMovesWithTheSessionAndIsNeverReadAsARecording() {
        let id = "140000-weekly"
        let backup = SummaryBackup.name(forSessionId: id, writtenAt: Date(timeIntervalSince1970: 0), timeZone: .current) { _ in false }
        #expect(SessionRenamer.belongs(backup, to: id))
        #expect(SessionRenamer.renamed(backup, from: id, to: "140000-planning").hasPrefix("140000-planning-summary.previous-"))
        #expect(!backup.hasSuffix(".json"), "only a .json is a transcript or a skipped file")
        let names = [backup, "\(id).json", "\(id)-summary.md"]
        let root = URL(fileURLWithPath: "/lib", isDirectory: true)
        #expect(PastRecordings.list(root: root, days: [.init(day: "2026-12-16", names: names)], limit: 10).map(\.name) == ["weekly"])
        #expect(LibraryReconcile.transcripts(day: "2026-12-16", names: names).map(\.sessionId) == [id])
        #expect(LibraryReconcile.skipped(names: names).isEmpty)
        // Fits the bytes `maxSessionIdBytes` leaves for the longest file named from a session id.
        let longId = String(repeating: "é", count: maxSessionIdBytes / 2)
        let longest = SummaryBackup.name(forSessionId: longId, writtenAt: Date(), timeZone: .current) { !$0.hasSuffix("-9.md") }
        #expect(longest.utf8.count <= 255)
    }

    @Test func keepingAsideCopiesTheOldSummaryAndLeavesItInPlace() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("summary-backup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let summary = dir.appendingPathComponent("140000-weekly-summary.md")
        #expect(try SummaryBackup.keepAside(summary) == nil, "nothing to keep")
        try "old notes".write(to: summary, atomically: true, encoding: .utf8)
        let kept = try #require(try SummaryBackup.keepAside(summary))
        #expect(kept.lastPathComponent.hasPrefix("140000-weekly" + SummaryBackup.marker))
        #expect(try String(contentsOf: kept, encoding: .utf8) == "old notes")
        #expect(try String(contentsOf: summary, encoding: .utf8) == "old notes", "the summary stays until the new one replaces it")
        let again = try #require(try SummaryBackup.keepAside(summary))
        #expect(again != kept, "a second backup never overwrites the first")
    }
}
