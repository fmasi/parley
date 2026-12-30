import Foundation
import Testing
@testable import TranscriberCore

/// Every string speaker memory shows (#68, spec §2), and the asked-once opt-in. Made-up names.
@Suite struct SpeakerMemoryNoticeTests {

    final class Flags: OneShotFlagStore {
        var values: [String: Bool] = [:]
        func bool(forKey key: String) -> Bool { values[key] ?? false }
        func set(_ value: Bool, forKey key: String) { values[key] = value }
    }

    @Test func theConsentSheetIsTheSpecsAndSaysItOnlySuggestsForNow() {
        #expect(SpeakerMemoryNotice.consentTitle == "Remember these voices?")
        let dormant = SpeakerMemoryNotice.consentMessage(canRecognise: false)
        #expect(dormant.hasPrefix("Parley can keep a voice print of each person you name and recognise them in later recordings."))
        #expect(dormant.contains("A voice print is biometric data. It stays on this Mac, encrypted. It is never put in a transcript, a summary, a log or a backup. You can forget one person or everyone in Settings."))
        #expect(dormant.hasSuffix("Tell the people you record, as you do for the recording itself."))
        #expect(dormant.contains(SpeakerMemoryNotice.dormantSentence), "honest while nothing can be recognised")
        #expect(!SpeakerMemoryNotice.consentMessage(canRecognise: true).contains(SpeakerMemoryNotice.dormantSentence))
        #expect(SpeakerMemoryNotice.consentMessage() == dormant, "the shipped calibration is nil")
        #expect(SpeakerMemoryNotice.consentDecline == "Not Now" && SpeakerMemoryNotice.consentAccept == "Remember Voices")
    }

    @Test func theDialogsLines() {
        #expect(SpeakerMemoryNotice.checking == "Checking the voices Parley knows…")
        #expect(SpeakerMemoryNotice.recognised == "Recognised by voice")
        #expect(SpeakerMemoryNotice.notButton("Anna") == "Not Anna")
        #expect(SpeakerMemoryNotice.heldNote("Anna") == "Parley will only suggest Anna until you confirm this voice again.")
        #expect(SpeakerMemoryNotice.soundsLike == "Sounds like:")
        #expect(SpeakerMemoryNotice.thisIsMe == "This is me")
        #expect(SpeakerMemoryNotice.echoNotRemembered == "Not remembered: this looks like the other side’s voice.")
        #expect(SpeakerMemoryNotice.audioGone == "This recording’s audio is gone, so Parley can’t check or learn its voices.")
        #expect(SpeakerMemoryNotice.tookTooLong == "Known voices weren’t checked (it took too long).")
        #expect(SpeakerMemoryNotice.learningFailedBody == "Parley couldn’t save the voices you named. See Settings → Voices.")
    }

    @Test func noLineHasAPercentage() {
        let lines = [SpeakerMemoryNotice.consentMessage(), SpeakerMemoryNotice.checking, SpeakerMemoryNotice.recognised,
                     SpeakerMemoryNotice.heldNote("Anna"), SpeakerMemoryNotice.toggleHelp, SpeakerMemoryNotice.recordings(3)]
        #expect(lines.allSatisfy { !$0.contains("%") })
    }

