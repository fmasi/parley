import Foundation
import Testing
@testable import TranscriberCore

/// The pure matcher (#68, spec §3). Synthetic vectors only: a candidate on axis 0 and a person's
/// print `cos θ·e0 + sin θ·e_k` score exactly cos θ against each other.
@Suite struct SpeakerMatcherTests {

    static let dimension = 8
    static let model = VoiceprintModelIdentity(provider: "test", revision: "r1", digest: "abc", dimension: dimension, recipe: 1)
    static let otherModel = VoiceprintModelIdentity(provider: "test", revision: "r2", digest: "def", dimension: dimension, recipe: 1)

    static let calibrated = SpeakerMemoryPolicy(
        auto: 0.70, suggest: 0.50, margin: 0.10, consistency: 0.50, autoMinRecordings: 1, canRecognise: true
    )

    static let remote1 = SpeakerRow(track: SpeakerRow.remoteTrack, label: "Remote Speaker 1")
    static let remote2 = SpeakerRow(track: SpeakerRow.remoteTrack, label: "Remote Speaker 2")
    static let local1 = SpeakerRow(track: SpeakerRow.localTrack, label: "Local Speaker 1")
    static let epoch = Date(timeIntervalSince1970: 1_800_000_000)

    /// Unit vector along `axis`.
    static func axis(_ axis: Int) -> [Float] {
        var v = [Float](repeating: 0, count: dimension)
        v[axis] = 1
        return v
    }

    /// A unit vector whose cosine with `axis(base)` is `score`, leaning toward `axis(toward)`.
    static func at(_ score: Double, base: Int = 0, toward: Int) -> [Float] {
        var v = [Float](repeating: 0, count: dimension)
        v[base] = Float(score)
        v[toward] = Float((1 - score * score).squareRoot())
        return v
    }

    static func candidate(
        _ row: SpeakerRow, _ vector: [Float] = axis(0), seconds: Double = 40, consistency: Double = 0.8,
        model: VoiceprintModelIdentity = model
    ) -> CandidatePrint {
        CandidatePrint(row: row, vector: vector, seconds: seconds, consistency: consistency, model: model)
    }

    static func person(
        _ name: String, _ prints: [(track: String, vector: [Float])], recordings: Int = 1,
        isMe: Bool = false, onHold: Bool = false, model: VoiceprintModelIdentity = model
    ) -> Person {
        let confirmations = (0..<recordings).map {
            VoiceprintEvent(source: UUID(), recorded: epoch, saved: epoch.addingTimeInterval(Double($0)))
        }
        let rejections = onHold
            ? [VoiceprintEvent(source: UUID(), recorded: epoch, saved: epoch.addingTimeInterval(1_000))] : []
        return Person(
            id: UUID(), name: name, isMe: isMe, created: epoch,
            confirmations: confirmations, rejections: rejections,
            prints: prints.map {
                Voiceprint(source: UUID(), track: $0.track, seconds: 40, consistency: 0.8, added: epoch,
                           model: model, vector: $0.vector)
            }
        )
    }

    static func remotePerson(_ name: String, score: Double, toward: Int, recordings: Int = 1, onHold: Bool = false) -> Person {
        person(name, [(SpeakerRow.remoteTrack, at(score, toward: toward))], recordings: recordings, onHold: onHold)
    }

    static func recognised(_ decision: SpeakerMatcher.Decision?) -> UUID? {
        if case .recognised(let top, _) = decision { return top.person }
        return nil
    }

    static func suggested(_ decision: SpeakerMatcher.Decision?) -> [UUID] {
        if case .suggested(let people) = decision { return people.map(\.person) }
        return []
    }

    private func decide(
        _ candidates: [CandidatePrint], _ people: [Person], policy: SpeakerMemoryPolicy = calibrated
    ) -> [SpeakerRow: SpeakerMatcher.Decision] {
        SpeakerMatcher.decide(candidates: candidates, people: people, policy: policy)
    }

    // MARK: - Recognised when every condition holds

