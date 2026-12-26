import AVFoundation
import Foundation
import Testing
@testable import TranscriberCore

// #407 follow-up: the likeness limit (0.4) refused two real people on a real call (0.91 and 0.52 to the
// voice they were split from) and, on AMI, kept 40 overstated counts from inventing people. No limit
// tells these apart, so the limit stays and the user is offered what it refused for likeness alone, to
// keep apart or leave merged. Every fixture is procedural: made-up words and vectors, no recording.

// MARK: - The rule: what the merge-back refused for likeness alone

@Suite("SpeakerCountRescue refusals")
struct SpeakerCountRescueRefusalTests {
    private func at(_ degrees: Double) -> [Float] {
        let r = degrees * .pi / 180
        return [Float(Foundation.cos(r)), Float(Foundation.sin(r))]
    }

    private func result(_ clusters: [(String, Double, [Float]?)]) -> DiarizationResult {
        var t = 0.0
        var segments: [DiarizedSegment] = []
        var database: [String: [Float]] = [:]
        for (label, seconds, vector) in clusters {
            segments.append(DiarizedSegment(start: t, end: t + seconds, speaker: label))
            t += seconds
            if let vector { database[label] = vector }
        }
        return DiarizationResult(segments: segments, speakerDatabase: database)
    }

    @Test("a voice with enough speech folded for likeness alone is a refusal: which, into what, how alike, how long")
    func aLikenessMergeIsRecorded() throws {
        let held = SpeakerCountRescue.distinctVoices(in: result([("S1", 300, at(0)), ("S2", 60, at(25)), ("S3", 100, at(150))]))
        let refusal = try #require(held.refused.first)
        #expect(held.refused.count == 1)
        #expect(refusal.voice == "S2" && refusal.into == "S1" && refusal.members == ["S2"])
        #expect(abs(Double(refusal.cosine) - Foundation.cos(25 * .pi / 180)) < 1e-4)
        #expect(refusal.speech == 60)
    }

    @Test("a voice under the floor is no refusal: it was never a person to offer")
    func aShortPieceIsNoRefusal() {
        let held = SpeakerCountRescue.distinctVoices(in: result([("S1", 300, at(0)), ("S2", 15, at(25)), ("S3", 100, at(150))]))
        #expect(held.mergedBack == 1)
        #expect(held.refused.isEmpty)
    }

    @Test("a piece of an echo voice goes back to it and is no refusal")
    func anEchoPieceIsNoRefusal() {
        let held = SpeakerCountRescue.distinctVoices(
            in: result([("S1", 300, at(0)), ("E", 200, at(150)), ("E2", 60, at(95))]), keeping: ["E"])
        #expect(held.mergedBack == 1)
        #expect(held.refused.isEmpty)
    }

    @Test("a short piece folded into a voice first is part of that voice's refusal, and counts in its speech")
    func piecesGoWithTheirVoice() throws {
        // P (10 s) is nearest S2 and goes there first; then S2 (60 s + P) is folded into S1 for likeness.
        let held = SpeakerCountRescue.distinctVoices(
            in: result([("S1", 300, at(0)), ("S2", 60, at(25)), ("P", 10, at(27)), ("S3", 100, at(150))]))
        let refusal = try #require(held.refused.first)
        #expect(refusal.voice == "S2" && refusal.members == ["S2", "P"] && refusal.speech == 70)
    }

    @Test("a voice whose own turns fall under the floor once an earlier refusal's are taken out is not offered twice")
    func refusalsDoNotShareTurns() {
        // S3 is folded into S2 first (likeness 1.0), then S2, holding S3, into S1: S2's refusal is S2's turns alone.
        let held = SpeakerCountRescue.distinctVoices(
            in: result([("S1", 300, at(0)), ("S2", 60, at(25)), ("S3", 40, at(25)), ("S4", 100, at(150))]))
        #expect(held.refused.map(\.voice) == ["S3", "S2"])
        #expect(held.refused[1].members == ["S2"])
        #expect(held.refused[1].speech == 60)
    }

