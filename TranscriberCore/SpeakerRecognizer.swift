import Foundation
import os

/// The rename dialog's check of the voices Parley knows (#68, spec §4.4, §4.9 "For C1/C2").
///
/// The dialog never extracts: it reads the recording's prints from the store through
/// `SpeakerRecognitionRecord.usablePrints(of:in:)` (never a stale channel's), finds the dialog row
/// each print belongs to through `speaker_names`, and asks the pure `SpeakerMatcher` about them
/// against everyone saved — this recording's own contribution taken out first, so a row never
/// matches the print a Save of it filed (no self-reinforcement, spec §2.3).
///
/// Off (`speaker_memory` off) or with no reference in the transcript, the store is never opened.
/// Bounded (`checkSeconds`); never throws: a failure is a status. Logs counts only.
public enum SpeakerRecognizer {

    /// The dialog continues without the check after this (spec §4.4, §5).
    public static let checkSeconds: Double = 30

    /// A person as the dialog shows them: the id the store knows, the name the user gave.
    public struct PersonRef: Equatable, Hashable, Sendable {
        public let id: UUID
        public let name: String
        public let isMe: Bool

        public init(id: UUID, name: String, isMe: Bool) {
            self.id = id
            self.name = name
            self.isMe = isMe
        }
    }

    /// One dialog row's proposal.
    public enum Proposal: Equatable, Sendable {
        case recognised(PersonRef, score: Double, runnerUp: Double?)
        /// Best first, at most `SpeakerMemoryPolicy.maxSuggestions`.
        case suggested([(PersonRef, Double)])
        case noMatch
        case skipped(SpeakerMatcher.SkipReason)

        public static func == (a: Proposal, b: Proposal) -> Bool {
            switch (a, b) {
            case let (.recognised(p, s, r), .recognised(q, t, u)): return p == q && s == t && r == u
            case let (.suggested(x), .suggested(y)): return x.map(\.0) == y.map(\.0) && x.map(\.1) == y.map(\.1)
            case (.noMatch, .noMatch): return true
            case let (.skipped(x), .skipped(y)): return x == y
            default: return false
            }
        }

        /// The people offered: the recognised one, or the suggestions.
        public var people: [PersonRef] {
            switch self {
            case .recognised(let person, _, _): return [person]
            case .suggested(let scored): return scored.map(\.0)
            case .noMatch, .skipped: return []
            }
        }
    }

    /// What the dialog knows of a transcript, read once with its rows (off the main thread).
    public struct Recording: Equatable, Sendable {
        public let reference: UUID?
        public let staleTracks: Set<String>
        /// `metadata.speaker_names`.
        public let speakerNames: [String: String]
        /// Per channel, the labels the lines carry now.
        public let presentLabels: [String: Set<String>]
        /// `metadata.recorded_at`: what "last heard" shows for a Save.
        public let recordedAt: Date?

        public static let none = Recording(json: [:])

