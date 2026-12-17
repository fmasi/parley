import Foundation
import Testing
@testable import TranscriberCore

/// A gate the test opens and closes; `closeAfter` closes it once that many recordings were let through.
final class TestBackfillGate: SpeakerBackfillGating, @unchecked Sendable {
    private let lock = NSLock()
    private var open: Bool
    private var asked = 0
    var closeAfter: Int?
    /// Called with the count of each ask, on the asking task.
    var onAsk: (@Sendable (Int) -> Void)?
    init(open: Bool = true) { self.open = open }
    var timesAsked: Int { lock.withLock { asked } }
    func set(_ open: Bool) { lock.withLock { self.open = open } }
    var mayRun: Bool {
        let (count, answer) = lock.withLock { () -> (Int, Bool) in
            asked += 1
            if let closeAfter, asked > closeAfter { open = false }
            return (asked, open)
        }
        onAsk?(count)
        return answer
    }
}

/// Reads as its `base`, after telling the test: what stands in for "the transcript changed while the
/// recording's audio was read".
typealias Hold = SpeakerModelGateTests.Hold

final class TellingAudio: SpeakerSpanAudioReading, @unchecked Sendable {
    let base = SpeakerPrintExtractorTests.FakeAudio()
    var onRead: (@Sendable () -> Void)?
    /// Spans that cannot be read (one channel of an archive, say).
    var failing: (@Sendable (SpeakerSampleLocation) -> Bool)?
    func samples(at location: SpeakerSampleLocation) throws -> [Float] {
        onRead?()
        if failing?(location) == true { throw CocoaError(.fileReadNoSuchFile) }
        return try base.samples(at: location)
    }
}

/// Embeds as its `base`, after an async step of the test's: "the user saved in the dialog while the
/// back-fill was embedding this recording".
final class TellingEmbedder: SpeakerEmbedding, @unchecked Sendable {
    let base = SpeakerPrintExtractorTests.FakeEmbedder()
    var beforeEmbed: (@Sendable () async -> Void)?
    func embeddingIdentity() async throws -> VoiceprintModelIdentity { try await base.embeddingIdentity() }
    func embed(audio: [Float], spans: [Range<TimeInterval>]) async throws -> [[Float]] {
        await beforeEmbed?()
        return try await base.embed(audio: audio, spans: spans)
    }
}

/// What a transcript says about its prints: the reference, and the channels whose prints went stale.
@Suite struct SpeakerRecognitionRecordTests {
    typealias R = SpeakerRedetectPrintsTests

    @Test func theReferenceAndTheStaleChannelsAreReadFromTheRecord() {
        let ref = UUID()
        #expect(SpeakerRecognitionRecord.reference(in: [:]) == nil)
        #expect(SpeakerRecognitionRecord.staleTracks(in: [:]).isEmpty)
        let metadata: [String: Any] = ["speaker_recognition": ["ref": ref.uuidString, "stale_tracks": ["local", 7, "remote"]]]
        #expect(SpeakerRecognitionRecord.reference(in: metadata) == ref)
        #expect(SpeakerRecognitionRecord.staleTracks(in: metadata) == ["local", "remote"])
        #expect(SpeakerRecognitionRecord.reference(in: ["speaker_recognition": ["ref": "not a uuid"]]) == nil)
    }

    @Test func aChannelIsMarkedAndClearedWithoutTouchingTheRestOfTheRecord() {
        let ref = UUID().uuidString
        var metadata: [String: Any] = ["language": "en", "speaker_recognition": ["ref": ref, "backfill": ["rows": 2]]]
        SpeakerRecognitionRecord.setStale(true, track: "local", in: &metadata)
        SpeakerRecognitionRecord.setStale(true, track: "local", in: &metadata)
        #expect(SpeakerRecognitionRecord.staleTracks(in: metadata) == ["local"])
        #expect((metadata["speaker_recognition"] as? [String: Any])?["stale_tracks"] as? [String] == ["local"], "once")
        SpeakerRecognitionRecord.setStale(true, track: "remote", in: &metadata)
        SpeakerRecognitionRecord.setStale(false, track: "local", in: &metadata)
        #expect(SpeakerRecognitionRecord.staleTracks(in: metadata) == ["remote"])
        SpeakerRecognitionRecord.setStale(false, track: "remote", in: &metadata)
        let record = metadata["speaker_recognition"] as? [String: Any]
        #expect(record?["stale_tracks"] == nil, "no empty list left behind")
        #expect(record?["ref"] as? String == ref && record?["backfill"] != nil && metadata["language"] as? String == "en")
        // The back-fill clears only the channels whose prints it dropped.
        var marked: [String: Any] = ["ref": ref, "stale_tracks": ["local", "remote"]]
        SpeakerRecognitionRecord.clearStale(["local"], in: &marked)
        #expect(marked["stale_tracks"] as? [String] == ["remote"] && marked["ref"] as? String == ref)
        SpeakerRecognitionRecord.clearStale(["remote"], in: &marked)
        #expect(marked["stale_tracks"] == nil)
        // A transcript with no record gets none from a clear.
        var bare: [String: Any] = [:]
        SpeakerRecognitionRecord.setStale(false, track: "local", in: &bare)
        #expect(bare["speaker_recognition"] == nil)
    }

