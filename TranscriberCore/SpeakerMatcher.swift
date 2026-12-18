import Foundation

/// Decides, for each speaker row of one transcript, whether a saved person is recognised, suggested
/// or neither (#68, spec §3). Pure: candidates × people × policy in, one decision per row out.
///
/// A row is **recognised** only when all hold, else **suggested** at a score of at least `suggest`:
/// 1. score ≥ `auto` and score − the runner-up person's ≥ `margin`, the runner-up taken before the
///    Me and heard-remotely filters below (a person left out still makes the row too close to call);
/// 2. the candidate has ≥ `minimumSecondsToRecognise` of speech and passes the consistency gate;
/// 3. the person has a print from the same channel (local/remote): cross-channel is suggest-only;
/// 4. the person is not on hold and has ≥ `autoMinRecordings` confirmed recordings;
/// 5. one person ↔ one row: a person who reaches `suggest` on two rows is recognised on neither
///    (likely one voice split in two), which also makes the tier one-to-one;
/// 6. a person matched (≥ `suggest`) on the remote channel is never offered on the mic channel
///    (bleed the echo check missed).
/// Me is matched only on the mic channel: a remote row whose best match is Me is skipped
/// (`own_voice_on_remote`, #252's case). Nothing is recognised while `policy.canRecognise` is false.
///
/// Score = cosine(candidate, mean of the person's L2-normalised prints), over the person's prints of
/// the candidate's model identity only. Logs nothing: scores and ids are the caller's to record.
public enum SpeakerMatcher {

    public struct ScoredPerson: Equatable, Sendable {
        public let person: UUID
        public let score: Double

        public init(person: UUID, score: Double) {
            self.person = person
            self.score = score
        }
    }

    public enum SkipReason: String, Equatable, Sendable {
        /// The candidate's vector is empty, not finite, zero or of the wrong length.
        case invalidPrint = "invalid_print"
        /// Under `minimumSecondsToSuggest` of clean speech.
        case tooLittleSpeech = "too_little_speech"
        /// A remote row that sounds most like the user.
        case ownVoiceOnRemote = "own_voice_on_remote"
    }

    public enum Decision: Equatable, Sendable {
        case recognised(ScoredPerson, runnerUp: Double?)
        /// Best first, at most `SpeakerMemoryPolicy.maxSuggestions`.
        case suggested([ScoredPerson])
        case noMatch
        case skipped(SkipReason)
    }

    public static func decide(
        candidates: [CandidatePrint], people: [Person], policy: SpeakerMemoryPolicy
    ) -> [SpeakerRow: Decision] {
        var decisions: [SpeakerRow: Decision] = [:]

        // Every row's eligible people, best first, before the cross-row rules.
        var ranked: [SpeakerRow: [ScoredPerson]] = [:]
        // Before the Me and heard-remotely filters: who is left out is not offered, but still makes
        // the row too close to call.
        var unfiltered: [SpeakerRow: [ScoredPerson]] = [:]
        var usable: [CandidatePrint] = []
        for candidate in candidates {
            guard candidate.vector.count == candidate.model.dimension,
                  VoiceprintMath.normalised(candidate.vector) != nil else {
                decisions[candidate.row] = .skipped(.invalidPrint)
                continue
            }
            guard candidate.seconds >= SpeakerMemoryPolicy.minimumSecondsToSuggest else {
                decisions[candidate.row] = .skipped(.tooLittleSpeech)
                continue
            }
            let scores = people.compactMap { person -> ScoredPerson? in
                guard let centroid = centroid(of: person, model: candidate.model),
                      let score = VoiceprintMath.cosine(candidate.vector, centroid) else { return nil }
                return ScoredPerson(person: person.id, score: score)
            }.sorted { $0.score > $1.score }
            ranked[candidate.row] = scores
            unfiltered[candidate.row] = scores
            usable.append(candidate)
        }

        let byID = Dictionary(people.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let isMe: (UUID) -> Bool = { byID[$0]?.isMe == true }

        // Me on the remote channel: skip the row when Me is its best match, else leave Me out.
        for candidate in usable where !candidate.row.isLocal {
            let scores = ranked[candidate.row] ?? []
            if let top = scores.first, isMe(top.person), top.score >= policy.suggest {
                decisions[candidate.row] = .skipped(.ownVoiceOnRemote)
                ranked[candidate.row] = nil
            } else {
                ranked[candidate.row] = scores.filter { !isMe($0.person) }
            }
        }

        // Rule 6: whoever the remote channel matched is not offered on the mic.
        let heardRemotely = Set(usable.filter(\.row.isRemote).flatMap { candidate in
            (ranked[candidate.row] ?? []).filter { $0.score >= policy.suggest }.map(\.person)
        })
        for candidate in usable where candidate.row.isLocal {
            ranked[candidate.row] = ranked[candidate.row]?.filter { !heardRemotely.contains($0.person) }
        }

        // Rule 5: a person reaching suggest on two rows is recognised on neither.
        var rowsReached: [UUID: Int] = [:]
        for scores in ranked.values {
            for scored in scores where scored.score >= policy.suggest { rowsReached[scored.person, default: 0] += 1 }
        }

        for candidate in usable {
            guard let scores = ranked[candidate.row] else { continue }
            let offered = scores.filter { $0.score >= policy.suggest }
            guard let top = offered.first, let person = byID[top.person] else {
                decisions[candidate.row] = .noMatch
                continue
            }
            let runnerUp = unfiltered[candidate.row]?.first { $0.person != top.person }?.score
            let recognisable = policy.canRecognise
                && top.score >= policy.auto
                && top.score - (runnerUp ?? -1) >= policy.margin
                && candidate.seconds >= SpeakerMemoryPolicy.minimumSecondsToRecognise
                && candidate.consistency >= policy.consistency
                && hasPrint(person, track: candidate.row.track, model: candidate.model)
                && !person.isOnHold
                && person.recordings >= policy.autoMinRecordings
                && rowsReached[top.person, default: 0] < 2
            decisions[candidate.row] = recognisable
                ? .recognised(top, runnerUp: runnerUp)
                : .suggested(Array(offered.prefix(SpeakerMemoryPolicy.maxSuggestions)))
        }
        return decisions
    }

    /// The prints that can be compared with a candidate of `model`: that identity, its length, a direction.
    static func comparablePrints(of person: Person, model: VoiceprintModelIdentity) -> [Voiceprint] {
        person.prints.filter {
            $0.model == model && $0.vector.count == model.dimension && VoiceprintMath.normalised($0.vector) != nil
        }
    }

    static func centroid(of person: Person, model: VoiceprintModelIdentity) -> [Float]? {
        VoiceprintMath.centroid(comparablePrints(of: person, model: model).map(\.vector))
    }

    static func hasPrint(_ person: Person, track: String, model: VoiceprintModelIdentity) -> Bool {
        comparablePrints(of: person, model: model).contains { $0.track == track }
    }
}
