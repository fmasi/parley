import Foundation
import os

/// The rename dialog's speaker-memory state, pure (#68, spec §2.2, §2.3, §4.4): what the check
/// proposed per row, what the user did with it (edited a field, "Not Anna", "This is me"), what each
/// card shows, and the Save's plan. The dialog holds one and only places what it says.
///
/// Rules:
/// - A recognised name fills a field only while it holds a pipeline label and the user has not
///   focused or edited it, and only when no other field holds that name already (a name a re-detect
///   carried onto another row wins, `SpeakerNameCarryOver`): otherwise it is a suggestion.
/// - "Not Anna" puts the label back; Anna is then suggest-only until a Save confirms her again.
/// - "This is me" is offered on the mic channel only, and on one row at a time.
/// - Nothing is offered on an echo voice's card, or on a channel whose prints are stale.
public struct SpeakerMemoryCards: Equatable, Sendable {

    /// What one card shows under its name field.
    public enum Card: Equatable, Sendable {
        /// The field holds the recognised name: "Recognised by voice" and a "Not <name>" button.
        case recognised(String)
        /// "Not <name>" was clicked: the hold note.
        case declined(String)
        /// "Sounds like:" with up to three names.
        case suggestions([String])
        /// An echo voice: "Not remembered: …" (beside the #244 notice).
        case echoNotRemembered
        case none
    }

    public private(set) var check: SpeakerRecognizer.Check?
    /// Rows whose field the user focused or edited: never filled.
    public private(set) var touched: Set<String> = []
    /// Rows a recognised name was filled into, and by whom.
    public private(set) var filled: [String: SpeakerRecognizer.PersonRef] = [:]
    /// Rows where the user clicked "Not <name>".
    public private(set) var declined: [String: SpeakerRecognizer.PersonRef] = [:]
    /// Rows whose proposal a card has shown ("Sounds like:", or a fill): only those were offered, so
    /// only those can be confirmed, corrected or turned away. A proposal for a row already named when
    /// it arrived was never seen.
    public private(set) var shown: Set<String> = []
    /// The mic row ticked "This is me"; nil when none.
    public private(set) var meRow: String?
    /// Whether the user changed the "This is me" ticks: a Save says false for the row that was Me.
    public private(set) var meChanged = false
    private var initialMeRow: String?

    public init() {}

    // MARK: The check

    /// The check's result, with the fields as they are: returns the fields to fill (row → name).
    public mutating func apply(_ check: SpeakerRecognizer.Check, rows: [SpeakerRecognizer.Row], fields: [String: String]) -> [String: String] {
        self.check = check
        initialMeRow = Self.meRow(rows: rows, fields: fields, people: check.people)
        if !meChanged { meRow = initialMeRow }
        let fills = fill(rows: rows, fields: fields)
        markShown(rows: rows, fields: fields.merging(fills) { _, new in new })
        return fills
    }

    /// A card shows a row's proposal while its field holds a label or nothing (or the name filled in).
    private mutating func markShown(rows: [SpeakerRecognizer.Row], fields: [String: String]) {
        guard let check else { return }
        for row in rows where check.proposals[row.id].map({ !$0.people.isEmpty }) ?? false {
            let field = (fields[row.id] ?? row.id).trimmingCharacters(in: .whitespacesAndNewlines)
            if filled[row.id] != nil || field.isEmpty || SpeakerNameCarryOver.isPipelineLabel(field) { shown.insert(row.id) }
        }
    }