    // MARK: What a re-detect writes

    typealias Record = SpeakerRecognitionRecord
    static func stale(_ record: [String: Any]?) -> [String] { record?["stale_tracks"] as? [String] ?? [] }

    @Test func aTranscriptWithNoRecordGetsTheNewReferenceOrNone() {
        let ref = UUID()
        let fresh = Record.merged(onDisk: nil, readRef: nil, track: "local", oldPrintsDropped: true, newRef: ref)
        #expect(fresh.record?["ref"] as? String == ref.uuidString && fresh.filesUnder == ref)
        #expect(Self.stale(fresh.record).isEmpty)
        let none = Record.merged(onDisk: nil, readRef: nil, track: "local", oldPrintsDropped: true, newRef: nil)
        #expect(none.record == nil && none.filesUnder == nil, "no print, no record")
    }

    @Test func theRecordOnDiskIsKeptAndTheChannelsMarkSetOrCleared() {
        let ref = UUID()
        let disk: [String: Any] = ["ref": ref.uuidString, "backfill": ["rows": 2], "stale_tracks": ["local", "remote"]]
        let dropped = Record.merged(onDisk: disk, readRef: ref, track: "local", oldPrintsDropped: true, newRef: nil)
        #expect(dropped.filesUnder == ref)
        #expect(Self.stale(dropped.record) == ["remote"], "this channel's mark cleared; the other's as the disk has it")
        #expect(dropped.record?["backfill"] != nil && dropped.record?["ref"] as? String == ref.uuidString)

        let kept = Record.merged(onDisk: ["ref": ref.uuidString, "backfill": ["rows": 2]], readRef: ref, track: "local", oldPrintsDropped: false, newRef: nil)
        #expect(kept.filesUnder == nil, "nothing fresh beside old prints")
        #expect(Self.stale(kept.record) == ["local"] && kept.record?["backfill"] != nil)
        // A reference is never replaced by a new one.
        let never = Record.merged(onDisk: ["ref": ref.uuidString], readRef: ref, track: "local", oldPrintsDropped: true, newRef: UUID())
        #expect(never.record?["ref"] as? String == ref.uuidString && never.filesUnder == ref)
    }

    @Test func aReferenceThatAppearedOrChangedMeanwhileIsKeptAndItsChannelMarked() {
        // The re-detect read no reference; the back-fill stamped one while it diarized, and may have
        // filed prints under the labels this re-detect replaces: they were not dropped.
        let theirs = UUID(), ours = UUID()
        let appeared = Record.merged(onDisk: ["ref": theirs.uuidString, "backfill": ["rows": 1]], readRef: nil, track: "remote",
                                     oldPrintsDropped: true, newRef: ours)
        #expect(appeared.record?["ref"] as? String == theirs.uuidString && appeared.record?["backfill"] != nil)
        #expect(Self.stale(appeared.record) == ["remote"])
        #expect(appeared.filesUnder == nil)
        let changed = Record.merged(onDisk: ["ref": theirs.uuidString], readRef: ours, track: "remote", oldPrintsDropped: true, newRef: nil)
        #expect(changed.record?["ref"] as? String == theirs.uuidString && Self.stale(changed.record) == ["remote"] && changed.filesUnder == nil)
        // The record went meanwhile: none is written back, nothing is filed.
        let gone = Record.merged(onDisk: nil, readRef: ours, track: "remote", oldPrintsDropped: true, newRef: nil)
        #expect(gone.record == nil && gone.filesUnder == nil)
    }

    @Test func aReaderGetsNoPrintOfAStaleChannel() async throws {
        let (store, _, _) = SpeakerPipelinePrintsTests.store(), ref = UUID()
        let mic = R.old("Local Speaker 1", "local"), far = R.old("Remote Speaker 1", "remote")
        try await store.storePending([mic, far], of: ref)
        try await store.replaceContribution(of: ref, with: VoiceprintStoreTests.contribution([VoiceprintStoreTests.naming("Sam", print: mic)]))
        let fresh: [String: Any] = ["speaker_recognition": ["ref": ref.uuidString]]
        let all = try await SpeakerRecognitionRecord.usablePrints(of: fresh, in: store)
        #expect(all.unnamed == [far] && all.named.map(\.print) == [mic])
        let stale: [String: Any] = ["speaker_recognition": ["ref": ref.uuidString, "stale_tracks": ["local"]]]
        let usable = try await SpeakerRecognitionRecord.usablePrints(of: stale, in: store)
        #expect(usable.unnamed == [far] && usable.named.isEmpty, "the mic's print is under a label that now means another row")
        #expect(try await SpeakerRecognitionRecord.usablePrints(of: [:], in: store) == RecordingPrints())
    }
}

/// Speaker memory's one-off back-fill (#68, owner decision 2026-12-17): the people already named in
/// the recordings on disk get their prints from those recordings' archives. Made-up names and levels.
@Suite struct SpeakerMemoryBackfillTests {
    typealias T = SpeakerPrintExtractorTests

