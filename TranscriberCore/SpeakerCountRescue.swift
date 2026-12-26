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
/// the clustering did, and its echo voices were handed no person (`judge`).
public enum SpeakerCountRescue {
    /// Seconds of turns a voice needs to count as a person; and the seconds of a person's lines the
    /// echo voices may not be handed (`handedToEcho`).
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
        /// The voices merged back for likeness alone (#407 follow-up): each had enough speech to be a
        /// person and was folded into another voice only because the two were more alike than the limit.
        /// What the rename dialog may offer the user to keep apart (`Verdict.candidates`). In merge order.
        public var refused: [Refusal] = []
    }

    /// A voice with enough speech that the merge-back folded into another for being too like it.
    ///
    /// On a real call two people sat at a cosine of 0.91 and 0.52 to the person they were split from and
    /// the likeness limit folded both back; on AMI the same limit kept 40 overstated counts from inventing
    /// people. No limit tells these apart, so the limit stays and the person who was there decides: the
    /// rename dialog offers the voice, never adopts it (`RedetectCandidates`). Numbers and cluster ids only.
    public struct Refusal: Sendable, Equatable {
        /// The regrouping's cluster that was folded.
        public let voice: String
        /// The regrouping's clusters whose turns this voice held when it was folded: its own, and the
        /// pieces too short to hold that went into it first. Never a cluster of an earlier refusal.
        public let members: Set<String>
        /// The voice it went into, as it stands once every merge is done.
        public let into: String
        /// The likeness that folded it: its vector against the voice it was merged with.
        public let cosine: Float
        /// Seconds of turns `members` hold in the regrouping.
        public let speech: Double
    }

    /// What the echo check says about a diarization (the mic channel; the remote channel has none).
    ///
    /// What it cannot see: the echo of a second remote speaker that matched no line, cut off as a voice
    /// of its own, is nobody's echo here — neither in `coverage` nor among the lines handed to an echo
    /// voice — and may hold as a person when it clears the floor and the likeness limit.
    public struct EchoJudgement: Sendable, Equatable {
        /// The clusters judged echo: the other side's voice, not a person.
        public let clusterIDs: Set<String>
        /// How much of the echo the echo voices hold (the mic lines matched to the other side that
        /// fall in an echo cluster). Compared only with another judgement of the same channel.
        public let coverage: Double
        /// The channel's lines, each where this diarization places it: the same lines in the same order
        /// in every judgement of one re-detect, so a line is followed from one diarization to another by
        /// its place in this list. Empty without a check.
        public let lines: [Line]
        /// Seconds of turns per cluster of the diarization judged: what a cluster needs to hold as a person.
        public let speech: [String: Double]

        /// A line of the channel's transcript.
        public struct Line: Sendable, Equatable {
            public let seconds: Double
            /// The line repeats speech of the other side (the check's match: the words, not the cluster, so
            /// the same in every judgement).
            public let matched: Bool
            /// The diarizer's cluster the line falls in; nil when no turn of one covers it (unattributed).
            public let cluster: String?

            public init(seconds: Double, matched: Bool, cluster: String?) {
                self.seconds = seconds
                self.matched = matched
                self.cluster = cluster
            }
        }

        public init(clusterIDs: Set<String>, coverage: Double, lines: [Line] = [], speech: [String: Double] = [:]) {
            self.clusterIDs = clusterIDs
            self.coverage = coverage
            self.lines = lines
            self.speech = speech
        }

        /// A judgement of `result`, its turns giving each cluster's speech.
        public init(of result: DiarizationResult, clusterIDs: Set<String>, coverage: Double, lines: [Line]) {
            var speech: [String: Double] = [:]
            for s in result.segments { speech[s.speaker, default: 0] += max(0, s.end - s.start) }
            self.init(clusterIDs: clusterIDs, coverage: coverage, lines: lines, speech: speech)
        }

        public static let none = EchoJudgement(clusterIDs: [], coverage: 0)

        /// Line `i` sits in an echo voice.
        func isEcho(_ i: Int) -> Bool {
            guard lines.indices.contains(i), let cluster = lines[i].cluster else { return false }
            return clusterIDs.contains(cluster)
        }

        /// Line `i` sits in a voice that holds as a person here: not an echo voice, `floor` seconds of turns.
        /// Unattributed speech is nobody's.
        func isPerson(_ i: Int, floor: Double) -> Bool {
            guard lines.indices.contains(i), let cluster = lines[i].cluster, !clusterIDs.contains(cluster) else { return false }
            return (speech[cluster] ?? 0) >= floor
        }
    }

    /// A regrouping judged.
    public struct Verdict: Sendable {
        /// The regrouping with what did not hold merged back.
        public let held: Held
        /// The people that hold once the echo is judged again on `held.result`.
        public let people: Int
        /// The echo check on `held.result`.
        public let echo: EchoJudgement
        /// Seconds of lines that match nothing on the other side, sat in a person in the clustering or in
        /// the regrouping, and sit in an echo voice of `held.result` (`handedToEcho`).
        public let handedToEcho: Double
        /// Voices of the regrouping that held as people, their lines not the echo, that the merge-back
        /// folded into an echo voice (`personsFolded`).
        public let personsFolded: Int
        /// Whether `held.result` replaces the clustering.
        public let adopted: Bool
        /// The voices refused for likeness alone that the user may be offered to keep apart
        /// (`Held.refused`), with every echo rule kept: none when the regrouping failed an echo rule
        /// (`judge`), none that folds into an echo voice, and none that, kept apart, would be judged
        /// echo, would leave less of the echo in echo voices than the clustering's, or would hand the
        /// echo voices a person's lines. Never adopted here.
        public var candidates: [Refusal] = []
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
    /// calls echo would hand the other side's speech to a person. Nor when the echo voices were handed
    /// a person: a voice that held as a person, its lines not the echo, folded into one by the
    /// merge-back (`personsFolded`), or `minimumSpeechSeconds` or more of lines that match nothing on the
    /// other side and sat in a person, in the clustering or in the regrouping (`handedToEcho`) — the
    /// clusterer may put a person in the echo voice itself, and a person who sounds like the other side
    /// is folded into it. Each line is followed by its place in `EchoJudgement.lines`, not summed.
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
        let handed = handedToEcho(second, from: [clusteringEcho, first], floor: rule.floor)
        let folded = personsFolded(first, into: second, floor: rule.floor)
        let echoHolds = second.coverage >= clusteringEcho.coverage - coverageTolerance
            && handed < minimumSpeechSeconds
            && folded == 0
        let adopted = people > clusteringPeople && echoHolds
        var verdict = Verdict(held: held, people: people, echo: second, handedToEcho: handed, personsFolded: folded, adopted: adopted)
        // A regrouping that failed an echo rule offers nothing: its voices are not judged one by one.
        guard echoHolds else { return verdict }
        verdict.candidates = held.refused.filter { refusal in
            // Into the other side's voice: a person is never offered out of the echo.
            guard !first.clusterIDs.contains(refusal.into), !second.clusterIDs.contains(refusal.into) else { return false }
            // Kept apart, the echo judged again: not echo itself, the echo voices holding as much as the
            // clustering's, and handed no person.
            let apart = judge(restoring(refusal, in: held, from: regrouped))
            return !apart.clusterIDs.contains(refusal.voice)
                && apart.coverage >= clusteringEcho.coverage - coverageTolerance
                && handedToEcho(apart, from: [clusteringEcho, first], floor: rule.floor) < minimumSpeechSeconds
        }
        return verdict
    }

    /// `held.result` with one refused voice kept apart: the turns of its `members` carry its id again,
    /// every other turn as the merge-back left it. `held` must be `regrouped`'s, turn for turn.
    public static func restoring(_ refusal: Refusal, in held: Held, from regrouped: DiarizationResult) -> DiarizationResult {
        guard held.result.segments.count == regrouped.segments.count else { return held.result }
        let segments = zip(regrouped.segments, held.result.segments).map { original, now -> DiarizedSegment in
            guard refusal.members.contains(original.speaker) else { return now }
            return DiarizedSegment(start: now.start, end: now.end, speaker: refusal.voice, qualityScore: now.qualityScore)
        }
        var database = held.result.speakerDatabase
        database[refusal.voice] = regrouped.speakerDatabase[refusal.voice]
        return DiarizationResult(segments: segments, speakerDatabase: database)
    }

    /// The seconds of lines that match nothing on the other side, sat in a person in any of `before`,
    /// and sit in an echo voice in `after`: a person's speech the echo voices were handed, or the echo's
    /// own lines the text check missed (residue) that a person held. The two cannot be told apart here,
    /// so both count. Lines that only move among echo voices and unattributed speech do not, nor lines
    /// that sat in a voice too short to hold as a person (a piece the merge-back puts back).
    static func handedToEcho(_ after: EchoJudgement, from before: [EchoJudgement], floor: Double) -> Double {
        var seconds = 0.0
        for i in after.lines.indices where !after.lines[i].matched && after.isEcho(i)
            && before.contains(where: { $0.isPerson(i, floor: floor) }) {
            seconds += after.lines[i].seconds
        }
        return seconds
    }

    /// The voices that hold as people in `first` and whose lines the echo check would not call echo
    /// (matched under `EchoDeduplicator.clusterShareThreshold` of their seconds), with lines in an echo
    /// voice in `second`: a person folded into the other side's voice, however few seconds of lines it
    /// has. The floor counts turns and a voice may hold fewer seconds of lines than of turns; a voice
    /// with no line hands the echo nothing. A piece of the echo voice — its lines mostly the echo — goes
    /// back to it.
    static func personsFolded(_ first: EchoJudgement, into second: EchoJudgement, floor: Double) -> Int {
        var seconds: [String: Double] = [:], matched: [String: Double] = [:], folded: Set<String> = []
        for i in first.lines.indices where first.isPerson(i, floor: floor) {
            guard let cluster = first.lines[i].cluster else { continue }
            seconds[cluster, default: 0] += first.lines[i].seconds
            if first.lines[i].matched { matched[cluster, default: 0] += first.lines[i].seconds }
            if second.isEcho(i) { folded.insert(cluster) }
        }
        return folded.filter { (matched[$0] ?? 0) / (seconds[$0] ?? 0) < EchoDeduplicator.clusterShareThreshold }.count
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
        // The regrouping's clusters each voice holds now, and the voices folded for likeness alone.
        var members = Dictionary(uniqueKeysWithValues: order.map { ($0, Set([$0])) })
        var refusals: [(voice: String, members: Set<String>, cosine: Float)] = []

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
            members[target, default: []].formUnion(members[victim] ?? [])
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
            guard let (a, b, c) = closest else { break }
            let (victim, target) = less(a, b) ? (a, b) : (b, a)
            // Enough speech, folded for likeness alone: kept as a refusal the user may answer. Its own
            // turns only — a cluster an earlier refusal holds stays that refusal's.
            let earlier = refusals.reduce(into: Set<String>()) { $0.formUnion($1.members) }
            refusals.append((victim, (members[victim] ?? [victim]).subtracting(earlier), c))
            merge(victim, into: target)
        }

        let people = live.filter { !stranded.contains($0) }.count
        let merged = Set(resolved.filter { $0.key != $0.value }.keys)
        guard !merged.isEmpty else { return Held(result: regrouped, people: people, mergedBack: 0) }
        // Turns are counted in the regrouping as it came: a refusal's speech is its own members'.
        var own: [String: Double] = [:]
        for s in regrouped.segments { own[s.speaker, default: 0] += max(0, s.end - s.start) }
        // Every voice still live at the likeness step has `floor` seconds of turns or more (the floor's
        // merges come first each round), and its members never lose its own turns.
        let refused = refusals.compactMap { r -> Refusal? in
            guard let into = resolved[r.voice] else { return nil }
            return Refusal(voice: r.voice, members: r.members, into: into, cosine: r.cosine,
                           speech: r.members.reduce(0) { $0 + (own[$1] ?? 0) })
        }
        let segments = regrouped.segments.map { seg -> DiarizedSegment in
            guard let target = resolved[seg.speaker], target != seg.speaker else { return seg }
            return DiarizedSegment(start: seg.start, end: seg.end, speaker: target, qualityScore: seg.qualityScore)
        }
        return Held(result: DiarizationResult(segments: segments,
                                              speakerDatabase: regrouped.speakerDatabase.filter { !merged.contains($0.key) }),
                    people: people, mergedBack: merged.count, refused: refused)
    }
}