    /// A re-detect rewrote `track`: its rows are new, so what was decided about the old ones goes, and
    /// the fresh check's proposals for that channel replace the old (the other channel keeps its own).
    public mutating func applyRedetect(
        _ fresh: SpeakerRecognizer.Check, track: String, rows: [SpeakerRecognizer.Row], fields: [String: String]
    ) -> [String: String] {
        let onTrack = Set(rows.filter { $0.track == track }.map(\.id))
        let kept = check.map { old in
            old.proposals.filter { row, _ in rows.contains { $0.id == row && $0.track != track } }
        } ?? [:]
        var proposals = kept
        for (row, proposal) in fresh.proposals where onTrack.contains(row) { proposals[row] = proposal }
        var prints = (check?.prints ?? [:]).filter { row, _ in rows.contains { $0.id == row && $0.track != track } }
        for (row, print) in fresh.prints where onTrack.contains(row) { prints[row] = print }
        // Rows the old labels named on this channel are gone; a field typed since is the user's.
        let dropped = { (row: String) in !rows.contains { $0.id == row && $0.track != track } }
        filled = filled.filter { !dropped($0.key) }
        declined = declined.filter { !dropped($0.key) }
        touched = touched.filter { !dropped($0) }.union(onTrack.filter { fields[$0].map { !SpeakerNameCarryOver.isPipelineLabel($0) } ?? false })
        shown = shown.filter { !dropped($0) }
        if let me = meRow, dropped(me), track == SpeakerRow.localTrack { meRow = nil }
        check = SpeakerRecognizer.Check(status: fresh.status, proposals: proposals, prints: prints,
                                        people: fresh.people, policy: fresh.policy ?? check?.policy)
        let fills = fill(rows: rows, fields: fields)
        markShown(rows: rows.filter { $0.track == track }, fields: fields.merging(fills) { _, new in new })
        return fills
    }

    /// A re-detect of `track` returned: until its rows are checked again, nothing of the old ones is
    /// kept (their labels may now name other voices), so a Save meanwhile files no print and records
    /// no proposal for that channel.
    public mutating func forgetTrack(_ track: String, rows: [SpeakerRecognizer.Row]) {
        guard let old = check else { return }
        // The channel's rows as the dialog had them, and any row whose print says it was this channel's.
        let onTrack = Set(rows.filter { $0.track == track }.map(\.id))
            .union(old.prints.filter { $0.value.row.track == track }.map(\.key))
        let keep = { (row: String) in !onTrack.contains(row) }
        filled = filled.filter { keep($0.key) }
        declined = declined.filter { keep($0.key) }
        shown = shown.filter(keep)
        if let me = meRow, !keep(me) { meRow = nil }
        check = SpeakerRecognizer.Check(status: old.status, proposals: old.proposals.filter { keep($0.key) },
                                        prints: old.prints.filter { keep($0.key) }, people: old.people, policy: old.policy)
    }

    private mutating func fill(rows: [SpeakerRecognizer.Row], fields: [String: String]) -> [String: String] {
        guard let check else { return [:] }
        var taken = Set(fields.values.compactMap { VoiceprintStore.validName($0).map(VoiceprintStore.nameKey) })
        var fills: [String: String] = [:]
        for row in rows {
            guard case .recognised(let person, _, _)? = check.proposals[row.id],
                  !touched.contains(row.id), declined[row.id] == nil,
                  SpeakerNameCarryOver.isPipelineLabel(fields[row.id] ?? row.id),
                  !taken.contains(VoiceprintStore.nameKey(person.name)) else { continue }
            taken.insert(VoiceprintStore.nameKey(person.name))
            filled[row.id] = person
            fills[row.id] = person.name
        }
        return fills
    }

    /// The mic row named as the person who is Me, when exactly one is.
    private static func meRow(rows: [SpeakerRecognizer.Row], fields: [String: String], people: [SpeakerRecognizer.PersonRef]) -> String? {
        guard let me = people.first(where: \.isMe) else { return nil }
        let rowsNamedMe = rows.filter {
            $0.track == SpeakerRow.localTrack && fields[$0.id].map(VoiceprintStore.nameKey) == VoiceprintStore.nameKey(me.name)
        }
        return rowsNamedMe.count == 1 ? rowsNamedMe[0].id : nil
    }

    // MARK: The user

    /// The user focused or typed in a row's field.
    public mutating func edited(_ row: String, field: String) {
        touched.insert(row)
        // Cleared back to a label or nothing: the card shows the proposal now.
        let trimmed = field.trimmingCharacters(in: .whitespacesAndNewlines)
        if check?.proposals[row].map({ !$0.people.isEmpty }) ?? false, trimmed.isEmpty || SpeakerNameCarryOver.isPipelineLabel(trimmed) {
            shown.insert(row)
        }
        if let person = filled[row], VoiceprintStore.nameKey(field) != VoiceprintStore.nameKey(person.name) {
            filled[row] = nil
        }
    }

