import Foundation
import os

/// A Summarize or Regenerate the Meetings window is running or ran (owner feedback, 0.13.0-beta.1): one at a time.
public struct MeetingSummaryRun: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case running
        /// Why it did not write a summary: the provider's reason (`SummaryOutcome.failed`), or the route's.
        case failed(String)
    }

    public let key: MeetingKey
    public let state: State

    public init(key: MeetingKey, state: State) {
        self.key = key
        self.state = state
    }
}

/// Summarize / Regenerate in the Meetings window (owner feedback, 0.13.0-beta.1), the decisions only: whether a route can
/// summarize and, when not, why (naming Settings → Summary); where the transcript goes, by host only; what the button
/// offers for a meeting given Parley's activity and the run in progress. The run is the automatic summary's path — it
/// adds no route and no network path: `MeetingSummarizer.summarizeIfConfigured` through `SummaryRoute`, with its
/// disclosure stamp, keeping the summary a Regenerate replaces (`SummaryBackup`).
public enum MeetingSummaryAction {
    public enum Kind: Equatable, Sendable {
        /// The meeting has no summary.
        case summarize
        /// It has one; a new one replaces it, the old kept beside the transcript.
        case regenerate
    }

    /// Where the transcript goes, by host only (`SummaryDisclosure.destination`): never a path, a query or a token.
    public enum Destination: Equatable, Sendable {
        /// A loopback endpoint (`localhost`, `127.0.0.1`, `::1`): host and port.
        case thisMac(String)
        /// Anything else; nil when the endpoint does not parse (its text is never shown).
        case remote(String?)
    }

    public enum Availability: Equatable, Sendable {
        case available(Destination)
        /// No route can summarize; the reason names where to turn one on.
        case unavailable(String)
    }

    /// What the button offers for one meeting.
    public struct Offer: Equatable, Sendable {
        public let kind: Kind
        public let title: String
        public let isEnabled: Bool
        /// This meeting's summary is being written now.
        public let isRunning: Bool
        /// Under the button: why it is off, "Summarizing…", or where the transcript goes.
        public let note: String?
        /// The last run for this meeting failed: why.
        public let failure: String?
        /// The reason is the route's: Settings is where to turn one on.
        public let opensSettings: Bool
        /// Asked before a Regenerate: what happens to the summary it replaces, and where the transcript goes.
        public let confirmation: Confirmation?
    }

    public struct Confirmation: Equatable, Sendable {
        public let title: String
        public let message: String
        public let action: String
    }

    /// Whether the configured route can summarize, by `SummaryRoute.resolve` — the summarizer's own rule, so the button
    /// is never offered where the summarizer would skip. The on-device route has no provider in this build yet.
    public static func availability(config: Config?) -> Availability {
        guard let config else { return .unavailable(LibraryWindowText.summaryNotSetUp) }
        switch SummaryRoute.resolve(config) {
        case .endpoint(let summary):
            let destination = SummaryDisclosure.destination(of: summary.endpoint)
            return .available(destination.isRemote ? .remote(destination.host) : .thisMac(destination.host ?? ""))
        case .onDevice:
            return .unavailable(LibraryWindowText.summaryOnDeviceNotYet)
        case .off:
            if config.summaryModel == .off { return .unavailable(LibraryWindowText.summaryOff) }
            let endpoint = config.summary?.endpoint.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .unavailable(endpoint.isEmpty ? LibraryWindowText.summaryNotSetUp : LibraryWindowText.summaryOff)
        }
    }

