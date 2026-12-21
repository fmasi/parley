import AVFoundation
import Foundation
import Testing
@testable import TranscriberCore

// #407: Re-detect at a stated count gave back fewer speakers, silently (4 asked, 2 returned).
//
// FluidAudio takes a stated count as `clustering.maxSpeakers`: a ceiling. VBx found 2 voices, 2 is
// within [1, 4], and nothing asked it for more. Only `numSpeakers` (min = max = N) makes it regroup
// the embeddings it already has into N (K-Means). A regrouping can split one voice as readily as it
// finds a quiet one, so what it gives is kept only where it holds: each voice with enough speech and
// unlike every other. When the count still falls short, the result says so, in the transcript and
// under the row. Every fixture here is procedural: made-up words and vectors, no recording.

// MARK: - The rule: which voices of a regrouping hold

@Suite("SpeakerCountRescue")
struct SpeakerCountRescueTests {
    private func seg(_ start: Double, _ end: Double, _ speaker: String) -> DiarizedSegment {
        DiarizedSegment(start: start, end: end, speaker: speaker)
    }

    /// A 2-D vector at an angle: cosine similarity is the cosine of the angle between two of them.
    private func at(_ degrees: Double) -> [Float] {
        let r = degrees * .pi / 180
        return [Float(Foundation.cos(r)), Float(Foundation.sin(r))]
    }

    private func speakers(_ result: DiarizationResult) -> Set<String> { Set(result.segments.map(\.speaker)) }

    /// One turn per cluster, `seconds` long, one after another.
    private func result(_ clusters: [(String, Double, [Float]?)]) -> DiarizationResult {
        var t = 0.0
        var segments: [DiarizedSegment] = []
        var database: [String: [Float]] = [:]
        for (label, seconds, vector) in clusters {
            segments.append(seg(t, t + seconds, label))
            t += seconds
            if let vector { database[label] = vector }
        }
        return DiarizationResult(segments: segments, speakerDatabase: database)
    }

    @Test("the floor and the likeness a voice must clear are pinned")
    func theThresholdsArePinned() {
        // Measured on AMI ES2004a (docs/parameters.md): a regrouping's splits of one voice sat at 0.45
        // and above, different people at 0.40 and below; the shortest real voice it found held 21 s.
        #expect(SpeakerCountRescue.minimumSpeechSeconds == 20)
        #expect(SpeakerCountRescue.maximumSimilarity == 0.4)
    }

    @Test("distinct voices with enough speech all hold")
    func distinctVoicesHold() {
        let r = result([("S1", 300, at(0)), ("S2", 200, at(90)), ("S3", 60, at(180)), ("S4", 25, at(270))])
        let held = SpeakerCountRescue.distinctVoices(in: r)
        #expect(held.people == 4)
        #expect(held.mergedBack == 0)
        #expect(speakers(held.result) == ["S1", "S2", "S3", "S4"])
    }

    @Test("a voice split in two goes back together, into the part with more speech")
    func aSplitVoiceIsMergedBack() {
        // S3 is S1 again (15 degrees), S4 is S2 again (10 degrees).
        let r = result([("S1", 200, at(0)), ("S2", 150, at(90)), ("S3", 80, at(15)), ("S4", 60, at(100))])
        let held = SpeakerCountRescue.distinctVoices(in: r)
        #expect(held.people == 2)
        #expect(held.mergedBack == 2)
        #expect(speakers(held.result) == ["S1", "S2"])
        // Every turn kept, only relabelled.
        #expect(held.result.segments.count == 4)
        #expect(held.result.segments.map(\.start) == r.segments.map(\.start))
        #expect(held.result.segments[2].speaker == "S1" && held.result.segments[3].speaker == "S2")
        #expect(Set(held.result.speakerDatabase.keys) == ["S1", "S2"])
        #expect(!SpeakerCountRescue.adopt(held, over: 2))
    }

    @Test("a voice under the floor joins the voice it sounds most like, however distinct")
    func tooLittleSpeechIsMergedIntoTheNearest() {
        // S3: 19 s, opposite S1, at right angles to S2: S2 is the nearer.
        let short = SpeakerCountRescue.distinctVoices(in: result([("S1", 200, at(0)), ("S2", 100, at(90)), ("S3", 19, at(180))]))
        #expect(short.people == 2)
        #expect(short.result.segments[2].speaker == "S2")
        // 20 s is enough.
        let enough = SpeakerCountRescue.distinctVoices(in: result([("S1", 200, at(0)), ("S2", 100, at(90)), ("S3", 20, at(180))]))
        #expect(enough.people == 3)
    }