    /// "Not <name>": returns what the field goes back to (the row's label).
    public mutating func decline(_ row: String) -> String {
        if let person = filled[row] ?? recognisedPerson(row) { declined[row] = person }
        filled[row] = nil
        touched.insert(row)
        return row
    }

    /// "This is me" ticked or unticked on a mic row.
    public mutating func setMe(_ row: String, _ on: Bool) {
        meChanged = true
        if on { meRow = row } else if meRow == row { meRow = nil }
    }

    private func recognisedPerson(_ row: String) -> SpeakerRecognizer.PersonRef? {
        if case .recognised(let person, _, _)? = check?.proposals[row] { return person }
        return nil
    }

    // MARK: The card

    /// What a row's card shows, given its field now. Speaker memory off: nothing (the dialog asks
    /// only when on). An echo voice: the not-remembered note, never a name.
    public func card(row: SpeakerRecognizer.Row, field: String, isEchoVoice: Bool) -> Card {
        guard check != nil else { return .none }
        if isEchoVoice { return .echoNotRemembered }
        if let person = declined[row.id] { return .declined(person.name) }
        if let person = filled[row.id], VoiceprintStore.nameKey(field) == VoiceprintStore.nameKey(person.name) {
            return .recognised(person.name)
        }
        // Offered only on a row nobody has named yet: a name typed or saved is the user's answer.
        guard SpeakerNameCarryOver.isPipelineLabel(field.trimmingCharacters(in: .whitespacesAndNewlines)) || field.isEmpty,
              let proposal = check?.proposals[row.id] else { return .none }
        let elsewhere = Set(filled.filter { $0.key != row.id }.values.map(\.id))
        let names = proposal.people.filter { !elsewhere.contains($0.id) }.map(\.name)
        return names.isEmpty ? .none : .suggestions(Array(names.prefix(SpeakerMemoryPolicy.maxSuggestions)))
    }

    /// Whether the row offers "This is me": a mic row, not an echo voice.
    public func offersMe(row: SpeakerRecognizer.Row, isEchoVoice: Bool, isUnattributed: Bool = false) -> Bool {
        check != nil && row.track == SpeakerRow.localTrack && !isEchoVoice && !isUnattributed
    }

    // MARK: The Save

    /// One row as the Save writes it.
    public struct PlannedRow: Equatable, Sendable {
        public let row: SpeakerRecognizer.Row
        /// The real name saved for it; nil when the field holds a label or nothing.
        public let name: String?
        /// The print the row learns from, when the check gave one (else the Save may extract it).
        public let print: CandidatePrint?
        public let isMe: Bool?
        /// `confirmed` / `corrected` / `ignored`, for a row Parley proposed someone for.
        public let outcome: Outcome?
    }

    public enum Outcome: String, Equatable, Sendable {
        case confirmed, corrected, ignored
    }

    public struct Plan: Equatable, Sendable {
        /// Rows a person is learned from or confirmed by: a real name, not an echo voice.
        public let rows: [PlannedRow]
        /// People the user turned away from a proposal ("Not Anna", or another name over hers).
        public let rejected: [UUID]
        /// The proposals and what the user did with them, for the transcript's record.
        public let record: [RecordEntry]
        public var isEmpty: Bool { rows.isEmpty && rejected.isEmpty }
    }

    /// One row of `speaker_recognition.speakers` (spec §4.5): ids and numbers, never a name.
    public struct RecordEntry: Equatable, Sendable {
        public let track: String
        /// The row as the pipeline labelled it (its print's row).
        public let label: String
        public let proposal: SpeakerRecognizer.Proposal
        public let seconds: Double
        public let outcome: Outcome

        public var json: [String: Any] {
            var entry: [String: Any] = ["track": track, "label": label, "seconds": seconds, "outcome": outcome.rawValue]
            switch proposal {
            case .recognised(let person, let score, let runnerUp):
                entry["decision"] = "recognised"
                entry["person"] = person.id.uuidString
                entry["score"] = score
                if let runnerUp { entry["runner_up"] = runnerUp }
            case .suggested(let scored):
                entry["decision"] = "suggested"
                entry["candidates"] = scored.map { ["person": $0.0.id.uuidString, "score": $0.1] as [String: Any] }
            case .noMatch:
                entry["decision"] = "no_match"
            case .skipped(let reason):
                entry["decision"] = "skipped"
                entry["reason"] = reason.rawValue
            }
            return entry
        }
    }