    final class Library {
        let root: URL
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("spk-backfill-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        deinit { try? FileManager.default.removeItem(at: root) }

        /// A transcript `day/time-name.json` whose audio is the placeholder archive `audio` (read by the fake).
        @discardableResult
        func add(_ day: String, _ time: String, _ segments: [[String: Any]], audio: String = "a", metadata extra: [String: Any] = [:]) throws -> URL {
            let folder = root.appendingPathComponent(day)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var extra = extra
            extra["chunk_durations"] = [10_000.0]
            if extra["recorded_at"] == nil { extra["recorded_at"] = "\(day)T10:00:00Z" }
            let url = folder.appendingPathComponent("\(time)-call.json")
            try JSONSerialization.data(withJSONObject: T.transcript(segments, audio: [T.chunk(audio)], metadata: extra)).write(to: url)
            return url
        }
    }

    static func named(_ remote: String = "Anna", mic: String? = "Sam") -> [[String: Any]] {
        T.lines(remote, "remote", from: 0, count: 6, seconds: 5)
            + (mic.map { T.lines($0, "local", from: 100, count: 6, seconds: 5) } ?? [])
    }

    static func metadata(_ url: URL) throws -> [String: Any] {
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try #require(json["metadata"] as? [String: Any])
    }
    static func record(_ url: URL) throws -> [String: Any]? { try metadata(url)["speaker_recognition"] as? [String: Any] }

    struct Kit {
        let store: VoiceprintStore, file: FakeVoiceprintFile, keychain: FakeKeychainStore
        let embedder = T.FakeEmbedder(), audio = T.FakeAudio(), gate = TestBackfillGate()
        init() { (store, file, keychain) = SpeakerPipelinePrintsTests.store() }

        func run(_ library: Library, mode: SpeakerMemoryMode = .on) async -> SpeakerMemoryBackfill.Outcome {
            await SpeakerMemoryBackfill.run(root: library.root, mode: mode, store: store, embedder: embedder, gate: gate, audio: audio)
        }
    }

    // MARK: What it learns

    @Test func theNamedSpeakersOfARecordingGetTheirPrints() async throws {
        let library = try Library(), kit = Kit()
        kit.audio.levels = ["a.m4a": 0.5]
        let transcript = try library.add("2026-01-02", "101500", Self.named())
        let outcome = await kit.run(library)

        #expect(outcome.stop == .finished)
        #expect(outcome.found == 1 && outcome.done == 1 && outcome.rowsLearned == 2)
        let people = try await kit.store.people()
        #expect(Set(people.map(\.name)) == ["Anna", "Sam"])
        let anna = try #require(people.first { $0.name == "Anna" })
        let print = try #require(anna.prints.first)
        #expect(anna.prints.count == 1 && print.track == "remote" && print.label == "Anna")
        #expect(abs(print.seconds - 28.2) < 0.01)
        #expect(anna.confirmations.count == 1)
        #expect(anna.confirmations.first?.recorded == ISO8601DateFormatter().date(from: "2026-01-02T10:00:00Z"), "when the recording was made")
        #expect(!anna.isMe && people.allSatisfy { !$0.isMe }, "the back-fill never decides who is Me")

        // The transcript: a reference and a stamp. No vector, no person.
        let record = try #require(try Self.record(transcript))
        #expect(Set(record.keys) == ["ref", "backfill"])
        #expect((record["ref"] as? String).flatMap(UUID.init(uuidString:)) == print.source)
        let stamp = try #require(record["backfill"] as? [String: Any])
        #expect(Set(stamp.keys) == ["at", "recipe", "rows"])
        #expect(stamp["recipe"] as? Int == SpeakerPrintExtractor.recipeVersion && stamp["rows"] as? Int == 2)
    }

    @Test func rowsNobodyNamedAreNotLearnedAndNotKeptUnnamed() async throws {
        let library = try Library(), kit = Kit()
        try library.add("2026-01-02", "101500", Self.named("Anna", mic: "Local Speaker 1")
            + T.lines("Remote Speaker 2", "remote", from: 300, count: 6, seconds: 5))
        let outcome = await kit.run(library)
        #expect(outcome.rowsLearned == 1)
        #expect(try await kit.store.people().map(\.name) == ["Anna"])
        #expect(try await kit.store.pendingCount() == 0)
        #expect(kit.embedder.embeds.count == 1, "an unnamed row is not even embedded")
    }

    @Test func aRecordingNobodyWasNamedInIsLeftUntouched() async throws {
        let library = try Library(), kit = Kit()
        let transcript = try library.add("2026-01-02", "101500", Self.named("Remote Speaker 1", mic: "Local Speaker 1"))
        let before = try Data(contentsOf: transcript)
        let outcome = await kit.run(library)
        #expect(outcome.nothingNamed == 1 && outcome.done == 0)
        #expect(try Data(contentsOf: transcript) == before)
        #expect(kit.audio.reads.isEmpty && kit.embedder.embeds.isEmpty)
        #expect(kit.file.writes == 0)
    }