    @Test("restoring a refusal puts its turns back under its own id, the rest as merged")
    func restoring() throws {
        let regrouped = result([("S1", 300, at(0)), ("S2", 60, at(25)), ("S3", 100, at(150))])
        let held = SpeakerCountRescue.distinctVoices(in: regrouped)
        let apart = SpeakerCountRescue.restoring(try #require(held.refused.first), in: held, from: regrouped)
        #expect(apart.segments.map(\.speaker) == ["S1", "S2", "S3"])
        #expect(apart.speakerDatabase["S2"] == at(25))
        #expect(held.result.segments.map(\.speaker) == ["S1", "S1", "S3"])
    }

    // MARK: The echo rules

    private typealias Judgement = SpeakerCountRescue.EchoJudgement

    @Test("a regrouping that fails an echo rule offers nothing")
    func anEchoRuleFailingOffersNothing() {
        let regrouped = result([("S1", 300, at(0)), ("S2", 60, at(25)), ("E", 200, at(150))])
        // The clustering's echo voices held 100 s of the echo; the regrouping's hold none.
        let verdict = SpeakerCountRescue.judge(regrouped, clusteringPeople: 1,
                                               clusteringEcho: Judgement(clusterIDs: ["X"], coverage: 100)) { _ in .none }
        #expect(!verdict.held.refused.isEmpty)
        #expect(verdict.candidates.isEmpty)
    }

    @Test("a regrouping that fails an echo rule offers nothing, even a voice that would pass them kept apart")
    func anEchoRuleFailingOffersNothingEvenWhenApartPasses() {
        let regrouped = result([("S1", 300, at(0)), ("S2", 60, at(25)), ("E", 200, at(150))])
        let echo = Judgement(clusterIDs: ["E"], coverage: 100)
        // What holds (S2 merged back) keeps less of the echo than the clustering; with S2 apart it keeps all of it.
        let verdict = SpeakerCountRescue.judge(regrouped, clusteringPeople: 1, clusteringEcho: echo) { r in
            Set(r.segments.map(\.speaker)).contains("S2") ? echo : Judgement(clusterIDs: ["E"], coverage: 50)
        }
        #expect(!verdict.held.refused.isEmpty)
        #expect(verdict.candidates.isEmpty)
    }

    @Test("with every echo rule kept, the refusal is offered and the regrouping is not adopted")
    func offeredWhenTheEchoHolds() {
        let regrouped = result([("S1", 300, at(0)), ("S2", 60, at(25)), ("E", 200, at(150))])
        let echo = Judgement(clusterIDs: ["E"], coverage: 100)
        let verdict = SpeakerCountRescue.judge(regrouped, clusteringPeople: 1, clusteringEcho: echo) { _ in echo }
        #expect(!verdict.adopted)
        #expect(verdict.candidates.map(\.voice) == ["S2"])
    }

    @Test("a refusal the echo check calls echo once kept apart is not offered")
    func echoOnceApartIsNotOffered() {
        let regrouped = result([("S1", 300, at(0)), ("S2", 60, at(25)), ("E", 200, at(150))])
        let echo = Judgement(clusterIDs: ["E"], coverage: 100)
        // The regrouping and what holds judged as they are; the voice kept apart (the third judgement) called echo.
        var calls = 0
        let verdict = SpeakerCountRescue.judge(regrouped, clusteringPeople: 1, clusteringEcho: echo) { _ in
            calls += 1
            return calls == 3 ? Judgement(clusterIDs: ["E", "S2"], coverage: 100) : echo
        }
        #expect(!verdict.held.refused.isEmpty)
        #expect(verdict.candidates.isEmpty)
    }

    @Test("a refusal that, kept apart, leaves less of the echo in echo voices is not offered")
    func lessEchoApartIsNotOffered() {
        let regrouped = result([("S1", 300, at(0)), ("S2", 60, at(25)), ("E", 200, at(150))])
        let echo = Judgement(clusterIDs: ["E"], coverage: 100)
        let verdict = SpeakerCountRescue.judge(regrouped, clusteringPeople: 1, clusteringEcho: echo) { r in
            Set(r.segments.map(\.speaker)).contains("S2") ? Judgement(clusterIDs: ["E"], coverage: 50) : echo
        }
        #expect(verdict.candidates.isEmpty)
    }

    @Test("a refusal that, kept apart, hands the echo voices a person's lines is not offered")
    func handedApartIsNotOffered() {
        let regrouped = result([("S1", 300, at(0)), ("S2", 60, at(25)), ("E", 200, at(150))])
        // One line of 30 s: S1's in the clustering, the echo voice's once S2 is kept apart.
        let line = { (cluster: String) in [Judgement.Line(seconds: 30, matched: false, cluster: cluster)] }
        let clustering = Judgement(clusterIDs: ["E"], coverage: 100, lines: line("S1"), speech: ["S1": 300, "E": 200])
        let verdict = SpeakerCountRescue.judge(regrouped, clusteringPeople: 1, clusteringEcho: clustering) { r in
            Set(r.segments.map(\.speaker)).contains("S2")
                ? Judgement(clusterIDs: ["E"], coverage: 100, lines: line("E"), speech: ["E": 200])
                : clustering
        }
        #expect(verdict.candidates.isEmpty)
    }

    @Test("a refusal folded into a voice the echo check calls echo is not offered")
    func intoTheEchoIsNotOffered() {
        let regrouped = result([("S1", 300, at(0)), ("S2", 60, at(25)), ("S3", 100, at(150))])
        // The check calls S1 echo on what holds (not on the regrouping, which would keep it apart first).
        var calls = 0
        let verdict = SpeakerCountRescue.judge(regrouped, clusteringPeople: 1, clusteringEcho: .none) { _ in
            calls += 1
            return calls == 2 ? Judgement(clusterIDs: ["S1"], coverage: 0) : .none
        }
        #expect(!verdict.held.refused.isEmpty)
        #expect(verdict.candidates.isEmpty)
    }
}

// MARK: - The record and the answer

@Suite("RedetectCandidates")
struct RedetectCandidatesTests {
    private func line(_ start: Double, _ end: Double, _ speaker: String, _ source: String = "remote",
                      echo: Bool = false) -> [String: Any] {
        var d: [String: Any] = ["start": start, "end": end, "speaker": speaker, "source": source, "text": "w\(Int(start)) words here"]
        if echo { d["echo"] = true }
        return d
    }

    /// Six remote lines of 10 s: RS1 the first four, RS2 the last two.
    private var segments: [[String: Any]] {
        // Built in steps: Swift 6.3 (CI) times out type-checking the chained form.
        let first: [[String: Any]] = (0..<4).map { line(Double($0) * 10, Double($0) * 10 + 10, "Remote Speaker 1") }
        let second: [[String: Any]] = (4..<6).map { line(Double($0) * 10, Double($0) * 10 + 10, "Remote Speaker 2") }
        return first + second
    }

    private func spans(_ indices: [Int]) -> [RedetectCandidate.Span] {
        indices.map { .init(start: Double($0) * 10, end: Double($0) * 10 + 10) }
    }

    private func json(candidates: [RedetectCandidate], segments: [[String: Any]]? = nil,
                      metadata extra: [String: Any] = [:]) -> [String: Any] {
        var metadata: [String: Any] = ["speaker_count_remote": 4, "speakers_found_remote": 2]
        metadata.merge(extra) { _, new in new }
        RedetectCandidates.write(candidates, track: "remote", into: &metadata)
        return ["segments": segments ?? self.segments, "metadata": metadata]
    }

    private func candidate(_ id: Int = 1, _ indices: [Int] = [2, 3], into: String = "Remote Speaker 1") -> RedetectCandidate {
        RedetectCandidate(id: id, lines: spans(indices), seconds: Double(indices.count) * 10, foldsInto: into, likeness: 0.907)
    }

    @Test("the record round-trips, holds numbers and line times only, and none removes the key")
    func theRecord() throws {
        var metadata: [String: Any] = [:]
        RedetectCandidates.write([candidate()], track: "remote", into: &metadata)
        let entry = try #require((metadata["redetect_candidates_remote"] as? [[String: Any]])?.first)
        #expect(Set(entry.keys) == ["id", "lines", "seconds", "folds_into", "likeness"])
        #expect(RedetectCandidates.read(metadata, track: "remote") == [candidate()])
        #expect(RedetectCandidates.read(metadata, track: "local").isEmpty)
        RedetectCandidates.write([], track: "remote", into: &metadata)
        #expect(metadata["redetect_candidates_remote"] == nil)
    }