    /// The Save's plan from the names being saved (`mapping`: row id → trimmed name, as the dialog
    /// writes them). Pure.
    /// - Parameters:
    ///   - isEchoVoice: rows judged the other side's voice (#244): never learned, never confirmed.
    ///   - isUnattributed: rows holding the lines nobody could be tied to ("Remote Unknown", or the name a
    ///     Save gave it, `Recording.isUnattributed`): never learned, never confirmed, whatever they are named.
    ///   - staleTracks: channels whose prints are stale: a row there learns nothing (no print).
    public func plan(
        mapping: [String: String], rows: [SpeakerRecognizer.Row], isEchoVoice: (String) -> Bool,
        isUnattributed: (SpeakerRecognizer.Row) -> Bool, staleTracks: Set<String>
    ) -> Plan {
        var planned: [PlannedRow] = []
        var rejected: [UUID] = []
        var record: [RecordEntry] = []
        for row in rows {
            let saved = mapping[row.id].flatMap(VoiceprintStore.validName)
            // Only what a card showed was offered (a row already named when the check came saw nothing).
            let proposal = shown.contains(row.id) ? check?.proposals[row.id] : nil
            let offered = proposal?.people ?? []
            var outcome: Outcome?
            if !offered.isEmpty {
                if let saved, offered.contains(where: { VoiceprintStore.nameKey($0.name) == VoiceprintStore.nameKey(saved) }) {
                    outcome = .confirmed
                } else if saved != nil {
                    outcome = .corrected
                } else {
                    outcome = .ignored
                }
            }
            // Turned away: "Not Anna", or another name saved over a proposal. A row left unnamed
            // rejects nobody: silence is not an answer.
            if let declined = declined[row.id], saved.map(VoiceprintStore.nameKey) != VoiceprintStore.nameKey(declined.name) {
                rejected.append(declined.id)
                if outcome == nil || outcome == .ignored { outcome = saved == nil ? .ignored : .corrected }
            } else if outcome == .corrected, let first = offered.first {
                rejected.append(first.id)
            }
            if let proposal, let outcome, let print = check?.prints[row.id] {
                record.append(RecordEntry(track: row.track, label: print.row.label, proposal: proposal,
                                          seconds: print.seconds, outcome: outcome))
            }
            guard let saved, !isEchoVoice(row.id), !isUnattributed(row) else { continue }
            let isMe: Bool? = row.track != SpeakerRow.localTrack ? nil
                : meRow == row.id ? true
                : (meChanged && initialMeRow == row.id ? false : nil)
            let print = staleTracks.contains(row.track) ? nil : check?.prints[row.id]
            planned.append(PlannedRow(row: row, name: saved, print: print, isMe: isMe, outcome: outcome))
        }
        return Plan(rows: planned, rejected: Array(Set(rejected)).sorted { $0.uuidString < $1.uuidString }, record: record)
    }
}

/// A Save's learning (#68, spec §2.3, §4.9): after the names are written to the transcript, the
/// recording's contribution to the store is made exactly this Save — prints moved to the people named,
/// confirmations, rejections, the Me flag — and the transcript's record stamped with what was proposed
/// and what the user did. A named row with no print from the pipeline (the recording was made with
/// speaker memory off, or its unnamed print ran out) is extracted from the archive here, when an
/// embedder is given and the gate is open (never beside a recording).
///
/// The store change is the user's: never abandoned. Off (`speaker_memory` off): nothing is read,
/// opened, embedded or written. Logs counts only.
public enum SpeakerEnrolment {

    public enum Outcome: Equatable, Sendable {
        /// `speaker_memory` is off: nothing was touched.
        case off
        /// Nobody real was named: nothing to learn.
        case nothingToLearn
        /// Saved. `printsLearned` rows gave a print; `refusedNames` were not added (500 people);
        /// `notRead` named rows had no print and their audio could not be read now (Parley was recording
        /// or transcribing, or no voice model was at hand): not saved for them, not even as a
        /// confirmation — a Save once Parley is idle again does it.
        case saved(printsLearned: Int, refusedNames: [String], notRead: Int = 0)
        /// The transcript could not be read or stamped.
        case transcriptUnreadable
        /// The store could not be read or written.
        case storeFailed
    }