    @Test func theSettingsLines() {
        #expect(SpeakerMemoryNotice.toggle == "Remember the voices of people I name")
        #expect(SpeakerMemoryNotice.toggleHelp == "Voice prints are biometric data. They stay on this Mac, encrypted, and are left out of backups. Turning this off stops recognising and learning; saved voices stay until you forget them.")
        #expect(SpeakerMemoryNotice.recordings(1) == "Learned from 1 recording")
        #expect(SpeakerMemoryNotice.recordings(4) == "Learned from 4 recordings")
        #expect(SpeakerMemoryNotice.lastHeard(nil) == nil)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let date = ISO8601DateFormatter().date(from: "2026-01-02T10:00:00Z")!
        #expect(SpeakerMemoryNotice.rowDetail(recordings: 2, lastHeard: date, calendar: calendar, locale: Locale(identifier: "en_GB"))
                == "Learned from 2 recordings · Last heard 2 Jan 2026")
        #expect(SpeakerMemoryNotice.modelChanged == "Parley’s voice model changed. Each saved person needs naming once more.")
        #expect(SpeakerMemoryNotice.unreadable == "Saved voices could not be opened. Forget everyone to start again.")
        #expect(SpeakerMemoryNotice.full == "500 people saved: forget some to add more.")
        let merge = SpeakerMemoryNotice.mergeConfirmation(from: "Ann", into: "Anna")
        #expect(merge.title == "Merge Ann into Anna?" && merge.action == "Merge")
    }

    @Test func theBackfillOutcomeIsCountsOnly() {
        var outcome = SpeakerMemoryBackfill.Outcome(stop: .finished)
        outcome.done = 1
        outcome.rowsLearned = 3
        #expect(SpeakerMemoryNotice.backfillOutcome(outcome) == "1 recording read, 3 voices saved.")
        outcome.stop = .paused
        outcome.audioGone = 2
        #expect(SpeakerMemoryNotice.backfillOutcome(outcome)
                == "Stopped: Parley is recording or transcribing, or speakers are being named. Start again later; it goes on where it was. 1 recording read, 3 voices saved. 2 recordings’ audio is gone.")
        #expect(SpeakerMemoryNotice.backfillOutcome(.init(stop: .off)) == SpeakerMemoryNotice.backfillNeedsOn)
        #expect(SpeakerMemoryNotice.backfillRunning(looked: 2, found: 9) == "Learning from earlier recordings… 2 of 9")
    }

    // MARK: Asked once

    @Test func theOptInIsAskedOnceForARealName() {
        let flags = Flags()
        #expect(!SpeakerMemoryConsent.shouldAsk(mode: .off, savedNames: ["Remote Speaker 1", "Local Unknown", " "], store: flags),
                "labels and blanks are not names")
        #expect(SpeakerMemoryConsent.shouldAsk(mode: .off, savedNames: ["Remote Speaker 1", "Anna"], store: flags))
        #expect(!SpeakerMemoryConsent.shouldAsk(mode: .on, savedNames: ["Anna"], store: flags), "already on")
        SpeakerMemoryConsent.markAsked(store: flags)
        #expect(!SpeakerMemoryConsent.shouldAsk(mode: .off, savedNames: ["Anna"], store: flags), "Not now is never asked again")
    }
}

/// Settings → Voices (#68, spec §2.4): the list, its lines, rename and merge, forget, the back-fill.
@MainActor
@Suite struct VoicesSettingsModelTests {
    typealias R = SpeakerRecognizerTests

    final class FakeStore: VoicesStoreAccess, @unchecked Sendable {
        private let lock = NSLock()
        private var _people: [Person]
        var statusValue: VoiceprintStoreStatus = .ready(people: 0)
        var hang = false
        var failChanges = false
        private(set) var renames: [(UUID, String)] = []
        private(set) var forgotten: [UUID] = []
        private(set) var forgotEveryone = false

        init(_ people: [Person]) { _people = people }

        func status() async -> VoiceprintStoreStatus {
            if hang { try? await Task.sleep(for: .seconds(5)) }
            return statusValue
        }
        func people() async throws -> [Person] { lock.withLock { _people } }
        func rename(_ id: UUID, to newName: String) async throws {
            if failChanges { throw VoiceprintStoreError.writeFailed }
            lock.withLock {
                renames.append((id, newName))
                if let i = _people.firstIndex(where: { $0.id == id }) { _people[i].name = newName }
            }
        }
        func forget(_ id: UUID) async throws {
            if failChanges { throw VoiceprintStoreError.writeFailed }
            lock.withLock { forgotten.append(id); _people.removeAll { $0.id == id } }
        }
        func forgetEveryone() async throws {
            lock.withLock { forgotEveryone = true; _people = [] }
        }
        /// Someone saved behind the model's back (the dialog's Save, the back-fill).
        func add(_ person: Person) { lock.withLock { _people.append(person) } }
    }

    static let other = VoiceprintModelIdentity(provider: "test", revision: "r0", digest: "old", dimension: 8, recipe: 1)

    static func person(_ name: String, me: Bool = false, model: VoiceprintModelIdentity = SpeakerPrintExtractorTests.identity) -> Person {
        let source = UUID()
        return Person(id: UUID(), name: name, isMe: me, created: Date(),
                      confirmations: [VoiceprintEvent(source: source, recorded: Date(timeIntervalSince1970: 2_000), saved: Date())],
                      prints: [Voiceprint(source: source, track: "remote", seconds: 30, consistency: 0.8, added: Date(),
                                          model: model, vector: SpeakerPrintExtractorTests.direction(0.3))])
    }