    @Test("just under the likeness limit two voices are two people; just over, one")
    func theLikenessLimit() {
        let apart = acos(0.39) * 180 / .pi, close = acos(0.41) * 180 / .pi
        #expect(SpeakerCountRescue.distinctVoices(in: result([("S1", 200, at(0)), ("S2", 100, at(apart))])).people == 2)
        let merged = SpeakerCountRescue.distinctVoices(in: result([("S1", 200, at(0)), ("S2", 100, at(close))]))
        #expect(merged.people == 1)
        #expect(speakers(merged.result) == ["S1"])
    }

    @Test("a voice with no vector cannot be told apart: it joins the one with the most speech")
    func noVectorIsNoVoice() {
        let held = SpeakerCountRescue.distinctVoices(in: result([("S1", 100, at(0)), ("S2", 300, at(90)), ("S3", 80, nil)]))
        #expect(held.people == 2)
        #expect(held.result.segments[2].speaker == "S2")
        // A vector of zeros has no direction either.
        let zero = SpeakerCountRescue.distinctVoices(in: result([("S1", 100, at(0)), ("S2", 300, at(90)), ("S3", 80, [0, 0])]))
        #expect(zero.people == 2)
    }

    @Test("an echo voice is never merged, never merged into, and is nobody")
    func keptClustersStayApart() {
        // E sounds like S1 (5 degrees) but is the other side through the speakers. S3 (10 s) is nearest E.
        let r = result([("S1", 200, at(0)), ("E", 100, at(5)), ("S2", 100, at(90)), ("S3", 10, at(8))])
        let held = SpeakerCountRescue.distinctVoices(in: r, keeping: ["E"])
        #expect(held.people == 2)
        #expect(held.result.segments[1].speaker == "E")
        #expect(held.result.segments[3].speaker == "S1")
        #expect(held.result.speakerDatabase["E"] != nil)
        #expect(SpeakerCountRescue.people(in: r, keeping: ["E"]) == 3)
    }

    @Test("a regrouping is used only when it holds more people than the clustering found")
    func adoptedOnlyForMorePeople() {
        // S4 is S1 split off; S3 is a quiet voice of its own.
        let r = result([("S1", 200, at(0)), ("S2", 150, at(90)), ("S3", 40, at(200)), ("S4", 50, at(12))])
        let held = SpeakerCountRescue.distinctVoices(in: r)
        #expect(held.people == 3)
        #expect(SpeakerCountRescue.adopt(held, over: 2))
        #expect(!SpeakerCountRescue.adopt(held, over: 3))
    }

    @Test("the same regrouping gives the same voices every time")
    func deterministic() {
        // A chain: S2 is like S1 and like S3; S3 is like nobody else.
        let r = result([("S1", 100, at(0)), ("S2", 50, at(30)), ("S3", 50, at(60)), ("S4", 30, at(180))])
        let first = SpeakerCountRescue.distinctVoices(in: r)
        for _ in 0..<5 {
            #expect(SpeakerCountRescue.distinctVoices(in: r).result.segments.map(\.speaker) == first.result.segments.map(\.speaker))
        }
        #expect(first.people == 2)
    }

    @Test func nothingToJudge() {
        let held = SpeakerCountRescue.distinctVoices(in: DiarizationResult(segments: [], speakerDatabase: [:]))
        #expect(held.people == 0 && held.mergedBack == 0)
        let one = SpeakerCountRescue.distinctVoices(in: result([("S1", 5, at(0))]))
        #expect(one.people == 1, "a single voice is a person, however short")
    }
}

// MARK: - Re-detect: regroup, keep what holds, say what is missing

@Suite(.serialized)
struct RedetectStatedCountTests {
    typealias Line = TranscriptRediarizerEchoGuardTests.Line

