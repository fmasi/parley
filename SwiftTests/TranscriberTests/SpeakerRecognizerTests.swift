import Foundation
import Testing
@testable import TranscriberCore

/// The rename dialog's check of the voices Parley knows (#68, spec §4.4): prints from the store,
/// found on the dialog's rows, matched against everyone else saved. Synthetic vectors and made-up names.
@Suite struct SpeakerRecognizerTests {
    typealias T = SpeakerPrintExtractorTests

    static let remote1 = SpeakerRecognizer.Row(id: "Remote Speaker 1", track: "remote")
    static let local1 = SpeakerRecognizer.Row(id: "Local Speaker 1", track: "local")
    static let dormant = SpeakerMemoryPolicy.resolve(.default)
    static let calibrated = SpeakerMemoryPolicy(auto: 0.7, suggest: 0.5, margin: 0.1, consistency: 0.5, autoMinRecordings: 1, canRecognise: true)

    static func print(_ label: String, _ track: String, level: Float, seconds: Double = 40) -> CandidatePrint {
        CandidatePrint(row: SpeakerRow(track: track, label: label), vector: T.direction(level), seconds: seconds, consistency: 0.8, model: T.identity)
    }

    static func recording(ref: UUID?, names: [String: String] = [:], present: [String: [String]] = [:], stale: [String] = []) -> SpeakerRecognizer.Recording {
        var record: [String: Any] = [:]
        if let ref { record["ref"] = ref.uuidString }
        if !stale.isEmpty { record["stale_tracks"] = stale }
        var segments: [[String: Any]] = []
        for (track, labels) in present { for label in labels { segments.append(["speaker": label, "source": track]) } }
        if present.isEmpty {
            segments = [["speaker": "Remote Speaker 1", "source": "remote"], ["speaker": "Local Speaker 1", "source": "local"]]
        }
        return SpeakerRecognizer.Recording(json: ["segments": segments, "metadata": ["speaker_names": names, "speaker_recognition": record]])
    }

    /// A store where Anna was saved from another recording, and this recording's rows wait unnamed.
    static func store(anna level: Float = 0.2, pending: [CandidatePrint], ref: UUID) async throws -> (VoiceprintStore, FakeVoiceprintFile) {
        let (store, file, _) = SpeakerPipelinePrintsTests.store()
        try await store.replaceContribution(of: UUID(), with: VoiceprintContribution(
            recorded: Date(timeIntervalSince1970: 1_000), namings: [.init(name: "Anna", print: print("Remote Speaker 1", "remote", level: level), track: "remote")]))
        try await store.storePending(pending, of: ref)
        return (store, file)
    }

    @Test func offOpensNothing() async {
        let (store, file, keychain) = SpeakerPipelinePrintsTests.store()
        let check = await SpeakerRecognizer.check(recording: Self.recording(ref: UUID()), rows: [Self.remote1], mode: .off,
                                                  store: store, policy: Self.dormant)
        #expect(check.status == .off && check.proposals.isEmpty)
        #expect(file.reads == 0 && file.locks == 0 && keychain.getCallCount == 0)
    }

    @Test func aRecordingWithoutAReferenceHasNothingToCheckAndOpensNothing() async {
        let (store, file, _) = SpeakerPipelinePrintsTests.store()
        let check = await SpeakerRecognizer.check(recording: Self.recording(ref: nil), rows: [Self.remote1], mode: .on,
                                                  store: store, policy: Self.dormant)
        #expect(check.status == .nothingToCheck)
        #expect(file.reads == 0)
    }

    @Test func whileNotCalibratedAKnownVoiceIsOnlySuggested() async throws {
        let ref = UUID()
        let (store, _) = try await Self.store(pending: [Self.print("Remote Speaker 1", "remote", level: 0.2)], ref: ref)
        let check = await SpeakerRecognizer.check(recording: Self.recording(ref: ref), rows: [Self.remote1, Self.local1], mode: .on,
                                                  store: store, policy: Self.dormant)
        #expect(check.status == .checked)
        guard case .suggested(let scored)? = check.proposals["Remote Speaker 1"] else {
            Issue.record("expected a suggestion, got \(String(describing: check.proposals["Remote Speaker 1"]))")
            return
        }
        #expect(scored.map(\.0.name) == ["Anna"])
        #expect(!check.proposals.values.contains { if case .recognised = $0 { true } else { false } }, "nothing is recognised before calibration")
        #expect(check.prints["Remote Speaker 1"] != nil && check.prints["Local Speaker 1"] == nil)
    }