    @Test func theListPutsMeFirstThenByName() async {
        let model = VoicesSettingsModel(store: FakeStore([Self.person("ben"), Self.person("Sam", me: true), Self.person("Anna")]))
        await model.load()
        #expect(model.state == .ready)
        #expect(model.rows.map(\.name) == ["Sam", "Anna", "ben"])
        #expect(model.rows[0].isMe && model.rows[0].recordings == 1)
        #expect(model.statusLines.isEmpty)
    }

    @Test func aPersonWithNoPrintOfTheCurrentModelNeedsNamingAgain() async {
        let model = VoicesSettingsModel(store: FakeStore([Self.person("Anna", model: Self.other)]))
        await model.load(currentModel: SpeakerPrintExtractorTests.identity)
        #expect(model.statusLines == [SpeakerMemoryNotice.modelChanged])
        #expect(model.rows.first?.current == false)
    }

    @Test func anUnreadableStoreSaysSo() async {
        let store = FakeStore([Self.person("Anna")])
        store.statusValue = .unreadable(.keyMissing)
        let model = VoicesSettingsModel(store: store)
        await model.load()
        #expect(model.state == .unreadable && model.rows.isEmpty)
        #expect(model.statusLines == [SpeakerMemoryNotice.unreadable])
    }

    @Test func aStoreThatDoesNotAnswerIsNotWaitedOn() async {
        let store = FakeStore([Self.person("Anna")])
        store.hang = true
        let model = VoicesSettingsModel(store: store, readSeconds: 0.2)
        let started = ContinuousClock.now
        await model.load()
        #expect(model.state == .notAnswering)
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    @Test func fiveHundredPeopleSayTheStoreIsFull() async {
        let model = VoicesSettingsModel(store: FakeStore((0..<SpeakerMemoryPolicy.maxPeople).map { Self.person("P\($0)") }))
        await model.load()
        #expect(model.statusLines == [SpeakerMemoryNotice.full])
    }

    @Test func renameOntoASavedNameAsksForTheMergeFirst() async {
        let anna = Self.person("Anna"), ann = Self.person("Ann")
        let store = FakeStore([anna, ann])
        let model = VoicesSettingsModel(store: store)
        await model.load()
        #expect(await model.rename(ann.id, to: "Remote Speaker 2") == .invalidName)
        #expect(await model.rename(ann.id, to: " anna ") == .confirmMerge(SpeakerMemoryNotice.mergeConfirmation(from: "Ann", into: "Anna")))
        #expect(store.renames.isEmpty, "nothing changed before the confirm")
        #expect(await model.rename(ann.id, to: "anna", confirmed: true) == .done)
        #expect(store.renames.count == 1)
        #expect(await model.rename(anna.id, to: "Annabel") == .done, "a new name needs no confirm")
    }

    @Test func forgetActsAtOnceAndTheListFollows() async {
        let anna = Self.person("Anna")
        let store = FakeStore([anna, Self.person("Ben")])
        let model = VoicesSettingsModel(store: store)
        await model.load()
        await model.forget(anna.id)
        #expect(store.forgotten == [anna.id] && model.rows.map(\.name) == ["Ben"])
        await model.forgetEveryone()
        #expect(store.forgotEveryone && model.rows.isEmpty)
    }

    @Test func aFailedChangeIsSaid() async {
        let store = FakeStore([Self.person("Anna")])
        store.failChanges = true
        let model = VoicesSettingsModel(store: store)
        await model.load()
        await model.forget(model.rows[0].id)
        #expect(model.changeError == SpeakerMemoryNotice.changeFailed && model.rows.count == 1)
    }

    @Test func theBackfillShowsProgressAndItsOutcomeAndCanBeStopped() async throws {
        let model = VoicesSettingsModel(store: FakeStore([]))
        let progressed = LockedBox(false)
        model.startBackfill { report in
            report(.init(looked: 1, found: 4, rowsLearned: 0))
            progressed.with { $0 = true }
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
            var outcome = SpeakerMemoryBackfill.Outcome(stop: .cancelled)
            outcome.done = 1
            return outcome
        }
        #expect(model.isBackfilling)
        for _ in 0..<200 where model.backfill != .running(looked: 1, found: 4) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.backfillLine == "Learning from earlier recordings… 1 of 4")
        model.cancelBackfill()
        for _ in 0..<200 where model.isBackfilling { try await Task.sleep(for: .milliseconds(10)) }
        guard case .finished(let outcome) = model.backfill else {
            Issue.record("the run did not end on Stop")
            return
        }
        #expect(outcome.stop == .cancelled)
        #expect(model.backfillLine?.hasPrefix("Stopped.") == true)
    }