    /// A diarizer that keeps its analysis and can regroup it at an exact count, answering from scripts.
    final class RegroupingDiarizer: SpeakerAnalysisReusing, ExactCountClustering, @unchecked Sendable {
        private let lock = NSLock()
        private var log: [String] = []
        let upTo: [Int: DiarizationResult]
        let exactly: [Int: DiarizationResult]
        var failExactly = false
        var cancelExactly = false
        init(upTo: [Int: DiarizationResult], exactly: [Int: DiarizationResult] = [:]) {
            self.upTo = upTo; self.exactly = exactly
        }
        var calls: [String] { lock.withLock { log } }
        private func note(_ s: String) { lock.withLock { log.append(s) } }
        var preparationIdentity: String { "regrouping-fake" }

        func diarize(audioPath: URL, numSpeakers: Int?) async throws -> DiarizationResult {
            note("path \(numSpeakers ?? 0)"); return upTo[numSpeakers ?? 0] ?? DiarizationResult(segments: [], speakerDatabase: [:])
        }
        func diarize(audio: [Float], numSpeakers: Int?, progress: (@Sendable (Int, Int) -> Void)?) async throws -> DiarizationResult {
            note("full \(numSpeakers ?? 0)"); return upTo[numSpeakers ?? 0] ?? DiarizationResult(segments: [], speakerDatabase: [:])
        }
        func prepare(audio: [Float], speakerCountHint: Int?, progress: (@Sendable (Int, Int) -> Void)?) async throws -> PreparedSpeakerAnalysis {
            note("prepare \(speakerCountHint ?? 0)")
            return PreparedSpeakerAnalysis(payload: audio.count, sampleCount: audio.count, embeddingCount: 40)
        }
        func cluster(_ prepared: PreparedSpeakerAnalysis, numSpeakers: Int?) async throws -> DiarizationResult {
            note("cluster \(numSpeakers ?? 0)"); return upTo[numSpeakers ?? 0] ?? DiarizationResult(segments: [], speakerDatabase: [:])
        }
        func cluster(_ prepared: PreparedSpeakerAnalysis, exactly count: Int) async throws -> DiarizationResult {
            note("exactly \(count)")
            if failExactly { throw CocoaError(.featureUnsupported) }
            if cancelExactly { throw CancellationError() }
            return exactly[count] ?? DiarizationResult(segments: [], speakerDatabase: [:])
        }
    }

    /// The same answers, without a kept analysis to regroup.
    struct PlainDiarizer: DiarizationProvider {
        let upTo: [Int: DiarizationResult]
        func diarize(audioPath: URL, numSpeakers: Int?) async throws -> DiarizationResult { upTo[numSpeakers ?? 0]! }
        func diarize(audio: [Float], numSpeakers: Int?, progress: (@Sendable (Int, Int) -> Void)?) async throws -> DiarizationResult {
            upTo[numSpeakers ?? 0]!
        }
    }

    /// One-hot vectors: every voice unlike every other.
    static func vector(_ k: Int) -> [Float] { (0..<6).map { $0 == k ? 1 : 0 } }
    /// Voice `k` again, a little off (cosine about 0.95): a split of it.
    static func near(_ k: Int) -> [Float] { (0..<6).map { $0 == k ? 1 : ($0 == 5 ? 0.33 : 0) } }

    /// The other side: eight lines of 30 s, each its own words.
    static let remote: [Line] = (0..<8).map { i in
        Line(start: Double(i) * 32, end: Double(i) * 32 + 30, text: TranscriptRediarizerEchoGuardTests.words("r\(i)", 8))
    }

    static func turns(_ lines: [Line], _ speaker: String) -> [DiarizedSegment] {
        TranscriptRediarizerEchoGuardTests.turns(lines, speaker)
    }

    /// The clustering at a ceiling of 4: two voices, A the first six lines, B the last two.
    static let two = DiarizationResult(
        segments: turns(Array(remote[0..<6]), "A") + turns(Array(remote[6..<8]), "B"),
        speakerDatabase: ["A": vector(0), "B": vector(1)])
    /// Regrouped at exactly 4: A keeps three lines, C and D are the next three, B the last two.
    static func four(c: [Float], d: [Float]) -> DiarizationResult {
        DiarizationResult(
            segments: turns(Array(remote[0..<3]), "A") + turns(Array(remote[3..<5]), "C") + turns([remote[5]], "D")
                + turns(Array(remote[6..<8]), "B"),
            speakerDatabase: ["A": vector(0), "B": vector(1), "C": c, "D": d])
    }