    @Test("a damaged entry is skipped, never half read")
    func damagedEntries() {
        let metadata: [String: Any] = ["redetect_candidates_remote": [
            ["id": 1, "lines": [[0, 10], "x"], "folds_into": "Remote Speaker 1"],
            ["id": 2, "lines": [[20, 10]], "folds_into": "Remote Speaker 1"],
            "nonsense",
            ["id": 3, "lines": [[20, 30]], "folds_into": "Remote Speaker 1", "seconds": 10, "likeness": 0.5],
        ]]
        #expect(RedetectCandidates.read(metadata, track: "remote").map(\.id) == [3])
    }

    @Test("lines of one person's voice, with lines of that voice left behind, make a candidate")
    func makes() throws {
        let made = try RedetectCandidates.make(id: 1, lines: spans([2, 3, 4]), likeness: 0.524, in: segments,
                                               track: "remote", echoLabels: []).get()
        #expect(made.foldsInto == "Remote Speaker 1")
        #expect(made.seconds == 30)
        #expect(made.lines == spans([2, 3, 4]))
        #expect(abs(made.likeness - 0.524) < 1e-6)
    }

    @Test("a flagged line, a line nobody's, or a line in an echo voice: not offered")
    func notAPersonsLine() {
        var flagged = segments
        flagged[2]["echo"] = true
        var nobody = segments
        nobody[2]["speaker"] = "Remote Unknown"
        let cases: [([[String: Any]], Set<String>)] = [(flagged, []), (nobody, []), (segments, ["Remote Speaker 1"])]
        for (s, echo) in cases {
            #expect(RedetectCandidates.make(id: 1, lines: spans([2, 3]), likeness: 0.5, in: s, track: "remote",
                                            echoLabels: echo) == .failure(.notAPersonsLine))
        }
    }

    @Test("every line of a label is not another voice: keeping it apart would only rename it")
    func theWholeVoiceIsNotOffered() {
        #expect(RedetectCandidates.make(id: 1, lines: spans([4, 5]), likeness: 0.5, in: segments, track: "remote",
                                        echoLabels: []) == .failure(.wholeVoice))
    }

    @Test("a line that is not on the channel as given, or no line at all: not offered")
    func noLines() {
        #expect(RedetectCandidates.make(id: 1, lines: [], likeness: 0.5, in: segments, track: "remote", echoLabels: [])
                == .failure(.noLines))
        #expect(RedetectCandidates.make(id: 1, lines: [.init(start: 3, end: 7)], likeness: 0.5, in: segments,
                                        track: "remote", echoLabels: []) == .failure(.noLines))
        #expect(RedetectCandidates.make(id: 1, lines: spans([2]), likeness: 0.5, in: segments, track: "local",
                                        echoLabels: []) == .failure(.noLines))
        // The same line twice, or a span two lines answer to: never a guess between them.
        #expect(RedetectCandidates.make(id: 1, lines: spans([2, 2]), likeness: 0.5, in: segments, track: "remote",
                                        echoLabels: []) == .failure(.noLines))
        var twice = segments
        twice.append(line(20, 30, "Remote Speaker 1"))
        #expect(RedetectCandidates.make(id: 1, lines: spans([2]), likeness: 0.5, in: twice, track: "remote",
                                        echoLabels: []) == .failure(.noLines))
    }

    @Test("keep: the lines go to the next free label, the rest untouched, one more found, the candidate answered")
    func keep() throws {
        let other = candidate(2, [0], into: "Remote Speaker 1")
        let (out, result) = RedetectCandidates.keeping(1, lines: spans([2, 3]), track: "remote", in: json(candidates: [candidate(), other]))
        #expect(result == .kept(label: "Remote Speaker 3"))
        let segs = try #require(out["segments"] as? [[String: Any]])
        #expect(segs.map { $0["speaker"] as? String } == ["Remote Speaker 1", "Remote Speaker 1", "Remote Speaker 3",
                                                          "Remote Speaker 3", "Remote Speaker 2", "Remote Speaker 2"])
        let metadata = try #require(out["metadata"] as? [String: Any])
        #expect(metadata["speakers_found_remote"] as? Int == 3)
        #expect(metadata["speaker_count_remote"] as? Int == 4)
        #expect(RedetectCandidates.read(metadata, track: "remote") == [other])
    }

    @Test("the new label is one no line, rename, earlier name or echo record holds")
    func theNewLabelIsFree() {
        let named = json(candidates: [candidate()], metadata: [
            "speaker_names": ["Remote Speaker 3": "Ana"],
            "speaker_names_previous": ["Remote Speaker 5": "Sam"],
        ])
        #expect(RedetectCandidates.newLabel(track: "remote", json: named) == "Remote Speaker 6")
        #expect(RedetectCandidates.newLabel(track: "local", json: named) == "Local Speaker 1")
    }

    @Test("a kept voice takes its lines out of a named speaker: the name stays on the lines left")
    func keepFromANamedSpeaker() throws {
        let renamed = segments.map { s -> [String: Any] in
            var s = s
            if s["speaker"] as? String == "Remote Speaker 1" { s["speaker"] = "Ana" }
            return s
        }
        let (out, result) = RedetectCandidates.keeping(
            1, lines: spans([2, 3]), track: "remote", in: json(candidates: [candidate()], segments: renamed,
                                         metadata: ["speaker_names": ["Remote Speaker 1": "Ana"]]))
        #expect(result == .kept(label: "Remote Speaker 3"))
        let segs = try #require(out["segments"] as? [[String: Any]])
        #expect(segs.prefix(2).allSatisfy { $0["speaker"] as? String == "Ana" })
        #expect(((out["metadata"] as? [String: Any])?["speaker_names"] as? [String: String]) == ["Remote Speaker 1": "Ana"])
    }

    @Test("keep marks the channel's voice prints stale when the recording has any; none, no record made")
    func keepMarksPrintsStale() throws {
        let ref = UUID().uuidString
        let (with, _) = RedetectCandidates.keeping(1, lines: spans([2, 3]), track: "remote", in: json(
            candidates: [candidate()], metadata: ["speaker_recognition": ["ref": ref]]))
        let record = try #require((with["metadata"] as? [String: Any])?["speaker_recognition"] as? [String: Any])
        #expect(record["stale_tracks"] as? [String] == ["remote"])
        #expect(record["ref"] as? String == ref)
        let (without, _) = RedetectCandidates.keeping(1, lines: spans([2, 3]), track: "remote", in: json(candidates: [candidate()]))
        #expect((without["metadata"] as? [String: Any])?["speaker_recognition"] == nil)
    }

    @Test("keep on the remote channel moves the echo record's quote only where the speech clearly went")
    func keepRemapsMatchedRemote() throws {
        // RS1 (40 s) loses 20 s to the new voice: half, so RS1's key has no clear successor and is dropped;
        // RS2 keeps all its speech and its key.
        let echo: [[String: Any]] = [["track": "local", "label": "Local Speaker 2", "verdict": "echo",
                                      "matched_remote": ["Remote Speaker 1": 12.0, "Remote Speaker 2": 4.0]]]
        let (out, _) = RedetectCandidates.keeping(1, lines: spans([2, 3]), track: "remote", in: json(
            candidates: [candidate()], metadata: ["echo_clusters": echo, "echo_matched_remote_current": true]))
        let entry = try #require(((out["metadata"] as? [String: Any])?["echo_clusters"] as? [[String: Any]])?.first)
        #expect(entry["matched_remote"] as? [String: Double] == ["Remote Speaker 2": 4.0])
        // A keep that takes a quarter: RS1 keeps 3 of 4 lines, more than half and nobody else a quarter.
        let (small, _) = RedetectCandidates.keeping(1, lines: spans([3]), track: "remote", in: json(
            candidates: [candidate(1, [3])], metadata: ["echo_clusters": echo, "echo_matched_remote_current": true]))
        let kept = try #require(((small["metadata"] as? [String: Any])?["echo_clusters"] as? [[String: Any]])?.first)
        #expect(kept["matched_remote"] as? [String: Double] == ["Remote Speaker 2": 4.0])
        let (tiny, _) = RedetectCandidates.keeping(1, lines: spans([3]), track: "remote", in: json(
            candidates: [candidate(1, [3])],
            segments: (0..<8).map { line(Double($0) * 10, Double($0) * 10 + 10, "Remote Speaker 1") }
                + [line(80, 90, "Remote Speaker 2")],
            metadata: ["echo_clusters": echo, "echo_matched_remote_current": true]))
        let follows = try #require(((tiny["metadata"] as? [String: Any])?["echo_clusters"] as? [[String: Any]])?.first)
        #expect(follows["matched_remote"] as? [String: Double] == ["Remote Speaker 1": 12.0, "Remote Speaker 2": 4.0])
    }

    @Test("a transcript changed since the re-detect: nothing moves, the candidate is dropped")
    func stale() throws {
        var moved = segments
        moved[2]["start"] = 21.5
        var flagged = segments
        flagged[3]["echo"] = true
        for s in [moved, flagged] {
            let input = json(candidates: [candidate()], segments: s)
            let (out, result) = RedetectCandidates.keeping(1, lines: spans([2, 3]), track: "remote", in: input)
            #expect(result == .stale)
            #expect((out["segments"] as? [[String: Any]])?.map { $0["speaker"] as? String } == s.map { $0["speaker"] as? String })
            let metadata = try #require(out["metadata"] as? [String: Any])
            #expect(metadata["redetect_candidates_remote"] == nil)
            #expect(metadata["speakers_found_remote"] as? Int == 2)
        }
    }

    @Test("a line of the echo voice refuses the keep on the mic channel")
    func echoVoiceLineRefusesTheKeep() {
        let mic = (0..<4).map { line(Double($0) * 10, Double($0) * 10 + 10, $0 < 2 ? "Local Speaker 1" : "Local Speaker 2", "local") }
        var metadata: [String: Any] = ["echo_clusters": [["track": "local", "label": "Local Speaker 2", "verdict": "echo"]]]
        RedetectCandidates.write([RedetectCandidate(id: 1, lines: spans([1, 2]), seconds: 20, foldsInto: "Local Speaker 1", likeness: 0.5)],
                                 track: "local", into: &metadata)
        let (_, result) = RedetectCandidates.keeping(1, lines: spans([1, 2]), track: "local", in: ["segments": mic, "metadata": metadata])
        #expect(result == .stale)
    }

    @Test("a candidate not on record is gone; leave merged takes only that one out")
    func goneAndDecline() throws {
        let input = json(candidates: [candidate(1), candidate(2, [0])])
        #expect(RedetectCandidates.keeping(9, lines: spans([2, 3]), track: "remote", in: input).result == .gone)
        let out = RedetectCandidates.declining(1, lines: spans([2, 3]), track: "remote", in: input)
        let metadata = try #require(out["metadata"] as? [String: Any])
        #expect(RedetectCandidates.read(metadata, track: "remote").map(\.id) == [2])
        #expect((out["segments"] as? [[String: Any]])?.count == 6)
    }

    @Test("the offer says where the lines are now, by the label they carry (a name after a Save)")
    func offers() throws {
        var renamed = segments
        for i in 0..<4 { renamed[i]["speaker"] = "Ana" }
        let offers = RedetectCandidates.offers(json: json(candidates: [candidate(), candidate(2, [0, 9])], segments: renamed))
        let offer = try #require(offers["remote"]?.first)
        #expect(offers["remote"]?.count == 1, "a candidate whose lines are gone is not offered")
        #expect(offer.mostlyIn == "Ana")
        #expect(offer.samples.count == 2)
        #expect(Set(offer.samples.map(\.text)) == ["w20 words here", "w30 words here"])
    }

    @Test("the copy says looks like, never is")
    func copy() {
        #expect(RedetectCandidates.title(seconds: 59.4, mostlyIn: "Ana") == "Possible extra voice — 59 s, mostly in Ana")
        let text = RedetectCandidates.explanation(mostlyIn: "Ana")
        #expect(text.contains("looks like"))
        #expect(!text.contains(" is someone"))
        #expect(RedetectCandidates.keepTitle == "Keep as a separate speaker")
        #expect(RedetectCandidates.declineTitle == "Leave merged")
    }

    @Test("keep and leave merged on disk go through the transcript's lock and write once; nothing on record, no write")
    func onDisk() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("candidates-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("t.json")
        try JSONSerialization.data(withJSONObject: json(candidates: [candidate(), candidate(2, [0])])).write(to: url)
        // Every `TranscriptWrites.exclusive` on this file is told after its lock is released.
        let seen = LockedBox(0)
        let token = TranscriptWrites.addObserver { written in if written == url { seen.with { $0 += 1 } } }
        defer { TranscriptWrites.removeObserver(token) }
        func modified() throws -> Date? { try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date }
        #expect(try RedetectCandidates.keep(1, lines: spans([2, 3]), track: "remote", transcript: url) == .kept(label: "Remote Speaker 3"))
        #expect(seen.value == 1)
        try RedetectCandidates.decline(2, lines: spans([0]), track: "remote", transcript: url)
        #expect(seen.value == 2)
        let written = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let metadata = try #require(written["metadata"] as? [String: Any])
        #expect(metadata["redetect_candidates_remote"] == nil)
        #expect(metadata["speakers_found_remote"] as? Int == 3)
        // Gone: asked under the lock, nothing written.
        let before = try modified()
        let bytes = try Data(contentsOf: url)
        #expect(try RedetectCandidates.keep(1, lines: spans([2, 3]), track: "remote", transcript: url) == .gone)
        try RedetectCandidates.decline(2, lines: spans([0]), track: "remote", transcript: url)
        #expect(seen.value == 4)
        #expect(try Data(contentsOf: url) == bytes && (try modified()) == before)
        // A record with another candidate under the number: a Leave merged for the old one writes nothing.
        try JSONSerialization.data(withJSONObject: json(candidates: [candidate(1, [0])])).write(to: url)
        let other = try Data(contentsOf: url)
        try RedetectCandidates.decline(1, lines: spans([2, 3]), track: "remote", transcript: url)
        #expect(try Data(contentsOf: url) == other)
    }

    // MARK: Review fixes

    @Test("lines taking part of one speaker and all of another are not another voice: keeping them would erase a speaker")
    func takingAllOfAnotherLabelIsNotOffered() throws {
        // RS1 50 s (lines 0-4), RS2 20 s (lines 5-6). Lines 1-3 and 5-6: mostly RS1's, which keeps lines 0 and 4,
        // and every line of RS2's.
        let rs1: [[String: Any]] = (0..<5).map { line(Double($0) * 10, Double($0) * 10 + 10, "Remote Speaker 1") }
        let rs2: [[String: Any]] = (5..<7).map { line(Double($0) * 10, Double($0) * 10 + 10, "Remote Speaker 2") }
        let segs = rs1 + rs2
        let big = RedetectCandidate(id: 1, lines: spans([1, 2, 3, 5, 6]), seconds: 50, foldsInto: "Remote Speaker 1", likeness: 0.6)
        #expect(RedetectCandidates.make(id: 1, lines: big.lines, likeness: 0.6, in: segs, track: "remote", echoLabels: [])
                == .failure(.wholeVoice))
        // On record anyway (an older build's): the keep refuses, names who would be left with nothing, moves nothing.
        let (out, result) = RedetectCandidates.keeping(1, lines: big.lines, track: "remote", in: json(candidates: [big], segments: segs))
        #expect(result == .wouldEmpty(label: "Remote Speaker 2"))
        #expect((out["segments"] as? [[String: Any]])?.map { $0["speaker"] as? String } == segs.map { $0["speaker"] as? String })
        #expect((out["metadata"] as? [String: Any])?["speakers_found_remote"] as? Int == 2)
        #expect((out["metadata"] as? [String: Any])?["redetect_candidates_remote"] == nil)
    }

    @Test("two voices from one speaker that together take all of it: the second is not offered, and its keep says why")
    func twoThatTogetherEmptyALabel() throws {
        // RS1 holds lines 0-3. One candidate takes 0-1, another 2-3: each alone leaves lines, both leave none.
        #expect(RedetectCandidates.make(id: 2, lines: spans([2, 3]), likeness: 0.6, in: segments, track: "remote",
                                        echoLabels: [], alsoTaken: [0, 1]) == .failure(.wholeVoice))
        #expect((try? RedetectCandidates.make(id: 2, lines: spans([2, 3]), likeness: 0.6, in: segments, track: "remote",
                                              echoLabels: [], alsoTaken: [0]).get()) != nil)
        let first = candidate(1, [0, 1]), second = candidate(2, [2, 3])
        let (afterFirst, kept) = RedetectCandidates.keeping(1, lines: first.lines, track: "remote",
                                                            in: json(candidates: [first, second]))
        #expect(kept == .kept(label: "Remote Speaker 3"))
        let (_, refused) = RedetectCandidates.keeping(2, lines: second.lines, track: "remote", in: afterFirst)
        #expect(refused == .wouldEmpty(label: "Remote Speaker 1"))
        #expect(RedetectCandidates.wouldEmptyNotice(name: "Ana").contains("no lines for Ana"))
    }

    @Test("a candidate on record with other lines under the same number is another one: gone, nothing moves")
    func idsRestartSoLinesMustMatch() throws {
        // The dialog offered #1 = lines 2-3; a re-detect since wrote another #1 = line 0.
        let input = json(candidates: [candidate(1, [0])])
        let (out, result) = RedetectCandidates.keeping(1, lines: spans([2, 3]), track: "remote", in: input)
        #expect(result == .gone)
        #expect(RedetectCandidates.read(out["metadata"] as? [String: Any] ?? [:], track: "remote").map(\.lines) == [spans([0])])
        let declined = RedetectCandidates.declining(1, lines: spans([2, 3]), track: "remote", in: input)
        #expect(RedetectCandidates.read(declined["metadata"] as? [String: Any] ?? [:], track: "remote").count == 1)
    }

    @Test("a keep past the people stated raises the stated count: the user's keep says who was there")
    func keepPastTheStatedCount() throws {
        let (out, _) = RedetectCandidates.keeping(1, lines: spans([2, 3]), track: "remote", in: json(
            candidates: [candidate()], metadata: ["speaker_count_remote": 2, "speakers_found_remote": 2]))
        let metadata = try #require(out["metadata"] as? [String: Any])
        #expect(metadata["speakers_found_remote"] as? Int == 3)
        #expect(metadata["speaker_count_remote"] as? Int == 3)
        let outcome = TranscriptRediarizer.Outcome(speakerCount: 2, segmentsRelabeled: 0, echoClusters: 0, echoFlagged: 0)
        var stated = outcome
        stated.statedCount = 2
        #expect(stated.keepingOneMoreVoice().statedCount == 3)
        stated.statedCount = 4
        #expect(stated.keepingOneMoreVoice().statedCount == 4)
    }

    @Test("found counts the people the move made, not one more: two rows saved under one name stay as found")
    func foundCountsThePeopleMade() throws {
        // Saved: RS1 and RS2 both named Ana: one label on the lines, two people found.
        var named = segments
        for i in 0..<6 { named[i]["speaker"] = "Ana" }
        let (out, result) = RedetectCandidates.keeping(1, lines: spans([2, 3]), track: "remote", in: json(
            candidates: [candidate(1, [2, 3], into: "Ana")], segments: named,
            metadata: ["speaker_names": ["Remote Speaker 1": "Ana", "Remote Speaker 2": "Ana"]]))
        #expect(result == .kept(label: "Remote Speaker 3"))
        #expect((out["metadata"] as? [String: Any])?["speakers_found_remote"] as? Int == 3)
    }

    @Test("keep after a Save: names on the lines, the new label free of them, matched_remote follows the speech")
    func keepAfterASave() throws {
        // Saved: RS1 = Ana (lines 0-3), RS2 = Ben (lines 4-5); the echo record still keys the pipeline labels.
        var named = segments
        for i in 0..<4 { named[i]["speaker"] = "Ana" }
        for i in 4..<6 { named[i]["speaker"] = "Ben" }
        let echo: [[String: Any]] = [["track": "local", "label": "Local Speaker 2", "verdict": "echo",
                                      "matched_remote": ["Remote Speaker 1": 12.0, "Remote Speaker 2": 4.0]]]
        let (out, result) = RedetectCandidates.keeping(1, lines: spans([3]), track: "remote", in: json(
            candidates: [candidate(1, [3], into: "Ana")], segments: named,
            metadata: ["speaker_names": ["Remote Speaker 1": "Ana", "Remote Speaker 2": "Ben"],
                       "echo_clusters": echo, "echo_matched_remote_current": true]))
        #expect(result == .kept(label: "Remote Speaker 3"))
        let segs = try #require(out["segments"] as? [[String: Any]])
        #expect(segs.map { $0["speaker"] as? String } == ["Ana", "Ana", "Ana", "Remote Speaker 3", "Ben", "Ben"])
        let metadata = try #require(out["metadata"] as? [String: Any])
        #expect(metadata["speaker_names"] as? [String: String] == ["Remote Speaker 1": "Ana", "Remote Speaker 2": "Ben"])
        // As a re-detect does (#270): each quote follows its speaker's lines, under the label they carry now (the
        // name). Ben keeps all of his; the new voice took a quarter of Ana's, so hers has no clear successor.
        let entry = try #require((metadata["echo_clusters"] as? [[String: Any]])?.first)
        #expect(entry["matched_remote"] as? [String: Double] == ["Ben": 4.0])
        // Ana keeping more than three quarters: her quote follows her name.
        var longer = named
        longer.insert(contentsOf: (6..<10).map { line(Double($0) * 10, Double($0) * 10 + 10, "Ana") }, at: 4)
        let (more, _) = RedetectCandidates.keeping(1, lines: spans([3]), track: "remote", in: json(
            candidates: [candidate(1, [3], into: "Ana")], segments: longer,
            metadata: ["speaker_names": ["Remote Speaker 1": "Ana", "Remote Speaker 2": "Ben"],
                       "echo_clusters": echo, "echo_matched_remote_current": true]))
        let follows = try #require(((more["metadata"] as? [String: Any])?["echo_clusters"] as? [[String: Any]])?.first)
        #expect(follows["matched_remote"] as? [String: Double] == ["Ana": 12.0, "Ben": 4.0])
        #expect(metadata["speakers_found_remote"] as? Int == 3)
    }

    @Test("offers work the audio layout out once for every candidate: each its own samples")
    func offersSampleEachGroup() throws {
        let groups = TranscriptRenamer.samples(ofGroups: [[2, 3], [0], []], json: json(candidates: []), maxSamples: 3)
        #expect(groups.count == 3)
        #expect(Set(groups[0].map(\.text)) == ["w20 words here", "w30 words here"])
        #expect(groups[1].map(\.text) == ["w0 words here"])
        #expect(groups[2].isEmpty)
        #expect(TranscriptRenamer.samples(ofGroups: [], json: json(candidates: []), maxSamples: 3).isEmpty)
    }
}

