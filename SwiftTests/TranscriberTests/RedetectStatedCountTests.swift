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
        #expect(!SpeakerCountRescue.judge(r, clusteringPeople: 2, clusteringEcho: .none) { _ in .none }.adopted)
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

    @Test("an echo voice is never merged away and is nobody; a piece of it goes back into it")
    func keptClustersStayApart() {
        // E is the other side through the speakers. P (40 s) is a piece of it (5 degrees off); F (10 s)
        // sits nearer E than either person.
        let r = result([("S1", 200, at(0)), ("E", 100, at(200)), ("S2", 100, at(90)), ("P", 40, at(205)), ("F", 10, at(190))])
        let held = SpeakerCountRescue.distinctVoices(in: r, keeping: ["E"])
        #expect(held.people == 2)
        #expect(held.mergedBack == 2)
        #expect(held.result.segments.map(\.speaker) == ["S1", "E", "S2", "E", "E"])
        #expect(held.result.speakerDatabase["E"] != nil)
        #expect(SpeakerCountRescue.people(in: r, keeping: ["E"]) == 4)
    }

    @Test("a voice under the floor goes to the voice it sounds most like, an echo voice included")
    func aFragmentGoesToTheNearestVoiceKeptOrNot() {
        // F (10 s) at 80 degrees: 10 degrees off E, 80 off S1; E and S1 nothing alike.
        let r = result([("S1", 200, at(0)), ("E", 100, at(90)), ("F", 10, at(80))])
        let held = SpeakerCountRescue.distinctVoices(in: r, keeping: ["E"])
        #expect(held.result.segments.map(\.speaker) == ["S1", "E", "E"])
        #expect(held.people == 1)
    }

    @Test("an echo voice is never merged away, whatever its speech or its vector")
    func anEchoVoiceIsNeverMergedAway() {
        let blind = SpeakerCountRescue.distinctVoices(in: result([("S1", 40, at(0)), ("E", 100, nil)]), keeping: ["E"])
        #expect(blind.result.segments.map(\.speaker) == ["S1", "E"])
        #expect(blind.people == 1)
        let short = SpeakerCountRescue.distinctVoices(in: result([("S1", 40, at(0)), ("E", 10, at(90))]), keeping: ["E"])
        #expect(short.result.segments.map(\.speaker) == ["S1", "E"])
    }

    @Test("a voice that sounds like an echo voice is folded into it: two people are never told apart from the other side by a guess")
    func aVoiceLikeTheEchoIsFoldedIntoIt() {
        let apart = acos(0.39) * 180 / .pi, close = acos(0.41) * 180 / .pi
        let kept = SpeakerCountRescue.distinctVoices(in: result([("E", 100, at(0)), ("S1", 200, at(apart))]), keeping: ["E"])
        #expect(kept.people == 1)
        let folded = SpeakerCountRescue.distinctVoices(in: result([("E", 100, at(0)), ("S1", 200, at(close))]), keeping: ["E"])
        #expect(folded.people == 0)
        #expect(speakers(folded.result) == ["E"])
    }

    @Test("beside only an echo voice, a fragment is nobody: it goes back to the echo voice")
    func aFragmentBesideOnlyTheEchoIsNobody() {
        // Case A of the review: the user silent, the mic only hears the other side, and a regrouping
        // at 2 splits the echo voice into its bulk and a 6 s fragment unlike it.
        let held = SpeakerCountRescue.distinctVoices(in: result([("E", 300, at(0)), ("F", 6, at(90))]), keeping: ["E"])
        #expect(held.people == 0)
        #expect(speakers(held.result) == ["E"])
        // With no vector to compare, the same.
        let blind = SpeakerCountRescue.distinctVoices(in: result([("E", 300, at(0)), ("F", 6, nil)]), keeping: ["E"])
        #expect(blind.people == 0)
        #expect(speakers(blind.result) == ["E"])
        // Enough speech but nothing to compare it with: it cannot be told apart from the echo either.
        let unknown = SpeakerCountRescue.distinctVoices(in: result([("E", 300, at(0)), ("V", 40, nil)]), keeping: ["E"])
        #expect(unknown.people == 0)
        #expect(speakers(unknown.result) == ["E"])
        // An echo voice with no vector: the fragment still goes back to it, not left on its own.
        let echoBlind = SpeakerCountRescue.distinctVoices(in: result([("E", 300, nil), ("F", 6, at(90))]), keeping: ["E"])
        #expect(echoBlind.people == 0)
        #expect(speakers(echoBlind.result) == ["E"])
    }

    @Test("a regrouping is used only when it holds more people than the clustering found")
    func adoptedOnlyForMorePeople() {
        // S4 is S1 split off; S3 is a quiet voice of its own.
        let r = result([("S1", 200, at(0)), ("S2", 150, at(90)), ("S3", 40, at(200)), ("S4", 50, at(12))])
        let verdict = SpeakerCountRescue.judge(r, clusteringPeople: 2, clusteringEcho: .none) { _ in .none }
        #expect(verdict.people == 3)
        #expect(verdict.adopted)
        #expect(!SpeakerCountRescue.judge(r, clusteringPeople: 3, clusteringEcho: .none) { _ in .none }.adopted)
    }

    @Test("the people are counted from the echo judged on what holds, not on the regrouping")
    func thePeopleAreCountedFromTheSecondJudgement() {
        let r = result([("S1", 200, at(0)), ("S2", 100, at(90)), ("E", 150, at(200))])
        var calls = 0
        // The regrouping's own clusters: E is echo. What holds of them, judged again: S2 too.
        let verdict = SpeakerCountRescue.judge(r, clusteringPeople: 1, clusteringEcho: .init(clusterIDs: ["X"], coverage: 50)) { _ in
            calls += 1
            return calls == 1 ? .init(clusterIDs: ["E"], coverage: 50) : .init(clusterIDs: ["E", "S2"], coverage: 60)
        }
        #expect(calls == 2)
        #expect(verdict.people == 1)
        #expect(verdict.echo.clusterIDs == ["E", "S2"])
        #expect(!verdict.adopted)
    }

    @Test("the echo voice keeps its label when a larger piece of it is merged back, and the piece is not a person")
    func aLargerPieceOfTheEchoGoesIntoIt() {
        // P (60 s) is a piece of E (40 s) the first judgement did not call echo; S is a person.
        let r = result([("E", 40, at(0)), ("P", 60, at(20)), ("S", 100, at(90))])
        let verdict = SpeakerCountRescue.judge(r, clusteringPeople: 1, clusteringEcho: .init(clusterIDs: ["E"], coverage: 40)) { r in
            let ids = Set(r.segments.map(\.speaker)).intersection(["E"])
            return .init(clusterIDs: ids, coverage: ids.isEmpty ? 0 : 40)
        }
        #expect(speakers(verdict.held.result) == ["E", "S"])
        #expect(verdict.people == 1)
        #expect(!verdict.adopted)
    }

    @Test("a regrouping whose echo voices hold less of the echo than the clustering's is not used")
    func lessEchoIsRefused() {
        // Three people where the clustering found one, but the echo voice was cut into pieces the check
        // no longer calls echo: the other side's speech would go to people.
        let r = result([("S1", 200, at(0)), ("P1", 25, at(90)), ("P2", 29, at(200))])
        let less = SpeakerCountRescue.judge(r, clusteringPeople: 1, clusteringEcho: .init(clusterIDs: ["E"], coverage: 50)) { _ in
            .init(clusterIDs: [], coverage: 0)
        }
        #expect(less.people == 3)
        #expect(!less.adopted)
        let asMuch = SpeakerCountRescue.judge(r, clusteringPeople: 1, clusteringEcho: .init(clusterIDs: ["E"], coverage: 50)) { _ in
            .init(clusterIDs: [], coverage: 50)
        }
        #expect(asMuch.adopted)
        // The same lines summed in another order: not less of the echo.
        let summedElsewhere = SpeakerCountRescue.judge(r, clusteringPeople: 1, clusteringEcho: .init(clusterIDs: ["E"], coverage: 50)) { _ in
            .init(clusterIDs: [], coverage: 50 - SpeakerCountRescue.coverageTolerance * 0.6)
        }
        #expect(summedElsewhere.adopted)
        let aLineLess = SpeakerCountRescue.judge(r, clusteringPeople: 1, clusteringEcho: .init(clusterIDs: ["E"], coverage: 50)) { _ in
            .init(clusterIDs: [], coverage: 50 - SpeakerCountRescue.coverageTolerance * 2)
        }
        #expect(!aLineLess.adopted)
    }

    // MARK: Lines followed from one diarization to another (review round 3)

    /// A line of the channel: where it starts, how long it is, and whether it repeats the other side.
    struct Said { let start: Double, seconds: Double, matched: Bool }

    /// `count` lines of `seconds`, one after another 1 s apart, from `from`.
    private func said(from: Double, _ count: Int, of seconds: Double, matched: Bool = false) -> [Said] {
        (0..<count).map { Said(start: from + Double($0) * (seconds + 1), seconds: seconds, matched: matched) }
    }

    /// A diarization: per cluster, one turn on each of its lines, `extra` seconds of turn on no line
    /// (from 10 000 s on, out of every line's way), and its vector.
    private func diarization(_ clusters: [(String, [Said], extra: Double, [Float]?)]) -> DiarizationResult {
        var segments: [DiarizedSegment] = [], database: [String: [Float]] = [:]
        var spare = 10_000.0
        for (label, lines, extra, vector) in clusters {
            segments += lines.map { seg($0.start, $0.start + $0.seconds, label) }
            if extra > 0 { segments.append(seg(spare, spare + extra, label)); spare += extra + 1 }
            if let vector { database[label] = vector }
        }
        return DiarizationResult(segments: segments.sorted { $0.start < $1.start }, speakerDatabase: database)
    }

    /// The echo check's stand-in on `lines`: each line in the cluster whose turn covers its middle; a
    /// cluster is echo with 30 s of lines, half of them matched (`EchoDeduplicator`'s share and floor).
    private func judged(_ r: DiarizationResult, _ lines: [Said]) -> SpeakerCountRescue.EchoJudgement {
        let placed = lines.map { line -> SpeakerCountRescue.EchoJudgement.Line in
            let middle = line.start + line.seconds / 2
            return .init(seconds: line.seconds, matched: line.matched,
                         cluster: r.segments.first { $0.start <= middle && middle < $0.end }?.speaker)
        }
        var seconds: [String: Double] = [:], matched: [String: Double] = [:]
        for line in placed {
            guard let c = line.cluster else { continue }
            seconds[c, default: 0] += line.seconds
            if line.matched { matched[c, default: 0] += line.seconds }
        }
        let echo = Set(seconds.filter { c, total in
            total >= EchoDeduplicator.clusterMinimumSeconds && (matched[c] ?? 0) / total >= EchoDeduplicator.clusterShareThreshold
        }.keys)
        return .init(of: r, clusterIDs: echo, coverage: echo.reduce(0) { $0 + (matched[$1] ?? 0) }, lines: placed)
    }

    /// The clustering found one person (A, B and U together) beside the echo voice E. The regrouping
    /// tells the three apart, but U sounds like E (cosine 0.45) and is folded into it: two people
    /// hold, more than one, and E keeps all of the echo — yet U's 100 s of speech now sits under the
    /// other side's voice. A person handed to the echo voices is a person lost: not used.
    @Test("a voice folded into the echo voice that carries none of the echo is not handed to the other side",
          arguments: [(0.45, false), (0.39, true)])
    func aPersonFoldedIntoTheEchoIsRefused(likeness: Double, adopted: Bool) {
        let u = -Foundation.acos(likeness) * 180 / .pi
        let a = said(from: 0, 6, of: 10), b = said(from: 100, 6, of: 10), uu = said(from: 200, 10, of: 10)
        let far = said(from: 400, 20, of: 10, matched: true), residue = said(from: 700, 10, of: 10)
        let lines = a + b + uu + far + residue
        let clustering = judged(diarization([("P", a + b + uu, extra: 0, at(90)), ("E", far + residue, extra: 0, at(0))]), lines)
        let r = diarization([("A", a, extra: 0, at(90)), ("B", b, extra: 0, at(180)), ("U", uu, extra: 0, at(u)),
                             ("E", far + residue, extra: 0, at(0))])
        let verdict = SpeakerCountRescue.judge(r, clusteringPeople: 1, clusteringEcho: clustering) { judged($0, lines) }
        #expect(verdict.people == (adopted ? 3 : 2))
        #expect(verdict.handedToEcho == (adopted ? 0 : 100))
        #expect(verdict.personsFolded == (adopted ? 0 : 1))
        #expect(verdict.adopted == adopted)
    }

    /// Review round 3, case (a): the clusterer itself puts a person in the echo voice. The clustering had
    /// Una with Ana and Cal; K-Means tells Ana and Cal apart, puts Una's 25 s in the echo voice, and the
    /// echo voice sheds 10 s of its residue to Ana. Its speech that is not the echo grew by 15 s only,
    /// under a voice's worth — but 25 s of a person's lines are now the other side's. Not used.
    @Test("the clusterer handing a person to the echo voice is seen line by line, not in sums")
    func theClustererHandsAPersonToTheEcho() {
        let ana = said(from: 0, 4, of: 10), cal = said(from: 100, 4, of: 8), una = said(from: 200, 5, of: 5)
        let far = said(from: 300, 10, of: 5, matched: true), residue = said(from: 400, 1, of: 4), shed = said(from: 500, 2, of: 5)
        let lines = ana + cal + una + far + residue + shed
        let clustering = judged(diarization([("P", ana + cal + una, extra: 0, at(90)), ("E", far + residue + shed, extra: 0, at(0))]), lines)
        #expect(clustering.clusterIDs == ["E"])
        let r = diarization([("A", ana + shed, extra: 0, at(90)), ("C", cal, extra: 0, at(180)),
                             ("E", far + residue + una, extra: 0, at(0))])
        let verdict = SpeakerCountRescue.judge(r, clusteringPeople: 1, clusteringEcho: clustering) { judged($0, lines) }
        #expect(verdict.people == 2)
        #expect(verdict.echo.clusterIDs == ["E"], "the echo voice still judged echo, Una inside")
        #expect(verdict.echo.coverage == clustering.coverage)
        #expect(verdict.handedToEcho == 25)
        #expect(!verdict.adopted)
        // Una left with Ana: the same regrouping is used.
        let kept = diarization([("A", ana + shed + una, extra: 0, at(90)), ("C", cal, extra: 0, at(180)),
                                ("E", far + residue, extra: 0, at(0))])
        #expect(SpeakerCountRescue.judge(kept, clusteringPeople: 1, clusteringEcho: clustering) { judged($0, lines) }.adopted)
    }

    /// Review round 3, case (b): on a long call through the speakers the echo voice holds hundreds of
    /// seconds the text check did not match (residue), and two clusterers place it differently. Lines
    /// that only move among echo voices and unattributed speech, or through a piece too short to be
    /// anybody, are nobody handed to the echo.
    @Test("the echo's own residue moving among echo voices, pieces and unattributed speech is nobody handed to it")
    func residueMovingAroundTheEchoIsNobody() {
        let user = said(from: 0, 20, of: 10), ben = said(from: 300, 4, of: 10)
        let far = said(from: 1_000, 60, of: 10, matched: true), residue = said(from: 2_000, 20, of: 10)
        let piece1 = said(from: 2_500, 3, of: 5), piece2 = said(from: 2_600, 3, of: 5), loose = said(from: 2_700, 6, of: 5)
        let lines = user + ben + far + residue + piece1 + piece2 + loose
        // The clustering: the user (Ben inside), the echo voice in two (each remote speaker's), and 30 s of
        // residue no turn covers.
        let clustering = judged(diarization([("U", user + ben, extra: 0, at(90)), ("E1", Array(far[0..<30]) + residue + piece1, extra: 0, at(0)),
                                             ("E2", Array(far[30..<60]) + piece2, extra: 0, at(10))]), lines)
        #expect(clustering.clusterIDs == ["E1", "E2"])
        // K-Means: Ben apart, one echo voice taking the loose residue, and two 15 s pieces of residue the
        // merge-back puts back into it.
        let r = diarization([("U", user, extra: 0, at(90)), ("B", ben, extra: 0, at(180)), ("E", far + residue + loose, extra: 0, at(0)),
                             ("R1", piece1, extra: 0, at(5)), ("R2", piece2, extra: 0, at(-5))])
        let verdict = SpeakerCountRescue.judge(r, clusteringPeople: 1, clusteringEcho: clustering) { judged($0, lines) }
        #expect(verdict.people == 2)
        #expect(verdict.held.mergedBack == 2)
        #expect(verdict.handedToEcho == 0, "230 s of residue in echo voices, none of it from a person")
        #expect(verdict.adopted)
        // No echo voice in the clustering at all (the echo unattributed): the same.
        let none = judged(diarization([("U", user + ben, extra: 0, at(90))]), lines)
        #expect(none.clusterIDs.isEmpty)
        #expect(SpeakerCountRescue.judge(r, clusteringPeople: 1, clusteringEcho: none) { judged($0, lines) }.adopted)
        // What lines cannot tell apart: residue a person's voice held in the clustering is counted when the
        // regrouping puts it in the echo voice — the regrouping is then not used and the count left short.
        let blended = judged(diarization([("U", user + ben + loose, extra: 0, at(90)), ("E1", Array(far[0..<30]) + residue + piece1, extra: 0, at(0)),
                                          ("E2", Array(far[30..<60]) + piece2, extra: 0, at(10))]), lines)
        let refused = SpeakerCountRescue.judge(r, clusteringPeople: 1, clusteringEcho: blended) { judged($0, lines) }
        #expect(refused.handedToEcho == 30)
        #expect(!refused.adopted)
    }

    @Test("the echo voices may be handed less than a voice's worth of a person's lines, never a voice's worth")
    func theHandedLimit() {
        let floor = SpeakerCountRescue.minimumSpeechSeconds
        let p = SpeakerCountRescue.EchoJudgement.Line.init
        /// Lines in a person P (100 s of turns), a short voice Q (15 s), an echo voice E, or none; then in
        /// `after`'s places.
        func handed(_ before: [String?], _ after: [String?], seconds: Double = 10, matched: Bool = false,
                    first: [String?]? = nil) -> Double {
            func judgement(_ places: [String?]) -> SpeakerCountRescue.EchoJudgement {
                .init(clusterIDs: ["E", "E2"], coverage: 0, lines: places.map { p(seconds, matched, $0) },
                      speech: ["P": 100, "Q": 15, "E": 300, "E2": 300])
            }
            return SpeakerCountRescue.handedToEcho(judgement(after), from: [judgement(before), judgement(first ?? before)],
                                                   floor: floor)
        }
        #expect(handed(["P", "P"], ["E", "E"]) == 20)
        #expect(handed(["P", "P"], ["E", "P"]) == 10)
        #expect(handed(["P"], ["E"], seconds: floor - 0.1) == floor - 0.1)
        #expect(handed(["P", "P"], ["E", "E"], matched: true) == 0, "the echo going where it belongs")
        #expect(handed(["E", "E"], ["E2", "E2"]) == 0, "from one echo voice to another")
        #expect(handed([nil, nil], ["E", "E"]) == 0, "unattributed")
        #expect(handed(["Q", "Q"], ["E", "E"]) == 0, "a voice too short to be anybody")
        #expect(handed(["E", "E"], ["E", "E"], first: ["P", "P"]) == 20, "a person of the regrouping folded back")
        #expect(handed(["P", "P"], ["P", "E"], first: ["E", "E"]) == 10, "a person of the clustering")
        // No check on the clustering (its lines not labelled): only the regrouping's persons count.
        let first = SpeakerCountRescue.EchoJudgement(clusterIDs: ["E"], coverage: 0, lines: [p(10, false, "P"), p(10, false, "E")],
                                                     speech: ["P": 100, "E": 300])
        let after = SpeakerCountRescue.EchoJudgement(clusterIDs: ["E"], coverage: 0, lines: [p(10, false, "E"), p(10, false, "E")],
                                                     speech: ["E": 300])
        #expect(SpeakerCountRescue.handedToEcho(after, from: [.none, first], floor: floor) == 10)
        #expect(SpeakerCountRescue.personsFolded(first, into: .none, floor: floor) == 0)
        #expect(SpeakerCountRescue.personsFolded(first, into: after, floor: floor) == 1)
        // Through `judge`: under a voice's worth used, a voice's worth not.
        let r = result([("S1", 100, at(0)), ("S2", 100, at(90))])
        func adopted(_ seconds: Double) -> Bool {
            let before = SpeakerCountRescue.EchoJudgement(clusterIDs: ["E"], coverage: 50, lines: [p(seconds, false, "S1")],
                                                          speech: ["S1": 100, "E": 300])
            let after = SpeakerCountRescue.EchoJudgement(clusterIDs: ["E"], coverage: 50, lines: [p(seconds, false, "E")],
                                                         speech: ["S1": 100, "E": 300])
            return SpeakerCountRescue.judge(r, clusteringPeople: 1, clusteringEcho: before) { _ in after }.adopted
        }
        #expect(adopted(floor - 0.1))
        #expect(!adopted(floor))
        // A person of the regrouping only (the clustering left its lines unattributed), half its words
        // repeated by the other side (it leads, so the check keeps it a person), its lines then folded
        // into the echo voice: not a fold the count sees (its lines are half the echo's), but handed.
        func adoptedFromTheRegrouping(_ seconds: Double) -> Bool {
            let clustering = SpeakerCountRescue.EchoJudgement(clusterIDs: ["E"], coverage: 50,
                                                              lines: [p(seconds, false, nil), p(seconds, true, nil)],
                                                              speech: ["E": 300])
            let first = SpeakerCountRescue.EchoJudgement(clusterIDs: ["E"], coverage: 50,
                                                         lines: [p(seconds, false, "S1"), p(seconds, true, "S1")],
                                                         speech: ["S1": 100, "E": 300])
            let second = SpeakerCountRescue.EchoJudgement(clusterIDs: ["E"], coverage: 50,
                                                          lines: [p(seconds, false, "E"), p(seconds, true, "E")],
                                                          speech: ["S2": 100, "E": 300])
            var judged = 0
            let verdict = SpeakerCountRescue.judge(r, clusteringPeople: 1, clusteringEcho: clustering) { _ in
                judged += 1
                return judged == 1 ? first : second
            }
            #expect(verdict.personsFolded == 0)
            return verdict.adopted
        }
        #expect(adoptedFromTheRegrouping(floor - 0.1))
        #expect(!adoptedFromTheRegrouping(floor))
    }

    /// Review round 3 (minor): the floor counts turns, the lines are what the transcript shows, and a
    /// voice may hold 20 s of turns over 15 s of lines. Such a voice that sounds like the echo voice is
    /// folded into it; when its lines are not the echo it is a person, whatever their seconds.
    @Test("a voice that holds as a person is not folded into the echo voice for having few seconds of lines",
          arguments: [(false, false), (true, true)])
    func aShortSpokenPersonIsNotFoldedIntoTheEcho(linesMatched: Bool, adopted: Bool) {
        let a = said(from: 0, 6, of: 10), b = said(from: 100, 6, of: 10)
        let v = said(from: 200, 3, of: 5, matched: linesMatched)
        let far = said(from: 300, 20, of: 10, matched: true)
        let lines = a + b + v + far
        let clustering = judged(diarization([("P", a + b + (linesMatched ? [] : v), extra: 0, at(90)),
                                             ("E", far + (linesMatched ? v : []), extra: 0, at(0))]), lines)
        // V: 25 s of turns (15 s of lines, 10 s more on no line), at 0.45 to the echo voice.
        let r = diarization([("A", a, extra: 0, at(90)), ("B", b, extra: 0, at(180)),
                             ("V", v, extra: 10, at(-Foundation.acos(0.45) * 180 / .pi)), ("E", far, extra: 0, at(0))])
        let verdict = SpeakerCountRescue.judge(r, clusteringPeople: 1, clusteringEcho: clustering) { judged($0, lines) }
        #expect(verdict.held.mergedBack == 1, "V folded into the echo voice")
        #expect(verdict.people == 2)
        #expect(verdict.handedToEcho < SpeakerCountRescue.minimumSpeechSeconds)
        #expect(verdict.personsFolded == (linesMatched ? 0 : 1))
        #expect(verdict.adopted == adopted)
        // The same voice with no line at all hands the echo nothing.
        let silent = diarization([("A", a, extra: 0, at(90)), ("B", b, extra: 0, at(180)),
                                  ("V", [], extra: 25, at(-Foundation.acos(0.45) * 180 / .pi)), ("E", far, extra: 0, at(0))])
        let quiet = SpeakerCountRescue.judge(silent, clusteringPeople: 1, clusteringEcho: clustering) { judged($0, lines) }
        #expect(quiet.personsFolded == 0)
    }

    /// The rules the measurement compares with the one in use (docs/parameters.md, #407).
    @Test("the rule in use is the constants; a lower limit or a joint floor merges more")
    func theMeasuredRules() {
        let standard = SpeakerCountRescue.Rule.standard
        #expect(standard.floor == SpeakerCountRescue.minimumSpeechSeconds && standard.limit == SpeakerCountRescue.maximumSimilarity)
        #expect(standard.joint == nil)
        let lower = SpeakerCountRescue.Rule(limit: 0.3), joint = SpeakerCountRescue.Rule(joint: (likeness: 0.3, floor: 40))
        func people(_ seconds: Double, likeness: Double, _ rule: SpeakerCountRescue.Rule) -> Int {
            let r = result([("S1", 100, at(0)), ("S2", seconds, at(Foundation.acos(likeness) * 180 / .pi))])
            return SpeakerCountRescue.distinctVoices(in: r, keeping: [], rule: rule).people
        }
        // 30 s at 0.35: a person under the rule in use, not under the others.
        #expect(people(30, likeness: 0.35, standard) == 2)
        #expect(people(30, likeness: 0.35, lower) == 1)
        #expect(people(30, likeness: 0.35, joint) == 1)
        // 45 s at 0.35: a person under the joint floor too.
        #expect(people(45, likeness: 0.35, joint) == 2)
        // At 0.25, every rule keeps both; the joint floor does not reach it.
        #expect(people(30, likeness: 0.25, lower) == 2)
        #expect(people(30, likeness: 0.25, joint) == 2)
        // The lower limit holds against an echo voice too: P, at 0.35 to E, is folded into it.
        let echo = result([("S1", 100, at(0)), ("E", 100, at(90)), ("P", 30, at(90 + Foundation.acos(0.35) * 180 / .pi))])
        #expect(SpeakerCountRescue.distinctVoices(in: echo, keeping: ["E"]).people == 2)
        let folded = SpeakerCountRescue.distinctVoices(in: echo, keeping: ["E"], rule: lower)
        #expect(folded.people == 1)
        #expect(speakers(folded.result) == ["S1", "E"])
        // The joint floor is counted in a judgement too.
        let r = result([("S1", 100, at(0)), ("S2", 30, at(Foundation.acos(0.35) * 180 / .pi))])
        #expect(SpeakerCountRescue.judge(r, clusteringPeople: 1, clusteringEcho: .none) { _ in .none }.adopted)
        #expect(!SpeakerCountRescue.judge(r, clusteringPeople: 1, clusteringEcho: .none, rule: joint) { _ in .none }.adopted)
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

    @Test("the floor holds for a voice on its own too")
    func nothingToJudge() {
        let held = SpeakerCountRescue.distinctVoices(in: DiarizationResult(segments: [], speakerDatabase: [:]))
        #expect(held.people == 0 && held.mergedBack == 0)
        // Nowhere to go: it keeps its turns, and is no person.
        let short = SpeakerCountRescue.distinctVoices(in: result([("S1", 5, at(0))]))
        #expect(short.people == 0 && short.mergedBack == 0)
        #expect(short.result.segments.map(\.speaker) == ["S1"])
        #expect(SpeakerCountRescue.distinctVoices(in: result([("S1", 25, at(0))])).people == 1)
        // Nor in a verdict.
        let verdict = SpeakerCountRescue.judge(result([("S1", 5, at(0))]), clusteringPeople: 0, clusteringEcho: .none) { _ in .none }
        #expect(verdict.people == 0 && !verdict.adopted)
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

    /// A person on this side whose voice sounds like the echo voice cannot be told apart from it by
    /// how it sounds: they are folded into it, the regrouping then holds no more people than the
    /// clustering, and the clustering's answer stands with the shortfall said. Never the other way
    /// round: none of their lines is marked as echo, and the echo voice is never merged into them.
    @Test("a person who sounds like the echo voice is not told apart from it by a guess: the clustering stands")
    func aPersonLikeTheEchoVoiceIsNotGuessed() async throws {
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
        #expect(d.calls == ["prepare 3", "cluster 3", "exactly 3"])
        #expect(outcome.speakerCount == 1)
        #expect(outcome.echoClusters == 1)
        let after = try read(t).segments
        let own = after.filter { s in voices.own.contains { $0.text == s["text"] as? String } }
        #expect(own.allSatisfy { $0["echo"] as? Bool != true }, "none of Ana's or Ben's lines is marked as echo")
        #expect(Set(own.compactMap { $0["speaker"] as? String }).count == 1)
    }

    /// Review round 2: the regrouping tells Ana, Ben and Una apart and finds more people than the
    /// clustering (one), but Una sounds like the echo voice and is folded into it — and the echo voice,
    /// her 40 s inside, is still judged echo. Used, it would put Una's lines under the other side's
    /// voice. The echo voice gained a voice's worth of speech that is not the echo: not used, the
    /// clustering's answer stands, Una with Ana.
    @Test("a person folded into the echo voice is never handed to the other side, even when more people hold")
    func aPersonFoldedIntoTheEchoIsNotAdopted() async throws {
        let voices = TranscriptRediarizerEchoGuardTests.TwoVoices()
        let ana = Array(voices.own[0..<5]), ben = Array(voices.own[5..<10])
        let una = TranscriptRediarizerEchoGuardTests.lines("una", count: 5, offset: 210, length: 8)
        let segments = voices.segments(own: "Local Speaker 1", bleed: "Local Speaker 2")
            + una.map { TranscriptRediarizerEchoGuardTests.segment($0, "Local Speaker 1", "local") }
        let (t, cleanup) = try makeRecording(segments: segments)
        defer { cleanup() }
        let wider = DiarizationResult(
            segments: Self.turns(voices.own + una, "S1") + Self.turns(voices.far + voices.residue, "S2"),
            speakerDatabase: ["S1": Self.vector(0), "S2": Self.vector(1)])
        // Una at a cosine of 0.45 to the echo voice, unlike Ana and Ben.
        let regrouped = DiarizationResult(
            segments: Self.turns(ana, "S1") + Self.turns(ben, "S3") + Self.turns(una, "S4")
                + Self.turns(voices.far + voices.residue, "S2"),
            speakerDatabase: ["S1": Self.vector(0), "S2": Self.vector(1), "S3": Self.vector(2), "S4": [0, 0.45, 0, 0, 0.893, 0]])
        let d = RegroupingDiarizer(upTo: [4: wider], exactly: [4: regrouped])
        let outcome = try await redetect(t, "local", at: 3, with: d)
        #expect(d.calls == ["prepare 4", "cluster 4", "exactly 4"])
        #expect(outcome.speakerCount == 1)
        #expect(outcome.echoClusters == 1)
        let after = try read(t).segments
        let label = { (lines: [Line]) in
            Set(after.filter { s in s["source"] as? String == "local" && lines.contains { $0.text == s["text"] as? String } }
                .compactMap { $0["speaker"] as? String })
        }
        #expect(label(una) == label(ana), "Una stays with Ana, as the clustering had her")
        #expect(label(una).isDisjoint(with: label(voices.far)), "Una is not under the echo voice")
        #expect(after.filter { s in una.contains { $0.text == s["text"] as? String } }.allSatisfy { $0["echo"] as? Bool != true })
    }

    /// Review round 3, case (a): the clustering had Una with Ana, Ben and Cal beside the echo voice. K-Means
    /// tells Ana, Ben and Cal apart, puts Una's 25 s in the echo voice itself, and the echo voice sheds 10 s
    /// of its residue to Ana. The echo voice's speech that is not the echo grew by 15 s only, but Una's
    /// lines — a person's in the clustering — would be the other side's. Not used: Una stays with Ana.
    @Test("a person the clusterer itself puts in the echo voice is never handed to the other side")
    func aPersonTheClustererPutsInTheEchoIsNotAdopted() async throws {
        let voices = TranscriptRediarizerEchoGuardTests.TwoVoices()
        let ana = Array(voices.own[0..<5]), ben = Array(voices.own[5..<10])
        let una = TranscriptRediarizerEchoGuardTests.lines("una", count: 5, offset: 210, length: 5)
        let shed = TranscriptRediarizerEchoGuardTests.lines("shed", count: 2, offset: 310, length: 5)
        let cal = TranscriptRediarizerEchoGuardTests.lines("cal", count: 4, offset: 350, length: 8)
        let segments = voices.segments(own: "Local Speaker 1", bleed: "Local Speaker 2")
            + (una + cal).map { TranscriptRediarizerEchoGuardTests.segment($0, "Local Speaker 1", "local") }
            + shed.map { TranscriptRediarizerEchoGuardTests.segment($0, "Local Speaker 2", "local") }
        let (t, cleanup) = try makeRecording(segments: segments)
        defer { cleanup() }
        let wider = DiarizationResult(
            segments: Self.turns(voices.own + una + cal, "S1") + Self.turns(voices.far + voices.residue + shed, "S2"),
            speakerDatabase: ["S1": Self.vector(0), "S2": Self.vector(1)])
        let regrouped = DiarizationResult(
            segments: Self.turns(ana + shed, "S1") + Self.turns(ben, "S3") + Self.turns(cal, "S4")
                + Self.turns(voices.far + voices.residue + una, "S2"),
            speakerDatabase: ["S1": Self.vector(0), "S2": Self.vector(1), "S3": Self.vector(2), "S4": Self.vector(3)])
        let d = RegroupingDiarizer(upTo: [4: wider], exactly: [4: regrouped])
        let outcome = try await redetect(t, "local", at: 3, with: d)
        #expect(d.calls == ["prepare 4", "cluster 4", "exactly 4"])
        #expect(outcome.speakerCount == 1)
        #expect(outcome.echoClusters == 1)
        let after = try read(t).segments
        let label = { (lines: [Line]) in
            Set(after.filter { s in s["source"] as? String == "local" && lines.contains { $0.text == s["text"] as? String } }
                .compactMap { $0["speaker"] as? String })
        }
        #expect(label(una) == label(ana), "Una stays with Ana, as the clustering had her")
        #expect(label(una).isDisjoint(with: label(voices.far)), "Una is not under the echo voice")
        #expect(after.filter { s in una.contains { $0.text == s["text"] as? String } }.allSatisfy { $0["echo"] as? Bool != true })
    }

    /// Review round 3 (minor): Vic has 21 s of turns over 15 s of lines — a person by the floor, which
    /// counts turns. He sounds like the echo voice (cosine 0.45) and the merge-back folds him into it;
    /// 15 s of lines is under a voice's worth, but he held as a person and his lines are not the echo.
    /// Not used: Vic stays with Ana, as the clustering had him.
    @Test("a person with fewer seconds of lines than of turns is not folded into the echo voice and used")
    func aPersonWithFewLinesFoldedIntoTheEchoIsNotAdopted() async throws {
        let voices = TranscriptRediarizerEchoGuardTests.TwoVoices()
        let ana = Array(voices.own[0..<5]), ben = Array(voices.own[5..<10])
        let vic = TranscriptRediarizerEchoGuardTests.lines("vic", count: 3, offset: 210, length: 5)
        let vicTurns = vic.map { DiarizedSegment(start: $0.start, end: $0.end + 2, speaker: "S4", qualityScore: 0.9) }
        let segments = voices.segments(own: "Local Speaker 1", bleed: "Local Speaker 2")
            + vic.map { TranscriptRediarizerEchoGuardTests.segment($0, "Local Speaker 1", "local") }
        let (t, cleanup) = try makeRecording(segments: segments)
        defer { cleanup() }
        let wider = DiarizationResult(
            segments: Self.turns(voices.own + vic, "S1") + Self.turns(voices.far + voices.residue, "S2"),
            speakerDatabase: ["S1": Self.vector(0), "S2": Self.vector(1)])
        let regrouped = DiarizationResult(
            segments: Self.turns(ana, "S1") + Self.turns(ben, "S3") + vicTurns + Self.turns(voices.far + voices.residue, "S2"),
            speakerDatabase: ["S1": Self.vector(0), "S2": Self.vector(1), "S3": Self.vector(2), "S4": [0, 0.45, 0, 0, 0.893, 0]])
        let d = RegroupingDiarizer(upTo: [4: wider], exactly: [4: regrouped])
        let outcome = try await redetect(t, "local", at: 3, with: d)
        #expect(d.calls == ["prepare 4", "cluster 4", "exactly 4"])
        #expect(outcome.speakerCount == 1)
        let after = try read(t).segments
        let label = { (lines: [Line]) in
            Set(after.filter { s in s["source"] as? String == "local" && lines.contains { $0.text == s["text"] as? String } }
                .compactMap { $0["speaker"] as? String })
        }
        #expect(label(vic) == label(ana), "Vic stays with Ana, as the clustering had him")
        #expect(label(vic).isDisjoint(with: label(voices.far)), "Vic is not under the echo voice")
    }

    /// The clustering found two people (Ana with two of Ben's lines, and the rest of Ben) beside the echo
    /// voice. The regrouping parts Ana and Ben better, but holds the same two people: the echo voice is
    /// nobody, so it is not more people, and the clustering's answer stands.
    @Test("the echo voice is not counted among the people a regrouping must add")
    func theEchoVoiceIsNotAPersonTheRegroupingAdds() async throws {
        let voices = TranscriptRediarizerEchoGuardTests.TwoVoices()
        let ana = Array(voices.own[0..<5]), ben = Array(voices.own[5..<10])
        let (t, cleanup) = try makeRecording(segments: voices.segments(own: "Local Speaker 1", bleed: "Local Speaker 2"))
        defer { cleanup() }
        let wider = DiarizationResult(
            segments: Self.turns(ana + ben[0..<2], "S1") + Self.turns(Array(ben[2..<5]), "S3")
                + Self.turns(voices.far + voices.residue, "S2"),
            speakerDatabase: ["S1": Self.vector(0), "S2": Self.vector(1), "S3": Self.vector(2)])
        // Ana in two (the smaller part under the floor, merged back), Ben whole, the echo voice as it was.
        let regrouped = DiarizationResult(
            segments: Self.turns(Array(ana[0..<3]), "S1") + Self.turns(Array(ana[3..<5]), "S4") + Self.turns(ben, "S3")
                + Self.turns(voices.far + voices.residue, "S2"),
            speakerDatabase: ["S1": Self.vector(0), "S2": Self.vector(1), "S3": Self.vector(2), "S4": Self.near(0)])
        let d = RegroupingDiarizer(upTo: [4: wider], exactly: [4: regrouped])
        let outcome = try await redetect(t, "local", at: 3, with: d)
        #expect(d.calls == ["prepare 4", "cluster 4", "exactly 4"])
        #expect(outcome.speakerCount == 2)
        #expect(outcome.echoClusters == 1)
        let after = try read(t).segments
        let label = { (lines: [Line]) in
            Set(after.filter { s in s["source"] as? String == "local" && lines.contains { $0.text == s["text"] as? String } }
                .compactMap { $0["speaker"] as? String })
        }
        #expect(label(Array(ben[0..<2])) == label(ana), "the clustering's answer: Ben's first two lines with Ana")
    }

    /// The far side's lines on the mic, nobody of this side speaking: the user was silent, the other
    /// side came through the speakers.
    private static func onlyEcho(_ voices: TranscriptRediarizerEchoGuardTests.TwoVoices) -> [[String: Any]] {
        voices.far.map { TranscriptRediarizerEchoGuardTests.segment($0, "Remote Speaker 1", "remote") }
            + voices.far.map { TranscriptRediarizerEchoGuardTests.segment($0, "Local Speaker 1", "local") }
            + voices.residue.map { TranscriptRediarizerEchoGuardTests.segment($0, "Local Speaker 1", "local") }
    }

    /// Review case A: the mic hears only the other side, re-detected at 1. The clustering finds the
    /// echo voice and nobody; regrouped at 2, K-Means cuts a 5 s fragment off the echo voice. That
    /// fragment is no person, whatever it sounds like: it goes back to the echo voice.
    @Test("a fragment cut off the echo voice is never a person, even when it is the only voice left",
          arguments: [false, true])
    func aFragmentOfTheEchoIsNobody(alike: Bool) async throws {
        let voices = TranscriptRediarizerEchoGuardTests.TwoVoices()
        let (t, cleanup) = try makeRecording(segments: Self.onlyEcho(voices)); defer { cleanup() }
        let wider = DiarizationResult(segments: Self.turns(voices.far + voices.residue, "S1"), speakerDatabase: ["S1": Self.vector(1)])
        let regrouped = DiarizationResult(
            segments: Self.turns(Array(voices.far[0..<9]) + voices.residue, "S1") + Self.turns([voices.far[9]], "S2"),
            speakerDatabase: ["S1": Self.vector(1), "S2": alike ? Self.near(1) : Self.vector(3)])
        let d = RegroupingDiarizer(upTo: [2: wider], exactly: [2: regrouped])
        let outcome = try await redetect(t, "local", at: 1, with: d)
        #expect(d.calls == ["prepare 2", "cluster 2", "exactly 2"])
        #expect(outcome.speakerCount == 0)
        let (after, metadata) = try read(t)
        #expect(metadata["speakers_found_local"] as? Int == 0)
        #expect(Set(labels(after, "local")).count == 1, "every line of the other side under the echo voice")
        let shortfall = try #require(EchoNotice.redetectShortfall(outcome))
        #expect(shortfall.hasPrefix("Found no voice on this channel but the other side's echo"), "\(shortfall)")
    }

    /// Review case B: one person and the echo voice, re-detected at 2. Regrouped at 3, K-Means cuts
    /// the echo voice in two: its bulk, still judged echo, and a 20 s piece too short to be judged as
    /// a cluster, unlike the person but very like the echo voice. The piece goes back to the echo voice.
    @Test("a piece of the echo voice that sounds like it goes back to it, and no speaker is invented")
    func aPieceOfTheEchoIsNotAPerson() async throws {
        let voices = TranscriptRediarizerEchoGuardTests.TwoVoices()
        let (t, cleanup) = try makeRecording(segments: voices.segments(own: "Local Speaker 1", bleed: "Local Speaker 2"))
        defer { cleanup() }
        let wider = DiarizationResult(
            segments: Self.turns(voices.own, "S1") + Self.turns(voices.far + voices.residue, "S2"),
            speakerDatabase: ["S1": Self.vector(0), "S2": Self.vector(1)])
        let regrouped = DiarizationResult(
            segments: Self.turns(voices.own, "S1") + Self.turns(Array(voices.far[0..<6]) + voices.residue, "S2")
                + Self.turns(Array(voices.far[6..<10]), "S3"),
            speakerDatabase: ["S1": Self.vector(0), "S2": Self.vector(1), "S3": Self.near(1)])
        let d = RegroupingDiarizer(upTo: [3: wider], exactly: [3: regrouped])
        let outcome = try await redetect(t, "local", at: 2, with: d)
        #expect(d.calls == ["prepare 3", "cluster 3", "exactly 3"])
        #expect(outcome.speakerCount == 1)
        let (after, metadata) = try read(t)
        #expect(metadata["speakers_found_local"] as? Int == 1)
        let farLabels = Set(after.filter { s in s["source"] as? String == "local" && voices.far.contains { $0.text == s["text"] as? String } }
            .compactMap { $0["speaker"] as? String })
        #expect(farLabels.count == 1, "the other side's lines under one voice, the echo voice")
    }

    /// The regrouping finds the quiet person and cuts a piece off the echo voice; the piece goes back
    /// to it, and the echo is judged on what holds: every line of the other side is the echo voice's,
    /// marked echo, and the record names no other voice of this side as matching the other side.
    @Test("a piece of the echo voice merged back is judged with it, not as the voice it was in the regrouping")
    func theEchoIsJudgedOnWhatHolds() async throws {
        let voices = TranscriptRediarizerEchoGuardTests.TwoVoices()
        let ana = Array(voices.own[0..<5]), ben = Array(voices.own[5..<10])
        let (t, cleanup) = try makeRecording(segments: voices.segments(own: "Local Speaker 1", bleed: "Local Speaker 2"))
        defer { cleanup() }
        let wider = DiarizationResult(
            segments: Self.turns(voices.own, "S1") + Self.turns(voices.far + voices.residue, "S2"),
            speakerDatabase: ["S1": Self.vector(0), "S2": Self.vector(1)])
        let regrouped = DiarizationResult(
            segments: Self.turns(ana, "S1") + Self.turns(ben, "S2") + Self.turns(Array(voices.far[0..<6]) + voices.residue, "S3")
                + Self.turns(Array(voices.far[6..<10]), "S4"),
            speakerDatabase: ["S1": Self.vector(0), "S2": Self.vector(2), "S3": Self.vector(1), "S4": Self.near(1)])
        let d = RegroupingDiarizer(upTo: [3: wider], exactly: [3: regrouped])
        let outcome = try await redetect(t, "local", at: 2, with: d)
        #expect(outcome.speakerCount == 2)
        #expect(outcome.echoClusters == 1)
        let (after, metadata) = try read(t)
        let far = after.filter { s in s["source"] as? String == "local" && voices.far.contains { $0.text == s["text"] as? String } }
        #expect(Set(far.compactMap { $0["speaker"] as? String }).count == 1)
        #expect(far.allSatisfy { $0["echo"] as? Bool == true }, "every line of the other side marked echo")
        let local = (metadata["echo_clusters"] as? [[String: Any]] ?? []).filter { $0["track"] as? String == "local" }
        #expect(local.filter { $0["verdict"] as? String != "echo" }.allSatisfy { ($0["matched_segments"] as? Int ?? 0) == 0 },
                "\(local)")
    }

    /// The echo voice cut into pieces too short to be judged as clusters, each unlike the rest: the
    /// regrouping counts them as people. Its echo voices hold less of the echo than the clustering's
    /// did, so it is not used: the other side's speech would have gone to people of this side.
    @Test("a regrouping that holds less of the echo in echo voices than the clustering did is not used")
    func lessEchoInEchoVoicesIsRefused() async throws {
        let voices = TranscriptRediarizerEchoGuardTests.TwoVoices()
        let (t, cleanup) = try makeRecording(segments: voices.segments(own: "Local Speaker 1", bleed: "Local Speaker 2"))
        defer { cleanup() }
        let wider = DiarizationResult(
            segments: Self.turns(voices.own, "S1") + Self.turns(voices.far + voices.residue, "S2"),
            speakerDatabase: ["S1": Self.vector(0), "S2": Self.vector(1)])
        let regrouped = DiarizationResult(
            segments: Self.turns(voices.own, "S1") + Self.turns(Array(voices.far[0..<5]), "S2")
                + Self.turns(Array(voices.far[5..<10]) + voices.residue, "S3"),
            speakerDatabase: ["S1": Self.vector(0), "S2": Self.vector(3), "S3": Self.vector(4)])
        let d = RegroupingDiarizer(upTo: [3: wider], exactly: [3: regrouped])
        let outcome = try await redetect(t, "local", at: 2, with: d)
        #expect(outcome.speakerCount == 1)
        #expect(outcome.echoClusters == 1)
        let after = try read(t).segments
        let far = after.filter { s in s["source"] as? String == "local" && voices.far.contains { $0.text == s["text"] as? String } }
        #expect(far.allSatisfy { $0["echo"] as? Bool == true }, "the other side's lines are still marked as echo")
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
    /// A #407 build re-detected at 4 and found 4; an older build then re-detected the channel and
    /// wrote only `speaker_count_remote`, the 2 it found. The 4 found is stale: more found than the
    /// count beside it is no record a re-detect writes, so it is not read.
    @Test("a count found above the count stated is stale and not read")
    func aStaleFoundCountIsIgnored() {
        let f = EchoNotice.Findings(metadata: ["speaker_count_remote": 2, "speakers_found_remote": 4])
        #expect(f.recordedPeople["remote"] == 2)
        #expect(f.redetectShortfall(on: "remote") == nil)
        #expect(f.people(on: "remote", rows: ["Remote Speaker 1", "Remote Speaker 2"]) == 2)
    }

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

    /// The regrouping's manager is one more full model stack (#265's bound): held in the forced
    /// managers' one slot, it goes before a forced count's loads, and a forced count's goes before it.
    @Test("an exact count's manager is held in the forced managers' slot and evicted like one")
    func anExactCountsManagerSharesTheForcedSlot() {
        let exact = FluidAudioDiarizer.exactCountKey(4)
        var slots = ForcedManagerSlots()
        #expect(slots.makeRoom(for: 4) == [])
        slots.loaded(4)
        // A re-detect at 4 that found fewer: the stated count's manager goes before the regrouping's loads.
        #expect(slots.makeRoom(for: exact) == [4])
        slots.loaded(exact)
        #expect(slots.held == [exact])
        // The next re-detect: the regrouping's manager goes before the wider pass's loads.
        #expect(slots.makeRoom(for: 5) == [exact])
        slots.loaded(5)
        #expect(slots.held == [5])
        // An embedding's manager, the same.
        #expect(slots.makeRoom(for: FluidAudioDiarizer.embeddingSlot) == [5])
        slots.loaded(FluidAudioDiarizer.embeddingSlot)
        #expect(slots.makeRoom(for: exact) == [FluidAudioDiarizer.embeddingSlot])
    }

    @Test func anotherProvidersAnalysisIsRefused() async {
        let foreign = PreparedSpeakerAnalysis(payload: 1, sampleCount: 16_000, embeddingCount: 3)
        await #expect(throws: ForeignSpeakerAnalysis.self) {
            _ = try await FluidAudioDiarizer().cluster(foreign, exactly: 3)
        }
    }
}