    @Test func aClearMatchIsRecognisedWithItsScoreAndRunnerUp() throws {
        let anna = Self.remotePerson("Anna", score: 0.85, toward: 1)
        let ben = Self.remotePerson("Ben", score: 0.40, toward: 2)
        let decision = decide([Self.candidate(Self.remote1)], [anna, ben])[Self.remote1]
        guard case .recognised(let top, let runnerUp) = decision else {
            Issue.record("expected recognised, got \(String(describing: decision))")
            return
        }
        #expect(top.person == anna.id)
        #expect(abs(top.score - 0.85) < 1e-4)
        #expect(abs(try #require(runnerUp) - 0.40) < 1e-4)
    }

    @Test func aLonePersonNeedsNoRunnerUp() {
        let anna = Self.remotePerson("Anna", score: 0.85, toward: 1)
        let decision = decide([Self.candidate(Self.remote1)], [anna])[Self.remote1]
        #expect(decision == .recognised(.init(person: anna.id, score: decision.flatMap(Self.score) ?? -1), runnerUp: nil))
    }

    private static func score(_ decision: SpeakerMatcher.Decision) -> Double? {
        if case .recognised(let top, _) = decision { return top.score }
        return nil
    }

    // MARK: - Each condition alone makes it a suggestion (spec §3)

    @Test func withoutACalibrationNothingIsEverRecognised() {
        let anna = Self.remotePerson("Anna", score: 0.99, toward: 1, recordings: 5)
        let uncalibrated = SpeakerMemoryPolicy.resolve(.default, calibration: nil)
        let decision = decide([Self.candidate(Self.remote1, seconds: 60, consistency: 0.99)], [anna], policy: uncalibrated)[Self.remote1]
        #expect(Self.recognised(decision) == nil)
        #expect(Self.suggested(decision) == [anna.id])
    }

    @Test func belowAutoIsASuggestion() {
        let anna = Self.remotePerson("Anna", score: 0.65, toward: 1)
        let decision = decide([Self.candidate(Self.remote1)], [anna])[Self.remote1]
        #expect(Self.suggested(decision) == [anna.id])
    }

    @Test func aRunnerUpWithinTheMarginMakesBothSuggestions() {
        let anna = Self.remotePerson("Anna", score: 0.85, toward: 1)
        let ben = Self.remotePerson("Ben", score: 0.80, toward: 2)
        let decision = decide([Self.candidate(Self.remote1)], [anna, ben])[Self.remote1]
        #expect(Self.suggested(decision) == [anna.id, ben.id])
    }

    @Test func lessThanTwentySecondsIsASuggestion() {
        let anna = Self.remotePerson("Anna", score: 0.85, toward: 1)
        let decision = decide([Self.candidate(Self.remote1, seconds: 15)], [anna])[Self.remote1]
        #expect(Self.suggested(decision) == [anna.id])
    }

    @Test func lessThanTenSecondsIsSkipped() {
        let anna = Self.remotePerson("Anna", score: 0.85, toward: 1)
        let decision = decide([Self.candidate(Self.remote1, seconds: 9)], [anna])[Self.remote1]
        #expect(decision == .skipped(.tooLittleSpeech))
    }

    @Test func anImpureCandidateIsASuggestion() {
        let anna = Self.remotePerson("Anna", score: 0.85, toward: 1)
        let decision = decide([Self.candidate(Self.remote1, consistency: 0.45)], [anna])[Self.remote1]
        #expect(Self.suggested(decision) == [anna.id])
    }

    @Test func aPersonKnownOnlyFromTheOtherChannelIsASuggestion() {
        let anna = Self.person("Anna", [(SpeakerRow.localTrack, Self.at(0.85, toward: 1))])
        let decision = decide([Self.candidate(Self.remote1)], [anna])[Self.remote1]
        #expect(Self.suggested(decision) == [anna.id])
    }

    @Test func aPersonOnHoldIsASuggestion() {
        let anna = Self.remotePerson("Anna", score: 0.85, toward: 1, onHold: true)
        let decision = decide([Self.candidate(Self.remote1)], [anna])[Self.remote1]
        #expect(Self.suggested(decision) == [anna.id])
    }