// MARK: - Re-detect: what it refused is offered, then answered

@Suite(.serialized)
struct RedetectCandidatesFlowTests {
    typealias Line = TranscriptRediarizerEchoGuardTests.Line
    typealias Fake = RedetectStatedCountTests.RegroupingDiarizer
    static let remote = RedetectStatedCountTests.remote
    static func vector(_ k: Int) -> [Float] { RedetectStatedCountTests.vector(k) }
    static func turns(_ lines: [Line], _ speaker: String) -> [DiarizedSegment] { RedetectStatedCountTests.turns(lines, speaker) }

    /// A vector at `cosine` to one-hot `k`, its rest on axis `rest`: unlike every other one-hot vector.
    static func like(_ k: Int, cosine: Float, rest: Int) -> [Float] {
        (0..<6).map { $0 == k ? cosine : ($0 == rest ? (1 - cosine * cosine).squareRoot() : 0) }
    }

    private func makeRecording(segments: [[String: Any]]) throws -> (transcript: URL, cleanup: () -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("redetect-candidates-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        let files = [dir.appendingPathComponent("call-0_mic.wav"), dir.appendingPathComponent("call-1.wav")]
        for file in files {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000)!
            buffer.frameLength = 16000
            try AVAudioFile(forWriting: file, settings: format.settings).write(from: buffer)
        }
        let metadata: [String: Any] = ["audio_paths": files.map(\.path), "chunk_durations": [1.0, 1.0]]
        let transcript = dir.appendingPathComponent("t.json")
        try JSONSerialization.data(withJSONObject: ["metadata": metadata, "segments": segments]).write(to: transcript)
        return (transcript, { try? FileManager.default.removeItem(at: dir) })
    }