    private func makeRecording(segments: [[String: Any]]) throws -> (transcript: URL, cleanup: () -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("redetect-407-\(UUID().uuidString)")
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

    private static var remoteSegments: [[String: Any]] {
        remote.map { TranscriptRediarizerEchoGuardTests.segment($0, "Remote Speaker 1", "remote") }
    }

    private func read(_ t: URL) throws -> (segments: [[String: Any]], metadata: [String: Any]) {
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: t)) as? [String: Any])
        return (try #require(json["segments"] as? [[String: Any]]), try #require(json["metadata"] as? [String: Any]))
    }
    private func labels(_ segments: [[String: Any]], _ source: String) -> [String] {
        segments.filter { $0["source"] as? String == source }.compactMap { $0["speaker"] as? String }
    }

    private func redetect(_ t: URL, _ source: String = "remote", at count: Int, with d: any DiarizationProvider,
                          cache: SpeakerAnalysisCache? = SpeakerAnalysisCache()) async throws -> TranscriptRediarizer.Outcome {
        try await TranscriptRediarizer.rediarize(transcript: t, source: source, speakerCount: count, diarizer: d,
                                                 speakerAnalysis: cache)
    }

    @Test("fewer voices than stated: the kept analysis is regrouped at exactly the stated count")
    func regroupsAtTheStatedCount() async throws {
        let (t, cleanup) = try makeRecording(segments: Self.remoteSegments); defer { cleanup() }
        let d = RegroupingDiarizer(upTo: [4: Self.two], exactly: [4: Self.four(c: Self.vector(2), d: Self.vector(3))])
        let outcome = try await redetect(t, at: 4, with: d)
        #expect(d.calls == ["prepare 4", "cluster 4", "exactly 4"])
        #expect(outcome.speakerCount == 4)
        #expect(outcome.statedCount == 4)
        let (segments, metadata) = try read(t)
        #expect(Set(labels(segments, "remote")).count == 4)
        #expect(metadata["speaker_count_remote"] as? Int == 4)
        #expect(metadata["speakers_found_remote"] as? Int == 4)
        #expect(EchoNotice.redetectShortfall(outcome) == nil)
    }

    @Test("a regrouping that only splits the voices already found is not used, and the shortfall is said")
    func aSplittingRegroupingIsNotUsed() async throws {
        let (t, cleanup) = try makeRecording(segments: Self.remoteSegments); defer { cleanup() }
        let d = RegroupingDiarizer(upTo: [4: Self.two], exactly: [4: Self.four(c: Self.near(0), d: Self.near(0))])
        let outcome = try await redetect(t, at: 4, with: d)
        #expect(d.calls == ["prepare 4", "cluster 4", "exactly 4"])
        #expect(outcome.speakerCount == 2)
        #expect(outcome.statedCount == 4)
        let (segments, metadata) = try read(t)
        // The clustering's two voices, line for line.
        let remote = labels(segments, "remote")
        #expect(Set(remote).count == 2)
        #expect(Set(remote[0..<6]).count == 1 && Set(remote[6..<8]).count == 1 && remote[0] != remote[6])
        // Both numbers on record: what was asked, what was found.
        #expect(metadata["speaker_count_remote"] as? Int == 4)
        #expect(metadata["speakers_found_remote"] as? Int == 2)
        let shortfall = try #require(EchoNotice.redetectShortfall(outcome))
        #expect(shortfall.hasPrefix("Found 2 distinct voices on this channel, not 4"), "\(shortfall)")
    }

    @Test("only the voices that hold are kept: one new voice of two")
    func onlyTheVoicesThatHold() async throws {
        let (t, cleanup) = try makeRecording(segments: Self.remoteSegments); defer { cleanup() }
        let d = RegroupingDiarizer(upTo: [4: Self.two], exactly: [4: Self.four(c: Self.vector(2), d: Self.near(1))])
        let outcome = try await redetect(t, at: 4, with: d)
        #expect(outcome.speakerCount == 3)
        let (segments, metadata) = try read(t)
        let remote = labels(segments, "remote")
        #expect(Set(remote).count == 3)
        // D (line 5) sounded like B: it is under B's label again.
        #expect(remote[5] == remote[6])
        #expect(metadata["speakers_found_remote"] as? Int == 3)
        #expect(metadata["speaker_count_remote"] as? Int == 4)
        #expect(EchoNotice.redetectShortfall(outcome)?.hasPrefix("Found 3 distinct voices on this channel, not 4") == true)
    }

    @Test("a voice with too little speech is not counted, however distinct")
    func tooShortIsNotAPerson() async throws {
        // D holds one line of 10 s.
        var lines = Self.remote
        lines[5] = Line(start: lines[5].start, end: lines[5].start + 10, text: lines[5].text)
        let (t, cleanup) = try makeRecording(segments: lines.map { TranscriptRediarizerEchoGuardTests.segment($0, "Remote Speaker 1", "remote") })
        defer { cleanup() }
        let four = DiarizationResult(
            segments: Self.turns(Array(lines[0..<3]), "A") + Self.turns(Array(lines[3..<5]), "C") + Self.turns([lines[5]], "D")
                + Self.turns(Array(lines[6..<8]), "B"),
            speakerDatabase: ["A": Self.vector(0), "B": Self.vector(1), "C": Self.vector(2), "D": Self.vector(3)])
        let d = RegroupingDiarizer(upTo: [4: Self.two], exactly: [4: four])
        let outcome = try await redetect(t, at: 4, with: d)
        #expect(outcome.speakerCount == 3)
    }

    @Test("the stated count found at once: nothing is regrouped")
    func noRegroupingWhenTheCountIsFound() async throws {
        let (t, cleanup) = try makeRecording(segments: Self.remoteSegments); defer { cleanup() }
        let d = RegroupingDiarizer(upTo: [2: Self.two], exactly: [2: Self.four(c: Self.vector(2), d: Self.vector(3))])
        let outcome = try await redetect(t, at: 2, with: d)
        #expect(d.calls == ["prepare 2", "cluster 2"])
        #expect(outcome.speakerCount == 2 && outcome.statedCount == 2)
        #expect(EchoNotice.redetectShortfall(outcome) == nil)
        let (_, metadata) = try read(t)
        #expect(metadata["speaker_count_remote"] as? Int == 2)
        #expect(metadata["speakers_found_remote"] as? Int == 2)
    }

    @Test("without a kept analysis there is nothing to regroup cheaply: the shortfall is said")
    func withoutAnAnalysisTheShortfallIsSaid() async throws {
        let (t, cleanup) = try makeRecording(segments: Self.remoteSegments); defer { cleanup() }
        let outcome = try await redetect(t, at: 4, with: PlainDiarizer(upTo: [4: Self.two]), cache: nil)
        #expect(outcome.speakerCount == 2 && outcome.statedCount == 4)
        let (_, metadata) = try read(t)
        #expect(metadata["speaker_count_remote"] as? Int == 4)
        #expect(metadata["speakers_found_remote"] as? Int == 2)
        #expect(EchoNotice.redetectShortfall(outcome) != nil)
    }

    @Test("a regrouping that fails leaves the clustering's answer, and the shortfall is said")
    func aFailedRegroupingIsNotARedetectFailure() async throws {
        let (t, cleanup) = try makeRecording(segments: Self.remoteSegments); defer { cleanup() }
        let d = RegroupingDiarizer(upTo: [4: Self.two])
        d.failExactly = true
        let outcome = try await redetect(t, at: 4, with: d)
        #expect(d.calls == ["prepare 4", "cluster 4", "exactly 4"])
        #expect(outcome.speakerCount == 2 && outcome.statedCount == 4)
    }

    @Test("a cancel during the regrouping is the re-detect's cancel: nothing is written")
    func aCancelledRegroupingCancelsTheRedetect() async throws {
        let (t, cleanup) = try makeRecording(segments: Self.remoteSegments); defer { cleanup() }
        let before = try Data(contentsOf: t)
        let d = RegroupingDiarizer(upTo: [4: Self.two])
        d.cancelExactly = true
        await #expect(throws: CancellationError.self) { _ = try await redetect(t, at: 4, with: d) }
        #expect(try Data(contentsOf: t) == before)
    }

    /// The mic channel (#265): the echo voice is kept apart and is nobody, so the regrouping asks for
    /// the people stated plus the echo voices the clustering found, and judges the echo again on it.
    @Test("on the mic channel the regrouping makes room for the echo voice and keeps it apart")
    func theMicChannelRegroupsAroundTheEchoVoice() async throws {
        let voices = TranscriptRediarizerEchoGuardTests.TwoVoices()
        let ana = Array(voices.own[0..<5]), ben = Array(voices.own[5..<10])
        let segments = voices.segments(own: "Local Speaker 1", bleed: "Local Speaker 2")
        let (t, cleanup) = try makeRecording(segments: segments); defer { cleanup() }
        // Asked for room for 3 (2 people + 1): one person and the echo voice.
        let wider = DiarizationResult(
            segments: Self.turns(voices.own, "S1") + Self.turns(voices.far + voices.residue, "S2"),
            speakerDatabase: ["S1": Self.vector(0), "S2": Self.vector(1)])
        // Regrouped at exactly 3: the two people and the echo voice, under another label than before
        // (a clustering's labels are positional): the echo is judged again on the regrouping.
        let regrouped = DiarizationResult(
            segments: Self.turns(ana, "S1") + Self.turns(ben, "S2") + Self.turns(voices.far + voices.residue, "S3"),
            speakerDatabase: ["S1": Self.vector(0), "S2": Self.vector(2), "S3": Self.vector(1)])
        let d = RegroupingDiarizer(upTo: [3: wider], exactly: [3: regrouped])
        let outcome = try await redetect(t, "local", at: 2, with: d)
        #expect(d.calls == ["prepare 3", "cluster 3", "exactly 3"])
        #expect(outcome.speakerCount == 2)
        #expect(outcome.echoClusters == 1)
        let (after, metadata) = try read(t)
        let anaLabels = Set(after.filter { s in ana.contains { $0.text == s["text"] as? String } }.compactMap { $0["speaker"] as? String })
        let benLabels = Set(after.filter { s in ben.contains { $0.text == s["text"] as? String } }.compactMap { $0["speaker"] as? String })
        #expect(anaLabels.count == 1 && benLabels.count == 1 && anaLabels != benLabels)
        #expect(metadata["speaker_count_local"] as? Int == 2)
        #expect(metadata["speakers_found_local"] as? Int == 2)
    }

    /// The clustering folded a quiet person into the echo voice (Ben's lines under it): the regrouping
    /// takes them back out, and the echo is judged again on it — the clustering's verdicts were about
    /// clusters that no longer exist, and would have left Ben's lines under the echo voice.
    @Test("a person the clustering folded into the echo voice comes back out")
    func aPersonFoldedIntoTheEchoVoiceComesBack() async throws {
        let voices = TranscriptRediarizerEchoGuardTests.TwoVoices()
        // Ben speaks last, after the echo voice's last line: a verdict carried over from the clustering
        // would follow its old cluster's last line and name Ben's label as the echo voice.
        let late = Line(start: 230, end: 238, text: TranscriptRediarizerEchoGuardTests.words("late", 8))
        let ana = Array(voices.own[0..<7]), ben = Array(voices.own[7..<10]) + [late]
        let segments = voices.segments(own: "Local Speaker 1", bleed: "Local Speaker 2")
            + [TranscriptRediarizerEchoGuardTests.segment(late, "Local Speaker 1", "local")]
        let (t, cleanup) = try makeRecording(segments: segments)
        defer { cleanup() }
        let wider = DiarizationResult(
            segments: Self.turns(ana, "S1") + Self.turns(ben + voices.far + voices.residue, "S2"),
            speakerDatabase: ["S1": Self.vector(0), "S2": Self.vector(1)])
        let regrouped = DiarizationResult(
            segments: Self.turns(ana, "S1") + Self.turns(ben, "S2") + Self.turns(voices.far + voices.residue, "S3"),
            speakerDatabase: ["S1": Self.vector(0), "S2": Self.vector(2), "S3": Self.vector(1)])
        let d = RegroupingDiarizer(upTo: [3: wider], exactly: [3: regrouped])
        let outcome = try await redetect(t, "local", at: 2, with: d)
        #expect(d.calls == ["prepare 3", "cluster 3", "exactly 3"])
        #expect(outcome.speakerCount == 2)
        #expect(outcome.echoClusters == 1)
        let after = try read(t).segments
        let benLines = after.filter { s in ben.contains { $0.text == s["text"] as? String } }
        let farLabels = Set(after.filter { s in s["source"] as? String == "local" && voices.far.contains { $0.text == s["text"] as? String } }
            .compactMap { $0["speaker"] as? String })
        #expect(Set(benLines.compactMap { $0["speaker"] as? String }).isDisjoint(with: farLabels), "Ben is not under the echo voice")
        #expect(benLines.allSatisfy { $0["echo"] as? Bool != true })
        // The record names the far side's voice as the echo voice, not Ben's.
        let echoVoices = (try read(t).metadata["echo_clusters"] as? [[String: Any]] ?? [])
            .filter { $0["track"] as? String == "local" && $0["verdict"] as? String == "echo" }
            .compactMap { $0["label"] as? String }
        #expect(Set(echoVoices) == farLabels)
    }

    /// The echo voice is the other side's, judged by what it says, not by how it sounds: one whose
    /// vector is close to a person's on this side is still never merged into them.
    @Test("an echo voice that sounds like someone on this side is kept apart from them in the regrouping")
    func anEchoVoiceLikeAPersonIsKeptApart() async throws {
        let voices = TranscriptRediarizerEchoGuardTests.TwoVoices()
        let ana = Array(voices.own[0..<5]), ben = Array(voices.own[5..<10])
        let (t, cleanup) = try makeRecording(segments: voices.segments(own: "Local Speaker 1", bleed: "Local Speaker 2"))
        defer { cleanup() }
        let wider = DiarizationResult(
            segments: Self.turns(voices.own, "S1") + Self.turns(voices.far + voices.residue, "S2"),
            speakerDatabase: ["S1": Self.vector(0), "S2": Self.vector(1)])
        let regrouped = DiarizationResult(
            segments: Self.turns(ana, "S1") + Self.turns(ben, "S3") + Self.turns(voices.far + voices.residue, "S2"),
            speakerDatabase: ["S1": Self.vector(0), "S2": Self.near(0), "S3": Self.vector(2)])
        let d = RegroupingDiarizer(upTo: [3: wider], exactly: [3: regrouped])
        let outcome = try await redetect(t, "local", at: 2, with: d)
        #expect(outcome.speakerCount == 2)
        #expect(outcome.echoClusters == 1)
        let after = try read(t).segments
        let anaLabels = Set(after.filter { s in ana.contains { $0.text == s["text"] as? String } }.compactMap { $0["speaker"] as? String })
        #expect(after.filter { s in ana.contains { $0.text == s["text"] as? String } }.allSatisfy { $0["echo"] as? Bool != true },
                "none of Ana's lines is marked as echo")
        #expect(anaLabels.count == 1)
    }
}