        public init(json: [String: Any]) {
            let metadata = json["metadata"] as? [String: Any] ?? [:]
            reference = SpeakerRecognitionRecord.reference(in: metadata)
            staleTracks = SpeakerRecognitionRecord.staleTracks(in: metadata)
            speakerNames = (metadata["speaker_names"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
            var present: [String: Set<String>] = [:]
            for case let segment as [String: Any] in json["segments"] as? [Any] ?? [] {
                guard let speaker = segment["speaker"] as? String else { continue }
                present[segment["source"] as? String ?? SpeakerRow.remoteTrack, default: []].insert(speaker)
            }
            presentLabels = present
            recordedAt = (metadata["recorded_at"] as? String).flatMap(Self.date(from:))
        }

        /// Whether a dialog row holds the lines nobody could be tied to ("Remote Unknown", or the name
        /// a Save gave it): never learned, never offered Me (`SpeakerPrintExtractor.isUnattributed`).
        public func isUnattributed(_ row: Row) -> Bool {
            SpeakerPrintExtractor.isUnattributed(label: row.id, track: row.track, names: speakerNames, present: presentLabels[row.track])
        }

        static func date(from raw: String) -> Date? {
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return fractional.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
        }
    }

    /// A dialog row: its label now (the pipeline's, or the name a Save gave it) and its channel.
    public struct Row: Equatable, Hashable, Sendable {
        public let id: String
        public let track: String

        public init(id: String, track: String) {
            self.id = id
            self.track = track
        }
    }

    public struct Check: Equatable, Sendable {
        public enum Status: String, Equatable, Sendable {
            /// `speaker_memory` is off: nothing was opened.
            case off
            /// The recording has no prints (no reference, or none usable): nothing to check.
            case nothingToCheck = "nothing_to_check"
            case checked
            case tookTooLong = "took_too_long"
            /// The store could not be read (key missing, seal broken, …).
            case unreadable
        }

        public let status: Status
        /// Per dialog row id.
        public let proposals: [String: Proposal]
        /// The print each dialog row may learn from at Save: its unnamed print, or the one a Save of it
        /// filed before. Process memory only (spec §4.7).
        public let prints: [String: CandidatePrint]
        /// Everyone saved, as the dialog may show them (the Me flag, the names).
        public let people: [PersonRef]
        /// What the matcher scored against, for the record (`speaker_recognition.thresholds`).
        public let policy: SpeakerMemoryPolicy?

        public init(status: Status, proposals: [String: Proposal] = [:], prints: [String: CandidatePrint] = [:],
                    people: [PersonRef] = [], policy: SpeakerMemoryPolicy? = nil) {
            self.status = status
            self.proposals = proposals
            self.prints = prints
            self.people = people
            self.policy = policy
        }

        public static func == (a: Check, b: Check) -> Bool {
            a.status == b.status && a.proposals == b.proposals && a.prints == b.prints && a.people == b.people && a.policy == b.policy
        }
    }

    /// The check, bounded, never throwing.
    public static func check(
        recording: Recording, rows: [Row], mode: SpeakerMemoryMode, store: @autoclosure () -> VoiceprintStore,
        policy: SpeakerMemoryPolicy, seconds: Double = checkSeconds
    ) async -> Check {
        guard mode == .on else { return Check(status: .off) }
        guard let ref = recording.reference else { return Check(status: .nothingToCheck) }
        let store = store()
        let check: Check
        do {
            check = try await withDeadline(seconds: seconds, label: "speaker memory: check") {
                try await compute(ref: ref, recording: recording, rows: rows, store: store, policy: policy)
            }
        } catch is DeadlineError {
            check = Check(status: .tookTooLong)
        } catch {
            check = Check(status: .unreadable)
        }
        log(check)
        return check
    }

    private static func compute(
        ref: UUID, recording: Recording, rows: [Row], store: VoiceprintStore, policy: SpeakerMemoryPolicy
    ) async throws -> Check {
        let metadata: [String: Any] = [SpeakerMemoryBackfill.recordKey: [
            SpeakerMemoryBackfill.refKey: ref.uuidString,
            SpeakerRecognitionRecord.staleTracksKey: recording.staleTracks.sorted(),
        ]]
        let prints = try await SpeakerRecognitionRecord.usablePrints(of: metadata, in: store)
        let people = try await store.people()
        return match(prints: prints, people: people, ref: ref, recording: recording, rows: rows, policy: policy)
    }

    /// The check from what the store holds. Pure.
    static func match(
        prints: RecordingPrints, people: [Person], ref: UUID, recording: Recording, rows: [Row], policy: SpeakerMemoryPolicy
    ) -> Check {
        let byRow = rowPrints(prints, recording: recording, rows: rows)
        let refs = people.map { PersonRef(id: $0.id, name: $0.name, isMe: $0.isMe) }
        guard !byRow.isEmpty else { return Check(status: .nothingToCheck, people: refs, policy: policy) }

        // This recording's own Save taken out: its prints, confirmations and rejections.
        let others = people.compactMap { person -> Person? in
            var person = person
            person.prints.removeAll { $0.source == ref }
            person.confirmations.removeAll { $0.source == ref }
            person.rejections.removeAll { $0.source == ref }
            return person.confirmations.isEmpty && person.prints.isEmpty ? nil : person
        }
        let decisions = SpeakerMatcher.decide(candidates: Array(byRow.values), people: others, policy: policy)
        let named = Dictionary(refs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var proposals: [String: Proposal] = [:]
        for (row, print) in byRow {
            switch decisions[print.row] {
            case .recognised(let scored, let runnerUp)?:
                if let person = named[scored.person] { proposals[row] = .recognised(person, score: scored.score, runnerUp: runnerUp) }
            case .suggested(let scored)?:
                proposals[row] = .suggested(scored.compactMap { s in named[s.person].map { ($0, s.score) } })
            case .noMatch?: proposals[row] = .noMatch
            case .skipped(let reason)?: proposals[row] = .skipped(reason)
            case nil: break
            }
        }
        return Check(status: .checked, proposals: proposals, prints: byRow, people: refs, policy: policy)
    }

    /// Each dialog row's print: a print's row (as the pipeline labelled it) is the dialog row its lines
    /// carry now, followed through `speaker_names` (`TranscriptRenamer.currentLabel`, as `EchoNotice`
    /// finds a row). Unsettled, or on a stale channel: no print. Two prints on one row (a rename that
    /// merged two speakers): neither, as a print of one voice cannot stand for two.
    static func rowPrints(_ prints: RecordingPrints, recording: Recording, rows: [Row]) -> [String: CandidatePrint] {
        let known = Set(rows)
        var found: [String: [CandidatePrint]] = [:]
        for print in prints.unnamed + prints.named.map(\.print) where !recording.staleTracks.contains(print.row.track) {
            guard let current = TranscriptRenamer.currentLabel(
                of: print.row.label, names: recording.speakerNames, present: recording.presentLabels[print.row.track]),
                  known.contains(Row(id: current, track: print.row.track)) else { continue }
            found[current, default: []].append(print)
        }
        return found.compactMapValues { $0.count == 1 ? $0[0] : nil }
    }

    private static func log(_ check: Check) {
        var recognised = 0, suggested = 0
        for proposal in check.proposals.values {
            switch proposal {
            case .recognised: recognised += 1
            case .suggested: suggested += 1
            default: break
            }
        }
        Logger.transcription.info(
            "Speaker memory check \(check.status.rawValue, privacy: .public): \(check.prints.count, privacy: .public) row(s) with a print, \(recognised, privacy: .public) recognised, \(suggested, privacy: .public) suggested")
    }
}