    /// The lines candidate `id` of the remote channel has on record, as the dialog's offer carries them.
    private func lines(_ t: URL, _ id: Int) throws -> [RedetectCandidate.Span] {
        try #require(RedetectCandidates.read(try read(t).metadata, track: "remote").first { $0.id == id }).lines
    }

    private func read(_ t: URL) throws -> (segments: [[String: Any]], metadata: [String: Any]) {
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: t)) as? [String: Any])
        return (try #require(json["segments"] as? [[String: Any]]), try #require(json["metadata"] as? [String: Any]))
    }

    private func labels(_ segments: [[String: Any]], _ source: String) -> [String] {
        segments.filter { $0["source"] as? String == source }.compactMap { $0["speaker"] as? String }
    }

    private func redetect(_ t: URL, _ source: String = "remote", at count: Int, with d: any DiarizationProvider,
                          cache: SpeakerAnalysisCache = SpeakerAnalysisCache()) async throws -> TranscriptRediarizer.Outcome {
        try await TranscriptRediarizer.rediarize(transcript: t, source: source, speakerCount: count, diarizer: d, speakerAnalysis: cache)
    }

    /// The call that started this: four stated, two found; the regrouping finds two more, at 0.907 and
    /// 0.524 to the voices they were split from. Neither is adopted, both are offered.
    static var theCall: Fake {
        let two = RedetectStatedCountTests.two
        let four = DiarizationResult(
            segments: turns(Array(remote[0..<3]), "A") + turns(Array(remote[3..<5]), "C")
                + turns([remote[5]], "B") + turns([remote[6]], "D") + turns([remote[7]], "B"),
            speakerDatabase: ["A": vector(0), "B": vector(1), "C": like(0, cosine: 0.907, rest: 2), "D": like(1, cosine: 0.524, rest: 3)])
        return Fake(upTo: [4: two], exactly: [4: four])
    }

    @Test("the voices refused for likeness are recorded with the re-detect, never adopted, and without a vector")
    func refusedVoicesAreOffered() async throws {
        let (t, cleanup) = try makeRecording(segments: Self.remote.map { TranscriptRediarizerEchoGuardTests.segment($0, "Remote Speaker 1", "remote") })
        defer { cleanup() }
        let outcome = try await redetect(t, at: 4, with: Self.theCall)
        #expect(outcome.speakerCount == 2)
        let (segments, metadata) = try read(t)
        #expect(Set(labels(segments, "remote")).count == 2)
        let candidates = RedetectCandidates.read(metadata, track: "remote")
        #expect(candidates.map(\.id) == [1, 2])
        // C (lines 3-4) at 0.907 to A, D (line 6) at 0.524 to B; each mostly in the voice it was folded into.
        let c = try #require(candidates.first { $0.lines.count == 2 })
        let d = try #require(candidates.first { $0.lines.count == 1 })
        #expect(c.lines.map(\.start) == [Self.remote[3].start, Self.remote[4].start])
        #expect(abs(c.likeness - 0.907) < 0.001 && abs(d.likeness - 0.524) < 0.001)
        #expect(c.seconds == 60 && d.seconds == 30)
        #expect(c.foldsInto == labels(segments, "remote")[0] && d.foldsInto == labels(segments, "remote")[6])
        // Numbers and line times only: no list of floats longer than a line's two times anywhere in the record.
        let raw = try #require(metadata["redetect_candidates_remote"] as? [[String: Any]])
        for entry in raw {
            for (_, value) in entry { #expect(!((value as? [Any])?.contains { ($0 as? [Any])?.count ?? 0 > 2 } ?? false)) }
            #expect((entry["lines"] as? [[Double]])?.allSatisfy { $0.count == 2 } == true)
        }
    }

    @Test("both kept: four speakers, each candidate answered, the shortfall gone")
    func keepingBoth() async throws {
        let (t, cleanup) = try makeRecording(segments: Self.remote.map { TranscriptRediarizerEchoGuardTests.segment($0, "Remote Speaker 1", "remote") })
        defer { cleanup() }
        _ = try await redetect(t, at: 4, with: Self.theCall)
        #expect(try RedetectCandidates.keep(1, lines: lines(t, 1), track: "remote", transcript: t) == .kept(label: "Remote Speaker 3"))
        #expect(try RedetectCandidates.keep(2, lines: lines(t, 2), track: "remote", transcript: t) == .kept(label: "Remote Speaker 4"))
        let (segments, metadata) = try read(t)
        let remote = labels(segments, "remote")
        #expect(Set(remote).count == 4)
        #expect(remote[3] == remote[4] && remote[3] != remote[0] && remote[6] != remote[5] && remote[6] != remote[3])
        #expect(metadata["speakers_found_remote"] as? Int == 4)
        #expect(metadata["redetect_candidates_remote"] == nil)
        let findings = EchoNotice.Findings(metadata: metadata)
        #expect(findings.redetectShortfall(on: "remote") == nil)
    }

    @Test("a later re-detect of the channel replaces what was offered")
    func aLaterRedetectReplaces() async throws {
        let (t, cleanup) = try makeRecording(segments: Self.remote.map { TranscriptRediarizerEchoGuardTests.segment($0, "Remote Speaker 1", "remote") })
        defer { cleanup() }
        _ = try await redetect(t, at: 4, with: Self.theCall)
        #expect(!RedetectCandidates.read(try read(t).metadata, track: "remote").isEmpty)
        // At 2 the clustering meets the count: no regrouping, nothing offered.
        _ = try await redetect(t, at: 2, with: Fake(upTo: [2: RedetectStatedCountTests.two]))
        #expect(try read(t).metadata["redetect_candidates_remote"] == nil)
    }

    @Test("a voice that only splits the voices found is offered too: the user, not the limit, says it is no one")
    func identicalSplitsAreOffered() async throws {
        let (t, cleanup) = try makeRecording(segments: Self.remote.map { TranscriptRediarizerEchoGuardTests.segment($0, "Remote Speaker 1", "remote") })
        defer { cleanup() }
        let d = Fake(upTo: [4: RedetectStatedCountTests.two],
                     exactly: [4: RedetectStatedCountTests.four(c: RedetectStatedCountTests.near(0), d: RedetectStatedCountTests.near(0))])
        _ = try await redetect(t, at: 4, with: d)
        let (segments, metadata) = try read(t)
        // D (line 5) folded into C, then A (lines 0-2) into C: both offered, out of the first voice.
        let candidates = RedetectCandidates.read(metadata, track: "remote")
        #expect(candidates.map { $0.lines.map(\.start) } == [[Self.remote[5].start], Self.remote[0..<3].map(\.start)])
        #expect(Set(candidates.map(\.foldsInto)) == [labels(segments, "remote")[0]])
    }

    @Test("two voices that together would take every line of the speaker they were folded into: only the first is offered")
    func aPairThatWouldEmptyASpeaker() async throws {
        let (t, cleanup) = try makeRecording(segments: Self.remote.map { TranscriptRediarizerEchoGuardTests.segment($0, "Remote Speaker 1", "remote") })
        defer { cleanup() }
        // The clustering (kept: nothing more holds) puts lines 0-5 in one row. Regrouped at 4: A lines 0-2, D lines
        // 3-5, B 6-7, and C 120 s of turns past every line. A and D are folded into C for likeness: each alone
        // leaves the row lines, together they take all six.
        let past = (0..<4).map { i in DiarizedSegment(start: 400 + Double(i) * 32, end: 430 + Double(i) * 32, speaker: "C") }
        let regrouped = DiarizationResult(
            segments: Self.turns(Array(Self.remote[0..<3]), "A") + Self.turns(Array(Self.remote[3..<6]), "D")
                + Self.turns(Array(Self.remote[6..<8]), "B") + past,
            speakerDatabase: ["A": Self.like(2, cosine: 0.9, rest: 3), "D": Self.like(2, cosine: 0.9, rest: 4),
                              "C": Self.vector(2), "B": Self.vector(1)])
        _ = try await redetect(t, at: 4, with: Fake(upTo: [4: RedetectStatedCountTests.two], exactly: [4: regrouped]))
        let candidates = RedetectCandidates.read(try read(t).metadata, track: "remote")
        #expect(candidates.count == 1)
        #expect(candidates.first?.lines.map(\.start) == Self.remote[0..<3].map(\.start))
    }

    @Test("on the mic channel a person refused for likeness is offered, and no line of the echo is in it")
    func theMicChannel() async throws {
        let voices = TranscriptRediarizerEchoGuardTests.TwoVoices()
        // Ana speaks more, so Ben is the one folded into her.
        let ana = Array(voices.own[0..<6]), ben = Array(voices.own[6..<10])
        let (t, cleanup) = try makeRecording(segments: voices.segments(own: "Local Speaker 1", bleed: "Local Speaker 2"))
        defer { cleanup() }
        let wider = DiarizationResult(
            segments: Self.turns(voices.own, "S1") + Self.turns(voices.far + voices.residue, "S2"),
            speakerDatabase: ["S1": Self.vector(0), "S2": Self.vector(1)])
        let regrouped = DiarizationResult(
            segments: Self.turns(ana, "S1") + Self.turns(ben, "S2") + Self.turns(voices.far + voices.residue, "S3"),
            speakerDatabase: ["S1": Self.vector(0), "S2": Self.like(0, cosine: 0.6, rest: 2), "S3": Self.vector(1)])
        _ = try await redetect(t, "local", at: 2, with: Fake(upTo: [3: wider], exactly: [3: regrouped]))
        let candidate = try #require(RedetectCandidates.read(try read(t).metadata, track: "local").first)
        #expect(candidate.lines.map(\.start) == ben.map(\.start))
        #expect(try RedetectCandidates.keep(candidate.id, lines: candidate.lines, track: "local", transcript: t) == .kept(label: "Local Speaker 3"))
        let after = try read(t).segments
        let farLines = after.filter { s in s["source"] as? String == "local" && voices.far.contains { $0.start == s["start"] as? Double } }
        #expect(!farLines.contains { $0["speaker"] as? String == "Local Speaker 3" })
    }

    @Test("a person who sounds like the echo voice is folded into it and never offered out of it")
    func nothingOutOfTheEcho() async throws {
        let voices = TranscriptRediarizerEchoGuardTests.TwoVoices()
        let ana = Array(voices.own[0..<5]), ben = Array(voices.own[5..<10])
        let (t, cleanup) = try makeRecording(segments: voices.segments(own: "Local Speaker 1", bleed: "Local Speaker 2"))
        defer { cleanup() }
        let wider = DiarizationResult(
            segments: Self.turns(voices.own, "S1") + Self.turns(voices.far + voices.residue, "S2"),
            speakerDatabase: ["S1": Self.vector(0), "S2": Self.vector(1)])
        let regrouped = DiarizationResult(
            segments: Self.turns(ana, "S1") + Self.turns(ben, "S3") + Self.turns(voices.far + voices.residue, "S2"),
            speakerDatabase: ["S1": Self.vector(0), "S2": RedetectStatedCountTests.near(0), "S3": Self.vector(2)])
        _ = try await redetect(t, "local", at: 2, with: Fake(upTo: [3: wider], exactly: [3: regrouped]))
        #expect(try read(t).metadata["redetect_candidates_local"] == nil)
    }
}