    @Test func calibratedAClearMatchIsRecognised() async throws {
        let ref = UUID()
        let (store, _) = try await Self.store(pending: [Self.print("Remote Speaker 1", "remote", level: 0.2)], ref: ref)
        let check = await SpeakerRecognizer.check(recording: Self.recording(ref: ref), rows: [Self.remote1], mode: .on,
                                                  store: store, policy: Self.calibrated)
        guard case .recognised(let person, _, _)? = check.proposals["Remote Speaker 1"] else {
            Issue.record("expected recognised")
            return
        }
        #expect(person.name == "Anna")
    }

    @Test func aRowNeverMatchesThePrintThisRecordingsOwnSaveFiled() async throws {
        let ref = UUID()
        let (store, _, _) = SpeakerPipelinePrintsTests.store()
        // Anna is known only from this recording.
        try await store.replaceContribution(of: ref, with: VoiceprintContribution(
            recorded: Date(), namings: [.init(name: "Anna", print: Self.print("Remote Speaker 1", "remote", level: 0.2), track: "remote")]))
        let check = await SpeakerRecognizer.check(
            recording: Self.recording(ref: ref, names: ["Remote Speaker 1": "Anna"], present: ["remote": ["Anna"]]),
            rows: [.init(id: "Anna", track: "remote")], mode: .on, store: store, policy: Self.calibrated)
        #expect(check.prints["Anna"] != nil, "the row's own print is found under its new name")
        #expect(check.proposals["Anna"] == .noMatch, "and is not matched against itself")
    }

    @Test func aRenamedRowIsFoundThroughSpeakerNames() async throws {
        let ref = UUID()
        let (store, _) = try await Self.store(pending: [Self.print("Remote Speaker 2", "remote", level: 0.2)], ref: ref)
        let check = await SpeakerRecognizer.check(
            recording: Self.recording(ref: ref, names: ["Remote Speaker 2": "Ben"], present: ["remote": ["Ben"]]),
            rows: [.init(id: "Ben", track: "remote")], mode: .on, store: store, policy: Self.dormant)
        #expect(check.prints["Ben"]?.row.label == "Remote Speaker 2")
    }

    @Test func aStaleChannelGivesNoPrint() async throws {
        let ref = UUID()
        let (store, _) = try await Self.store(pending: [Self.print("Remote Speaker 1", "remote", level: 0.2),
                                                        Self.print("Local Speaker 1", "local", level: 0.9)], ref: ref)
        let check = await SpeakerRecognizer.check(recording: Self.recording(ref: ref, stale: ["remote"]), rows: [Self.remote1, Self.local1],
                                                  mode: .on, store: store, policy: Self.dormant)
        #expect(check.prints["Remote Speaker 1"] == nil && check.proposals["Remote Speaker 1"] == nil)
        #expect(check.prints["Local Speaker 1"] != nil)
    }

    @Test func twoPrintsOnOneRowGiveNeither() async throws {
        let ref = UUID()
        let (store, _) = try await Self.store(pending: [Self.print("Remote Speaker 1", "remote", level: 0.2),
                                                        Self.print("Remote Speaker 2", "remote", level: 0.4)], ref: ref)
        // Both renamed to one name: one row now.
        let check = await SpeakerRecognizer.check(
            recording: Self.recording(ref: ref, names: ["Remote Speaker 1": "Ben", "Remote Speaker 2": "Ben"], present: ["remote": ["Ben"]]),
            rows: [.init(id: "Ben", track: "remote")], mode: .on, store: store, policy: Self.dormant)
        #expect(check.prints["Ben"] == nil)
    }

    @Test func aStoreThatDoesNotAnswerIsSaidAndNotWaitedOn() async throws {
        let ref = UUID()
        let (store, file) = try await Self.store(pending: [Self.print("Remote Speaker 1", "remote", level: 0.2)], ref: ref)
        file.readDelay = 2
        let started = ContinuousClock.now
        let check = await SpeakerRecognizer.check(recording: Self.recording(ref: ref), rows: [Self.remote1], mode: .on,
                                                  store: store, policy: Self.dormant, seconds: 0.2)
        #expect(check.status == .tookTooLong && check.proposals.isEmpty)
        #expect(ContinuousClock.now - started < .seconds(1.5))
    }

    @Test func anUnreadableStoreIsAStatus() async throws {
        let ref = UUID()
        let (store, _, keychain) = SpeakerPipelinePrintsTests.store()
        try await store.storePending([Self.print("Remote Speaker 1", "remote", level: 0.2)], of: ref)
        try keychain.delete(service: "test.voiceprints", account: VoiceprintKeyStore.account)
        let check = await SpeakerRecognizer.check(recording: Self.recording(ref: ref), rows: [Self.remote1], mode: .on,
                                                  store: store, policy: Self.dormant)
        #expect(check.status == .unreadable && check.prints.isEmpty)
    }
}
