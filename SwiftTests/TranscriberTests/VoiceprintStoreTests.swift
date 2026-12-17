import CryptoKit
import Foundation
import Testing
@testable import TranscriberCore

/// In-memory `VoiceprintFile`: what was written, and failures on demand.
final class FakeVoiceprintFile: VoiceprintFile, @unchecked Sendable {
    private let lock = NSLock()
    private var _data: Data?
    private var _writes = 0
    private var _reads = 0
    /// Times the file was asked for its contents: 0 says nobody opened the store.
    var reads: Int { lock.withLock { _reads } }
    var readError: Error?
    var writeError: Error?
    var deleteError: Error?
    /// The next N writes fail (a store that does not answer once, then does).
    var failingWrites = 0
    /// Called on every read, on the reading task.
    var onRead: (@Sendable () -> Void)?
    /// Widens the read-modify-write window, so a missing lock shows up as a lost update.
    var readDelay: TimeInterval = 0
    /// When set, `withLock` throws this instead of running its body.
    var lockError: Error?
    private let mutation = NSLock()
    private var held = false
    private var _unlockedChanges = 0
    /// Writes and deletes made without holding `withLock`.
    var unlockedChanges: Int { lock.withLock { _unlockedChanges } }

    private func noteChange() {
        lock.withLock { if !held { _unlockedChanges += 1 } }
    }

    init(data: Data? = nil) { _data = data }

    var data: Data? {
        get { lock.withLock { _data } }
        set { lock.withLock { _data = newValue } }
    }
    var writes: Int { lock.withLock { _writes } }

    func read() throws -> Data? {
        lock.withLock { _reads += 1 }
        onRead?()
        if let readError { throw readError }
        if readDelay > 0 { Thread.sleep(forTimeInterval: readDelay) }
        return data
    }

    private var _locks = 0
    /// Times the lock was asked for: 0 says nothing was made beside the file either.
    var locks: Int { lock.withLock { _locks } }

    func exists() -> Bool { data != nil }

    func withLock<T>(_ body: () throws -> T) throws -> T {
        lock.withLock { _locks += 1 }
        if let lockError { throw lockError }
        mutation.lock()
        lock.withLock { held = true }
        defer {
            lock.withLock { held = false }
            mutation.unlock()
        }
        return try body()
    }

    /// Called at the start of every write that is let through.
    var onWrite: (@Sendable () -> Void)?

    func write(_ data: Data) throws {
        if let writeError { throw writeError }
        let failing = lock.withLock { () -> Bool in
            guard failingWrites > 0 else { return false }
            failingWrites -= 1
            return true
        }
        if failing { throw CocoaError(.fileWriteUnknown) }
        onWrite?()
        noteChange()
        lock.withLock {
            _data = data
            _writes += 1
        }
    }

    func delete() throws {
        if let deleteError { throw deleteError }
        noteChange()
        data = nil
    }
}

/// A clock the test moves forward, so "saved later" is deterministic.
final class SteppingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    func now() -> Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval = 60) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

private struct Boom: Error {}

/// The encrypted voice-print store (#68, spec §4.2). Synthetic vectors only.
@Suite struct VoiceprintStoreTests {

    static let model = VoiceprintModelIdentity(provider: "test", revision: "r1", digest: "abc", dimension: 4, recipe: 1)
    static let newModel = VoiceprintModelIdentity(provider: "test", revision: "r2", digest: "def", dimension: 4, recipe: 1)
    static let service = "test.voiceprints"
    static let recorded = Date(timeIntervalSince1970: 1_700_000_000)

    let file = FakeVoiceprintFile()
    let keychain = FakeKeychainStore()
    let clock = SteppingClock()

    func makeStore(file: FakeVoiceprintFile? = nil) -> VoiceprintStore {
        let clock = clock
        return VoiceprintStore(file: file ?? self.file, keychain: keychain, keyService: Self.service, now: { clock.now() })
    }

    static func print(
        _ vector: [Float] = [1, 0, 0, 0], track: String = SpeakerRow.remoteTrack, seconds: Double = 40,
        consistency: Double = 0.8, model: VoiceprintModelIdentity = model
    ) -> CandidatePrint {
        CandidatePrint(row: SpeakerRow(track: track, label: "Remote Speaker 1"), vector: vector,
                       seconds: seconds, consistency: consistency, model: model)
    }

    static func naming(_ name: String, isMe: Bool? = nil, print: CandidatePrint? = print()) -> VoiceprintContribution.Naming {
        VoiceprintContribution.Naming(name: name, isMe: isMe, print: print)
    }

    static func contribution(_ namings: [VoiceprintContribution.Naming], rejected: [UUID] = [], recorded: Date = recorded) -> VoiceprintContribution {
        VoiceprintContribution(recorded: recorded, namings: namings, rejected: rejected)
    }