    @Test func tooFewConfirmedRecordingsIsASuggestion() {
        let anna = Self.remotePerson("Anna", score: 0.85, toward: 1, recordings: 1)
        let twice = SpeakerMemoryPolicy(auto: 0.7, suggest: 0.5, margin: 0.1, consistency: 0.5, autoMinRecordings: 2, canRecognise: true)
        #expect(Self.suggested(decide([Self.candidate(Self.remote1)], [anna], policy: twice)[Self.remote1]) == [anna.id])
        let annaTwice = Self.remotePerson("Anna", score: 0.85, toward: 1, recordings: 2)
        #expect(Self.recognised(decide([Self.candidate(Self.remote1)], [annaTwice], policy: twice)[Self.remote1]) == annaTwice.id)
    }

    // MARK: - One person, one row

    @Test func onePersonReachingSuggestOnTwoRowsIsRecognisedOnNeither() {
        let anna = Self.remotePerson("Anna", score: 0.90, toward: 1)
        let decisions = decide([
            Self.candidate(Self.remote1),
            Self.candidate(Self.remote2, Self.at(0.6, toward: 3)),  // 0.9 × 0.6 = 0.54 against Anna
        ], [anna])
        #expect(Self.recognised(decisions[Self.remote1]) == nil)
        #expect(Self.recognised(decisions[Self.remote2]) == nil)
        #expect(Self.suggested(decisions[Self.remote1]) == [anna.id])
        #expect(Self.suggested(decisions[Self.remote2]) == [anna.id])
    }

    @Test func twoPeopleOnTwoRowsAreBothRecognised() {
        let anna = Self.remotePerson("Anna", score: 0.90, toward: 1)
        let ben = Self.person("Ben", [(SpeakerRow.remoteTrack, Self.axis(3))])
        let decisions = decide([Self.candidate(Self.remote1), Self.candidate(Self.remote2, Self.axis(3))], [anna, ben])
        #expect(Self.recognised(decisions[Self.remote1]) == anna.id)
        #expect(Self.recognised(decisions[Self.remote2]) == ben.id)
    }

    // MARK: - Me, and the two channels

    @Test func meIsRecognisedOnTheMicChannel() {
        let me = Self.person("Fred", [(SpeakerRow.localTrack, Self.at(0.9, toward: 1))], isMe: true)
        #expect(Self.recognised(decide([Self.candidate(Self.local1)], [me])[Self.local1]) == me.id)
    }

    @Test func aRemoteRowThatSoundsLikeMeIsSkipped() {
        let me = Self.person("Fred", [(SpeakerRow.localTrack, Self.at(0.9, toward: 1))], isMe: true)
        let ben = Self.remotePerson("Ben", score: 0.55, toward: 2)
        #expect(decide([Self.candidate(Self.remote1)], [me, ben])[Self.remote1] == .skipped(.ownVoiceOnRemote))
    }

    @Test func meIsNeverOfferedOnARemoteRowAnotherPersonTops() {
        let me = Self.person("Fred", [(SpeakerRow.localTrack, Self.at(0.6, toward: 1))], isMe: true)
        let ben = Self.remotePerson("Ben", score: 0.65, toward: 2)
        #expect(Self.suggested(decide([Self.candidate(Self.remote1)], [me, ben])[Self.remote1]) == [ben.id])
    }

    @Test func meStillCountsAsTheRunnerUpOnARemoteRow() {
        // Anna 0.72 against Me 0.69: Me is not offered, but the 0.03 margin is too close to call.
        let anna = Self.remotePerson("Anna", score: 0.72, toward: 1)
        let me = Self.person("Fred", [(SpeakerRow.localTrack, Self.at(0.69, toward: 2))], isMe: true)
        let decision = decide([Self.candidate(Self.remote1)], [anna, me])[Self.remote1]
        #expect(Self.suggested(decision) == [anna.id])
    }