// MARK: - What the dialog says

@Suite struct RedetectShortfallNoticeTests {
    private func outcome(found: Int, stated: Int?, echo: Int = 0) -> TranscriptRediarizer.Outcome {
        var o = TranscriptRediarizer.Outcome(speakerCount: found, segmentsRelabeled: 10, echoClusters: echo, echoFlagged: 0)
        o.statedCount = stated
        return o
    }

    @Test("fewer people found than stated is said in plain words")
    func theShortfallIsSaid() {
        #expect(EchoNotice.redetectShortfall(outcome(found: 2, stated: 4))
                == "Found 2 distinct voices on this channel, not 4: the others may have spoken too little, or shared a microphone.")
        #expect(EchoNotice.redetectShortfall(outcome(found: 1, stated: 2))
                == "Found 1 distinct voice on this channel, not 2: the other may have spoken too little, or shared a microphone.")
    }

    @Test("a channel with no voice of its own says so")
    func noVoiceAtAll() throws {
        let echoOnly = try #require(EchoNotice.redetectShortfall(outcome(found: 0, stated: 1, echo: 1)))
        #expect(echoOnly.hasPrefix("Found no voice on this channel but the other side's echo, not 1"), "\(echoOnly)")
        let none = try #require(EchoNotice.redetectShortfall(outcome(found: 0, stated: 2)))
        #expect(none.hasPrefix("Found no distinct voice on this channel, not 2"), "\(none)")
    }

    @Test("nothing to say when the count was met, or not known")
    func nothingToSay() {
        #expect(EchoNotice.redetectShortfall(outcome(found: 3, stated: 3)) == nil)
        #expect(EchoNotice.redetectShortfall(outcome(found: 3, stated: nil)) == nil)
    }

    /// The dialog opened again later: the transcript holds both numbers.
    @Test("an earlier re-detect's shortfall is read back from the transcript")
    func theShortfallIsReadBack() {
        let f = EchoNotice.Findings(metadata: ["speaker_count_remote": 4, "speakers_found_remote": 2])
        #expect(f.redetectShortfall(on: "remote") == "Found 2 distinct voices on this channel, not 4: the others may have spoken too little, or shared a microphone.")
        #expect(f.redetectShortfall(on: "local") == nil)
        // Met: nothing.
        #expect(EchoNotice.Findings(metadata: ["speaker_count_remote": 2, "speakers_found_remote": 2]).redetectShortfall(on: "remote") == nil)
        // A transcript from before #407: `speaker_count_<track>` was the count found, and nothing was stated.
        #expect(EchoNotice.Findings(metadata: ["speaker_count_remote": 2]).redetectShortfall(on: "remote") == nil)
    }

    /// The stepper pre-fills what was found, never the count asked for: a stated 4 that found 2 is
    /// not a result (RenameDialog drops the stated count after a re-detect for the same reason).
    @Test("the people count the stepper offers is the count found, not the count stated")
    func thePeopleCountIsTheFoundOne() {
        let f = EchoNotice.Findings(metadata: ["speaker_count_remote": 4, "speakers_found_remote": 2])
        #expect(f.people(on: "remote", rows: ["Remote Speaker 1", "Remote Speaker 2"]) == 2)
        // Before #407 the one key was the count found.
        #expect(EchoNotice.Findings(metadata: ["speaker_count_remote": 3]).people(on: "remote", rows: ["Remote Speaker 1"]) == 3)
    }

    /// `speakers_found_<track>` is not a channel: the rename's list of re-detected channels is unchanged.
    @Test func theFoundCountIsNotAChannel() {
        let channels = TranscriptRenamer.rediarizedChannels(in: ["speaker_count_remote": 4, "speakers_found_remote": 2])
        #expect(channels == ["remote"])
    }
}

