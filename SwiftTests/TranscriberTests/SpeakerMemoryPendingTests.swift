import CryptoKit
import Foundation
import Testing
@testable import TranscriberCore

/// `speaker_memory_pending_days` (#68): how long the print of a speaker nobody has named is kept.
@Suite struct SpeakerMemoryPendingPolicyTests {

    @Test func anUnnamedPrintIsKeptThirtyDaysByDefault() {
        #expect(Config.default.speakerMemoryPendingDays == nil)
        #expect(SpeakerMemoryPolicy.pendingDays(.default) == 30)
        #expect(SpeakerMemoryPolicy.pendingLifetime(.default) == 30 * 86_400)
    }

    @Test func theKeyIsReadWrittenBackAndUsed() throws {
        var config = Config.default
        config.speakerMemoryPendingDays = 7
        let data = try JSONEncoder().encode(config)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["speaker_memory_pending_days"] as? Int == 7)
        let again = try JSONDecoder().decode(Config.self, from: data)
        #expect(again.speakerMemoryPendingDays == 7)
        #expect(SpeakerMemoryPolicy.pendingDays(again) == 7)
        #expect(SpeakerMemoryPolicy.pendingLifetime(again) == 7 * 86_400)
    }

    @Test func aConfigWithoutTheKeyReadsAsUnset() throws {
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(Config.default)) as? [String: Any])
        json["speaker_memory_pending_days"] = nil
        let config = try JSONDecoder().decode(Config.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(config.speakerMemoryPendingDays == nil)
    }

    @Test(arguments: [(0, 1), (-5, 1), (1, 1), (365, 365), (366, 365), (10_000, 365)])
    func theDaysAreClampedToADayAndAYear(written: Int, used: Int) {
        var config = Config.default
        config.speakerMemoryPendingDays = written
        #expect(SpeakerMemoryPolicy.pendingDays(config) == used)
    }

    @Test func aClampedValueIsNamedAsOverridden() {
        var config = Config.default
        config.speakerMemoryPendingDays = 90
        #expect(SpeakerMemoryPolicy.overriddenKeys(config).isEmpty)
        config.speakerMemoryPendingDays = 0
        #expect(SpeakerMemoryPolicy.overriddenKeys(config) == ["speaker_memory_pending_days"])
    }
}

/// The store's unnamed prints (#68): a recording's prints from the pipeline, kept sealed until the
/// user names their rows, moved to a person by a Save, dropped after their days. Synthetic vectors only.
@Suite struct VoiceprintPendingStoreTests {

    typealias Base = VoiceprintStoreTests
    static let day: TimeInterval = 86_400

    let file = FakeVoiceprintFile()
    let keychain = FakeKeychainStore()
    let clock = SteppingClock()
    let recording = UUID(), other = UUID()

    func makeStore(days: Double = 30) -> VoiceprintStore {
        let clock = clock
        return VoiceprintStore(file: file, keychain: keychain, keyService: Base.service,
                               pendingLifetime: days * Self.day, now: { clock.now() })
    }

    static func print(
        _ label: String, track: String = SpeakerRow.remoteTrack, vector: [Float] = [1, 0, 0, 0], seconds: Double = 40
    ) -> CandidatePrint {
        CandidatePrint(row: SpeakerRow(track: track, label: label), vector: vector, seconds: seconds, consistency: 0.8, model: Base.model)
    }

    static let a = print("Remote Speaker 1"), b = print("Remote Speaker 2", vector: [0, 1, 0, 0])
    static let mic = print("Local Speaker 1", track: SpeakerRow.localTrack, vector: [0, 0, 1, 0])

