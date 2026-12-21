import Foundation
import os

/// Which voices of a regrouping hold as people (#407).
///
/// A re-detect at a stated count asks the clusterer for at most that many voices; when it finds
/// fewer, the analysis is regrouped at exactly the stated count (`ExactCountClustering`). That
/// regrouping always gives the count asked for: it finds a voice the clustering folded into
/// another, or it splits one voice in two. Measured on AMI ES2004a (docs/parameters.md, #407), a
/// split of one voice and a real second voice differ in two ways this rule reads:
///
/// - Speech. A regrouping's fragments held 3 to 8 s where no voice was left to find; the shortest
///   real voice it recovered held 21 s. A voice needs `minimumSpeechSeconds` of turns.
/// - Likeness. The parts of one voice it split apart sat at a centroid cosine of 0.45 to 0.90;
///   different people at 0.40 and below. A voice must be no more like any other than
///   `maximumSimilarity`.
///
/// What fails either is merged back into the voice it sounds most like, so every turn keeps a
/// label and none is invented. The rule leans one way on purpose: merging two real people leaves
/// the count short, which the dialog says; keeping a split would invent a speaker, which nothing
/// would say. The regrouping is used only when what holds is more people than the clustering
/// found (`adopt`).
public enum SpeakerCountRescue {
    /// Seconds of turns a voice needs to count as a person.
    public static let minimumSpeechSeconds: Double = 20
    /// The most a voice's vector may be like another's (cosine) and still be another person.
    public static let maximumSimilarity: Float = 0.4

    /// A regrouping with its voices that did not hold merged back.
    public struct Held: Sendable {
        public let result: DiarizationResult
        /// Clusters that are people: neither kept nor merged.
        public let people: Int
        /// Clusters merged back into another.
        public let mergedBack: Int
    }

    /// The clusters of `result` that are people: every cluster with a turn, less the `keeping` ones.
    public static func people(in result: DiarizationResult, keeping: Set<String> = []) -> Int {
        Set(result.segments.map(\.speaker)).subtracting(keeping).count
    }

    /// Whether a regrouping replaces the clustering: only for more people than the clustering found.
    public static func adopt(_ held: Held, over clusteringPeople: Int) -> Bool {
        held.people > clusteringPeople
    }

    /// Merge back every voice of `regrouped` that does not hold, until each one left has enough
    /// speech and is unlike every other.
    ///
    /// Each round merges one cluster: first the one with the least speech under the floor, into the
    /// voice nearest it (the one with the most speech without vectors to compare); then one with no
    /// vector to compare, into the one with the most speech; then, of the two most alike above the
    /// limit, the one with less speech into the other. The survivor keeps its own vector, as
    /// `SpeakerCountEnforcer` does. Ties go by first appearance, so the same regrouping gives the
    /// same voices every time.
    ///
    /// - Parameter keeping: clusters that are not people (the echo voices, #243): never merged,
    ///   never merged into, not counted.
    public static func distinctVoices(in regrouped: DiarizationResult, keeping: Set<String> = []) -> Held {
        var order: [String] = []
        var speech: [String: Double] = [:]
        for s in regrouped.segments {
            if speech[s.speaker] == nil { order.append(s.speaker) }
            speech[s.speaker, default: 0] += max(0, s.end - s.start)
        }
        let rank = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
        var live = order.filter { !keeping.contains($0) }
        // A vector with no direction (all zeros) is no vector.
        let vectors = regrouped.speakerDatabase.filter { _, v in v.contains { $0 != 0 } }
        var resolved = Dictionary(uniqueKeysWithValues: order.map { ($0, $0) })

        func less(_ a: String, _ b: String) -> Bool {
            let da = speech[a] ?? 0, db = speech[b] ?? 0
            return da == db ? (rank[a] ?? 0) < (rank[b] ?? 0) : da < db
        }
        func cosine(_ a: String, _ b: String) -> Float? {
            guard let va = vectors[a], let vb = vectors[b] else { return nil }
            return SpeakerReconciler.cosineSimilarity(va, vb)
        }
        func merge(_ victim: String, into target: String) {
            for (original, current) in resolved where current == victim { resolved[original] = target }
            speech[target, default: 0] += speech[victim] ?? 0
            speech[victim] = nil
            live.removeAll { $0 == victim }
        }
        /// The voice `victim` sounds most like; the one with the most speech when there is nothing to compare.
        func nearest(_ victim: String) -> String? {
            let others = live.filter { $0 != victim }
            let scored = others.compactMap { other in cosine(victim, other).map { (other, $0) } }
            if let best = scored.max(by: { a, b in a.1 == b.1 ? (rank[a.0] ?? 0) > (rank[b.0] ?? 0) : a.1 < b.1 }) {
                return best.0
            }
            return others.max(by: less)
        }

        while live.count > 1 {
            if let victim = live.filter({ (speech[$0] ?? 0) < minimumSpeechSeconds }).min(by: less),
               let target = nearest(victim) {
                merge(victim, into: target)
                continue
            }
            if let victim = live.filter({ vectors[$0] == nil }).min(by: less),
               let target = live.filter({ $0 != victim }).max(by: less) {
                merge(victim, into: target)
                continue
            }
            var closest: (String, String, Float)?
            for (i, a) in live.enumerated() {
                for b in live[(i + 1)...] {
                    guard let c = cosine(a, b), c > maximumSimilarity else { continue }
                    if closest == nil || c > closest!.2 { closest = (a, b, c) }
                }
            }
            guard let (a, b, _) = closest else { break }
            if less(a, b) { merge(a, into: b) } else { merge(b, into: a) }
        }

        let merged = Set(resolved.filter { $0.key != $0.value }.keys)
        guard !merged.isEmpty else { return Held(result: regrouped, people: live.count, mergedBack: 0) }
        let segments = regrouped.segments.map { seg -> DiarizedSegment in
            guard let target = resolved[seg.speaker], target != seg.speaker else { return seg }
            return DiarizedSegment(start: seg.start, end: seg.end, speaker: target, qualityScore: seg.qualityScore)
        }
        return Held(result: DiarizationResult(segments: segments,
                                              speakerDatabase: regrouped.speakerDatabase.filter { !merged.contains($0.key) }),
                    people: live.count, mergedBack: merged.count)
    }
}
