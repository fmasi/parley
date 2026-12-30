import Foundation
import Testing
@testable import TranscriberCore

/// The rename dialog's speaker-memory state and a Save's plan (#68, spec §2.2, §2.3). Pure; made-up names.
@Suite struct SpeakerMemoryCardsTests {
    typealias R = SpeakerRecognizerTests
    typealias Row = SpeakerRecognizer.Row

    static let anna = SpeakerRecognizer.PersonRef(id: UUID(), name: "Anna", isMe: false)
    static let ben = SpeakerRecognizer.PersonRef(id: UUID(), name: "Ben", isMe: false)
    static let me = SpeakerRecognizer.PersonRef(id: UUID(), name: "Sam", isMe: true)
    static let remote1 = Row(id: "Remote Speaker 1", track: "remote")
    static let remote2 = Row(id: "Remote Speaker 2", track: "remote")
    static let local1 = Row(id: "Local Speaker 1", track: "local")
    static let local2 = Row(id: "Local Speaker 2", track: "local")
    static let rows = [remote1, remote2, local1, local2]

    static func fields(_ overrides: [String: String] = [:]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: rows.map { ($0.id, overrides[$0.id] ?? $0.id) })
    }

    static func check(_ proposals: [String: SpeakerRecognizer.Proposal], people: [SpeakerRecognizer.PersonRef] = [anna, ben, me]) -> SpeakerRecognizer.Check {
        var prints: [String: CandidatePrint] = [:]
        for row in rows where proposals[row.id] != nil { prints[row.id] = R.print(row.id, row.track, level: 0.2) }
        return SpeakerRecognizer.Check(status: .checked, proposals: proposals, prints: prints, people: people, policy: R.dormant)
    }

    static func mapping(_ fields: [String: String]) -> [String: String] { fields }

    // MARK: Filling

    /// A refused voice kept in the dialog (#410) moves its lines to a new row: the channel's prints were pooled with them,
    /// so the dialog drops them before the rows change and checks the channel again (the view is not in the test target:
    /// read as source).
    @Test func keepingARefusedVoiceDropsTheChannelsPrintsInTheDialog() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("TranscriberApp/Views/RenameDialog.swift"), encoding: .utf8)
        let start = try #require(source.range(of: "private func answer(_ offer"))
        let end = try #require(source.range(of: "private var unsavedNames", range: start.upperBound..<source.endIndex))
        let answer = source[start.lowerBound..<end.lowerBound]
        let forget = try #require(answer.range(of: "voiceCards.forgetTrack(channel, rows: memoryRows)"))
        let rows = try #require(answer.range(of: "speakers = refreshed.map"))
        let recheck = try #require(answer.range(of: "recheckVoices(after: channel)"))
        #expect(forget.lowerBound < rows.lowerBound && rows.lowerBound < recheck.lowerBound)
    }

    @Test func aSuggestionFillsNothingAndShowsSoundsLike() {
        var cards = SpeakerMemoryCards()
        let fills = cards.apply(Self.check(["Remote Speaker 1": .suggested([(Self.anna, 0.6), (Self.ben, 0.55)])]), rows: Self.rows, fields: Self.fields())
        #expect(fills.isEmpty, "a suggestion never fills a field")
        #expect(cards.card(row: Self.remote1, field: "Remote Speaker 1", isEchoVoice: false) == .suggestions(["Anna", "Ben"]))
        #expect(cards.card(row: Self.remote1, field: "Carla", isEchoVoice: false) == .none, "a name typed is the user's answer")
        #expect(cards.card(row: Self.remote2, field: "Remote Speaker 2", isEchoVoice: false) == .none)
    }

    @Test func aRecognisedNameFillsOnlyAnUntouchedLabelField() {
        let recognised = Self.check(["Remote Speaker 1": .recognised(Self.anna, score: 0.8, runnerUp: 0.3)])
        var cards = SpeakerMemoryCards()
        #expect(cards.apply(recognised, rows: Self.rows, fields: Self.fields()) == ["Remote Speaker 1": "Anna"])
        #expect(cards.card(row: Self.remote1, field: "Anna", isEchoVoice: false) == .recognised("Anna"))

        var typed = SpeakerMemoryCards()
        #expect(typed.apply(recognised, rows: Self.rows, fields: Self.fields(["Remote Speaker 1": "Carla"])).isEmpty, "a typed name stays")

        var focused = SpeakerMemoryCards()
        focused.edited("Remote Speaker 1", field: "Remote Speaker 1")
        #expect(focused.apply(recognised, rows: Self.rows, fields: Self.fields()).isEmpty, "a field the user focused is never overwritten")
        #expect(focused.card(row: Self.remote1, field: "Remote Speaker 1", isEchoVoice: false) == .suggestions(["Anna"]), "a late result is a suggestion")
    }

    @Test func aRecognisedNameAlreadyOnAnotherRowIsASuggestion() {
        var cards = SpeakerMemoryCards()
        let fills = cards.apply(Self.check(["Remote Speaker 1": .recognised(Self.anna, score: 0.8, runnerUp: nil)]),
                                rows: Self.rows, fields: Self.fields(["Remote Speaker 2": "anna"]))
        #expect(fills.isEmpty, "a name carried onto another row wins")
        #expect(cards.card(row: Self.remote1, field: "Remote Speaker 1", isEchoVoice: false) == .suggestions(["Anna"]))
    }

    @Test func editingAFilledNameEndsTheRecognisedNote() {
        var cards = SpeakerMemoryCards()
        _ = cards.apply(Self.check(["Remote Speaker 1": .recognised(Self.anna, score: 0.8, runnerUp: nil)]), rows: Self.rows, fields: Self.fields())
        cards.edited("Remote Speaker 1", field: "Annabel")
        #expect(cards.card(row: Self.remote1, field: "Annabel", isEchoVoice: false) == .none)
    }

    // MARK: Not Anna

    @Test func notAnnaPutsTheLabelBackAndRejectsHer() {
        var cards = SpeakerMemoryCards()
        _ = cards.apply(Self.check(["Remote Speaker 1": .recognised(Self.anna, score: 0.8, runnerUp: nil)]), rows: Self.rows, fields: Self.fields())
        #expect(cards.decline("Remote Speaker 1") == "Remote Speaker 1")
        #expect(cards.card(row: Self.remote1, field: "Remote Speaker 1", isEchoVoice: false) == .declined("Anna"))
        let plan = cards.plan(mapping: Self.fields(), rows: Self.rows, isEchoVoice: { _ in false }, isUnattributed: { _ in false }, staleTracks: [])
        #expect(plan.rejected == [Self.anna.id])
        #expect(plan.rows.isEmpty, "the label is nobody")
        #expect(plan.record.first?.outcome == .ignored)

        // Named again as Anna after all: confirmed, not rejected.
        let again = cards.plan(mapping: Self.fields(["Remote Speaker 1": "Anna"]), rows: Self.rows, isEchoVoice: { _ in false }, isUnattributed: { _ in false }, staleTracks: [])
        #expect(again.rejected.isEmpty && again.record.first?.outcome == .confirmed)
    }

    // MARK: The Save

    @Test func outcomesAndRejections() {
        var cards = SpeakerMemoryCards()
        _ = cards.apply(Self.check([
            "Remote Speaker 1": .suggested([(Self.anna, 0.6)]),
            "Remote Speaker 2": .suggested([(Self.ben, 0.6), (Self.anna, 0.52)]),
            "Local Speaker 2": .suggested([(Self.ben, 0.55)]),
        ]), rows: Self.rows, fields: Self.fields())
        let plan = cards.plan(mapping: Self.fields(["Remote Speaker 1": "Anna", "Remote Speaker 2": "Carla"]),
                              rows: Self.rows, isEchoVoice: { _ in false }, isUnattributed: { _ in false }, staleTracks: [])
        let outcomes = Dictionary(uniqueKeysWithValues: plan.record.map { ($0.label, $0.outcome) })
        #expect(outcomes == ["Remote Speaker 1": .confirmed, "Remote Speaker 2": .corrected, "Local Speaker 2": .ignored])
        #expect(plan.rejected == [Self.ben.id], "the top suggestion changed away from; silence rejects nobody")
        #expect(plan.rows.map(\.name) == ["Anna", "Carla"])
        #expect(plan.rows.allSatisfy { $0.print != nil })
    }

    @Test func theRecordHoldsIdsAndNumbersNeverANameOrAVector() throws {
        var cards = SpeakerMemoryCards()
        _ = cards.apply(Self.check(["Remote Speaker 1": .suggested([(Self.anna, 0.6)])]), rows: Self.rows, fields: Self.fields())
        let plan = cards.plan(mapping: Self.fields(["Remote Speaker 1": "Anna"]), rows: Self.rows, isEchoVoice: { _ in false }, isUnattributed: { _ in false }, staleTracks: [])
        let entry = try #require(plan.record.first).json
        #expect(Set(entry.keys) == ["track", "label", "seconds", "outcome", "decision", "candidates"])
        let text = String(decoding: try JSONSerialization.data(withJSONObject: entry), as: UTF8.self)
        #expect(!text.contains("Anna"))
        #expect(text.contains(Self.anna.id.uuidString))
    }

    @Test func anEchoVoiceIsNeverLearnedAndSaysSo() {
        var cards = SpeakerMemoryCards()
        _ = cards.apply(Self.check(["Local Speaker 2": .suggested([(Self.anna, 0.6)])]), rows: Self.rows, fields: Self.fields())
        #expect(cards.card(row: Self.local2, field: "Local Speaker 2", isEchoVoice: true) == .echoNotRemembered)
        #expect(!cards.offersMe(row: Self.local2, isEchoVoice: true))
        let plan = cards.plan(mapping: Self.fields(["Local Speaker 2": "Anna"]), rows: Self.rows,
                              isEchoVoice: { $0 == "Local Speaker 2" }, isUnattributed: { _ in false }, staleTracks: [])
        #expect(plan.rows.isEmpty)
    }

    @Test func aStaleChannelsRowLearnsNoPrint() {
        var cards = SpeakerMemoryCards()
        _ = cards.apply(Self.check(["Remote Speaker 1": .suggested([(Self.anna, 0.6)])]), rows: Self.rows, fields: Self.fields())
        let plan = cards.plan(mapping: Self.fields(["Remote Speaker 1": "Anna"]), rows: Self.rows, isEchoVoice: { _ in false }, isUnattributed: { _ in false }, staleTracks: ["remote"])
        #expect(plan.rows.count == 1 && plan.rows[0].print == nil)
    }

    @Test func pipelineLabelsAndBlanksAreNotNames() {
        var cards = SpeakerMemoryCards()
        _ = cards.apply(Self.check([:]), rows: Self.rows, fields: Self.fields())
        let plan = cards.plan(mapping: Self.fields(["Remote Speaker 2": "  ", "Local Speaker 1": "Local Unknown"]),
                              rows: Self.rows, isEchoVoice: { _ in false }, isUnattributed: { _ in false }, staleTracks: [])
        #expect(plan.isEmpty)
    }

    // MARK: This is me

    @Test func meIsOfferedOnTheMicOnlyAndMovesWithTheTick() {
        var cards = SpeakerMemoryCards()
        _ = cards.apply(Self.check([:]), rows: Self.rows, fields: Self.fields(["Local Speaker 1": "Sam"]))
        #expect(cards.meRow == "Local Speaker 1", "the row named as the person who is Me starts ticked")
        #expect(cards.offersMe(row: Self.local1, isEchoVoice: false) && !cards.offersMe(row: Self.remote1, isEchoVoice: false))

        let unchanged = cards.plan(mapping: Self.fields(["Local Speaker 1": "Sam", "Remote Speaker 1": "Anna"]), rows: Self.rows,
                                   isEchoVoice: { _ in false }, isUnattributed: { _ in false }, staleTracks: [])
        #expect(unchanged.rows.first { $0.name == "Sam" }?.isMe == true)
        #expect(unchanged.rows.first { $0.name == "Anna" }?.isMe == nil, "a remote row never sets Me")

        cards.setMe("Local Speaker 2", true)
        let moved = cards.plan(mapping: Self.fields(["Local Speaker 1": "Sam", "Local Speaker 2": "Tom"]), rows: Self.rows,
                               isEchoVoice: { _ in false }, isUnattributed: { _ in false }, staleTracks: [])
        #expect(moved.rows.first { $0.name == "Tom" }?.isMe == true)
        #expect(moved.rows.first { $0.name == "Sam" }?.isMe == false, "the old Me row is cleared")

        // A remote row is never Me, whatever asked for it.
        var remote = cards
        remote.setMe("Remote Speaker 1", true)
        let far = remote.plan(mapping: Self.fields(["Remote Speaker 1": "Anna"]), rows: Self.rows, isEchoVoice: { _ in false }, isUnattributed: { _ in false }, staleTracks: [])
        #expect(far.rows.first?.isMe == nil)

        cards.setMe("Local Speaker 2", false)
        let none = cards.plan(mapping: Self.fields(["Local Speaker 2": "Tom"]), rows: Self.rows, isEchoVoice: { _ in false }, isUnattributed: { _ in false }, staleTracks: [])
        #expect(none.rows.first?.isMe == nil)
    }

    @Test func withoutACheckTheCardsShowNothing() {
        let cards = SpeakerMemoryCards()
        #expect(cards.card(row: Self.remote1, field: "Remote Speaker 1", isEchoVoice: true) == .none)
        #expect(!cards.offersMe(row: Self.local1, isEchoVoice: false))
    }

    // MARK: After a re-detect

    @Test func aRedetectReplacesOnlyItsChannelsProposals() {
        var cards = SpeakerMemoryCards()
        _ = cards.apply(Self.check([
            "Remote Speaker 1": .recognised(Self.anna, score: 0.8, runnerUp: nil),
            "Local Speaker 2": .suggested([(Self.ben, 0.6)]),
        ]), rows: Self.rows, fields: Self.fields())
        // The mic channel re-detected: its rows are new labels.
        let newRows = [Self.remote1, Self.remote2, Row(id: "Local Speaker 3", track: "local")]
        let fresh = SpeakerRecognizer.Check(status: .checked, proposals: ["Local Speaker 3": .suggested([(Self.anna, 0.6)])],
                                            prints: ["Local Speaker 3": R.print("Local Speaker 3", "local", level: 0.5)],
                                            people: [Self.anna, Self.ben], policy: R.dormant)
        let fills = cards.applyRedetect(fresh, track: "local", rows: newRows,
                                        fields: ["Remote Speaker 1": "Anna", "Remote Speaker 2": "Remote Speaker 2", "Local Speaker 3": "Local Speaker 3"])
        #expect(fills.isEmpty)
        #expect(cards.card(row: Self.remote1, field: "Anna", isEchoVoice: false) == .recognised("Anna"), "the other channel keeps its own")
        #expect(cards.check?.proposals["Local Speaker 2"] == nil)
        #expect(cards.card(row: newRows[2], field: "Local Speaker 3", isEchoVoice: false) == .none, "Anna is filled on another row")
    }

    // MARK: Review (#68)

    @Test func theLinesNobodyCouldBeTiedToAreNeverLearnedWhateverTheyAreNamed() {
        let unknown = Row(id: "Remote Unknown", track: "remote"), bob = Row(id: "Bob", track: "remote")
        let localUnknown = Row(id: "Local Unknown", track: "local")
        // An earlier Save named "Remote Unknown" Bob: the row is "Bob" now.
        let recording = SpeakerRecognizer.Recording(json: ["metadata": ["speaker_names": ["Remote Unknown": "Bob"]]])
        #expect(recording.isUnattributed(bob) && recording.isUnattributed(unknown) && recording.isUnattributed(localUnknown))
        #expect(!recording.isUnattributed(Self.remote1))
        var cards = SpeakerMemoryCards()
        _ = cards.apply(Self.check([:]), rows: Self.rows + [bob, localUnknown], fields: Self.fields())
        let plan = cards.plan(mapping: ["Bob": "Bob", "Local Unknown": "Sam", "Remote Speaker 1": "Anna"],
                              rows: Self.rows + [bob, localUnknown], isEchoVoice: { _ in false },
                              isUnattributed: recording.isUnattributed, staleTracks: [])
        #expect(plan.rows.map(\.name) == ["Anna"])
        #expect(!cards.offersMe(row: localUnknown, isEchoVoice: false, isUnattributed: true))
        #expect(cards.offersMe(row: Self.local1, isEchoVoice: false, isUnattributed: false))
    }

    @Test func aProposalTheCardNeverShowedIsNeitherRejectedNorRecorded() {
        var cards = SpeakerMemoryCards()
        // The row was named Carla in an earlier Save: the suggestion of Anna is never shown.
        let fields = Self.fields(["Remote Speaker 1": "Carla"])
        _ = cards.apply(Self.check(["Remote Speaker 1": .suggested([(Self.anna, 0.6)])]), rows: Self.rows, fields: fields)
        #expect(cards.card(row: Self.remote1, field: "Carla", isEchoVoice: false) == .none)
        let plan = cards.plan(mapping: fields, rows: Self.rows, isEchoVoice: { _ in false }, isUnattributed: { _ in false }, staleTracks: [])
        #expect(plan.rejected == [])
        #expect(plan.record.isEmpty)
        // Cleared back to its label, the suggestion shows: then naming someone else turns Anna away.
        cards.edited("Remote Speaker 1", field: "Remote Speaker 1")
        let later = cards.plan(mapping: Self.fields(["Remote Speaker 1": "Dora"]), rows: Self.rows,
                               isEchoVoice: { _ in false }, isUnattributed: { _ in false }, staleTracks: [])
        #expect(later.rejected == [Self.anna.id])
    }

    @Test func aRedetectThatReturnsDropsItsChannelsProposalsAndPrintsAtOnce() {
        var cards = SpeakerMemoryCards()
        _ = cards.apply(Self.check([
            "Remote Speaker 1": .suggested([(Self.anna, 0.6)]),
            "Local Speaker 1": .suggested([(Self.ben, 0.6)]),
        ]), rows: Self.rows, fields: Self.fields())
        cards.setMe("Local Speaker 1", true)
        cards.forgetTrack("local", rows: Self.rows)
        // The re-detect reused "Local Speaker 1" for another voice; the user saves before the re-check.
        let plan = cards.plan(mapping: Self.fields(["Local Speaker 1": "Tom", "Remote Speaker 1": "Anna"]), rows: Self.rows,
                              isEchoVoice: { _ in false }, isUnattributed: { _ in false }, staleTracks: [])
        let tom = plan.rows.first { $0.name == "Tom" }
        #expect(tom?.print == nil, "the old cluster's print is never filed under the new voice")
        #expect(tom?.isMe == nil && cards.meRow == nil)
        #expect(plan.record.map(\.track) == ["remote"])
        #expect(plan.rejected == [], "nothing on the channel was offered any more")
        #expect(plan.rows.first { $0.name == "Anna" }?.print != nil, "the other channel keeps its own")
    }
}

