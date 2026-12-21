import Foundation

/// Which voices of a regrouping hold as people, and whether the regrouping is used (#407).
///
/// A re-detect at a stated count asks the clusterer for at most that many voices; when it finds
/// fewer, the analysis is regrouped at exactly the stated count plus the echo voices it found
/// (`ExactCountClustering`). That regrouping always gives the count asked for: it finds a voice
/// the clustering folded into another, or it splits one voice — a person's, or the echo voice of
/// the other side through the speakers — in two. Measured on AMI mixes and echo mixes
/// (docs/parameters.md, #407), a piece and a real second voice tend to differ in two ways this
/// rule reads, though neither separates them cleanly:
///
/// - Speech. Most pieces held under 20 s, two held 27 and 36 s; the real voices recovered held
///   21 to 43 s. A voice needs `minimumSpeechSeconds` of turns.
/// - Likeness. Pieces of one voice sat at a centroid cosine of 0.21 to 0.95 to each other; two
///   people at -0.04 to 0.44, a person and the echo at 0.30 or less, and the recovered voices at
///   0.37 or less to every other. A voice must be no more like any other, the echo voices
///   included, than `maximumSimilarity`.
///
/// The two pieces that cleared both were not used by luck, not by a rule aimed at them: the 36 s
/// one because the clustering had already split the same voice (had it found the two people, the
/// regrouping would have been used and said three), the 27 s one because its echo voices held 5 s
/// less of the echo. A likeness limit of 0.3, or a 40 s floor above 0.3, stops both and loses five
/// of the six voices recovered (docs/parameters.md); which to keep is the owner's call.
///
/// What fails either is merged back into the voice it sounds most like — an echo voice included,
/// so a piece of the other side's voice goes back to it — and every turn keeps a label: nothing is
/// invented, nothing dropped. The rule leans one way on purpose: merging two real people leaves the
/// count short, which the dialog says; keeping a split would invent a speaker, which nothing would
/// say. The regrouping is used only when the voices that hold, the echo judged again on them, are
/// more people than the clustering found, it keeps at least as much of the echo in echo voices as
/// the clustering did, and its echo voices gained no voice's worth of speech that is not the echo
/// (`judge`).
public enum SpeakerCountRescue {
    /// Seconds of turns a voice needs to count as a person.
    public static let minimumSpeechSeconds: Double = 20
    /// The most a voice's vector may be like another's (cosine) and still be another person.
    public static let maximumSimilarity: Float = 0.4
    /// How much less of the echo a regrouping's echo voices may hold and still hold as much as the
    /// clustering's: the same lines summed in another order (no line is this short).
    public static let coverageTolerance: Double = 0.05

    /// The thresholds a regrouping is judged by. Only `standard` is ever used to judge one; the others
    /// are what the measurement compares it with (`RedetectCountMeasurement`).
    struct Rule: Sendable {
        /// Seconds of turns a voice needs.
        var floor: Double = minimumSpeechSeconds
        /// The most a voice may be like another and still be another person.
        var limit: Float = maximumSimilarity
        /// A voice more like another than `joint.likeness` (and no more than `limit`) needs
        /// `joint.floor` seconds instead of `floor`.
        var joint: (likeness: Float, floor: Double)?

        static let standard = Rule()
    }

    /// A regrouping with its voices that did not hold merged back.
    public struct Held: Sendable {
        public let result: DiarizationResult
        /// Clusters that hold as people: not kept, not merged, with enough speech.
        public let people: Int
        /// Clusters merged back into another.
        public let mergedBack: Int
    }

    /// What the echo check says about a diarization (the mic channel; the remote channel has none).
    public struct EchoJudgement: Sendable, Equatable {
        /// The clusters judged echo: the other side's voice, not a person.
        public let clusterIDs: Set<String>
        /// How much of the echo the echo voices hold (the mic lines matched to the other side that
        /// fall in an echo cluster). Compared only with another judgement of the same channel.
        public let coverage: Double
        /// The seconds of mic lines in echo clusters that match nothing on the other side: residue of
        /// the echo the text check missed, or a person's speech folded into an echo voice. Compared
        /// only with another judgement of the same channel.
        ///
        /// What it cannot see: the echo of a second remote speaker that matched no line, cut off as a
        /// voice of its own, counts as nobody's echo — neither here nor in `coverage` — and may hold
        /// as a person when it clears the floor and the likeness limit.
        public let unmatched: Double

        public init(clusterIDs: Set<String>, coverage: Double, unmatched: Double = 0) {
            self.clusterIDs = clusterIDs
            self.coverage = coverage
            self.unmatched = unmatched
        }