    @Test func aPersonHeardRemotelyStillCountsAsTheRunnerUpOnTheMic() {
        // Ben 0.75 against Anna 0.74 on the mic; Anna is on the far end, so not offered, but the margin is 0.01.
        let ben = Self.person("Ben", [(SpeakerRow.localTrack, Self.at(0.75, toward: 1))])
        let anna = Self.person("Anna", [(SpeakerRow.remoteTrack, Self.at(0.74, toward: 2))])
        let decisions = decide([Self.candidate(Self.local1), Self.candidate(Self.remote1, Self.axis(2))], [ben, anna])
        #expect(Self.suggested(decisions[Self.remote1]) == [anna.id])
        #expect(Self.suggested(decisions[Self.local1]) == [ben.id])
    }

    @Test func meBelowSuggestOnARemoteRowDoesNotSkipIt() {
        let me = Self.person("Fred", [(SpeakerRow.localTrack, Self.at(0.3, toward: 1))], isMe: true)
        #expect(decide([Self.candidate(Self.remote1)], [me])[Self.remote1] == .noMatch)
    }

    @Test func aPersonMatchedOnTheRemoteChannelIsNeverOfferedOnTheMic() {
        // Ben is on the far end; his voice bleeding into the mic must not name a mic row.
        let ben = Self.person("Ben", [(SpeakerRow.localTrack, Self.axis(0)), (SpeakerRow.remoteTrack, Self.axis(0))])
        let decisions = decide([Self.candidate(Self.remote1, Self.at(0.6, toward: 4)), Self.candidate(Self.local1)], [ben])
        #expect(Self.suggested(decisions[Self.remote1]) == [ben.id])
        #expect(decisions[Self.local1] == .noMatch)
    }

    @Test func aPersonOnlyOnTheMicIsStillRecognisedThere() {
        let ben = Self.person("Ben", [(SpeakerRow.localTrack, Self.axis(0))])
        let decisions = decide([Self.candidate(Self.remote1, Self.axis(5)), Self.candidate(Self.local1)], [ben])
        #expect(Self.recognised(decisions[Self.local1]) == ben.id)
    }

    // MARK: - Vectors that say nothing

    @Test(arguments: [
        [Float](repeating: 0, count: 8),
        [Float.nan, 0, 0, 0, 0, 0, 0, 0],
        [Float.infinity, 0, 0, 0, 0, 0, 0, 0],
        [Float](repeating: 0.5, count: 7),
        [Float](),
    ])
    func aCandidateWithoutAUsableVectorIsSkipped(vector: [Float]) {
        let anna = Self.remotePerson("Anna", score: 0.85, toward: 1)
        #expect(decide([Self.candidate(Self.remote1, vector)], [anna])[Self.remote1] == .skipped(.invalidPrint))
    }

    @Test func aPersonsPrintsFromAnotherModelAreNeverCompared() {
        let anna = Self.person("Anna", [(SpeakerRow.remoteTrack, Self.axis(0))], model: Self.otherModel)
        #expect(decide([Self.candidate(Self.remote1)], [anna])[Self.remote1] == .noMatch)
    }

    @Test func aPersonsBrokenOrWrongLengthPrintsAreIgnored() {
        var anna = Self.person("Anna", [(SpeakerRow.remoteTrack, [Float](repeating: .nan, count: 8))])
        anna.prints.append(Voiceprint(source: UUID(), track: SpeakerRow.remoteTrack, seconds: 40, consistency: 0.8,
                                      added: Self.epoch, model: Self.model, vector: [1, 0, 0]))
        #expect(decide([Self.candidate(Self.remote1)], [anna])[Self.remote1] == .noMatch)
    }

    @Test func aWrongLengthPrintDoesNotSpoilThePersonsGoodOnes() {
        var anna = Self.remotePerson("Anna", score: 0.85, toward: 1)
        anna.prints.append(Voiceprint(source: UUID(), track: SpeakerRow.remoteTrack, seconds: 40, consistency: 0.8,
                                      added: Self.epoch, model: Self.model, vector: [1, 0, 0]))
        #expect(Self.recognised(decide([Self.candidate(Self.remote1)], [anna])[Self.remote1]) == anna.id)
    }