/// A Save's learning (#68, spec §2.3, §4.9 "For C1/C2"): the store made exactly this Save, the record stamped.
@Suite struct SpeakerEnrolmentTests {
    typealias T = SpeakerPrintExtractorTests
    typealias R = SpeakerRecognizerTests
    typealias B = SpeakerMemoryBackfillTests

    struct Kit {
        let store: VoiceprintStore, file: FakeVoiceprintFile
        let embedder = T.FakeEmbedder(), audio = T.FakeAudio(), gate = TestBackfillGate()
        init() { (store, file, _) = SpeakerPipelinePrintsTests.store() }

        func learn(_ transcript: URL, _ plan: SpeakerMemoryCards.Plan, mode: SpeakerMemoryMode = .on, embedder: Bool = true) async -> SpeakerEnrolment.Outcome {
            await SpeakerEnrolment.learn(transcript: transcript, plan: plan, policy: R.dormant, mode: mode, store: store,
                                         embedder: embedder ? self.embedder : nil, gate: gate, audio: audio)
        }
    }

    static func rows(_ transcript: URL) throws -> [SpeakerRecognizer.Row] {
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: transcript)) as? [String: Any])
        var seen: [SpeakerRecognizer.Row] = []
        for case let segment as [String: Any] in json["segments"] as? [Any] ?? [] {
            let row = SpeakerRecognizer.Row(id: segment["speaker"] as! String, track: segment["source"] as! String)
            if !seen.contains(row) { seen.append(row) }
        }
        return seen
    }

    /// A transcript with this recording's unnamed prints in the store, checked as the dialog does.
    static func checked(_ kit: Kit, _ library: B.Library) async throws -> (URL, SpeakerMemoryCards, [SpeakerRecognizer.Row]) {
        let ref = UUID()
        let transcript = try library.add("2026-01-02", "101500", B.named("Remote Speaker 1", mic: "Local Speaker 1"),
                                         metadata: ["speaker_recognition": ["ref": ref.uuidString]])
        try await kit.store.storePending([R.print("Remote Speaker 1", "remote", level: 0.2), R.print("Local Speaker 1", "local", level: 0.9)], of: ref)
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: transcript)) as? [String: Any])
        let rows = try Self.rows(transcript)
        let check = await SpeakerRecognizer.check(recording: .init(json: json), rows: rows, mode: .on, store: kit.store, policy: R.dormant)
        var cards = SpeakerMemoryCards()
        _ = cards.apply(check, rows: rows, fields: Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.id) }))
        return (transcript, cards, rows)
    }

    @Test func offTouchesNothing() async throws {
        let library = try B.Library(), kit = Kit()
        let transcript = try library.add("2026-01-02", "101500", B.named())
        let before = try Data(contentsOf: transcript)
        let row = SpeakerMemoryCards.PlannedRow(row: .init(id: "Anna", track: "remote"), name: "Anna", print: nil, isMe: nil, outcome: nil)
        let outcome = await kit.learn(transcript, .init(rows: [row], rejected: [], record: []), mode: .off)
        #expect(outcome == .off)
        #expect(try Data(contentsOf: transcript) == before)
        #expect(kit.file.reads == 0 && kit.embedder.embeds.isEmpty && kit.audio.reads.isEmpty)
    }

    @Test func aSaveMovesTheRowsPrintsToThePeopleNamed() async throws {
        let library = try B.Library(), kit = Kit()
        let (transcript, cards, rows) = try await Self.checked(kit, library)
        var named = cards
        named.setMe("Local Speaker 1", true)
        let mapping = ["Remote Speaker 1": "Anna", "Local Speaker 1": "Sam"]
        // The names are written first, as the dialog's Save does.
        #expect(TranscriptRenamer.applyRenames(mapping, jsonPath: transcript))
        let plan = named.plan(mapping: mapping, rows: rows, isEchoVoice: { _ in false }, isUnattributed: { _ in false }, staleTracks: [])
        let outcome = await kit.learn(transcript, plan)
        #expect(outcome == .saved(printsLearned: 2, refusedNames: []))
        let people = try await kit.store.people()
        #expect(Set(people.map(\.name)) == ["Anna", "Sam"])
        #expect(people.first { $0.name == "Sam" }?.isMe == true)
        #expect(try await kit.store.pendingCount() == 0, "both prints are named now")
        #expect(kit.embedder.embeds.isEmpty, "the pipeline's prints were used: nothing extracted")
        #expect(try B.record(transcript)?["speakers"] == nil, "nothing was proposed: no record of proposals")
    }

    @Test func aRecordingWithoutPrintsIsLearnedFromItsArchive() async throws {
        // The consent sheet's "learns this recording's names at once": made with speaker memory off.
        let library = try B.Library(), kit = Kit()
        kit.audio.levels = ["a.m4a": 0.5]
        let transcript = try library.add("2026-01-02", "101500", B.named("Remote Speaker 1", mic: "Local Speaker 1"))
        let rows = try Self.rows(transcript)
        let mapping = ["Remote Speaker 1": "Anna", "Local Speaker 1": "Sam"]
        #expect(TranscriptRenamer.applyRenames(mapping, jsonPath: transcript))
        let plan = SpeakerMemoryCards().plan(mapping: mapping, rows: rows, isEchoVoice: { _ in false }, isUnattributed: { _ in false }, staleTracks: [])
        let outcome = await kit.learn(transcript, plan)
        #expect(outcome == .saved(printsLearned: 2, refusedNames: []))
        let anna = try #require(try await kit.store.people().first { $0.name == "Anna" })
        let ref = try #require((try B.record(transcript)?["ref"] as? String).flatMap(UUID.init(uuidString:)))
        #expect(anna.prints.map(\.source) == [ref], "filed under the reference the transcript now holds")
        #expect(!kit.embedder.embeds.isEmpty)
    }

    @Test func withTheGateClosedNothingIsReadFromTheArchive() async throws {
        let library = try B.Library(), kit = Kit()
        kit.gate.set(false)
        let transcript = try library.add("2026-01-02", "101500", B.named("Remote Speaker 1", mic: nil))
        let mapping = ["Remote Speaker 1": "Anna"], rows = try Self.rows(transcript)
        #expect(TranscriptRenamer.applyRenames(mapping, jsonPath: transcript))
        let plan = SpeakerMemoryCards().plan(mapping: mapping, rows: rows, isEchoVoice: { _ in false }, isUnattributed: { _ in false }, staleTracks: [])
        let outcome = await kit.learn(transcript, plan)
        #expect(outcome == .saved(printsLearned: 0, refusedNames: [], notRead: 1))
        #expect(kit.audio.reads.isEmpty && kit.embedder.embeds.isEmpty)
        #expect(kit.embedder.identityCalls == 0, "the extraction is not even started beside a recording")
        #expect(try await kit.store.people().isEmpty, "a new name is added only with a print")
    }

    @Test func theRecordSaysWhatWasProposedAndWhatTheUserDid() async throws {
        let library = try B.Library(), kit = Kit()
        // Someone saved earlier, whose voice this recording's remote row is near.
        try await kit.store.replaceContribution(of: UUID(), with: VoiceprintContribution(
            recorded: Date(timeIntervalSince1970: 1_000), namings: [.init(name: "Anna", print: R.print("Remote Speaker 1", "remote", level: 0.2), track: "remote")]))
        let (transcript, cards, rows) = try await Self.checked(kit, library)
        guard case .suggested(let scored)? = cards.check?.proposals["Remote Speaker 1"] else {
            Issue.record("expected a suggestion")
            return
        }
        let mapping = ["Remote Speaker 1": "Carla"]
        #expect(TranscriptRenamer.applyRenames(mapping, jsonPath: transcript))
        let plan = cards.plan(mapping: mapping, rows: rows, isEchoVoice: { _ in false }, isUnattributed: { _ in false }, staleTracks: [])
        _ = await kit.learn(transcript, plan)

        let record = try #require(try B.record(transcript))
        let speakers = try #require(record["speakers"] as? [[String: Any]])
        #expect(speakers.count == 1)
        #expect(speakers[0]["outcome"] as? String == "corrected" && speakers[0]["decision"] as? String == "suggested")
        #expect((speakers[0]["candidates"] as? [[String: Any]])?.first?["person"] as? String == scored[0].0.id.uuidString)
        #expect(record["ran_at"] is String && record["thresholds"] is [String: Any])
        let text = String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self)
        #expect(!text.contains("Anna"), "a suggestion never writes a name into the meeting")
        let anna = try #require(try await kit.store.people().first { $0.name == "Anna" })
        #expect(anna.isOnHold, "changed away from: suggest-only until confirmed again")
    }

    // MARK: Review (#68)

    @Test func aRowOfLinesNobodyCouldBeTiedToIsNotReadFromTheArchiveEvenRenamed() async throws {
        let library = try B.Library(), kit = Kit()
        kit.audio.levels = ["a.m4a": 0.5]
        // Bob is someone Parley knows: a confirmation on the unattributed lines would count this recording for him.
        try await kit.store.replaceContribution(of: UUID(), with: VoiceprintContribution(
            recorded: Date(timeIntervalSince1970: 1_000), namings: [.init(name: "Bob", print: R.print("Remote Speaker 1", "remote", level: 0.2), track: "remote")]))
        let transcript = try library.add("2026-01-02", "101500", T.lines("Remote Unknown", "remote", from: 0, count: 6, seconds: 5))
        #expect(TranscriptRenamer.applyRenames(["Remote Unknown": "Bob"], jsonPath: transcript))
        // Whatever the dialog planned, the learning reads the row's origin from the transcript.
        let row = SpeakerMemoryCards.PlannedRow(row: .init(id: "Remote Unknown", track: "remote"), name: "Bob", print: nil, isMe: nil, outcome: nil)
        let renamed = SpeakerMemoryCards.PlannedRow(row: .init(id: "Bob", track: "remote"), name: "Bob", print: nil, isMe: nil, outcome: nil)
        for planned in [row, renamed] {
            _ = await kit.learn(transcript, .init(rows: [planned], rejected: [], record: []))
        }
        #expect(kit.embedder.embeds.isEmpty && kit.audio.reads.isEmpty)
        let bob = try #require(try await kit.store.people().first { $0.name == "Bob" })
        #expect(bob.confirmations.count == 1 && bob.prints.count == 1, "nothing from this recording")
    }

    @Test func theBackfillNeverLearnsARenamedUnattributedRow() async throws {
        let library = try B.Library(), kit = B.Kit()
        kit.audio.levels = ["a.m4a": 0.5]
        let transcript = try library.add("2026-01-02", "101500", T.lines("Remote Unknown", "remote", from: 0, count: 6, seconds: 5))
        #expect(TranscriptRenamer.applyRenames(["Remote Unknown": "Bob"], jsonPath: transcript))
        let outcome = await kit.run(library)
        #expect(outcome.rowsLearned == 0)
        #expect(try await kit.store.people().isEmpty)
        #expect(kit.embedder.embeds.isEmpty)
    }

    @Test func aConfirmationIsNotSavedWhenTheRowsAudioCouldNotBeRead() async throws {
        let library = try B.Library(), kit = Kit()
        try await kit.store.replaceContribution(of: UUID(), with: VoiceprintContribution(
            recorded: Date(timeIntervalSince1970: 1_000), namings: [.init(name: "Anna", print: R.print("Remote Speaker 1", "remote", level: 0.2), track: "remote")]))
        let transcript = try library.add("2026-01-02", "101500", B.named("Remote Speaker 1", mic: nil))
        let mapping = ["Remote Speaker 1": "Anna"], rows = try Self.rows(transcript)
        #expect(TranscriptRenamer.applyRenames(mapping, jsonPath: transcript))
        let plan = SpeakerMemoryCards().plan(mapping: mapping, rows: rows, isEchoVoice: { _ in false }, isUnattributed: { _ in false }, staleTracks: [])
        // No embedder (the CLI), and the gate closed (a recording): neither may confirm Anna on the name alone.
        #expect(await kit.learn(transcript, plan, embedder: false) == .saved(printsLearned: 0, refusedNames: [], notRead: 1))
        kit.gate.set(false)
        #expect(await kit.learn(transcript, plan) == .saved(printsLearned: 0, refusedNames: [], notRead: 1))
        let anna = try #require(try await kit.store.people().first { $0.name == "Anna" })
        #expect(anna.confirmations.count == 1, "only the first recording's: none from this one")
    }

    @Test func aSaveWithNothingProposedClearsAnEarlierRecord() async throws {
        let library = try B.Library(), kit = Kit()
        let ref = UUID()
        let transcript = try library.add("2026-01-02", "101500", B.named("Remote Speaker 1", mic: nil), metadata: [
            "speaker_recognition": ["ref": ref.uuidString, "speakers": [["track": "remote", "label": "Remote Speaker 1"]],
                                    "ran_at": "2026-01-02T10:00:00Z", "thresholds": ["auto": 0.7]],
        ])
        try await kit.store.storePending([R.print("Remote Speaker 1", "remote", level: 0.2)], of: ref)
        let mapping = ["Remote Speaker 1": "Anna"], rows = try Self.rows(transcript)
        #expect(TranscriptRenamer.applyRenames(mapping, jsonPath: transcript))
        let plan = SpeakerMemoryCards().plan(mapping: mapping, rows: rows, isEchoVoice: { _ in false }, isUnattributed: { _ in false }, staleTracks: [])
        _ = await kit.learn(transcript, plan)
        let record = try #require(try B.record(transcript))
        #expect(record["speakers"] == nil && record["ran_at"] == nil && record["thresholds"] == nil)
        #expect(record["ref"] as? String == ref.uuidString)
    }

    @Test func aRedetectDropsItsChannelsEntriesFromTheRecord() {
        let ref = UUID()
        let onDisk: [String: Any] = ["ref": ref.uuidString, "ran_at": "x", "speakers": [
            ["track": "local", "label": "Local Speaker 1"], ["track": "remote", "label": "Remote Speaker 1"],
        ]]
        let merged = SpeakerRecognitionRecord.merged(onDisk: onDisk, readRef: ref, track: "local", oldPrintsDropped: true, newRef: nil)
        let speakers = merged.record?["speakers"] as? [[String: Any]]
        #expect(speakers?.map { $0["track"] as? String } == ["remote"])
        #expect(merged.record?["ran_at"] as? String == "x")
        let both = SpeakerRecognitionRecord.merged(onDisk: merged.record, readRef: ref, track: "remote", oldPrintsDropped: true, newRef: nil)
        #expect(both.record?["speakers"] == nil && both.record?["ran_at"] == nil)
        #expect(both.record?["ref"] as? String == ref.uuidString)
    }

    // MARK: Re-review (#68)

    @Test func aReSaveWhoseAudioCannotBeReadKeepsWhatTheRecordingTaught() async throws {
        let library = try B.Library(), kit = Kit()
        let (transcript, cards, rows) = try await Self.checked(kit, library)
        let mapping = ["Remote Speaker 1": "Anna"]
        #expect(TranscriptRenamer.applyRenames(mapping, jsonPath: transcript))
        let first = cards.plan(mapping: mapping, rows: rows, isEchoVoice: { _ in false }, isUnattributed: { _ in false }, staleTracks: [])
        #expect(await kit.learn(transcript, first) == .saved(printsLearned: 1, refusedNames: []))
        // Saved again before the check answered (no print in the plan), while Parley records.
        let again = try Self.rows(transcript)
        let second = SpeakerMemoryCards().plan(mapping: ["Anna": "Anna"], rows: again, isEchoVoice: { _ in false },
                                               isUnattributed: { _ in false }, staleTracks: [])
        kit.gate.set(false)
        #expect(await kit.learn(transcript, second) == .saved(printsLearned: 1, refusedNames: []))
        let anna = try #require(try await kit.store.people().first { $0.name == "Anna" })
        #expect(anna.prints.count == 1 && anna.confirmations.count == 1, "nothing taken back")
    }

    @Test func aReSaveWithANewNameThatCannotBeReadLeavesTheStoreAsItWas() async throws {
        let library = try B.Library(), kit = Kit()
        let (transcript, cards, rows) = try await Self.checked(kit, library)
        let mapping = ["Remote Speaker 1": "Anna"]
        #expect(TranscriptRenamer.applyRenames(mapping, jsonPath: transcript))
        _ = await kit.learn(transcript, cards.plan(mapping: mapping, rows: rows, isEchoVoice: { _ in false }, isUnattributed: { _ in false }, staleTracks: []))
        let before = try await kit.store.people()
        // The mic row is named now too, and its audio cannot be read: Anna's row has no print in the plan either.
        #expect(TranscriptRenamer.applyRenames(["Local Speaker 1": "Ben"], jsonPath: transcript))
        let again = try Self.rows(transcript)
        let plan = SpeakerMemoryCards().plan(mapping: ["Anna": "Anna", "Ben": "Ben"], rows: again, isEchoVoice: { _ in false },
                                             isUnattributed: { _ in false }, staleTracks: [])
        kit.gate.set(false)
        #expect(await kit.learn(transcript, plan) == .saved(printsLearned: 0, refusedNames: [], notRead: 1))
        #expect(try await kit.store.people() == before, "the store is left as it was")
    }

    @Test func aTranscriptWithoutSpeakersHasNothingToReadAndSaysNothing() async throws {
        let library = try B.Library(), kit = Kit()
        let transcript = try library.add("2026-01-02", "101500", B.named("Remote Speaker 1", mic: nil), metadata: ["diarization": false])
        let mapping = ["Remote Speaker 1": "Anna"], rows = try Self.rows(transcript)
        #expect(TranscriptRenamer.applyRenames(mapping, jsonPath: transcript))
        let plan = SpeakerMemoryCards().plan(mapping: mapping, rows: rows, isEchoVoice: { _ in false }, isUnattributed: { _ in false }, staleTracks: [])
        #expect(await kit.learn(transcript, plan) == .saved(printsLearned: 0, refusedNames: []))
    }

    @Test func anOldUnknownEntryWhoseLinesAreCalledSomethingElseNowBlocksNobody() {
        let names = ["Remote Unknown": "Bob", "Bob": "Carl"]
        // The unattributed lines are "Carl" now; nothing carries "Bob".
        #expect(!SpeakerPrintExtractor.isUnattributed(label: "Bob", track: "remote", names: names, present: ["Carl", "Remote Speaker 1"]))
        #expect(SpeakerPrintExtractor.isUnattributed(label: "Carl", track: "remote", names: names, present: ["Carl", "Remote Speaker 1"]))
        #expect(SpeakerPrintExtractor.isUnattributed(label: "Bob", track: "remote", names: names), "the lines not known: left out")
        // Two groups share the chain: which is which is lost, so it is left out.
        #expect(SpeakerPrintExtractor.isUnattributed(label: "Bob", track: "remote", names: ["Remote Unknown": "Bob", "Remote Speaker 2": "Bob"], present: ["Bob"]))
    }
}