        public static let none = EchoJudgement(clusterIDs: [], coverage: 0)
    }

    /// A regrouping judged.
    public struct Verdict: Sendable {
        /// The regrouping with what did not hold merged back.
        public let held: Held
        /// The people that hold once the echo is judged again on `held.result`.
        public let people: Int
        /// The echo check on `held.result`.
        public let echo: EchoJudgement
        /// Whether `held.result` replaces the clustering.
        public let adopted: Bool
    }

    /// The clusters of `result` that are people: every cluster with a turn, less the `keeping` ones.
    public static func people(in result: DiarizationResult, keeping: Set<String> = []) -> Int {
        Set(result.segments.map(\.speaker)).subtracting(keeping).count
    }

    /// The clusters of `result` that hold as people: not in `keeping`, with at least
    /// `minimumSpeechSeconds` of turns.
    public static func peopleThatHold(in result: DiarizationResult, keeping: Set<String> = []) -> Int {
        peopleThatHold(in: result, keeping: keeping, rule: .standard)
    }

    static func peopleThatHold(in result: DiarizationResult, keeping: Set<String>, rule: Rule) -> Int {
        var speech: [String: Double] = [:]
        for s in result.segments where !keeping.contains(s.speaker) { speech[s.speaker, default: 0] += max(0, s.end - s.start) }
        return speech.values.filter { $0 >= rule.floor }.count
    }

    /// Judge a regrouping against the clustering it would replace.
    ///
    /// The echo is judged on the regrouping (`judge`), the voices that do not hold are merged back
    /// around the echo voices it found, the echo is judged again on what is left, and the people are
    /// counted from that second judgement. Used only for more people than the clustering found, and
    /// only when the echo voices still hold at least as much of the echo as the clustering's did (to
    /// `coverageTolerance`): a regrouping that split the echo voice into pieces the check no longer
    /// calls echo would hand the other side's speech to a person. Nor when the echo voices gained
    /// `minimumSpeechSeconds` or more of speech that matches nothing on the other side, against the
    /// clustering's echo voices or against the regrouping's own before the merge-back: a person
    /// folded into an echo voice — one who sounds like the other side — would be handed to it.
    public static func judge(_ regrouped: DiarizationResult, clusteringPeople: Int, clusteringEcho: EchoJudgement,
                             judge: (DiarizationResult) -> EchoJudgement) -> Verdict {
        self.judge(regrouped, clusteringPeople: clusteringPeople, clusteringEcho: clusteringEcho, rule: .standard, judge: judge)
    }

    static func judge(_ regrouped: DiarizationResult, clusteringPeople: Int, clusteringEcho: EchoJudgement, rule: Rule,
                      judge: (DiarizationResult) -> EchoJudgement) -> Verdict {
        let first = judge(regrouped)
        let held = distinctVoices(in: regrouped, keeping: first.clusterIDs, rule: rule)
        let second = judge(held.result)
        let people = peopleThatHold(in: held.result, keeping: second.clusterIDs, rule: rule)
        // Speech the echo voices gained that is not the echo, against the clustering's echo voices and
        // against the regrouping's own (what the merge-back folded in): a voice's worth is a person.
        let gained = second.unmatched - min(clusteringEcho.unmatched, first.unmatched)
        let adopted = people > clusteringPeople
            && second.coverage >= clusteringEcho.coverage - coverageTolerance
            && gained < minimumSpeechSeconds
        return Verdict(held: held, people: people, echo: second, adopted: adopted)
    }

    /// Merge back every voice of `regrouped` that does not hold, until each one left has enough
    /// speech and is unlike every other voice, the kept ones included.
    ///
    /// Each round merges one cluster: first the one with the least speech under the floor, into the
    /// voice nearest it, kept or not (with nothing to compare, the voice with the most speech); then
    /// one more like a kept voice than the limit, into that kept voice; then one with no vector to
    /// compare, into the voice with the most speech; then, of the two most alike above the limit, the
    /// one with less speech into the other. The survivor keeps its own vector, as
    /// `SpeakerCountEnforcer` does. A voice under the floor with nowhere to go (the only voice there
    /// is) keeps its turns and is no person. Ties go by first appearance, so the same regrouping
    /// gives the same voices every time.
    ///
    /// - Parameter keeping: clusters that are not people (the echo voices, #243): never merged, never
    ///   counted; a piece of one goes back into it.
    public static func distinctVoices(in regrouped: DiarizationResult, keeping: Set<String> = []) -> Held {
        distinctVoices(in: regrouped, keeping: keeping, rule: .standard)
    }