    // MARK: Review (#68): a change beside the back-fill, the merge on a fresh list, one model stack

    @Test func forgetWaitsForTheBackfillToStopSoNobodyComesBack() async throws {
        let anna = Self.person("Anna")
        let store = FakeStore([anna])
        let model = VoicesSettingsModel(store: store)
        await model.load()
        let ended = LockedBox(false), forgottenWhenItEnded = LockedBox<Int?>(nil)
        model.startBackfill { _ in
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
            // The run's last save: what it would write lands before the user's change, never after.
            forgottenWhenItEnded.with { $0 = store.forgotten.count }
            ended.with { $0 = true }
            return SpeakerMemoryBackfill.Outcome(stop: .cancelled)
        }
        #expect(model.isBackfilling)
        await model.forget(anna.id)
        #expect(ended.value, "Forget stopped the back-fill and waited for it")
        #expect(forgottenWhenItEnded.value == 0, "the back-fill ended before the forget was made")
        #expect(store.forgotten == [anna.id] && !model.isBackfilling)

        model.startBackfill { _ in
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
            return SpeakerMemoryBackfill.Outcome(stop: .cancelled)
        }
        await model.forgetEveryone()
        #expect(store.forgotEveryone && !model.isBackfilling)
    }

    @Test func theMergeIsDecidedOnTheListAsItIsNow() async {
        let ann = Self.person("Ann")
        let store = FakeStore([ann])
        let model = VoicesSettingsModel(store: store)
        await model.load()
        // Someone named "Anna" was saved after the list was read (a Save in the rename dialog).
        store.add(Self.person("Anna"))
        #expect(await model.rename(ann.id, to: "Anna") == .confirmMerge(SpeakerMemoryNotice.mergeConfirmation(from: "Ann", into: "Anna")))
        #expect(store.renames.isEmpty)
    }

    @Test func theBackfillDoesNotStartBesideARenameDialogsModels() async {
        let model = VoicesSettingsModel(store: FakeStore([]))
        let inUse = SpeakerModelsInUse()
        inUse.begin()
        let ran = LockedBox(false)
        model.startBackfill(models: inUse) { _ in
            ran.with { $0 = true }
            return SpeakerMemoryBackfill.Outcome(stop: .finished)
        }
        #expect(!model.isBackfilling && model.backfillRefusal == SpeakerMemoryNotice.backfillDialogOpen)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(!ran.value)
        inUse.end()
        model.startBackfill(models: inUse) { _ in SpeakerMemoryBackfill.Outcome(stop: .finished) }
        #expect(model.backfillRefusal == nil)
    }

    @Test func theBackfillsGateClosesWhileADialogHoldsTheModels() {
        let idle = TestBackfillGate(open: true), inUse = SpeakerModelsInUse()
        let gate = SpeakerBackfillGate(idle: idle, models: inUse)
        #expect(gate.mayRun)
        inUse.begin()
        inUse.begin()
        inUse.end()
        #expect(!gate.mayRun, "still held by one")
        inUse.end()
        #expect(gate.mayRun)
        idle.set(false)
        #expect(!gate.mayRun)
    }

    @Test func aMergeQuestionLeavesTheBackfillRunningUntilItIsConfirmed() async {
        let anna = Self.person("Anna"), ann = Self.person("Ann")
        let model = VoicesSettingsModel(store: FakeStore([anna, ann]))
        await model.load()
        model.startBackfill { _ in
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
            return SpeakerMemoryBackfill.Outcome(stop: .cancelled)
        }
        guard case .confirmMerge = await model.rename(ann.id, to: "Anna") else {
            Issue.record("expected the merge question")
            return
        }
        #expect(model.isBackfilling, "asking is not changing anything")
        #expect(await model.rename(ann.id, to: "Anna", confirmed: true) == .done)
        #expect(!model.isBackfilling)
    }
}