// MARK: - FluidAudio: the exact count is its own manager

@Suite struct DiarizerExactCountTests {
    @Test("an exact count asks FluidAudio for exactly that many, not for at most")
    func exactCountIsNumSpeakers() {
        let d = FluidAudioDiarizer()
        let exact = d.makeOfflineConfig(exactSpeakerCount: 4)
        #expect(exact.clustering.numSpeakers == 4)
        #expect(d.makeOfflineConfig(forcedSpeakerCount: 4).clustering.numSpeakers == nil)
        #expect(d.makeOfflineConfig().clustering.numSpeakers == nil)
        // Nothing else moves: the regrouping shares the analysis's segmentation and embeddings.
        let base = d.makeOfflineConfig()
        #expect("\(exact.segmentation)" == "\(base.segmentation)" && "\(exact.embedding)" == "\(base.embedding)")
        // A non-positive count is no count.
        #expect(d.makeOfflineConfig(exactSpeakerCount: 0).clustering.numSpeakers == nil)
    }

    @Test("an exact count's manager never shares a key with a forced count, the unforced one or an embedding's")
    func exactKeysAreTheirOwn() {
        let keys = (1...20).map(FluidAudioDiarizer.exactCountKey)
        #expect(Set(keys).count == 20)
        #expect(keys.allSatisfy { $0 < FluidAudioDiarizer.embeddingSlot })
        #expect((1...20).allSatisfy { FluidAudioDiarizer.exactCount(ofKey: FluidAudioDiarizer.exactCountKey($0)) == $0 })
        #expect(FluidAudioDiarizer.exactCount(ofKey: 4) == nil)
        #expect(FluidAudioDiarizer.exactCount(ofKey: 0) == nil)
        #expect(FluidAudioDiarizer.exactCount(ofKey: FluidAudioDiarizer.embeddingSlot) == nil)
    }

    @Test func anotherProvidersAnalysisIsRefused() async {
        let foreign = PreparedSpeakerAnalysis(payload: 1, sampleCount: 16_000, embeddingCount: 3)
        await #expect(throws: ForeignSpeakerAnalysis.self) {
            _ = try await FluidAudioDiarizer().cluster(foreign, exactly: 3)
        }
    }
}