    /// The button for `key`. Refused, always with the reason: no route (first: waiting would not change it), Parley not
    /// idle (only while idle, like Play: a summary is post-recording work, never beside a capture), another meeting's
    /// summary running (one at a time), the recording itself still in flight (its auto-summary, a rename).
    public static func offer(for key: MeetingKey, hasSummary: Bool, availability: Availability, pause: LibraryPause?,
                             run: MeetingSummaryRun?, inFlight: Bool) -> Offer {
        let kind: Kind = hasSummary ? .regenerate : .summarize
        let title = hasSummary ? LibraryWindowText.regenerate : LibraryWindowText.summarize
        let failure: String?
        if let run, run.key == key, case .failed(let why) = run.state { failure = LibraryWindowText.summaryFailed(why) } else { failure = nil }
        func refused(_ note: String, settings: Bool = false, running: Bool = false) -> Offer {
            Offer(kind: kind, title: title, isEnabled: false, isRunning: running, note: note, failure: failure,
                  opensSettings: settings, confirmation: nil)
        }
        let destination: Destination
        switch availability {
        case .unavailable(let why): return refused(why, settings: true)
        case .available(let where_): destination = where_
        }
        if let run, run.state == .running {
            return run.key == key ? refused(LibraryWindowText.summarizing, running: true) : refused(LibraryWindowText.summaryAnotherRunning)
        }
        if pause != nil { return refused(LibraryWindowText.summaryOffWhileBusy) }
        if inFlight { return refused(LibraryWindowText.summaryInFlight) }
        let note = Self.note(destination)
        let confirmation = hasSummary
            ? Confirmation(title: LibraryWindowText.regenerateTitle,
                           message: LibraryWindowText.regenerateMessage + (destination.isRemote ? " " + note : ""),
                           action: LibraryWindowText.regenerateAction)
            : nil
        return Offer(kind: kind, title: title, isEnabled: true, isRunning: false, note: note, failure: failure,
                     opensSettings: false, confirmation: confirmation)
    }

    /// Where the transcript goes, said under the button before anything is sent.
    static func note(_ destination: Destination) -> String {
        switch destination {
        case .thisMac(let host): return LibraryWindowText.summaryOnThisMac(host)
        case .remote(let host?): return LibraryWindowText.summarySendsTo(host)
        case .remote(nil): return LibraryWindowText.summarySendsToEndpoint
        }
    }
}

extension MeetingSummaryAction.Destination {
    var isRemote: Bool {
        if case .remote = self { return true }
        return false
    }
}

/// The summary a Regenerate replaces is never lost (owner feedback, 0.13.0-beta.1): it is copied beside the transcript as
/// `<id>-summary.previous-<yyyyMMdd-HHmmss>.md` (when it was written, local time; `-2`, `-3`… when that name is taken)
/// before the new one is written over it. The name is one of the session's files to every reader that sorts the folder:
/// `SessionRenamer.belongs` (`<id>-summary.`) renames it with the session; it is no `.json`, so neither the picker
/// (`PastRecordings`), the library (`LibraryReconcile.transcripts` / `skipped`) nor the MCP server reads it as a
/// recording; the summary they read is `<id>-summary.md` only. Its longest form fits what `maxSessionIdBytes` leaves.
public enum SummaryBackup {
    public static let marker = "-summary.previous-"

    /// The backup's file name for session `sessionId`'s summary written at `writtenAt`; `taken` answers whether a name is
    /// already in the folder.
    public static func name(forSessionId sessionId: String, writtenAt: Date, timeZone: TimeZone = .current,
                            taken: (String) -> Bool) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let base = sessionId + marker + formatter.string(from: writtenAt)
        var candidate = base + ".md"
        var n = 2
        while taken(candidate) {
            candidate = "\(base)-\(n).md"
            n += 1
        }
        return candidate
    }

    /// Copies the summary at `summary` (`<id>-summary.md`) aside, leaving it in place until the new one replaces it
    /// atomically. Returns the copy; nil when there is no summary. Throws when it cannot be copied — then nothing must be
    /// written over it.
    @discardableResult
    public static func keepAside(_ summary: URL) throws -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: summary.path) else { return nil }
        let file = summary.lastPathComponent
        guard file.hasSuffix("-summary.md") else { return nil }
        let id = String(file.dropLast("-summary.md".count))
        let written = (try? fm.attributesOfItem(atPath: summary.path)[.modificationDate] as? Date) ?? Date()
        let folder = summary.deletingLastPathComponent()
        let name = Self.name(forSessionId: id, writtenAt: written) { fm.fileExists(atPath: folder.appendingPathComponent($0).path) }
        let backup = folder.appendingPathComponent(name, isDirectory: false)
        try fm.copyItem(at: summary, to: backup)
        Logger.transcription.info("Kept the previous summary as \(name, privacy: .private)")
        return backup
    }
}