    @Test func aNameOnBothSidesGivesTheMicRowNoPrint() async throws {
        let library = try Library(), kit = Kit()
        try library.add("2026-01-02", "101500", Self.named("Anna", mic: "Anna") + T.lines("Sam", "local", from: 300, count: 6, seconds: 5))
        _ = await kit.run(library)
        let anna = try #require(try await kit.store.people().first { $0.name == "Anna" })
        #expect(anna.prints.map(\.track) == ["remote"])
        #expect(kit.audio.reads.filter(\.isLocal).allSatisfy { $0.start >= 300 }, "the mic row named Anna was never read")
    }

    @Test func anEchoVoiceAndEchoLinesGiveNothing() async throws {
        let library = try Library(), kit = Kit()
        let echo: [String: Any] = ["track": "local", "label": "Local Speaker 2", "verdict": "echo", "segments": 6, "matched_segments": 5,
                                   "seconds": 30.0, "matched_seconds": 25.0]
        try library.add("2026-01-02", "101500",
                        Self.named("Anna", mic: "Bea") + (0..<6).map { T.line("Sam", "local", 300 + Double($0) * 6, 305 + Double($0) * 6, flag: "echo") },
                        metadata: ["echo_clusters": [echo], "speaker_names": ["Local Speaker 2": "Bea"]])
        let outcome = await kit.run(library)
        #expect(outcome.rowsLearned == 1)
        #expect(try await kit.store.people().map(\.name) == ["Anna"])
    }

    @Test func aRecordingWhoseAudioIsGoneIsCountedAndLeftForLater() async throws {
        let library = try Library(), kit = Kit()
        kit.audio.failing = ["a.m4a"]
        let transcript = try library.add("2026-01-02", "101500", Self.named())
        let outcome = await kit.run(library)
        #expect(outcome.audioGone == 1 && outcome.done == 0 && outcome.rowsLearned == 0)
        #expect(try Self.record(transcript)?["backfill"] == nil, "not done: nothing says it was")
        #expect(try await kit.store.people().isEmpty)
    }

    @Test func aTranscriptThatIsNotARecordingsOrCannotBeReadIsCounted() async throws {
        let library = try Library(), kit = Kit()
        try library.add("2026-01-02", "101500", Self.named())
        try Data("not json".utf8).write(to: library.root.appendingPathComponent("2026-01-02/111500-broken.json"))
        try Data("{}".utf8).write(to: library.root.appendingPathComponent("2026-01-02/session.json"))
        let outcome = await kit.run(library)
        #expect(outcome.found == 2 && outcome.unreadable == 1 && outcome.done == 1)

        // A JSON file with a recording's name that is not a transcript: counted as that, never as
        // "nobody named", and left as it is.
        let other = try Library()
        let stray = other.root.appendingPathComponent("2026-01-02/121500-notes.json")
        try FileManager.default.createDirectory(at: stray.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"metadata":{"diarization":true}}"#.utf8).write(to: stray)
        let second = await Kit().run(other)
        #expect(second.found == 1 && second.unreadable == 1 && second.nothingNamed == 0)
        #expect(try Data(contentsOf: stray) == Data(#"{"metadata":{"diarization":true}}"#.utf8))
    }

    @Test func aRecordingDoneWithNothingLearnedIsNotReadAgain() async throws {
        // Named, with too little speech for a print: stamped with no rows and no reference. The next
        // run does not open its audio again.
        let library = try Library(), kit = Kit()
        let url = try library.add("2026-01-02", "101500", T.lines("Anna", "remote", from: 0, count: 1, seconds: 5))
        let first = await kit.run(library)
        #expect(first.done == 1 && first.rowsLearned == 0)
        #expect(try Self.record(url)?["ref"] == nil)
        let reads = kit.audio.reads.count
        let second = await kit.run(library)
        #expect(second.alreadyDone == 1 && second.done == 0)
        #expect(kit.audio.reads.count == reads && kit.file.writes == 0)
    }

    @Test func aRecordingASaveAlreadyRecordedIsLeftToTheUser() async throws {
        // The store has the user's own record of it — a confirmation with no print, and a rejection.
        // A back-fill from the archive would replace that record; it does not touch it.
        let library = try Library(), kit = Kit(), ref = UUID(), earlier = UUID()
        try await kit.store.replaceContribution(of: earlier, with: VoiceprintStoreTests.contribution([VoiceprintStoreTests.naming("Ben")]))
        let ben = try #require(try await kit.store.people().first).id
        try await kit.store.replaceContribution(
            of: earlier, with: VoiceprintStoreTests.contribution([VoiceprintStoreTests.naming("Ben"), VoiceprintStoreTests.naming("Anna")]))
        try await kit.store.replaceContribution(of: ref, with: VoiceprintStoreTests.contribution(
            [VoiceprintStoreTests.naming("Anna", print: nil)], rejected: [ben]))
        let before = try await kit.store.people()
        let url = try library.add("2026-01-02", "101500", Self.named(), metadata: ["speaker_recognition": ["ref": ref.uuidString]])

        let outcome = await kit.run(library)
        #expect(outcome.alreadyDone == 1 && outcome.done == 0)
        #expect(kit.audio.reads.isEmpty && kit.embedder.embeds.isEmpty)
        #expect(try await kit.store.people() == before, "the rejection and the confirmation are as the Save left them")
        #expect(try Self.record(url)?["backfill"] == nil)
    }