    /// How long the archive's extraction may take before it is cancelled (as the back-fill's).
    static let extractionSeconds: Double = 300

    public static func learn(
        transcript: URL, plan: SpeakerMemoryCards.Plan, policy: SpeakerMemoryPolicy?, mode: SpeakerMemoryMode,
        store: VoiceprintStore, embedder: (any SpeakerEmbedding)?, gate: any SpeakerBackfillGating,
        audio: any SpeakerSpanAudioReading = SpeakerSpanAudio(), reads: FolderReads = .shared,
        now: @escaping @Sendable () -> Date = Date.init
    ) async -> Outcome {
        guard mode == .on else { return .off }
        guard !plan.isEmpty else { return .nothingToLearn }
        let folder = transcript.deletingLastPathComponent().path
        guard let read = await reads.read("speaker memory: save", folder: folder, seconds: SpeakerMemoryBackfill.readSeconds, {
            try? Data(contentsOf: transcript)
        }), let data = read, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["segments"] is [Any] else { return .transcriptUnreadable }
        let metadata = json["metadata"] as? [String: Any] ?? [:]
        let stale = SpeakerRecognitionRecord.staleTracks(in: metadata)
        let recorded = (metadata["recorded_at"] as? String).flatMap(SpeakerRecognizer.Recording.date(from:)) ?? now()

        // A row whose lines nobody could be tied to is never learned, whatever the Save named it: told by
        // its origin in `speaker_names` as the transcript holds it now (the Save just renamed its label).
        let names = (metadata["speaker_names"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
        var present: [String: Set<String>] = [:]
        for case let segment as [String: Any] in json["segments"] as? [Any] ?? [] {
            guard let speaker = segment["speaker"] as? String else { continue }
            present[segment["source"] as? String ?? SpeakerRow.remoteTrack, default: []].insert(speaker)
        }
        let rows = plan.rows.filter { row in
            !SpeakerPrintExtractor.isUnattributed(label: row.row.id, track: row.row.track, names: names, present: present[row.row.track])
                && !(row.name.map {
                    SpeakerPrintExtractor.isUnattributed(label: $0, track: row.row.track, names: names, present: present[row.row.track])
                } ?? false)
        }
        let unattributedSkipped = plan.rows.count - rows.count

        // Rows with no print: from the archive, under the names just written (the rows' labels now).
        var extracted: [SpeakerRow: CandidatePrint] = [:]
        let missing = Set(rows.filter { $0.print == nil && !stale.contains($0.row.track) }
            .compactMap { row in row.name.map { SpeakerRow(track: row.row.track, label: $0) } })
        var notReadRows: Set<SpeakerRow> = []
        if !missing.isEmpty, let embedder, gate.mayRun {
            let boxed = Boxed(json)
            let extraction = try? await withCancellingDeadline(seconds: extractionSeconds, label: "speaker memory: save extraction", {
                await SpeakerPrintExtractor.extract(json: boxed.value, mode: .on, embedder: embedder, audio: audio, rows: missing,
                                                    shouldContinue: { !Task.isCancelled && gate.mayRun })
            })
            if let extraction, extraction.status == .extracted {
                for candidate in extraction.candidates { extracted[candidate.row] = candidate }
            } else if extraction?.status == .notDiarized {
                // No speaker rows to read: nothing was missed, nothing to tell.
            } else {
                // Stopped (a recording started, the bound) or the model was not there: not tried.
                notReadRows = missing
            }
        } else {
            notReadRows = missing
        }

        // The reference first, in a write of its own (as the back-fill): prints are never filed under
        // a reference no transcript holds.
        let ref: UUID
        if let existing = SpeakerRecognitionRecord.reference(in: metadata) {
            ref = existing
        } else {
            let proposed = UUID().uuidString
            switch await SpeakerMemoryBackfill.stamp(transcript, folder: folder, reads: reads, {
                if ($0[SpeakerMemoryBackfill.refKey] as? String).flatMap(UUID.init(uuidString:)) == nil {
                    $0[SpeakerMemoryBackfill.refKey] = proposed
                }
            }) {
            case .written(let held?): guard let held = UUID(uuidString: held) else { return .transcriptUnreadable }
                ref = held
            default: return .transcriptUnreadable
            }
        }

        // A row whose audio was not read now keeps what an earlier Save of this recording taught for that
        // name on that channel (the store's named print of `ref`). When there is none, the replace would
        // either confirm a person on the name alone or take back what this recording gave: the store is
        // left as it is, and the user told to save again once Parley is free.
        var carried: [SpeakerRow: CandidatePrint] = [:]
        if !notReadRows.isEmpty {
            do {
                let earlier = try await store.prints(of: ref).named
                let people = Dictionary(try await store.people().map { ($0.id, VoiceprintStore.nameKey($0.name)) }, uniquingKeysWith: { a, _ in a })
                for key in notReadRows {
                    if let found = earlier.first(where: { people[$0.person] == VoiceprintStore.nameKey(key.label) && $0.print.row.track == key.track }) {
                        carried[key] = found.print
                    }
                }
            } catch {
                Logger.transcription.error("Speaker memory: a Save's voices could not be stored")
                return .storeFailed
            }
            guard carried.count == notReadRows.count else {
                Logger.transcription.info(
                    "Speaker memory Save: \(notReadRows.count - carried.count, privacy: .public) named row(s) not read and not learned before: the store is left as it was")
                return .saved(printsLearned: 0, refusedNames: [], notRead: notReadRows.count - carried.count)
            }
        }

        let namings = rows.compactMap { row -> VoiceprintContribution.Naming? in
            guard let name = row.name else { return nil }
            let key = SpeakerRow(track: row.row.track, label: name)
            let print = row.print ?? extracted[key] ?? carried[key]
            return .init(name: name, isMe: row.isMe, print: print, track: row.row.track)
        }
        let contribution = VoiceprintContribution(recorded: recorded, namings: namings, rejected: plan.rejected)
        let result: ContributionResult
        let learned: Int
        do {
            result = try await store.replaceContribution(of: ref, with: contribution)
            learned = try await store.prints(of: ref).named.count
        } catch {
            Logger.transcription.error("Speaker memory: a Save's voices could not be stored")
            return .storeFailed
        }

        // What was proposed and what the user did (spec §4.5): ids, scores, outcomes; no vector, no name.
        let recordOnDisk = (metadata[SpeakerMemoryBackfill.recordKey] as? [String: Any])?[SpeakerMemoryBackfill.speakersKey] != nil
        if plan.record.isEmpty {
            // Nothing proposed this time: an earlier Save's record no longer says what was decided.
            if recordOnDisk {
                _ = await SpeakerMemoryBackfill.stamp(transcript, folder: folder, reads: reads, {
                    $0[SpeakerMemoryBackfill.speakersKey] = nil
                    $0[SpeakerMemoryBackfill.ranAtKey] = nil
                    $0[SpeakerMemoryBackfill.thresholdsKey] = nil
                })
            }
        } else {
            let speakers = plan.record.map(\.json)
            let thresholds: [String: Any]? = policy.map { ["auto": $0.auto, "suggest": $0.suggest, "margin": $0.margin] }
            let ranAt = ISO8601DateFormatter().string(from: now())
            let entries = Boxed(speakers)
            _ = await SpeakerMemoryBackfill.stamp(transcript, folder: folder, reads: reads, {
                $0[SpeakerMemoryBackfill.speakersKey] = entries.value
                $0[SpeakerMemoryBackfill.ranAtKey] = ranAt
                if let thresholds { $0[SpeakerMemoryBackfill.thresholdsKey] = thresholds }
            })
        }
        Logger.transcription.info(
            "Speaker memory Save: \(namings.count, privacy: .public) named, \(learned, privacy: .public) with a print, \(extracted.count, privacy: .public) extracted, \(plan.rejected.count, privacy: .public) rejected, \(result.refusedNames.count, privacy: .public) refused, \(carried.count, privacy: .public) kept from an earlier Save, \(unattributedSkipped, privacy: .public) unattributed")
        return .saved(printsLearned: learned, refusedNames: result.refusedNames)
    }

    private struct Boxed<Value>: @unchecked Sendable {
        let value: Value
        init(_ value: Value) { self.value = value }
    }
}