    func plaintext() throws -> String {
        let stored = try #require(try keychain.get(service: Base.service, account: VoiceprintKeyStore.account))
        let key = SymmetricKey(data: try #require(Data(base64Encoded: stored)))
        return String(decoding: try VoiceprintStore.open(try #require(file.data), key: key), as: UTF8.self)
    }

    // MARK: Kept and found

    @Test func aRecordingsUnnamedPrintsComeBackByItsReference() async throws {
        let store = makeStore()
        try await store.storePending([Self.a, Self.b, Self.mic], of: recording)
        let prints = try await store.prints(of: recording)
        #expect(Set(prints.unnamed.map(\.row)) == [Self.a.row, Self.b.row, Self.mic.row])
        #expect(prints.unnamed.first { $0.row == Self.b.row } == Self.b)
        #expect(prints.named.isEmpty)
        #expect(try await store.pendingCount() == 3)
        #expect(try await store.prints(of: other) == RecordingPrints())
        #expect(try await store.people().isEmpty, "an unnamed print is nobody yet")
    }

    @Test func storingAgainReplacesThatRecordingsUnnamedPrintsOnly() async throws {
        let store = makeStore()
        try await store.storePending([Self.a, Self.b], of: recording)
        try await store.storePending([Self.mic], of: other)
        try await store.storePending([Self.b], of: recording)
        #expect(try await store.prints(of: recording).unnamed == [Self.b])
        #expect(try await store.prints(of: other).unnamed == [Self.mic])
    }

    @Test func nothingToKeepOpensNoFileAndMakesNoKey() async throws {
        let store = makeStore()
        try await store.storePending([], of: recording)
        #expect(file.writes == 0)
        #expect(try keychain.get(service: Base.service, account: VoiceprintKeyStore.account) == nil)
    }

    @Test func unnamedPrintsAreSealedLikeEverythingElse() async throws {
        let store = makeStore()
        try await store.storePending([Self.a], of: recording)
        let sealed = try #require(file.data)
        #expect(sealed.range(of: Data("Remote Speaker 1".utf8)) == nil)
        #expect(sealed.range(of: Data(recording.uuidString.utf8)) == nil)
        #expect(try plaintext().contains("Remote Speaker 1"), "the plain document is where it is")
    }

    @Test func aPrintWithNoDirectionOrOfAnotherLengthIsNotKept() async throws {
        let store = makeStore()
        let flat = Self.print("Remote Speaker 1", vector: [0, 0, 0, 0]), short = Self.print("Remote Speaker 2", vector: [1, 0])
        try await store.storePending([flat, short, Self.mic], of: recording)
        #expect(try await store.prints(of: recording).unnamed == [Self.mic])
    }

    @Test func theRecordingsTheStoreHoldsAPrintOf() async throws {
        let store = makeStore(), named = UUID()
        #expect(try await store.sources().isEmpty)
        try await store.storePending([Self.a], of: recording)
        try await store.replaceContribution(of: named, with: Base.contribution([Base.naming("Anna", print: Self.b)]))
        #expect(try await store.sources() == [recording, named])
        clock.advance(31 * Self.day)
        #expect(try await store.sources() == [named], "an unnamed print past its days is not held")
    }

    @Test func twoPrintsGivenForOneRowAreOneTheLast() async throws {
        let store = makeStore()
        let again = Self.print("Remote Speaker 1", vector: [0, 0, 0, 1], seconds: 12)
        try await store.storePending([Self.a, Self.b, again], of: recording)
        #expect(try await store.prints(of: recording).unnamed == [Self.b, again])
        #expect(try await store.pendingCount() == 2)
    }

    @Test func aRowNamedAndThenKeptAgainIsStillOnePrintWhenTheNameGoes() async throws {
        // A Save names the row; the recording's prints are kept again (a recovery that finalizes it
        // twice); a Save without the name: the row has one unnamed print, not two.
        let store = makeStore()
        try await store.storePending([Self.a], of: recording)
        try await store.replaceContribution(of: recording, with: Base.contribution([Base.naming("Anna", print: Self.a)]))
        try await store.storePending([Self.a, Self.b], of: recording)
        try await store.replaceContribution(of: recording, with: Base.contribution([]))
        #expect(try await store.prints(of: recording).unnamed.map(\.row.label).sorted() == ["Remote Speaker 1", "Remote Speaker 2"])
        #expect(try await store.pendingCount() == 2)
    }

    @Test func aPrintStoredWithoutItsRowIsNotGivenBack() {
        // A print with no label cannot be found again by its row: when its name goes, so does it.
        let source = UUID(), saved = Date(timeIntervalSince1970: 1_800_000_000)
        let rowless = Voiceprint(source: source, track: SpeakerRow.remoteTrack, seconds: 40, consistency: 0.8, added: saved,
                                 model: Base.model, vector: [1, 0, 0, 0])
        let event = VoiceprintEvent(source: source, recorded: saved, saved: saved)
        var document = VoiceprintStore.Document(schema: 1, revision: 1, people: [
            Person(id: UUID(), name: "Anna", isMe: false, created: saved, confirmations: [event], prints: [rowless]),
        ])
        _ = try? VoiceprintStore.apply(Base.contribution([]), of: source, saved: saved, to: &document)
        #expect(document.people.isEmpty && document.pending.isEmpty)
    }

    @Test func aRecordingASaveConfirmedIsKnownEvenWithoutAPrint() async throws {
        let store = makeStore(), first = UUID(), second = UUID()
        try await store.replaceContribution(of: first, with: Base.contribution([Base.naming("Anna", print: Self.a)]))
        // The second recording confirms Anna with no print, and rejects nobody: still a Save's record.
        try await store.replaceContribution(of: second, with: Base.contribution([Base.naming("Anna", print: nil)]))
        #expect(try await store.sources() == [first, second])
        // A third only says a proposed row was not Anna.
        let anna = try #require(try await store.people().first).id, third = UUID()
        try await store.replaceContribution(of: third, with: Base.contribution([], rejected: [anna]))
        #expect(try await store.sources() == [first, second, third])
    }

    @Test func aContributionForARecordingTheStoreHasNoRecordOfIsApplied() async throws {
        let store = makeStore()
        let result = try await store.replaceContributionIfUnrecorded(of: recording, with: Base.contribution([Base.naming("Anna", print: Self.a)]))
        #expect(result != nil)
        #expect(try await store.people().map(\.name) == ["Anna"])
    }

    @Test func aContributionNeverReplacesWhatASaveRecorded() async throws {
        // The user's own record of the recording: Anna confirmed with no print, "not Ben" said.
        let store = makeStore()
        try await store.replaceContribution(of: other, with: Base.contribution([Base.naming("Ben", print: Self.b), Base.naming("Anna", print: Self.a)]))
        let ben = try #require(try await store.people().first { $0.name == "Ben" }).id
        try await store.replaceContribution(of: recording, with: Base.contribution([Base.naming("Anna", print: nil)], rejected: [ben]))
        let before = try await store.people(), writes = file.writes

        let result = try await store.replaceContributionIfUnrecorded(
            of: recording, with: Base.contribution([Base.naming("Carl", print: Self.print("Remote Speaker 3", vector: [0, 0, 0, 1]))]))
        #expect(result == nil)
        #expect(try await store.people() == before, "the confirmation and the rejection are as the Save left them")
        #expect(file.writes == writes)
    }

    @Test func aContributionNeverReplacesPrintsThePipelineKept() async throws {
        let store = makeStore()
        try await store.storePending([Self.a], of: recording)
        #expect(try await store.replaceContributionIfUnrecorded(of: recording, with: Base.contribution([Base.naming("Anna", print: Self.b)])) == nil)
        #expect(try await store.people().isEmpty)
        #expect(try await store.prints(of: recording).unnamed == [Self.a])
        // Past their days they are no record any more.
        clock.advance(31 * Self.day)
        #expect(try await store.replaceContributionIfUnrecorded(of: recording, with: Base.contribution([Base.naming("Anna", print: Self.b)])) != nil)
    }

    @Test func aPipelineChangeWhoseCallerGaveUpIsNotWritten() async throws {
        // Finalize, a re-detect and the back-fill wait a bounded time for the store; what they asked
        // for is not written once they have stopped waiting.
        let store = makeStore(), recording = recording
        func abandoned(_ change: @escaping @Sendable () async throws -> Void) async -> Bool {
            let task = Task { () -> Bool in
                withUnsafeCurrentTask { $0?.cancel() }
                do { try await change() } catch is CancellationError { return true } catch { return false }
                return false
            }
            return await task.value
        }
        #expect(await abandoned { try await store.storePending([Self.a], of: recording) })
        #expect(await abandoned { try await store.replacePrints(of: recording, track: "remote", with: [Self.a]) })
        #expect(await abandoned { _ = try await store.replaceContributionIfUnrecorded(of: recording, with: Base.contribution([Base.naming("Anna", print: Self.a)])) })
        #expect(file.writes == 0)
    }

    @Test func aSaveOrAForgetIsNeverAbandoned() async throws {
        // The user's own actions: a window closed right after the click must not undo them.
        let store = makeStore(), recording = recording
        let saved = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            return (try? await store.replaceContribution(of: recording, with: Base.contribution([Base.naming("Anna", print: Self.a)]))) != nil
        }
        #expect(await saved.value)
        #expect(try await store.people().map(\.name) == ["Anna"])
        let forgotten = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            return (try? await store.forgetEveryone()) != nil
        }
        #expect(await forgotten.value)
        #expect(file.data == nil)
    }

    // MARK: The launch sweep

    @Test func atLaunchUnnamedPrintsPastTheirDaysLeaveTheFileWhateverTheSetting() async throws {
        let store = makeStore()
        try await store.storePending([Self.a], of: recording)
        clock.advance(31 * Self.day)
        let writes = file.writes
        #expect(Config.default.speakerMemory == .off)
        #expect(await VoiceprintStore.dropExpiredAtLaunch(config: .default, store: store))
        #expect(file.writes == writes + 1)
        let early = VoiceprintStore(file: file, keychain: keychain, keyService: Base.service, pendingLifetime: 1_000 * Self.day)
        #expect(try await early.prints(of: recording).unnamed.isEmpty, "gone from the file")
    }

    @Test func atLaunchWithNoStoreFileNothingIsOpened() async throws {
        #expect(await VoiceprintStore.dropExpiredAtLaunch(config: .default, store: makeStore()))
        #expect(file.writes == 0 && keychain.getCallCount == 0 && keychain.setCallCount == 0, "no file: no key is read or made")
        #expect(file.locks == 0 && file.reads == 0, "no file: the lock is not taken (the real one makes the folder and a lock file)")
    }

    /// The real file type in a throwaway folder: what the fake cannot show.
    func diskStore(_ root: URL, days: Double = 30) -> VoiceprintStore {
        let clock = clock
        return VoiceprintStore(file: VoiceprintDiskFile(url: root.appendingPathComponent("voices/voiceprints.bin")), keychain: keychain,
                               keyService: Base.service, pendingLifetime: days * Self.day, now: { clock.now() })
    }

    @Test func atLaunchOnAMacThatNeverUsedSpeakerMemoryNothingIsCreatedOnDisk() async throws {
        let root = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("voiceprint-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(await VoiceprintStore.dropExpiredAtLaunch(config: .default, store: diskStore(root)))
        #expect(!FileManager.default.fileExists(atPath: root.path), "the sweep made the store's folder or its lock file")
        #expect(keychain.getCallCount == 0 && keychain.setCallCount == 0)
        // And the store's own sweep, however it is reached.
        try await diskStore(root).dropExpiredPending()
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func atLaunchTheRealFileLosesItsPrintsPastTheirDays() async throws {
        let root = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("voiceprint-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = diskStore(root)
        try await store.storePending([Self.a], of: recording)
        clock.advance(10 * Self.day)
        try await store.storePending([Self.b], of: other)
        clock.advance(21 * Self.day)
        let url = root.appendingPathComponent("voices/voiceprints.bin"), before = try Data(contentsOf: url)
        #expect(await VoiceprintStore.dropExpiredAtLaunch(config: .default, store: store))
        #expect(try Data(contentsOf: url) != before)
        let early = VoiceprintStore(file: VoiceprintDiskFile(url: url), keychain: keychain, keyService: Base.service, pendingLifetime: 1_000 * Self.day)
        #expect(try await early.prints(of: recording).unnamed.isEmpty)
        #expect(try await early.prints(of: other).unnamed == [Self.b])
    }

    @Test func atLaunchAStoreThatCannotBeReadIsLeftAsItIs() async throws {
        let store = makeStore()
        try await store.storePending([Self.a], of: recording)
        let sealed = file.data
        try keychain.delete(service: Base.service, account: VoiceprintKeyStore.account)
        #expect(await VoiceprintStore.dropExpiredAtLaunch(config: .default, store: store) == false)
        #expect(file.data == sealed)
    }

    @Test func aSweepDropsWhatHasRunOutAndWritesNothingOtherwise() async throws {
        let store = makeStore()
        try await store.dropExpiredPending()
        #expect(file.writes == 0 && keychain.storage.isEmpty, "no file, no key: nothing to drop")
        try await store.storePending([Self.a], of: recording)
        clock.advance(10 * Self.day)
        try await store.storePending([Self.b], of: other)
        let writes = file.writes
        try await store.dropExpiredPending()
        #expect(file.writes == writes, "nothing has run out yet")
        clock.advance(25 * Self.day)
        try await store.dropExpiredPending()
        #expect(file.writes == writes + 1)
        // Read with a clock that has not moved on: what is in the file, not what a read hides.
        let early = VoiceprintStore(file: file, keychain: keychain, keyService: Base.service, pendingLifetime: 1_000 * Self.day)
        #expect(try await early.prints(of: recording).unnamed.isEmpty, "gone from the file")
        #expect(try await early.prints(of: other).unnamed == [Self.b])
    }

    @Test func theStoreOfAConfigKeepsUnnamedPrintsItsDays() {
        var config = Config.default
        #expect(VoiceprintStore.atDefaultLocation(for: config).pendingLifetime == 30 * Self.day)
        config.speakerMemoryPendingDays = 7
        #expect(VoiceprintStore.atDefaultLocation(for: config).pendingLifetime == 7 * Self.day)
    }

    // MARK: Days

    @Test func anUnnamedPrintIsDroppedAfterItsDays() async throws {
        let store = makeStore()
        try await store.storePending([Self.a], of: recording)
        clock.advance(30 * Self.day - 60)
        #expect(try await store.prints(of: recording).unnamed == [Self.a], "still within its days")
        clock.advance(120)
        #expect(try await store.prints(of: recording).unnamed.isEmpty)
        #expect(try await store.pendingCount() == 0)
        // The next change of the file drops it from the file too.
        try await store.storePending([Self.mic], of: other)
        #expect(try !plaintext().contains("Remote Speaker 1"))
    }

    @Test func theDaysAreTheStoresOwn() async throws {
        let store = makeStore(days: 1)
        try await store.storePending([Self.a], of: recording)
        clock.advance(Self.day - 60)
        #expect(try await store.prints(of: recording).unnamed == [Self.a])
        clock.advance(120)
        #expect(try await store.prints(of: recording).unnamed.isEmpty)
    }

    @Test func theOldestUnnamedPrintsGoWhenThereAreTooMany() async throws {
        let store = makeStore()
        try await store.storePending([Self.a], of: other)
        clock.advance()
        let many = (0..<SpeakerMemoryPolicy.maxPendingPrints).map { Self.print("Remote Speaker \($0 + 1)") }
        try await store.storePending(many, of: recording)
        #expect(try await store.pendingCount() == SpeakerMemoryPolicy.maxPendingPrints)
        #expect(try await store.prints(of: other).unnamed.isEmpty, "the oldest went")
    }

    // MARK: A Save names a row

    @Test func aSaveMovesANamedRowsPrintToThePerson() async throws {
        let store = makeStore()
        try await store.storePending([Self.a, Self.b], of: recording)
        try await store.replaceContribution(of: recording, with: Base.contribution([Base.naming("Anna", print: Self.a)]))
        let anna = try #require(try await store.people().first)
        #expect(anna.prints.map(\.label) == ["Remote Speaker 1"])
        let prints = try await store.prints(of: recording)
        #expect(prints.unnamed == [Self.b])
        #expect(prints.named == [RecordingPrints.Named(person: anna.id, print: Self.a)])
        #expect(try await store.pendingCount() == 1)
    }

    @Test func aNamedPrintIsNotDroppedAfterTheDays() async throws {
        let store = makeStore()
        try await store.storePending([Self.a], of: recording)
        try await store.replaceContribution(of: recording, with: Base.contribution([Base.naming("Anna", print: Self.a)]))
        clock.advance(400 * Self.day)
        #expect(try await store.prints(of: recording).named.map(\.print) == [Self.a])
        #expect(try await store.people().first?.prints.count == 1)
    }

    @Test func aLaterSaveWithoutTheNameGivesThePrintBackUnnamed() async throws {
        let store = makeStore()
        try await store.storePending([Self.a], of: recording)
        try await store.replaceContribution(of: recording, with: Base.contribution([Base.naming("Anna", print: Self.a)]))
        clock.advance(100 * Self.day)
        try await store.replaceContribution(of: recording, with: Base.contribution([]))
        #expect(try await store.people().isEmpty)
        let prints = try await store.prints(of: recording)
        #expect(prints.named.isEmpty)
        #expect(prints.unnamed == [Self.a], "unnamed again, and its days start now")
        clock.advance(31 * Self.day)
        #expect(try await store.prints(of: recording).unnamed.isEmpty)
    }

    @Test func aLaterSaveWithAnotherNameMovesThePrint() async throws {
        let store = makeStore()
        try await store.storePending([Self.a], of: recording)
        try await store.replaceContribution(of: recording, with: Base.contribution([Base.naming("Anna", print: Self.a)]))
        let held = try await store.prints(of: recording).named.map(\.print)
        try await store.replaceContribution(of: recording, with: Base.contribution([Base.naming("Ben", print: held.first)]))
        let people = try await store.people()
        #expect(people.map(\.name) == ["Ben"])
        let ben = try #require(people.first)
        #expect(try await store.prints(of: recording) == RecordingPrints(named: [.init(person: ben.id, print: Self.a)]))
    }

    @Test func theSameSaveTwiceLeavesTheRecordingsPrintsAsTheyWere() async throws {
        let store = makeStore()
        try await store.storePending([Self.a, Self.b], of: recording)
        let save = Base.contribution([Base.naming("Anna", print: Self.a)])
        try await store.replaceContribution(of: recording, with: save)
        let first = try await store.prints(of: recording)
        try await store.replaceContribution(of: recording, with: save)
        #expect(try await store.prints(of: recording) == first)
        #expect(try await store.pendingCount() == 1)
    }

    @Test func aPrintTooShortToLearnStaysUnnamed() async throws {
        let short = Self.print("Remote Speaker 1", seconds: 12)
        let store = makeStore()
        try await store.storePending([short], of: recording)
        try await store.replaceContribution(of: recording, with: Base.contribution([Base.naming("Anna", print: short)]))
        #expect(try await store.people().isEmpty)
        #expect(try await store.prints(of: recording) == RecordingPrints(unnamed: [short]))
    }

    @Test func aSaveOfOneRecordingLeavesAnothersUnnamedPrintsAlone() async throws {
        let store = makeStore()
        try await store.storePending([Self.a], of: recording)
        try await store.storePending([Self.a, Self.b], of: other)
        try await store.replaceContribution(of: recording, with: Base.contribution([Base.naming("Anna", print: Self.a)]))
        #expect(try await store.prints(of: other).unnamed.count == 2)
    }

    @Test func forgettingAPersonDropsTheirPrintsForGood() async throws {
        let store = makeStore()
        try await store.storePending([Self.a], of: recording)
        try await store.replaceContribution(of: recording, with: Base.contribution([Base.naming("Anna", print: Self.a)]))
        #expect(try await store.prints(of: recording).named.count == 1)
        try await store.forget(try #require(try await store.people().first).id)
        #expect(try await store.prints(of: recording) == RecordingPrints(), "not given back as an unnamed print")
        #expect(try !plaintext().contains("Remote Speaker 1"))
    }

    // MARK: One name on both sides

    @Test func aNameSavedOnBothSidesTakesNoPrintFromTheMicRow() async throws {
        let store = makeStore()
        try await store.storePending([Self.a, Self.mic], of: recording)
        try await store.replaceContribution(of: recording, with: Base.contribution([
            Base.naming("Anna", print: Self.a), Base.naming(" anna ", print: Self.mic),
        ]))
        let anna = try #require(try await store.people().first)
        #expect(anna.prints.map(\.track) == ["remote"], "what is on the mic under her name is not her voice to learn")
        let prints = try await store.prints(of: recording)
        #expect(prints.named.map(\.print) == [Self.a])
        #expect(prints.unnamed == [Self.mic], "kept unnamed: another name for that row would take it")
    }

    @Test func theRuleHoldsWhenTheFarEndsRowHasNoPrint() async throws {
        let store = makeStore()
        try await store.replaceContribution(of: other, with: Base.contribution([Base.naming("Anna", print: Self.a)]))
        try await store.storePending([Self.mic], of: recording)
        try await store.replaceContribution(of: recording, with: Base.contribution([
            VoiceprintContribution.Naming(name: "Anna", print: nil, track: SpeakerRow.remoteTrack),
            Base.naming("Anna", print: Self.mic),
        ]))
        let anna = try #require(try await store.people().first)
        #expect(anna.prints.map(\.source) == [other])
        #expect(anna.confirmations.count == 2, "she was named in it; only the mic row's print is refused")
    }

    @Test func aNameOnTheMicOnlyStillLearnsFromIt() async throws {
        let store = makeStore()
        try await store.storePending([Self.a, Self.mic], of: recording)
        try await store.replaceContribution(of: recording, with: Base.contribution([
            Base.naming("Anna", print: Self.a), Base.naming("Sam", print: Self.mic),
        ]))
        let sam = try await store.people().first { $0.name == "Sam" }
        #expect(sam?.prints.map(\.track) == ["local"])
    }

    // MARK: A re-detect

    @Test func aReDetectDropsThatChannelsPrintsNamedAndUnnamedAndKeepsTheOtherChannels() async throws {
        let store = makeStore()
        try await store.storePending([Self.a, Self.b, Self.mic], of: recording)
        try await store.storePending([Self.a], of: other)
        try await store.replaceContribution(of: recording, with: Base.contribution([
            Base.naming("Anna", print: Self.a), Base.naming("Me", print: Self.mic),
        ]))
        let fresh = Self.print("Remote Speaker 1", vector: [0, 0, 0, 1])
        try await store.replacePrints(of: recording, track: SpeakerRow.remoteTrack, with: [fresh])

        let prints = try await store.prints(of: recording)
        #expect(prints.unnamed == [fresh], "the old clustering's rows are gone, named or not")
        #expect(prints.named.map(\.print) == [Self.mic], "the other channel is as it was")
        let anna = try await store.people().first { $0.name == "Anna" }
        #expect(anna?.prints.isEmpty == true, "the person stays; this recording's print of the old row does not")
        #expect(try await store.prints(of: other).unnamed == [Self.a])
    }

    @Test func aReDetectThatGivesNothingStillDropsTheOldPrints() async throws {
        let store = makeStore()
        try await store.storePending([Self.a, Self.mic], of: recording)
        try await store.replacePrints(of: recording, track: SpeakerRow.remoteTrack, with: [])
        #expect(try await store.prints(of: recording).unnamed == [Self.mic])
    }

    @Test func aFreshPrintOfAnotherChannelIsNotTaken() async throws {
        let store = makeStore()
        try await store.replacePrints(of: recording, track: SpeakerRow.remoteTrack, with: [Self.a, Self.mic])
        #expect(try await store.prints(of: recording).unnamed == [Self.a])
    }

    // MARK: The file

    @Test func aPrintsRowSurvivesTheFile() throws {
        let print = Voiceprint(source: recording, track: "remote", seconds: 40, consistency: 0.8, added: Base.recorded,
                               model: Base.model, vector: [1, 0, 0, 0], label: "Remote Speaker 3")
        let again = try JSONDecoder().decode(Voiceprint.self, from: JSONEncoder().encode(print))
        #expect(again == print)
        #expect(again.label == "Remote Speaker 3")
        let unlabelled = Voiceprint(source: recording, track: "remote", seconds: 40, consistency: 0.8, added: Base.recorded,
                                    model: Base.model, vector: [1, 0, 0, 0])
        let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(unlabelled)) as? [String: Any])
        #expect(json["label"] == nil)
        #expect(try JSONDecoder().decode(Voiceprint.self, from: JSONEncoder().encode(unlabelled)).label == nil)
    }

    @Test func aFileWrittenBeforeUnnamedPrintsExistedStillReads() async throws {
        let store = makeStore()
        try await store.replaceContribution(of: recording, with: Base.contribution([Base.naming("Anna")]))
        let stored = try #require(try keychain.get(service: Base.service, account: VoiceprintKeyStore.account))
        let key = SymmetricKey(data: try #require(Data(base64Encoded: stored)))
        var document = try #require(try JSONSerialization.jsonObject(with: Data(try plaintext().utf8)) as? [String: Any])
        document["pending"] = nil
        file.data = try VoiceprintStore.seal(JSONSerialization.data(withJSONObject: document), key: key)

        #expect(try await store.people().map(\.name) == ["Anna"])
        #expect(try await store.prints(of: other) == RecordingPrints())
        try await store.storePending([Self.b], of: other)
        #expect(try await store.prints(of: other).unnamed == [Self.b])
        #expect(try await store.people().map(\.name) == ["Anna"])
    }

    @Test func anUnreadableStoreKeepsNothingAndSaysSo() async throws {
        let store = makeStore()
        try await store.storePending([Self.a], of: recording)
        try keychain.delete(service: Base.service, account: VoiceprintKeyStore.account)
        await #expect(throws: VoiceprintStoreError.unreadable(.keyMissing)) { try await store.storePending([Self.b], of: recording) }
        await #expect(throws: VoiceprintStoreError.unreadable(.keyMissing)) { _ = try await store.prints(of: recording) }
        await #expect(throws: VoiceprintStoreError.unreadable(.keyMissing)) {
            try await store.replacePrints(of: recording, track: "remote", with: [])
        }
    }
}