    func key() throws -> SymmetricKey {
        let stored = try #require(try keychain.get(service: Self.service, account: VoiceprintKeyStore.account))
        return SymmetricKey(data: try #require(Data(base64Encoded: stored)))
    }

    func person(_ name: String, in store: VoiceprintStore) async throws -> Person {
        try #require(try await store.people().first { $0.name == name })
    }

    // MARK: - Sealed round trip

    @Test func anEmptyStoreIsReadyAndNeverAsksTheKeychain() async throws {
        let store = makeStore()
        #expect(await store.status() == .ready(people: 0))
        #expect(try await store.people().isEmpty)
        #expect(keychain.getCallCount == 0)
        #expect(keychain.setCallCount == 0)
    }

    @Test func aSavedPersonComesBackFromANewStoreExactly() async throws {
        let vector: [Float] = [0.1, -0.2, 0.3, 0.927_362]
        let source = UUID()
        try await makeStore().replaceContribution(of: source, with: Self.contribution([Self.naming("Anna", print: Self.print(vector))]))

        let reopened = makeStore()
        #expect(await reopened.status() == .ready(people: 1))
        let anna = try await person("Anna", in: reopened)
        #expect(anna.prints.count == 1)
        let saved = try #require(anna.prints.first)
        #expect(saved.vector == vector)
        #expect(saved.source == source)
        #expect(saved.model == Self.model)
        #expect(anna.recordings == 1)
        #expect(anna.lastHeard == Self.recorded)
    }

    @Test func theFileIsSealedNotPlain() async throws {
        let vector: [Float] = [0.25, 0.5, 0.75, 0.35]
        try await makeStore().replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna Zyxw", print: Self.print(vector))]))
        let bytes = try #require(file.data)
        let text = String(decoding: bytes, as: UTF8.self)
        #expect(!text.contains("Anna Zyxw"))
        #expect(!text.contains(Voiceprint.encodeVector(vector)))
        #expect(!text.contains("people"))
        // And it opens with the Keychain's key.
        let plain = try VoiceprintStore.open(bytes, key: try key())
        #expect(String(decoding: plain, as: UTF8.self).contains("Anna Zyxw"))
    }

    @Test func theKeyIsA256BitKeyInTheKeychain() async throws {
        try await makeStore().replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna")]))
        #expect(try key().bitCount == 256)
    }

    @Test func releaseAndDebugBuildsUseDifferentKeychainServices() {
        #expect(VoiceprintKeyStore.service(isDebug: false) == "eu.fmasi.parley.voiceprints")
        #expect(VoiceprintKeyStore.service(isDebug: true) != VoiceprintKeyStore.service(isDebug: false))
        #expect(VoiceprintKeyStore.service == VoiceprintKeyStore.service(isDebug: BuildConfiguration.isDebug))
    }

    // MARK: - Unreadable: nothing is overwritten, nothing is learned

    private func expectUnreadable(_ fault: VoiceprintStoreFault, store: VoiceprintStore? = nil) async throws {
        let store = store ?? makeStore()
        let before = file.data
        let writes = file.writes
        #expect(await store.status() == .unreadable(fault))
        await #expect(throws: VoiceprintStoreError.unreadable(fault)) { try await store.people() }
        await #expect(throws: VoiceprintStoreError.unreadable(fault)) {
            try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Ben")]))
        }
        await #expect(throws: VoiceprintStoreError.unreadable(fault)) { try await store.forget(UUID()) }
        await #expect(throws: VoiceprintStoreError.unreadable(fault)) { try await store.rename(UUID(), to: "Ben") }
        #expect(file.data == before)
        #expect(file.writes == writes)
    }

    private func saveAnna() async throws {
        try await makeStore().replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna")]))
    }

    @Test func aWrongKeyIsUnreadable() async throws {
        try await saveAnna()
        try keychain.set(SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.base64EncodedString(),
                         service: Self.service, account: VoiceprintKeyStore.account)
        try await expectUnreadable(.sealBroken)
    }

    @Test func aTamperedByteIsUnreadable() async throws {
        try await saveAnna()
        var bytes = try #require(file.data)
        bytes[bytes.count / 2] ^= 0x01
        file.data = bytes
        try await expectUnreadable(.sealBroken)
    }

    @Test func aMissingKeyIsUnreadable() async throws {
        try await saveAnna()
        try keychain.delete(service: Self.service, account: VoiceprintKeyStore.account)
        try await expectUnreadable(.keyMissing)
    }

    @Test func aKeyThatIsNotAKeyIsUnreadable() async throws {
        try await saveAnna()
        try keychain.set("not base64!", service: Self.service, account: VoiceprintKeyStore.account)
        try await expectUnreadable(.keyInvalid)
        try keychain.set(Data(repeating: 7, count: 16).base64EncodedString(), service: Self.service, account: VoiceprintKeyStore.account)
        try await expectUnreadable(.keyInvalid)
    }