    @Test func aBrokenPrintDoesNotCountAsAPrintFromThatChannel() {
        // Anna's only usable print is from the mic; a broken remote print must not pass rule 3.
        var anna = Self.person("Anna", [(SpeakerRow.localTrack, Self.at(0.85, toward: 1))])
        anna.prints.append(Voiceprint(source: UUID(), track: SpeakerRow.remoteTrack, seconds: 40, consistency: 0.8,
                                      added: Self.epoch, model: Self.model, vector: [Float](repeating: .nan, count: 8)))
        #expect(Self.suggested(decide([Self.candidate(Self.remote1)], [anna])[Self.remote1]) == [anna.id])
    }

    // MARK: - Scores and suggestions

    @Test func belowSuggestIsNoMatch() {
        let anna = Self.remotePerson("Anna", score: 0.45, toward: 1)
        #expect(decide([Self.candidate(Self.remote1)], [anna])[Self.remote1] == .noMatch)
    }

    @Test func noPeopleIsNoMatch() {
        #expect(decide([Self.candidate(Self.remote1)], [])[Self.remote1] == .noMatch)
    }

    @Test func atMostThreeSuggestionsBestFirst() {
        let people = [0.55, 0.62, 0.58, 0.66].enumerated().map {
            Self.remotePerson("P\($0.offset)", score: $0.element, toward: $0.offset + 1)
        }
        let decision = decide([Self.candidate(Self.remote1)], people)[Self.remote1]
        #expect(Self.suggested(decision) == [people[3].id, people[1].id, people[2].id])
    }

    @Test func theScoreIsAgainstTheMeanOfThePersonsPrints() throws {
        // Prints on e0 and e1: their mean direction is 45° from the candidate on e0.
        let anna = Self.person("Anna", [(SpeakerRow.remoteTrack, Self.axis(0)), (SpeakerRow.remoteTrack, Self.axis(1))])
        let decision = decide([Self.candidate(Self.remote1)], [anna])[Self.remote1]
        guard case .recognised(let top, _) = decision else {
            Issue.record("expected recognised, got \(String(describing: decision))")
            return
        }
        #expect(abs(top.score - 0.5.squareRoot()) < 1e-4)
    }

    @Test func everyCandidateRowGetsADecision() {
        let decisions = decide([Self.candidate(Self.remote1), Self.candidate(Self.local1, seconds: 1)], [])
        #expect(Set(decisions.keys) == [Self.remote1, Self.local1])
    }
}

/// The vector arithmetic the matcher and the store rely on.
@Suite struct VoiceprintMathTests {

    @Test func vectorsWithoutADirectionHaveNoUnitVector() {
        #expect(VoiceprintMath.normalised([]) == nil)
        #expect(VoiceprintMath.normalised([0, 0]) == nil)
        #expect(VoiceprintMath.normalised([.nan, 1]) == nil)
        #expect(VoiceprintMath.normalised([.infinity, 1]) == nil)
        #expect(VoiceprintMath.normalised([3, 4]) == [0.6, 0.8])
    }

    @Test func vectorsOfDifferentLengthsHaveNoCosine() {
        #expect(VoiceprintMath.cosine([1, 0], [1, 0, 0]) == nil)
        #expect(VoiceprintMath.cosine([1, 0, 0], [1, 0]) == nil)
        #expect(VoiceprintMath.cosine([1, 0], [0, 2]) == 0)
    }

    @Test func vectorsOfDifferentLengthsHaveNoCentroid() {
        #expect(VoiceprintMath.centroid([[1, 0], [1, 0, 0]]) == nil)
        #expect(VoiceprintMath.centroid([[1, 0, 0], [1, 0]]) == nil)
        #expect(VoiceprintMath.centroid([[2, 0], [0, 0], [1, 0]]) == [1, 0])
        #expect(VoiceprintMath.centroid([]) == nil)
    }

    @Test func aVectorRoundTripsThroughBase64AndATruncatedOneDoesNot() {
        let vector: [Float] = [0.5, -1.25, .leastNonzeroMagnitude, 3]
        #expect(Voiceprint.decodeVector(Voiceprint.encodeVector(vector)) == vector)
        #expect(Voiceprint.decodeVector(Data([0, 0, 128, 63, 1]).base64EncodedString()) == nil)
        #expect(Voiceprint.decodeVector("not base64!") == nil)
    }
}