    @Test func aStoreThatFailsWhileSavingStopsItAndTheRecordingIsDoneNextTime() async throws {
        let library = try Library(), kit = Kit()
        let url = try library.add("2026-01-02", "101500", Self.named())
        try library.add("2026-01-03", "101500", Self.named("Ben", mic: nil))
        kit.file.writeError = CocoaError(.fileWriteNoPermission)
        let first = await kit.run(library)
        #expect(first.stop == .storeUnreadable && first.done == 0)
        #expect(try Self.record(url)?["backfill"] == nil, "not marked done: nothing was saved")
        kit.file.writeError = nil
        let second = await kit.run(library)
        #expect(second.stop == .finished && second.done == 2)
        #expect(try await kit.store.people().count == 3)
    }

    @Test func theRestOfTheTranscriptIsKeptAsItWas() async throws {
        let library = try Library(), kit = Kit()
        let transcript = try library.add("2026-01-02", "101500", Self.named(), metadata: ["language": "en", "speaker_names": ["Remote Speaker 1": "Anna"]])
        let before = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: transcript)) as? NSDictionary)
        _ = await kit.run(library)
        let after = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: transcript)) as? NSDictionary)
        let (b, a) = (try #require(before["metadata"] as? NSDictionary).mutableCopy() as! NSMutableDictionary, try #require(after["metadata"] as? NSDictionary).mutableCopy() as! NSMutableDictionary)
        #expect(a["speaker_recognition"] != nil)
        a.removeObject(forKey: "speaker_recognition")
        #expect(a == b)
        #expect(after["segments"] as? NSArray == before["segments"] as? NSArray)
    }

    // MARK: Once, and where it left off

    @Test func aRecordingDoneIsPassedOverTheNextTime() async throws {
        let library = try Library(), kit = Kit()
        let transcript = try library.add("2026-01-02", "101500", Self.named())
        _ = await kit.run(library)
        let (embeds, writes, stamped) = (kit.embedder.embeds.count, kit.file.writes, try Data(contentsOf: transcript))
        let again = await kit.run(library)
        #expect(again.alreadyDone == 1 && again.done == 0 && again.rowsLearned == 0)
        #expect(kit.embedder.embeds.count == embeds && kit.file.writes == writes)
        #expect(try Data(contentsOf: transcript) == stamped)
        #expect(try await kit.store.people().allSatisfy { $0.prints.count == 1 && $0.confirmations.count == 1 })
    }

    @Test func aRecordingWhosePrintsTheStoreAlreadyHoldsIsNotReadFromItsArchive() async throws {
        // A recording made with speaker memory on has its prints from the pipeline: never again from the archive.
        let library = try Library(), kit = Kit(), ref = UUID()
        try library.add("2026-01-02", "101500", Self.named(), metadata: ["speaker_recognition": ["ref": ref.uuidString]])
        try await kit.store.storePending([VoiceprintPendingStoreTests.a], of: ref)
        let outcome = await kit.run(library)
        #expect(outcome.alreadyDone == 1)
        #expect(kit.audio.reads.isEmpty && kit.embedder.embeds.isEmpty)
        #expect(try await kit.store.people().isEmpty)
    }

    @Test func aRecordingKeepsTheReferenceItHas() async throws {
        let library = try Library(), kit = Kit(), ref = UUID()
        let transcript = try library.add("2026-01-02", "101500", Self.named(), metadata: ["speaker_recognition": ["ref": ref.uuidString, "ran_at": "x"]])
        _ = await kit.run(library)
        let record = try #require(try Self.record(transcript))
        #expect(record["ref"] as? String == ref.uuidString && record["ran_at"] as? String == "x")
        #expect(try await kit.store.people().first?.prints.first?.source == ref)
    }

    // MARK: Never while Parley records or transcribes

    @Test func aReferenceWrittenWhileTheRecordingWasReadLeavesItForTheNextRun() async throws {
        // A re-detect in the rename dialog, between this run's read of the transcript and its write:
        // the rows just embedded are no longer the transcript's, and its reference is the re-detect's.
        let library = try Library(), kit = Kit(), audio = TellingAudio(), theirs = UUID()
        let url = try library.add("2026-11-02", "100000", Self.named())
        audio.onRead = {
            guard var json = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any],
                  var metadata = json["metadata"] as? [String: Any], metadata["speaker_recognition"] == nil else { return }
            metadata["speaker_recognition"] = ["ref": theirs.uuidString]
            json["metadata"] = metadata
            try? JSONSerialization.data(withJSONObject: json).write(to: url)
        }
        let first = await SpeakerMemoryBackfill.run(root: library.root, mode: .on, store: kit.store, embedder: kit.embedder, gate: kit.gate, audio: audio)
        #expect(first.stop == .finished && first.done == 0 && first.changedMeanwhile == 1)
        #expect(try Self.record(url)?["ref"] as? String == theirs.uuidString, "the reference it found is kept")
        #expect(try Self.record(url)?["backfill"] == nil)
        #expect(try await kit.store.people().isEmpty && kit.file.writes == 0, "nothing filed under either reference")

        let second = await SpeakerMemoryBackfill.run(root: library.root, mode: .on, store: kit.store, embedder: kit.embedder, gate: kit.gate, audio: audio)
        #expect(second.done == 1 && second.rowsLearned == 2)
        #expect(try await kit.store.prints(of: theirs).named.count == 2)
    }

    @Test func aSaveMadeWhileTheRecordingWasEmbeddedIsNeverReplaced() async throws {
        // The run starts knowing nothing of this recording; while its rows are embedded the user saves
        // it in the dialog (a confirmation with no print, and "not Ben"). What the run then holds is
        // not written over that.
        let library = try Library(), kit = Kit(), ref = UUID(), earlier = UUID(), embedder = TellingEmbedder()
        try await kit.store.replaceContribution(of: earlier, with: VoiceprintStoreTests.contribution(
            [VoiceprintStoreTests.naming("Ben"), VoiceprintStoreTests.naming("Carl")]))
        let ben = try #require(try await kit.store.people().first { $0.name == "Ben" }).id
        let url = try library.add("2026-01-02", "101500", Self.named(), metadata: ["speaker_recognition": ["ref": ref.uuidString]])
        let store = kit.store, saved = LockedBox(false)
        embedder.beforeEmbed = {
            guard !saved.value else { return }
            saved.with { $0 = true }
            _ = try? await store.replaceContribution(of: ref, with: VoiceprintStoreTests.contribution(
                [VoiceprintStoreTests.naming("Carl", print: nil)], rejected: [ben]))
        }
        let outcome = await SpeakerMemoryBackfill.run(root: library.root, mode: .on, store: kit.store, embedder: embedder, gate: kit.gate, audio: kit.audio)
        #expect(saved.value, "the fixture: the Save happened mid-run")
        #expect(outcome.stop == .finished && outcome.done == 0 && outcome.alreadyDone == 1)
        let people = try await kit.store.people()
        #expect(people.map(\.name).sorted() == ["Ben", "Carl"], "nobody was added from the archive")
        let rejected = people.first { $0.name == "Ben" }?.rejections.map(\.source) ?? []
        #expect(rejected == [ref], "the rejection the user made is still there")
        let confirmed = Set(people.first { $0.name == "Carl" }?.confirmations.map(\.source) ?? [])
        #expect(confirmed == [earlier, ref])
        #expect(try Self.record(url)?["backfill"] == nil)
    }

    @Test func aGateThatClosesBetweenTwoRowsStopsBeforeTheSecond() async throws {
        // A recording starts while one long recording's rows are embedded: the next row is not begun.
        let library = try Library(), kit = Kit()
        let url = try library.add("2026-01-02", "101500", Self.named())
        kit.gate.closeAfter = 3   // the run's start, the recording, its first row
        let first = await kit.run(library)
        #expect(first.stop == .paused && first.done == 0)
        #expect(kit.embedder.embeds.count == 1, "the second row was embedded with the gate closed")
        #expect(try await kit.store.people().isEmpty && kit.file.writes == 0)
        #expect(try Self.record(url)?["backfill"] == nil)

        kit.gate.closeAfter = nil
        kit.gate.set(true)
        let second = await kit.run(library)
        #expect(second.stop == .finished && second.done == 1 && second.rowsLearned == 2)
    }

    @Test func aCancelBetweenTwoRowsStopsBeforeTheSecond() async throws {
        // The run is cancelled from outside while its first row is embedded: the cancel reaches the
        // extraction, and the second row is not begun.
        let library = try Library(), kit = Kit(), embedder = TellingEmbedder()
        let url = try library.add("2026-01-02", "101500", Self.named()), before = try Data(contentsOf: url)
        let run = LockedBox<Task<SpeakerMemoryBackfill.Outcome, Never>?>(nil), embeds = LockedBox(0)
        embedder.beforeEmbed = {
            embeds.with { $0 += 1 }
            run.value?.cancel()
        }
        let (store, gate, audio, root) = (kit.store, kit.gate, kit.audio, library.root)
        let started = Hold()
        let task = Task { () -> SpeakerMemoryBackfill.Outcome in
            await started.enter()
            return await SpeakerMemoryBackfill.run(root: root, mode: .on, store: store, embedder: embedder, gate: gate, audio: audio)
        }
        run.with { $0 = task }
        await started.release()
        let outcome = await task.value
        #expect(outcome.stop == .cancelled && outcome.done == 0)
        #expect(embeds.value == 1, "the second row was embedded after the cancel")
        #expect(try Data(contentsOf: url) == before && kit.file.writes == 0)
    }

    @Test func aCancelWhileTheLastRowIsEmbeddedChangesNothing() async throws {
        // The cancel arrives during the last row: no row is left to stop before, and still nothing is
        // written — not the transcript's reference, not the store.
        let library = try Library(), kit = Kit(), embedder = TellingEmbedder()
        let url = try library.add("2026-01-02", "101500", Self.named()), before = try Data(contentsOf: url)
        let run = LockedBox<Task<SpeakerMemoryBackfill.Outcome, Never>?>(nil), embeds = LockedBox(0)
        embedder.beforeEmbed = {
            embeds.with { $0 += 1 }
            if embeds.value == 2 { run.value?.cancel() }
        }
        let (store, gate, audio, root) = (kit.store, kit.gate, kit.audio, library.root)
        let started = Hold()
        let task = Task { () -> SpeakerMemoryBackfill.Outcome in
            await started.enter()
            return await SpeakerMemoryBackfill.run(root: root, mode: .on, store: store, embedder: embedder, gate: gate, audio: audio)
        }
        run.with { $0 = task }
        await started.release()
        let outcome = await task.value
        #expect(embeds.value == 2, "the fixture: both rows were embedded")
        #expect(outcome.stop == .cancelled && outcome.done == 0)
        #expect(try Data(contentsOf: url) == before && kit.file.writes == 0)
    }

    @Test func aCancelWhileTheStoreIsAskedIsACancelNotAStoreFailure() async throws {
        let library = try Library(), kit = Kit(), embedder = TellingEmbedder()
        try library.add("2026-01-02", "101500", Self.named())
        // Armed once the rows are embedded: the store's next read is the write's own.
        let armed = LockedBox(false), embeds = LockedBox(0)
        embedder.beforeEmbed = {
            embeds.with { $0 += 1 }
            if embeds.value == 2 { armed.with { $0 = true } }
        }
        kit.file.onRead = { if armed.value { withUnsafeCurrentTask { $0?.cancel() } } }
        let (store, gate, audio, root) = (kit.store, kit.gate, kit.audio, library.root)
        let outcome = await Task {
            await SpeakerMemoryBackfill.run(root: root, mode: .on, store: store, embedder: embedder, gate: gate, audio: audio)
        }.value
        #expect(outcome.stop == .cancelled && outcome.done == 0)
        #expect(kit.file.writes == 0)
    }

    @Test func aCancelWhileStalePrintsAreDroppedIsACancel() async throws {
        let library = try Library(), kit = Kit(), ref = UUID()
        try await kit.store.storePending([SpeakerRedetectPrintsTests.old("Local Speaker 1", "local")], of: ref)
        let url = try library.add("2026-01-02", "101500", Self.named(),
                                  metadata: ["speaker_recognition": ["ref": ref.uuidString, "stale_tracks": ["local"]]])
        let (file, writes, reads) = (kit.file, kit.file.writes, kit.file.reads)
        file.onRead = { if file.reads >= reads + 2 { withUnsafeCurrentTask { $0?.cancel() } } }   // the run's first read is `sources()`
        let outcome = await Task { await kit.run(library) }.value
        #expect(outcome.stop == .cancelled && outcome.staleCleared == 0)
        #expect(kit.file.writes == writes)
        #expect(try Self.record(url)?["stale_tracks"] as? [String] == ["local"])
    }

    @Test func aRecordingWithOneNamedRowsAudioGoneIsLeftWholeForLater() async throws {
        // The far end's archive side reads, the mic's does not: nothing is saved from half a recording
        // and nothing says it was done, so a run after the audio is back does all of it.
        let library = try Library(), kit = Kit(), audio = TellingAudio()
        let url = try library.add("2026-01-02", "101500", Self.named())
        audio.failing = { $0.isLocal }
        let first = await SpeakerMemoryBackfill.run(root: library.root, mode: .on, store: kit.store, embedder: kit.embedder, gate: kit.gate, audio: audio)
        #expect(first.audioGone == 1 && first.done == 0 && first.rowsLearned == 0)
        #expect(try await kit.store.people().isEmpty && kit.file.writes == 0)
        #expect(try Self.record(url)?["backfill"] == nil)

        audio.failing = nil
        let second = await SpeakerMemoryBackfill.run(root: library.root, mode: .on, store: kit.store, embedder: kit.embedder, gate: kit.gate, audio: audio)
        #expect(second.done == 1 && second.rowsLearned == 2)
    }

    @Test func aChannelReDetectedWithItsPrintsLeftBehindLosesThemHere() async throws {
        // `stale_tracks`: the mic channel was re-detected while its prints could not be dropped. The
        // run drops them (the labels they are under now mean other rows) and clears the mark.
        let library = try Library(), kit = Kit(), ref = UUID()
        let mic = SpeakerRedetectPrintsTests.old("Local Speaker 1", "local"), far = SpeakerRedetectPrintsTests.old("Remote Speaker 1", "remote")
        try await kit.store.storePending([mic, far], of: ref)
        let url = try library.add("2026-01-02", "101500", Self.named(),
                                  metadata: ["speaker_recognition": ["ref": ref.uuidString, "stale_tracks": ["local"]]])
        let outcome = await kit.run(library)
        #expect(outcome.staleCleared == 1 && outcome.stop == .finished)
        #expect(try await kit.store.prints(of: ref).unnamed == [far])
        #expect(try Self.record(url)?["stale_tracks"] == nil)
        #expect(try Self.record(url)?["ref"] as? String == ref.uuidString)
    }

    @Test func aStaleMarkStaysWhenTheStoreCannotDropThePrints() async throws {
        let library = try Library(), kit = Kit(), ref = UUID()
        try await kit.store.storePending([SpeakerRedetectPrintsTests.old("Local Speaker 1", "local")], of: ref)
        let url = try library.add("2026-01-02", "101500", Self.named(),
                                  metadata: ["speaker_recognition": ["ref": ref.uuidString, "stale_tracks": ["local"]]])
        kit.file.writeError = CocoaError(.fileWriteNoPermission)
        let outcome = await kit.run(library)
        #expect(outcome.stop == .storeUnreadable && outcome.staleCleared == 0)
        #expect(try Self.record(url)?["stale_tracks"] as? [String] == ["local"])
    }

    @Test func aClosedGateReadsNothing() async throws {
        let library = try Library(), kit = Kit()
        kit.gate.set(false)
        let transcript = try library.add("2026-01-02", "101500", Self.named())
        let before = try Data(contentsOf: transcript)
        let outcome = await kit.run(library)
        #expect(outcome.stop == .paused && outcome.done == 0)
        #expect(kit.audio.reads.isEmpty && kit.embedder.embeds.isEmpty && kit.file.writes == 0)
        #expect(try Data(contentsOf: transcript) == before)
    }

    @Test func aGateThatClosesStopsItAndTheNextRunGoesOn() async throws {
        let library = try Library(), kit = Kit()
        for day in 1...3 { try library.add("2026-01-0\(day)", "101500", Self.named("Person \(day)", mic: nil)) }
        kit.gate.closeAfter = 5      // asked at the start, before each recording and before each of its rows: the third recording is refused
        let first = await kit.run(library)
        #expect(first.stop == .paused && first.done == 2)
        #expect(try await kit.store.people().count == 2)

        kit.gate.closeAfter = nil
        kit.gate.set(true)
        let second = await kit.run(library)
        #expect(second.stop == .finished && second.done == 1 && second.alreadyDone == 2)
        #expect(try await kit.store.people().count == 3)
    }

    @Test func cancellingStopsItBeforeTheNextRecording() async throws {
        let library = try Library(), kit = Kit()
        for day in 1...3 { try library.add("2026-01-0\(day)", "101500", Self.named("Person \(day)", mic: nil)) }
        // Cancelled from inside the run, as it reaches its second recording (ask 1 is the run's start,
        // 2 and 3 the first recording and its one row).
        kit.gate.onAsk = { count in if count == 4 { withUnsafeCurrentTask { $0?.cancel() } } }
        let outcome = await Task { await kit.run(library) }.value
        #expect(outcome.stop == .cancelled && outcome.done == 1)
        #expect(try await kit.store.people().count == 1)
    }

    @Test func withSpeakerMemoryOffNothingIsOpenedOrRead() async throws {
        let library = try Library(), kit = Kit()
        try library.add("2026-01-02", "101500", Self.named())
        let outcome = await kit.run(library, mode: .off)
        #expect(outcome.stop == .off && outcome.found == 0)
        #expect(kit.gate.timesAsked == 0 && kit.audio.reads.isEmpty && kit.embedder.embeds.isEmpty)
        #expect(kit.file.writes == 0 && kit.keychain.getCallCount == 0)
    }

    // MARK: When it cannot

    @Test func anUnreadableStoreStopsItWithoutMarkingAnything() async throws {
        let library = try Library(), kit = Kit()
        try await kit.store.storePending([VoiceprintPendingStoreTests.a], of: UUID())
        try kit.keychain.delete(service: "test.voiceprints", account: VoiceprintKeyStore.account)
        let transcript = try library.add("2026-01-02", "101500", Self.named())
        let outcome = await kit.run(library)
        #expect(outcome.stop == .storeUnreadable && outcome.done == 0)
        #expect(try Self.record(transcript)?["backfill"] == nil)
        #expect(kit.embedder.embeds.isEmpty, "asked before any audio is read")
    }

    @Test func aModelThatIsNotThereStopsIt() async throws {
        let library = try Library(), kit = Kit()
        kit.embedder.identityError = T.Boom()
        let transcript = try library.add("2026-01-02", "101500", Self.named())
        let outcome = await kit.run(library)
        #expect(outcome.stop == .embedderUnavailable && outcome.done == 0)
        #expect(try Self.record(transcript)?["backfill"] == nil)
    }

    @Test func progressSaysHowFarItIsInCounts() async throws {
        let library = try Library(), kit = Kit()
        for day in 1...2 { try library.add("2026-01-0\(day)", "101500", Self.named("Person \(day)", mic: nil)) }
        let seen = LockedBox<[SpeakerMemoryBackfill.Progress]>([])
        _ = await SpeakerMemoryBackfill.run(root: library.root, mode: .on, store: kit.store, embedder: kit.embedder, gate: kit.gate,
                                            audio: kit.audio, onProgress: { progress in seen.with { $0.append(progress) } })
        #expect(seen.value.map(\.looked) == [1, 2] && seen.value.allSatisfy { $0.found == 2 })
        #expect(seen.value.last?.rowsLearned == 2)
    }
}

/// A value behind a lock, for a callback that runs off the test's task.
final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func with(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}
