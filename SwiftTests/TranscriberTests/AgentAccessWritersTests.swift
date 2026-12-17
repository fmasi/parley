import Foundation
import Testing
@testable import TranscriberCore

/// The other writers of a transcript, and what they must not undo (#152 review): a writer that read the transcript
/// earlier than it writes it carries the disclosure the file holds now; the late-audio note is written under the
/// transcript's lock; and what the index does not hold is counted by cause, from one snapshot.
@Suite struct AgentAccessWritersTests {
    typealias F = LibraryFixture

    // MARK: - Carrying the disclosure across a late write

    static let agent: [String: Any] = [
        "summary_generated": false, "transcript_transmitted": true, "transcript_transmitted_to": ["agent (Claude Desktop)"],
        "agent_access": ["first_at": "2026-12-16T14:22:11Z", "clients": ["Claude Desktop"], "kinds": ["excerpt"]] as [String: Any],
    ]
    static let summary: [String: Any] = [
        "summary_generated": true, "summary_endpoint": "remote (api.example.com)", "transcript_transmitted": true,
        "transcript_transmitted_to": ["remote (api.example.com)"],
    ]

    /// A writer that read the transcript before its long work writes the disclosure the file holds NOW.
    @Test func aLateWriterCarriesWhatTheFileSaysNow() {
        var metadata: [String: Any] = ["disclosure": SummaryDisclosure.airgapped.asMetadataDictionary(), "language": "en"]
        TranscriptDisclosure.carry(onDisk: ["disclosure": Self.agent], into: &metadata)
        let block = metadata["disclosure"] as? [String: Any]
        #expect(block?["transcript_transmitted"] as? Bool == true)
        #expect((block?["agent_access"] as? [String: Any])?["clients"] as? [String] == ["Claude Desktop"])
        #expect(metadata["language"] as? String == "en")

        // Nothing on disk (or no block there): what the writer holds stays.
        var kept: [String: Any] = ["disclosure": Self.agent]
        TranscriptDisclosure.carry(onDisk: nil, into: &kept)
        #expect(NSDictionary(dictionary: kept["disclosure"] as? [String: Any] ?? [:]).isEqual(to: Self.agent))
        TranscriptDisclosure.carry(onDisk: ["language": "en"], into: &kept)
        #expect(NSDictionary(dictionary: kept["disclosure"] as? [String: Any] ?? [:]).isEqual(to: Self.agent))
        // A transcript from before the block existed gains none.
        var old: [String: Any] = ["language": "en"]
        TranscriptDisclosure.carry(onDisk: ["language": "en"], into: &old)
        #expect(old["disclosure"] == nil)
    }