    static func distinctVoices(in regrouped: DiarizationResult, keeping: Set<String>, rule: Rule) -> Held {
        var order: [String] = []
        var speech: [String: Double] = [:]
        for s in regrouped.segments {
            if speech[s.speaker] == nil { order.append(s.speaker) }
            speech[s.speaker, default: 0] += max(0, s.end - s.start)
        }
        let rank = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
        var live = order.filter { !keeping.contains($0) }
        let kept = order.filter { keeping.contains($0) }
        // A vector with no direction (all zeros) is no vector.
        let vectors = regrouped.speakerDatabase.filter { _, v in v.contains { $0 != 0 } }
        var resolved = Dictionary(uniqueKeysWithValues: order.map { ($0, $0) })
        var stranded: Set<String> = []

        func less(_ a: String, _ b: String) -> Bool {
            let da = speech[a] ?? 0, db = speech[b] ?? 0
            return da == db ? (rank[a] ?? 0) < (rank[b] ?? 0) : da < db
        }
        func cosine(_ a: String, _ b: String) -> Float? {
            guard let va = vectors[a], let vb = vectors[b] else { return nil }
            return SpeakerReconciler.cosineSimilarity(va, vb)
        }
        /// Higher cosine first; on a tie, the earlier voice.
        func closer(_ a: (String, Float), _ b: (String, Float)) -> Bool {
            a.1 == b.1 ? (rank[a.0] ?? 0) > (rank[b.0] ?? 0) : a.1 < b.1
        }
        func merge(_ victim: String, into target: String) {
            for (original, current) in resolved where current == victim { resolved[original] = target }
            speech[target, default: 0] += speech[victim] ?? 0
            speech[victim] = nil
            live.removeAll { $0 == victim }
        }
        /// The voice `victim` sounds most like, kept or not; with nothing to compare, the other live
        /// voice with the most speech, else the kept one with the most.
        func nearest(_ victim: String) -> String? {
            let others = live.filter { $0 != victim }
            if let best = (others + kept).compactMap({ other in cosine(victim, other).map { (other, $0) } }).max(by: closer) {
                return best.0
            }
            return others.max(by: less) ?? kept.max(by: less)
        }

        /// The speech `voice` needs: more under a joint rule when it is close to another voice.
        func floor(_ voice: String) -> Double {
            guard let joint = rule.joint else { return rule.floor }
            let likeness = (live + kept).filter { $0 != voice }.compactMap { cosine(voice, $0) }.max() ?? -1
            return likeness > joint.likeness ? max(rule.floor, joint.floor) : rule.floor
        }

        while true {
            // Too little speech to be told apart: whatever it sounds like, not a person of its own.
            if let victim = live.filter({ (speech[$0] ?? 0) < floor($0) && !stranded.contains($0) }).min(by: less) {
                if let target = nearest(victim) { merge(victim, into: target) } else { stranded.insert(victim) }
                continue
            }
            // A piece of an echo voice: back into it.
            var piece: (voice: String, echo: String, cosine: Float)?
            for voice in live {
                for echo in kept {
                    guard let c = cosine(voice, echo), c > rule.limit else { continue }
                    if piece == nil || c > piece!.cosine { piece = (voice, echo, c) }
                }
            }
            if let piece {
                merge(piece.voice, into: piece.echo)
                continue
            }
            // Nothing to compare it with: it cannot be told apart.
            if let victim = live.filter({ vectors[$0] == nil }).min(by: less),
               let target = live.filter({ $0 != victim }).max(by: less) ?? kept.max(by: less) {
                merge(victim, into: target)
                continue
            }
            var closest: (String, String, Float)?
            for (i, a) in live.enumerated() {
                for b in live[(i + 1)...] {
                    guard let c = cosine(a, b), c > rule.limit else { continue }
                    if closest == nil || c > closest!.2 { closest = (a, b, c) }
                }
            }
            guard let (a, b, _) = closest else { break }
            if less(a, b) { merge(a, into: b) } else { merge(b, into: a) }
        }

        let people = live.filter { !stranded.contains($0) }.count
        let merged = Set(resolved.filter { $0.key != $0.value }.keys)
        guard !merged.isEmpty else { return Held(result: regrouped, people: people, mergedBack: 0) }
        let segments = regrouped.segments.map { seg -> DiarizedSegment in
            guard let target = resolved[seg.speaker], target != seg.speaker else { return seg }
            return DiarizedSegment(start: seg.start, end: seg.end, speaker: target, qualityScore: seg.qualityScore)
        }
        return Held(result: DiarizationResult(segments: segments,
                                              speakerDatabase: regrouped.speakerDatabase.filter { !merged.contains($0.key) }),
                    people: people, mergedBack: merged.count)
    }
}