    @Test func aKeychainFailureIsUnreadable() async throws {
        try await saveAnna()
        keychain.getError = Boom()
        try await expectUnreadable(.keychainFailed)
    }

    @Test func aFileThatCannotBeReadIsUnreadable() async throws {
        try await saveAnna()
        file.readError = Boom()
        try await expectUnreadable(.fileUnreadable)
    }

    @Test func aNewerSchemaIsUnreadable() async throws {
        try await saveAnna()
        let json = Data(#"{"schema": 2, "revision": 9, "people": [], "future": true}"#.utf8)
        file.data = try VoiceprintStore.seal(json, key: try key())
        try await expectUnreadable(.newerSchema)
    }

    @Test func badJSONIsUnreadable() async throws {
        try await saveAnna()
        file.data = try VoiceprintStore.seal(Data("{ not json".utf8), key: try key())
        try await expectUnreadable(.corrupt)
        file.data = try VoiceprintStore.seal(Data(#"{"schema": 1, "revision": 1, "people": [{"id": 3}]}"#.utf8), key: try key())
        try await expectUnreadable(.corrupt)
    }

    @Test func aSealedBoxMadeForSomethingElseDoesNotOpen() async throws {
        try await saveAnna()
        let json = Data(#"{"schema": 1, "revision": 1, "people": []}"#.utf8)
        file.data = try #require(try AES.GCM.seal(json, using: key()).combined)
        try await expectUnreadable(.sealBroken)
    }

    @Test func aKeychainThatRecoversIsReadAgain() async throws {
        try await saveAnna()
        keychain.getError = Boom()
        let store = makeStore()
        #expect(await store.status() == .unreadable(.keychainFailed))
        keychain.getError = nil
        #expect(await store.status() == .ready(people: 1))
    }

    // MARK: - Writes

    @Test func aFailedWriteLeavesTheOldFileAndTheOldPeople() async throws {
        let store = makeStore()
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna")]))
        let before = file.data
        file.writeError = Boom()
        await #expect(throws: VoiceprintStoreError.writeFailed) {
            try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Ben")]))
        }
        #expect(file.data == before)
        #expect(try await store.people().map(\.name) == ["Anna"])
    }

    @Test func aKeyThatCannotBeStoredWritesNothing() async throws {
        keychain.setError = Boom()
        let store = makeStore()
        await #expect(throws: VoiceprintStoreError.keychainFailed) {
            try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna")]))
        }
        #expect(file.data == nil)
        #expect(try await store.people().isEmpty)
    }

    @Test func anExistingKeyIsReusedWhenTheFileIsGone() async throws {
        try await saveAnna()
        let first = try key().withUnsafeBytes { Data($0) }
        file.data = nil
        try await makeStore().replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Ben")]))
        #expect(try key().withUnsafeBytes { Data($0) } == first)
        #expect(try await makeStore().people().map(\.name) == ["Ben"])
    }

    // MARK: - One recording's contribution

    @Test func replacingAContributionTwiceIsIdempotent() async throws {
        let store = makeStore()
        let source = UUID()
        let contribution = Self.contribution([Self.naming("Anna")])
        try await store.replaceContribution(of: source, with: contribution)
        let once = try await store.people()
        try await store.replaceContribution(of: source, with: contribution)
        #expect(try await store.people() == once)
        #expect(once.count == 1)
        #expect(try #require(once.first).prints.count == 1)
        #expect(try #require(once.first).recordings == 1)
    }

    @Test func aReSaveWithAnotherNameMovesThePrint() async throws {
        let store = makeStore()
        let r1 = UUID(), r2 = UUID()
        try await store.replaceContribution(of: r1, with: Self.contribution([Self.naming("Anna", print: Self.print([1, 0, 0, 0]))]))
        try await store.replaceContribution(of: r2, with: Self.contribution([Self.naming("Anna", print: Self.print([0, 1, 0, 0]))]))
        clock.advance()
        try await store.replaceContribution(of: r1, with: Self.contribution([Self.naming("Ben", print: Self.print([1, 0, 0, 0]))]))

        let anna = try await person("Anna", in: store)
        #expect(anna.prints.map(\.source) == [r2])
        #expect(anna.confirmations.map(\.source) == [r2])
        let ben = try await person("Ben", in: store)
        #expect(ben.prints.map(\.source) == [r1])
    }

    @Test func twoRowsGivenOneNameCountOneRecording() async throws {
        let store = makeStore()
        try await store.replaceContribution(of: UUID(), with: Self.contribution([
            Self.naming("Anna"), Self.naming("anna", print: Self.print([0, 1, 0, 0])),
        ]))
        let anna = try await person("Anna", in: store)
        #expect(anna.recordings == 1)
        #expect(anna.prints.count == 2)
    }

    @Test func aPersonLeftWithNoConfirmationIsRemoved() async throws {
        let store = makeStore()
        let r1 = UUID()
        try await store.replaceContribution(of: r1, with: Self.contribution([Self.naming("Anna")]))
        try await store.replaceContribution(of: r1, with: Self.contribution([Self.naming("Ben")]))
        #expect(try await store.people().map(\.name) == ["Ben"])
    }

    @Test func aNewNameWithoutALearnablePrintCreatesNobody() async throws {
        let store = makeStore()
        let result = try await store.replaceContribution(of: UUID(), with: Self.contribution([
            Self.naming("Anna", print: nil),
            Self.naming("Ben", print: Self.print(seconds: 12)),
            Self.naming("Cleo", print: Self.print(consistency: 0.3)),
        ]))
        #expect(try await store.people().isEmpty)
        #expect(result.refusedNames.isEmpty)
    }

    @Test func aKnownNameWithoutALearnablePrintIsStillConfirmed() async throws {
        let store = makeStore()
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna")]))
        let r2 = UUID()
        try await store.replaceContribution(of: r2, with: Self.contribution([Self.naming("Anna", print: Self.print(seconds: 12))]))
        let anna = try await person("Anna", in: store)
        #expect(anna.recordings == 2)
        #expect(anna.prints.count == 1)
        #expect(!anna.prints.contains { $0.source == r2 })
    }

    @Test func pipelineLabelsAndBlankNamesAreNeverLearned() async throws {
        let store = makeStore()
        try await store.replaceContribution(of: UUID(), with: Self.contribution([
            Self.naming("Remote Speaker 2"), Self.naming("Local Unknown"), Self.naming("   "), Self.naming(""),
        ]))
        #expect(try await store.people().isEmpty)
    }

    @Test func namesMatchIgnoringCaseDiacriticsAndSpaces() async throws {
        let store = makeStore()
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna Maria")]))
        for spelling in ["  anna maria ", "Ánna  María", "ANNA\tMARIA"] {
            try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming(spelling)]))
        }
        let people = try await store.people()
        #expect(people.count == 1)
        let anna = try #require(people.first)
        #expect(anna.name == "Anna Maria")
        #expect(anna.recordings == 4)
    }

    @Test func theNameKeyFoldsCaseDiacriticsAndWhitespace() {
        #expect(VoiceprintStore.nameKey("  Ánna \n María ") == VoiceprintStore.nameKey("anna maria"))
        #expect(VoiceprintStore.nameKey("Anna") != VoiceprintStore.nameKey("Anne"))
    }

    // MARK: - Rejections

    @Test func aRejectionHoldsAPersonUntilTheNextConfirmation() async throws {
        let store = makeStore()
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna")]))
        let annaID = try await person("Anna", in: store).id
        clock.advance()
        let r2 = UUID()
        try await store.replaceContribution(of: r2, with: Self.contribution([], rejected: [annaID]))
        #expect(try await person("Anna", in: store).isOnHold)
        #expect(try await person("Anna", in: store).rejections.count == 1)

        clock.advance()
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna")]))
        #expect(try await person("Anna", in: store).isOnHold == false)
    }

    @Test func reSavingTheRecordingWithoutTheRejectionLiftsTheHold() async throws {
        let store = makeStore()
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna")]))
        let annaID = try await person("Anna", in: store).id
        clock.advance()
        let r2 = UUID()
        try await store.replaceContribution(of: r2, with: Self.contribution([], rejected: [annaID]))
        try await store.replaceContribution(of: r2, with: Self.contribution([]))
        let anna = try await person("Anna", in: store)
        #expect(anna.rejections.isEmpty)
        #expect(!anna.isOnHold)
    }

    @Test func aRejectionOfSomeoneForgottenIsIgnored() async throws {
        let store = makeStore()
        try await store.replaceContribution(of: UUID(), with: Self.contribution([], rejected: [UUID()]))
        #expect(try await store.people().isEmpty)
    }

    @Test func holdFollowsTheSaveOrderNotTheRecordingDate() {
        let early = Date(timeIntervalSince1970: 1), late = Date(timeIntervalSince1970: 2)
        var anna = Person(id: UUID(), name: "Anna", isMe: false, created: early)
        anna.confirmations = [VoiceprintEvent(source: UUID(), recorded: late, saved: early)]
        anna.rejections = [VoiceprintEvent(source: UUID(), recorded: early, saved: late)]
        #expect(anna.isOnHold)
        anna.rejections = [VoiceprintEvent(source: UUID(), recorded: late, saved: early)]
        #expect(anna.isOnHold, "a tie holds")
        anna.confirmations = [VoiceprintEvent(source: UUID(), recorded: early, saved: late)]
        #expect(!anna.isOnHold)
        anna.confirmations = []
        #expect(anna.isOnHold)
    }

    // MARK: - Caps

    @Test func atMostEightPrintsTheOldestOfTheTrackGoesFirst() async throws {
        let store = makeStore()
        let local = UUID()
        try await store.replaceContribution(of: local, with: Self.contribution([Self.naming("Anna", print: Self.print(track: SpeakerRow.localTrack))]))
        var remotes: [UUID] = []
        for _ in 0..<8 {
            clock.advance()
            let source = UUID()
            remotes.append(source)
            try await store.replaceContribution(of: source, with: Self.contribution([Self.naming("Anna")]))
        }
        let anna = try await person("Anna", in: store)
        #expect(anna.prints.count == SpeakerMemoryPolicy.maxPrintsPerPerson)
        #expect(anna.prints.contains { $0.source == local }, "a track's last print is kept")
        #expect(!anna.prints.contains { $0.source == remotes[0] }, "the oldest remote print went")
        #expect(anna.recordings == 9)
    }

    @Test func aNewTracksOnlyPrintIsKeptAndTheOtherTracksOldestGoes() async throws {
        let store = makeStore()
        var locals: [UUID] = []
        for _ in 0..<8 {
            clock.advance()
            let source = UUID()
            locals.append(source)
            try await store.replaceContribution(of: source, with: Self.contribution([Self.naming("Anna", print: Self.print(track: SpeakerRow.localTrack))]))
        }
        clock.advance()
        let remote = UUID()
        try await store.replaceContribution(of: remote, with: Self.contribution([Self.naming("Anna")]))
        let anna = try await person("Anna", in: store)
        #expect(anna.prints.count == 8)
        #expect(anna.prints.contains { $0.source == remote })
        #expect(!anna.prints.contains { $0.source == locals[0] })
    }

    @Test func theOldestPrintGoesOnlyFromATrackThatKeepsAnother() async throws {
        // The oldest print is a remote one, the only one of its track: it stays even though it is oldest.
        let store = makeStore()
        let remote = UUID()
        try await store.replaceContribution(of: remote, with: Self.contribution([Self.naming("Anna")]))
        for _ in 0..<7 {
            clock.advance()
            try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna", print: Self.print(track: SpeakerRow.localTrack))]))
        }
        clock.advance()
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna", print: Self.print(track: "other"))]))
        let anna = try await person("Anna", in: store)
        #expect(anna.prints.count == 8)
        #expect(anna.prints.contains { $0.source == remote })
        #expect(anna.prints.filter { $0.track == SpeakerRow.localTrack }.count == 6)
    }

    @Test func the501stPersonIsRefusedAndNobodyIsDropped() async throws {
        let store = makeStore()
        let namings = (0...SpeakerMemoryPolicy.maxPeople).map { Self.naming("Person \($0)x") }
        let result = try await store.replaceContribution(of: UUID(), with: Self.contribution(namings))
        #expect(try await store.people().count == SpeakerMemoryPolicy.maxPeople)
        #expect(result.refusedNames == ["Person \(SpeakerMemoryPolicy.maxPeople)x"])
        // A known person still learns when the store is full.
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Person 0x")]))
        #expect(try await person("Person 0x", in: store).recordings == 2)
    }

    // MARK: - Model changes

    @Test func aNewModelsPrintReplacesTheOldModelsPrints() async throws {
        let store = makeStore()
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna")]))
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna", print: Self.print(model: Self.newModel))]))
        let anna = try await person("Anna", in: store)
        #expect(anna.prints.map(\.model) == [Self.newModel])
    }

    @Test func oldModelPrintsAndTheNameStayUntilANewPrintArrives() async throws {
        let store = makeStore()
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna")]))
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna", print: Self.print(seconds: 5, model: Self.newModel))]))
        let anna = try await person("Anna", in: store)
        #expect(anna.prints.map(\.model) == [Self.model])
        #expect(anna.recordings == 2)
    }

    // MARK: - Me

    @Test func meMovesToTheLastPersonMarked() async throws {
        let store = makeStore()
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna", isMe: true)]))
        #expect(try await person("Anna", in: store).isMe)
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Ben", isMe: true)]))
        #expect(try await person("Anna", in: store).isMe == false)
        #expect(try await person("Ben", in: store).isMe)
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Cleo")]))
        #expect(try await person("Ben", in: store).isMe, "an unmarked naming leaves me where it was")
    }

    // MARK: - Forget, rename

    @Test func forgettingOnePersonKeepsTheOthers() async throws {
        let store = makeStore()
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna"), Self.naming("Ben", print: Self.print([0, 1, 0, 0]))]))
        try await store.forget(try await person("Anna", in: store).id)
        #expect(try await makeStore().people().map(\.name) == ["Ben"])
        await #expect(throws: VoiceprintStoreError.unknownPerson) { try await store.forget(UUID()) }
    }

    @Test func forgettingEveryoneDeletesTheFileThenTheKey() async throws {
        let store = makeStore()
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna")]))
        try await store.forgetEveryone()
        #expect(file.data == nil)
        #expect(try keychain.get(service: Self.service, account: VoiceprintKeyStore.account) == nil)
        #expect(await store.status() == .ready(people: 0))
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Ben")]))
        #expect(try await makeStore().people().map(\.name) == ["Ben"])
    }

    @Test func forgettingEveryoneWorksOnAnUnreadableStore() async throws {
        try await saveAnna()
        keychain.getError = Boom()
        let store = makeStore()
        #expect(await store.status() == .unreadable(.keychainFailed))
        try await store.forgetEveryone()
        keychain.getError = nil
        #expect(file.data == nil)
        #expect(await store.status() == .ready(people: 0))
    }

    @Test func aFileThatCannotBeDeletedKeepsTheKey() async throws {
        let store = makeStore()
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna")]))
        file.deleteError = Boom()
        await #expect(throws: VoiceprintStoreError.deleteFailed) { try await store.forgetEveryone() }
        #expect(try keychain.get(service: Self.service, account: VoiceprintKeyStore.account) != nil)
        #expect(try await store.people().map(\.name) == ["Anna"])
    }

    @Test func renamingToANewNameKeepsEverything() async throws {
        let store = makeStore()
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna")]))
        let before = try await person("Anna", in: store)
        try await store.rename(before.id, to: "  Anna Smith ")
        let after = try await person("Anna Smith", in: store)
        #expect(after.id == before.id)
        #expect(after.prints == before.prints)
    }

    @Test func renamingToAnExistingNameMerges() async throws {
        let store = makeStore()
        let r1 = UUID(), r2 = UUID()
        try await store.replaceContribution(of: r1, with: Self.contribution([Self.naming("Anna", isMe: true)]))
        try await store.replaceContribution(of: r2, with: Self.contribution([Self.naming("Annie", print: Self.print([0, 1, 0, 0]))]))
        let annie = try await person("Annie", in: store)
        try await store.rename(annie.id, to: "anna")
        let people = try await store.people()
        #expect(people.count == 1)
        let anna = try #require(people.first)
        #expect(anna.name == "Anna")
        #expect(Set(anna.prints.map(\.source)) == [r1, r2])
        #expect(anna.recordings == 2)
        #expect(anna.isMe)
    }

    @Test func mergingTwoPeopleNamedInOneRecordingCountsItOnceAndKeepsMe() async throws {
        let store = makeStore()
        let shared = UUID()
        try await store.replaceContribution(of: shared, with: Self.contribution([
            Self.naming("Anna"), Self.naming("Annie", isMe: true, print: Self.print([0, 1, 0, 0])),
        ]))
        try await store.rename(try await person("Annie", in: store).id, to: "Anna")
        let anna = try await person("Anna", in: store)
        #expect(anna.recordings == 1)
        #expect(anna.isMe, "the merged person was me")
    }

    @Test func renamingRefusesABlankOrPipelineNameAndAnUnknownPerson() async throws {
        let store = makeStore()
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna")]))
        let anna = try await person("Anna", in: store)
        await #expect(throws: VoiceprintStoreError.invalidName) { try await store.rename(anna.id, to: "  ") }
        await #expect(throws: VoiceprintStoreError.invalidName) { try await store.rename(anna.id, to: "Remote Speaker 3") }
        await #expect(throws: VoiceprintStoreError.unknownPerson) { try await store.rename(UUID(), to: "Ben") }
    }

    // MARK: - Review fixes (two instances, merge models, Me, the cap, the key)

    @Test func oneInstancesForgetIsNotUndoneByAnotherInstancesSave() async throws {
        let a = makeStore(), b = makeStore()
        try await a.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna"), Self.naming("Ben", print: Self.print([0, 1, 0, 0]))]))
        #expect(try await b.people().count == 2)
        try await a.forget(try await person("Anna", in: a).id)
        try await b.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Cleo", print: Self.print([0, 0, 1, 0]))]))
        #expect(Set(try await makeStore().people().map(\.name)) == ["Ben", "Cleo"])
    }

    @Test func aStaleInstanceAfterForgetEveryoneSealsWithAKeyTheKeychainHolds() async throws {
        let a = makeStore(), b = makeStore()
        try await a.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna")]))
        #expect(await b.status() == .ready(people: 1))
        try await a.forgetEveryone()
        try await b.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Ben")]))
        let fresh = makeStore()
        #expect(await fresh.status() == .ready(people: 1))
        #expect(try await fresh.people().map(\.name) == ["Ben"])
    }

    @Test func concurrentWritersThroughTwoInstancesLoseNothing() async throws {
        file.readDelay = 0.002
        let a = makeStore(), b = makeStore()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<12 {
                let store = i.isMultiple(of: 2) ? a : b
                group.addTask {
                    try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Person \(i)x")]))
                }
            }
            try await group.waitForAll()
        }
        #expect(try await makeStore().people().count == 12)
    }

    @Test func everyChangeHoldsTheFilesLock() async throws {
        let store = makeStore()
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna"), Self.naming("Ben", print: Self.print([0, 1, 0, 0]))]))
        try await store.rename(try await person("Ben", in: store).id, to: "Benjamin")
        try await store.forget(try await person("Benjamin", in: store).id)
        try await store.forgetEveryone()
        #expect(file.unlockedChanges == 0)
        #expect(file.writes == 3)
    }

    @Test func aChangeSealsWithTheKeyItReadTheFileWith() async throws {
        // One Keychain read per change: the key that opened the file seals it again.
        try await saveAnna()
        let gets = keychain.getCallCount
        try await makeStore().replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Ben", print: Self.print([0, 1, 0, 0]))]))
        #expect(keychain.getCallCount == gets + 1)
    }

    @Test func aLockThatCannotBeTakenChangesNothing() async throws {
        let store = makeStore()
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna")]))
        let before = file.data
        file.lockError = Boom()
        await #expect(throws: VoiceprintStoreError.writeFailed) {
            try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Ben")]))
        }
        await #expect(throws: VoiceprintStoreError.deleteFailed) { try await store.forgetEveryone() }
        #expect(file.data == before)
        #expect(try keychain.get(service: Self.service, account: VoiceprintKeyStore.account) != nil)
    }

    @Test func concurrentWritersOnDiskLoseNothing() async throws {
        let root = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("voiceprint-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("voices/voiceprints.bin")
        let keychain = keychain
        let stores = (0..<2).map { _ in VoiceprintStore(file: VoiceprintDiskFile(url: url), keychain: keychain, keyService: Self.service) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<10 {
                let store = stores[i % 2]
                group.addTask {
                    try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Person \(i)x")]))
                }
            }
            try await group.waitForAll()
        }
        let fresh = VoiceprintStore(file: VoiceprintDiskFile(url: url), keychain: keychain, keyService: Self.service)
        #expect(try await fresh.people().count == 10)
    }

    @Test func aMergeKeepsTheTargetsModelAndDropsTheMergedPersonsOtherModelPrints() async throws {
        let store = makeStore()
        let r1 = UUID(), r2 = UUID()
        try await store.replaceContribution(of: r1, with: Self.contribution([Self.naming("Anna")]))
        try await store.replaceContribution(of: r2, with: Self.contribution([Self.naming("Annie", print: Self.print(model: Self.newModel))]))
        try await store.rename(try await person("Annie", in: store).id, to: "Anna")
        let anna = try await person("Anna", in: store)
        #expect(anna.prints.map(\.source) == [r1])
        #expect(anna.prints.map(\.model) == [Self.model])
        #expect(anna.recordings == 2)
    }

    @Test func aMergeIntoAPersonWithNoPrintsTakesTheMergedPrints() async throws {
        let store = makeStore()
        let r1 = UUID(), r2 = UUID()
        try await store.replaceContribution(of: r1, with: Self.contribution([Self.naming("Anna")]))
        try await store.replaceContribution(of: r2, with: Self.contribution([Self.naming("Annie", print: Self.print(model: Self.newModel))]))
        // Anna loses her only print to a re-Save that names nobody with a print, but keeps her confirmation.
        try await store.replaceContribution(of: r1, with: Self.contribution([Self.naming("Anna", print: nil)]))
        try await store.rename(try await person("Annie", in: store).id, to: "Anna")
        #expect(try await person("Anna", in: store).prints.map(\.model) == [Self.newModel])
    }

    @Test func meCanBeCleared() async throws {
        let store = makeStore()
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna", isMe: true), Self.naming("Ben", print: Self.print([0, 1, 0, 0]))]))
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Ben", isMe: false, print: nil)]))
        #expect(try await person("Anna", in: store).isMe, "clearing Me on someone else leaves Me alone")
        try await store.replaceContribution(of: UUID(), with: Self.contribution([Self.naming("Anna", isMe: false, print: nil)]))
        #expect(try await store.people().allSatisfy { !$0.isMe })
    }

    @Test func aPersonOnlyThisRecordingNamedDoesNotCountTowardTheCap() async throws {
        let store = makeStore()
        let full = UUID()
        let namings = (0..<SpeakerMemoryPolicy.maxPeople).map { Self.naming("Person \($0)x") }
        try await store.replaceContribution(of: full, with: Self.contribution(namings))
        #expect(try await store.people().count == SpeakerMemoryPolicy.maxPeople)
        // The same recording, re-saved with its last row named someone new: the old name goes first.
        var renamed = Array(namings.dropLast())
        renamed.append(Self.naming("Zed"))
        let result = try await store.replaceContribution(of: full, with: Self.contribution(renamed))
        #expect(result.refusedNames.isEmpty)
        #expect(try await store.people().contains { $0.name == "Zed" })
        #expect(try await store.people().count == SpeakerMemoryPolicy.maxPeople)
    }

    @Test func theKeyIsStoredForThisDeviceOnly() async throws {
        try await saveAnna()
        #expect(keychain.lastAccessibility == .afterFirstUnlockThisDeviceOnly)
    }

    @Test func debugAndReleaseBuildsUseDifferentFiles() {
        let data = URL(fileURLWithPath: "/x")
        #expect(VoiceprintStore.defaultFileURL(dataDirectory: data, isDebug: false).path == "/x/voices/voiceprints.bin")
        #expect(VoiceprintStore.defaultFileURL(dataDirectory: data, isDebug: true).path == "/x/voices/voiceprints.debug.bin")
    }

    // MARK: - The file on disk

    @Test func theDiskFileSaysWhetherItExistsWithoutMakingAnything() throws {
        let root = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("voiceprint-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = VoiceprintDiskFile(url: root.appendingPathComponent("voices/voiceprints.bin"))
        #expect(disk.exists() == false)
        #expect(!FileManager.default.fileExists(atPath: root.path), "asking made a folder")
        try disk.write(Data([1]))
        #expect(disk.exists())
        try disk.delete()
        #expect(disk.exists() == false)
    }

    @Test func theDiskFileIsPrivateExcludedFromBackupAndReplacedWhole() throws {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let folder = home.appendingPathComponent("voiceprint-test-\(UUID().uuidString)/voices")
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let disk = VoiceprintDiskFile(url: folder.appendingPathComponent("voiceprints.bin"))

        #expect(try disk.read() == nil)
        try disk.write(Data([1, 2, 3]))
        try disk.write(Data([4, 5]))
        #expect(try disk.read() == Data([4, 5]))

        let fm = FileManager.default
        let fileMode = try #require(try fm.attributesOfItem(atPath: disk.url.path)[.posixPermissions] as? NSNumber)
        let folderMode = try #require(try fm.attributesOfItem(atPath: folder.path)[.posixPermissions] as? NSNumber)
        #expect(fileMode.intValue & 0o777 == 0o600)
        #expect(folderMode.intValue & 0o777 == 0o700)
        #expect(try disk.url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #expect(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #expect(try fm.contentsOfDirectory(atPath: folder.path) == ["voiceprints.bin"], "no temporary file is left")

        try disk.delete()
        #expect(try disk.read() == nil)
        try disk.delete()
    }

    @Test func aFolderThatAlreadyExistsIsMadePrivate() throws {
        let root = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("voiceprint-test-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("voices")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try VoiceprintDiskFile(url: folder.appendingPathComponent("voiceprints.bin")).write(Data([1]))
        let mode = try #require(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue & 0o777 == 0o700)
    }

    @Test func aWriteThatCannotReplaceTheFileLeavesNoTemporaryFile() throws {
        let root = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("voiceprint-test-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("voices")
        defer { try? FileManager.default.removeItem(at: root) }
        // A non-empty folder where the file should be: the rename over it fails.
        let blocker = folder.appendingPathComponent("voiceprints.bin")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
        try Data([9]).write(to: blocker.appendingPathComponent("x"))
        #expect(throws: (any Error).self) { try VoiceprintDiskFile(url: blocker).write(Data([1])) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["voiceprints.bin"])
    }

    @Test func leftoverTemporaryFilesAreSweptOnWriteAndOnDelete() throws {
        let root = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("voiceprint-test-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("voices")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let disk = VoiceprintDiskFile(url: folder.appendingPathComponent("voiceprints.bin"))
        let stale = folder.appendingPathComponent(".voiceprints.bin.\(UUID().uuidString).tmp")
        // Kept: another file's temporary file, and the lock file, which shares the prefix.
        let unrelated = [folder.appendingPathComponent("keep.tmp"), folder.appendingPathComponent(".voiceprints.bin.lock")]
        try Data([1]).write(to: stale)
        for url in unrelated { try Data([1]).write(to: url) }
        try disk.write(Data([2]))
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(unrelated.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        try Data([1]).write(to: stale)
        try disk.delete()
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(unrelated.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test func theDefaultLocationIsUnderTheDataDirectory() {
        #expect(VoiceprintStore.defaultFileURL(dataDirectory: URL(fileURLWithPath: "/x"), isDebug: false).path == "/x/voices/voiceprints.bin")
    }
}