    /// Two versions of the block joined say everything either says, whichever is "on disk".
    @Test func joiningTwoBlocksOnlyEverAdds() throws {
        let later: [String: Any] = [
            "transcript_transmitted": true, "transcript_transmitted_to": ["agent (Claude Code)"], "from_a_later_parley": 1,
            "agent_access": ["first_at": "2026-12-20T09:00:00Z", "clients": ["Claude Code"], "kinds": ["transcript"], "x": 2] as [String: Any],
        ]
        let blocks: [[String: Any]] = [SummaryDisclosure.airgapped.asMetadataDictionary(), Self.agent, Self.summary, later, [:],
                                       ["transcript_transmitted": true, "summary_endpoint": "remote (old.example.com)"],
                                       ["transcript_transmitted": true], ["transcript_transmitted_to": ["agent (Old)"]]]
        func strings(_ raw: Any?) -> [String] { (raw as? [Any])?.compactMap { $0 as? String } ?? [] }
        for a in blocks {
            for b in blocks {
                let joined = try #require(TranscriptDisclosure.union(a, b))
                #expect(strings(joined["transcript_transmitted_to"]).isEmpty || joined["transcript_transmitted"] as? Bool == true,
                        "a host named, so transmitted: \(joined)")
                for side in [a, b] {
                    let label = "\(a) ∪ \(b) = \(joined)"
                    for key in side.keys { #expect(joined[key] != nil, "\(key) dropped: \(label)") }
                    if side["transcript_transmitted"] as? Bool == true { #expect(joined["transcript_transmitted"] as? Bool == true, "\(label)") }
                    if side["summary_generated"] as? Bool == true { #expect(joined["summary_generated"] as? Bool == true, "\(label)") }
                    let hosts = Set(strings(joined["transcript_transmitted_to"])).isSuperset(of: strings(side["transcript_transmitted_to"]))
                    let was = side["agent_access"] as? [String: Any] ?? [:], now = joined["agent_access"] as? [String: Any] ?? [:]
                    let clients = Set(strings(now["clients"])).isSuperset(of: strings(was["clients"]))
                    let kinds = Set(strings(now["kinds"])).isSuperset(of: strings(was["kinds"]))
                    #expect(hosts && clients && kinds, "\(label)")
                    for key in was.keys { #expect(now[key] != nil, "agent_access.\(key) dropped: \(label)") }
                    if let text = was["first_at"] as? String, let then = AgentAccessDates.date(text) {
                        let first = (now["first_at"] as? String).flatMap { AgentAccessDates.date($0) }
                        #expect(first != nil && first! <= then, "\(label)")
                    }
                }
            }
        }
        let both = try #require(TranscriptDisclosure.union(Self.summary, Self.agent))
        #expect(both["summary_endpoint"] as? String == "remote (api.example.com)" && both["summary_generated"] as? Bool == true)
        #expect(both["transcript_transmitted_to"] as? [String] == ["remote (api.example.com)", "agent (Claude Desktop)"])
        #expect(TranscriptDisclosure.union(nil, nil) == nil)
        #expect(NSDictionary(dictionary: TranscriptDisclosure.union(nil, Self.agent) ?? [:]).isEqual(to: Self.agent))
        #expect(NSDictionary(dictionary: TranscriptDisclosure.union(Self.agent, nil) ?? [:]).isEqual(to: Self.agent))
    }

    // MARK: - The late-audio note

    /// `noteAudioAfterTranscript` rewrites a finished transcript: under its lock, from what the file holds then — so a
    /// stamp written just before is kept.
    @Test func theLateAudioNoteWaitsForTheLockAndKeepsWhatTheFileHolds() throws {
        let dir = try F.temporaryFolder("late-audio")
        defer { try? FileManager.default.removeItem(at: dir) }
        let transcript = dir.appendingPathComponent("sess.json")
        try F.data(F.transcript([F.line("Ana", "hello there", at: 0)], recordedAt: Date(timeIntervalSince1970: 1_797_000_000))).write(to: transcript)
        let late = dir.appendingPathComponent("sess-7.wav")
        try RecoveryFixtures.writeFakeWav(at: late, seconds: 30)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(3_600)], ofItemAtPath: late.path)

        let holding = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            TranscriptWrites.exclusive(transcript) {
                holding.signal()
                release.wait()
                // What the stamp writes, while it holds the lock.
                guard var json = (try? JSONSerialization.jsonObject(with: Data(contentsOf: transcript))) as? [String: Any] else { return }
                var metadata = json["metadata"] as? [String: Any] ?? [:]
                TranscriptDisclosure.carry(onDisk: ["disclosure": Self.agent], into: &metadata)
                json["metadata"] = metadata
                try? JSONSerialization.data(withJSONObject: json).write(to: transcript)
            }
        }
        holding.wait()
        Thread.detachNewThread {
            _ = RecordingCoordinator.noteAudioAfterTranscript(outputDir: dir, sessionId: "sess")
            done.signal()
        }
        #expect(done.wait(timeout: .now() + 0.5) == .timedOut, "the note is not written while another writer holds the transcript")
        release.signal()
        #expect(done.wait(timeout: .now() + 10) == .success)

        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: transcript)) as? [String: Any])
        let metadata = try #require(json["metadata"] as? [String: Any])
        #expect((metadata["audio_after_transcript"] as? [String: Any])?["files"] as? [String] == ["sess-7.wav"])
        #expect(((metadata["disclosure"] as? [String: Any])?["agent_access"] as? [String: Any])?["clients"] as? [String] == ["Claude Desktop"],
                "written from what the file held under the lock, not from the earlier read")
    }

    // MARK: - A transcript finalized again

    /// A finalize can write a transcript that exists already (a recovery finishing a session again). It takes the
    /// transcript's lock: a writer that read the file under the lock (the stamp) can no longer write that older content
    /// back over the newer transcript, and the lock's observers are told, so a stamp the new file lacks is looked for.
    @Test func aFinalizeWaitsForTheTranscriptsLockAndIsNotWrittenOver() throws {
        let dir = try F.temporaryFolder("refinalize")
        defer { try? FileManager.default.removeItem(at: dir) }
        let transcript = dir.appendingPathComponent("sess.json")
        let first = F.line("Ana", "the first transcript", at: 0)
        try F.data(F.transcript([first])).write(to: transcript)
        let newer = try F.data(F.transcript([first, F.line("Ben", "and what the recovery found", at: 5)]))
        let told = AgentAccessStampTests.Ended()
        let token = TranscriptWrites.addObserver { if $0.lastPathComponent == "sess.json" { told.note($0) } }
        defer { TranscriptWrites.removeObserver(token) }

        let holding = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            TranscriptWrites.exclusive(transcript) {
                // The stamp: reads under the lock, and writes what it read, with its addition, before it lets go.
                let read = (try? JSONSerialization.jsonObject(with: Data(contentsOf: transcript))) as? [String: Any]
                holding.signal()
                release.wait()
                guard var json = read else { return }
                var metadata = json["metadata"] as? [String: Any] ?? [:]
                TranscriptDisclosure.carry(onDisk: ["disclosure": Self.agent], into: &metadata)
                json["metadata"] = metadata
                try? JSONSerialization.data(withJSONObject: json).write(to: transcript)
            }
        }
        holding.wait()
        Thread.detachNewThread {
            try? TranscriptionRunner.writeRecord(newer, to: transcript, sessionId: "sess", in: dir)
            done.signal()
        }
        #expect(done.wait(timeout: .now() + 0.5) == .timedOut, "the finalize does not write while another writer holds the transcript")
        release.signal()
        #expect(done.wait(timeout: .now() + 10) == .success)
        #expect(try Data(contentsOf: transcript) == newer, "the newer transcript is what the file holds, not the older one written back over it")
        #expect(told.paths.count == 2, "the finalize's write is told to the lock's observers, as the other writer's was")
    }

    /// Both of the runner's transcript writes go through the one locked write.
    @Test func theRunnerWritesATranscriptOnlyUnderItsLock() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let runner = try String(contentsOf: root.appendingPathComponent("TranscriberCore/TranscriptionRunner.swift"), encoding: .utf8)
        #expect(runner.components(separatedBy: "TranscriptAssembler.write(").count == 2, "one raw write, inside the locked one")
        #expect(runner.contains("try TranscriptWrites.exclusive(jsonPath) { try TranscriptAssembler.write(data: data, to: jsonPath) }"))
        #expect(runner.components(separatedBy: "try Self.writeTranscript(data, to: jsonPath)").count == 3, "the single-file run and the chunked finalize")
    }

    // MARK: - What the index does not hold, by cause, from one snapshot

    private func failure(_ key: String, _ reason: LibraryFailure.Reason) throws -> LibraryFailure {
        LibraryFailure(key: try F.key(key), reason: reason, source: nil, seenAt: nil)
    }

    /// Per day folder: a failure row can only account for a recording that is on disk and not in the index THERE. A row
    /// left from a file that is gone never hides a recording another folder still has to read.
    @Test func whatTheIndexDoesNotHoldIsAttributedPerDayFolder() throws {
        let folder = try F.temporaryFolder("coverage")
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try F.database(in: folder)
        let hello = [F.line("Ana", "hello", at: 0)]
        // Three on disk: one read, one unreadable, one still to read. Two rows that account for neither: a failure of
        // the meeting that IS read (left from before it could be), and a "partly read" whose meeting is gone.
        try database.replace(try F.entry("2026-01-05/100000-a", hello), indexedAt: F.indexedAt)
        try database.setOnDisk(3, day: "2026-01-05")
        try database.recordFailure(try failure("2026-01-05/110000-b", .notJSON))
        try database.recordFailure(try failure("2026-01-05/100000-a", .unreadable))
        try database.recordFailure(try failure("2026-01-05/120000-was", .partlyRead))
        // All read; a failure row left from a file that is gone.
        try database.replace(try F.entry("2026-01-06/100000-c", hello), indexedAt: F.indexedAt)
        try database.setOnDisk(1, day: "2026-01-06")
        try database.recordFailure(try failure("2026-01-06/110000-gone", .unreadable))
        // Two on disk, none read yet, and a file the index skipped.
        try database.setOnDisk(2, day: "2026-01-07")
        try database.setSkipped(["notes.json"], day: "2026-01-07")
        // In the index up to its line limit; and such a row whose meeting is gone.
        try database.replace(try F.entry("2026-01-08/100000-long", hello), indexedAt: F.indexedAt)
        try database.setOnDisk(1, day: "2026-01-08")
        try database.recordFailure(try failure("2026-01-08/100000-long", .partlyRead))
        try database.recordFailure(try failure("2026-01-08/110000-was", .partlyRead))

        let coverage = try database.coverage()
        #expect(coverage.status == (try database.status()), "the status of the same snapshot")
        #expect(coverage.status.unreadRecordings == 5, "the index's one number: 2 + 0 + 2 + 0, and the skipped file")
        #expect(coverage.toRead == 3, "one in the first folder, two in the third: the stale row hides none of them")
        #expect(coverage.unreadable == 1 && coverage.skipped == 1 && coverage.notSearchable == 2)
        #expect(coverage.partlyRead == 1)
        #expect(coverage.toRead + coverage.notSearchable == coverage.status.unreadRecordings, "every uncovered file has one cause")
    }

    @Test func anIndexThatHoldsEverythingHasNoGaps() throws {
        let folder = try F.temporaryFolder("coverage-none")
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try F.database(in: folder)
        try database.replace(try F.entry("2026-01-05/100000-a", [F.line("Ana", "hello", at: 0)]), indexedAt: F.indexedAt)
        try database.setOnDisk(1, day: "2026-01-05")
        let coverage = try database.coverage()
        #expect(coverage.toRead == 0 && coverage.notSearchable == 0 && coverage.partlyRead == 0 && coverage.isComplete)
        #expect(try LibraryDatabase(url: database.url, access: .readOnly).coverage() == coverage, "read-only, as the server opens it")
    }
}
