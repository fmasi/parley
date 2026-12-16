import Foundation
import Testing
@testable import TranscriberCore

/// End-to-end diarization quality guard, run against reference audio with known ground truth.
///
/// Every prior device test was a 1:1 call. Local and remote are captured on separate channels, so
/// a two-party call has exactly ONE remote speaker — remote clustering could collapse completely
/// and the transcript would still look perfect. That blind spot let `embeddingExcludeOverlap: false`
/// ship: it blended overlapping voices into every embedding, so all speakers merged into one, and
/// nothing in the suite noticed.
///
/// A multi-speaker fixture with realistic conversational overlap is the only thing that catches
/// this class of bug — measured: synthetic TTS fixtures (SyntheticDiarizationTests) cannot
/// reproduce the excludeOverlap collapse at any overlap level. Fetch the fixture with:
///     bash scripts/fetch-diarization-fixtures.sh
///
/// Skip semantics (#137, item 4 — a skip must never hide a missing assertion):
///   - The CI `test` job sets PARLEY_REQUIRE_AMI_FIXTURE=1 (it fetches the fixture first): there,
///     a missing fixture
///     or model is a test FAILURE, and `guardJobCannotSkip()` additionally proves the
///     ground-truth tests' preconditions hold, so they cannot have been silently disabled.
///   - Locally without the fixture, tests skip via `.enabled(if:)` — visible in test output,
///     and harmless because CI cannot take that path.
/// `.serialized`: these tests drive CoreML, which are clients of shared media XPC
/// daemons. A timed-out CI run on 2026-09-04 showed 27 such tests starting within six
/// seconds and none ever finishing — a wedged daemon blocks every client forever. Running
/// this suite's cases one at a time reduces how many are ever in flight together.
///
/// NOTE: CI currently also runs the whole suite with `--no-parallel`, because serialising
/// these suites alone cut the frozen set from 27 tests to 15 and did not stop the stall —
/// it is cross-suite. These traits are kept because they document which suites are
/// implicated, and they keep the constraint if parallelism is ever restored.
@Suite(.serialized) struct DiarizationRegressionTests {

    /// AMI ES2004a: a scenario meeting from the AMI Meeting Corpus with exactly 4 participants.
    private static var amiFixture: URL? {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // TranscriberTests
            .deletingLastPathComponent()   // SwiftTests
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent("fixtures/diarization/ES2004a.Mix-Headset.wav")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Set by the CI `test` job, which fetches the fixture first: with it set, the
    /// ground-truth tests RUN and fail loudly on a missing fixture instead of being disabled.
    private static var fixtureRequired: Bool {
        ProcessInfo.processInfo.environment["PARLEY_REQUIRE_AMI_FIXTURE"] == "1"
    }

    private static var canRun: Bool { amiFixture != nil || fixtureRequired }

    /// Meta-test: CI must be UNABLE to skip the ground-truth assertions.
    ///
    /// Rather than counting executed tests (test ordering is not guaranteed, so a counter check
    /// can race), this asserts the preconditions that decide whether they run: with the fixture
    /// required, the fixture must exist and the models must be obtainable. If this passes, the
    /// two ground-truth tests are enabled and their `#require`s succeed — they cannot have
    /// silently no-opped. This is the test that was missing when the guard skipped in CI for
    /// months while the suite reported green.
    @Test func guardJobCannotSkip() async throws {
        guard Self.fixtureRequired else { return }  // meaningful only where the fixture is required
        #expect(Self.amiFixture != nil,
                "PARLEY_REQUIRE_AMI_FIXTURE=1 but the AMI fixture is missing — did scripts/fetch-diarization-fixtures.sh run?")
        let modelsReady = try await TestModels.ensureDiarization()
        #expect(modelsReady, "PARLEY_REQUIRE_AMI_FIXTURE=1 but diarization models are unavailable")
    }

    /// The regression that matters: 4 real speakers must not collapse into one.
    ///
    /// Measured on this exact file:
    ///   excludeOverlap = false (the shipped bug) -> 1 speaker  (639/642 embeddings in one cluster)
    ///   excludeOverlap = true  (correct default) -> 4 speakers (cluster sizes 226/170/91/51)
    @Test(.enabled(if: DiarizationRegressionTests.canRun))
    func findsMultipleSpeakersInFourSpeakerMeeting() async throws {
        let fixture = try #require(Self.amiFixture, "AMI fixture missing — run scripts/fetch-diarization-fixtures.sh")
        guard try await TestModels.ensureDiarization() else { return }

        let diarizer = FluidAudioDiarizer()   // stock config — this is the shipping default
        let result = try await diarizer.diarize(audioPath: fixture, numSpeakers: nil)

        let speakers = Set(result.segments.map(\.speaker))
        #expect(!result.segments.isEmpty, "diarizer returned no segments")

        // Ground truth is 4. Assert >= 3 rather than == 4: the point of this guard is to catch
        // catastrophic collapse, not to pin an exact DER that a model update may legitimately move.
        #expect(
            speakers.count >= 3,
            "Expected ~4 speakers in a 4-speaker meeting, got \(speakers.count). A count of 1 means speaker embeddings collapsed — check embeddingExcludeOverlap in FluidAudioDiarizer."
        )
    }

    /// The misconfiguration that caused the collapse, at the cut where this file used to show it.
    ///
    /// FluidAudio 0.16 (#802) fixed an inverted clustering threshold: the stock 0.6 used to cut the
    /// dendrogram at an effective 0.894. Up to FluidAudio 0.18.3 this file showed the collapse only at
    /// that old cut: excludeOverlap=false -> 1 speaker, true -> 4 (0.17.7 and 0.18.3).
    ///
    /// FluidAudio 0.18.7 no longer collapses here. VBx applied the PLDA `sqrt(phi)` scale twice
    /// (its #1251: `PldaRho` already returns the scaled features), it now trains the clusters only on
    /// embeddings with at least 20% clean speech (#1252), and AHC cuts on each subtree's largest merge
    /// distance (#1224). Measured 2026-12-16 on 0.18.7: 4 vs 4 speakers at every cut from 0.6 to 1.0,
    /// and 1 vs 1 from 1.1 to 1.4, so no cut on this file tells the two settings apart any more. At
    /// Parley's default cut (0.6) the output did not change at all with the bump (identical segments).
    ///
    /// So this test now pins the fixed clustering: at the legacy cut both settings find the four
    /// people. If excludeOverlap=false collapses here again, FluidAudio's VBx scaling regressed. That
    /// excludeOverlap stays TRUE by default is guarded without models by `DiarizationDefaultsTests`.
    ///
    /// RED-FIRST-EXEMPT: the documented diarization-fixture gap (test.yml, `red-first`): CI's red-first
    /// job has no AMI fixture, so this suite skips at the merge base. Run locally at the merge base
    /// (FluidAudio 0.18.3) it is RED: excludeOverlap=false gives 1 speaker.
    @Test(.enabled(if: DiarizationRegressionTests.canRun))
    func overlapBlendedEmbeddingsNoLongerCollapseAtTheLegacyCut() async throws {
        let fixture = try #require(Self.amiFixture, "AMI fixture missing — run scripts/fetch-diarization-fixtures.sh")
        guard try await TestModels.ensureDiarization() else { return }

        let legacyCut = 0.894
        let blended = FluidAudioDiarizer(clusteringThreshold: legacyCut, excludeOverlap: false)
        let blendedResult = try await blended.diarize(audioPath: fixture, numSpeakers: nil)
        let blendedCount = Set(blendedResult.segments.map(\.speaker)).count

        let correct = FluidAudioDiarizer(clusteringThreshold: legacyCut, excludeOverlap: true)
        let correctResult = try await correct.diarize(audioPath: fixture, numSpeakers: nil)
        let correctCount = Set(correctResult.segments.map(\.speaker)).count

        #expect(correctCount >= 3, "excludeOverlap=true at the legacy cut found \(correctCount) speakers in a 4-speaker meeting")
        #expect(
            blendedCount >= 3,
            "excludeOverlap=false collapsed to \(blendedCount) speaker(s) at the legacy cut again: FluidAudio's VBx scaling (its #1251) regressed"
        )
        // Never more people with overlap blended in than without it.
        #expect(correctCount >= blendedCount, "excludeOverlap=true \(correctCount) vs false \(blendedCount)")
    }

    /// #341: a re-detect clusters the analysis it kept instead of diarizing again. That is only
    /// right if the clusters are the ones a full pass gives, at every count — including a count other
    /// than the one the analysis was made under (#265's wider pass makes it at N+1, then N reuses it).
    /// Exact: same segments, times, labels, quality scores and speaker embeddings.
    @Test(.enabled(if: DiarizationRegressionTests.canRun))
    func clusteringAKeptAnalysisGivesTheFullPassClusters() async throws {
        let fixture = try #require(Self.amiFixture, "AMI fixture missing — run scripts/fetch-diarization-fixtures.sh")
        guard try await TestModels.ensureDiarization() else { return }
        let samples = try AudioDecode.mono16kHzFloat(contentsOf: fixture)
        let diarizer = FluidAudioDiarizer()

        // Under 5, clustered at 5 down to 2. Then made under a small count and clustered at larger ones,
        // as in the dialog: a first re-detect makes it under its first pass's count, and the next
        // re-detect, one higher, clusters at its wider pass (N+1) and at N.
        for (hint, counts) in [(5, [5, 4, 3, 2]), (2, [4, 3])] {
            let prepared = try await diarizer.prepare(audio: samples, speakerCountHint: hint, progress: nil)
            #expect(prepared.embeddingCount > 100)
            for count in counts {
                try await Self.expectSameClusters(diarizer, prepared, samples, count, "hint \(hint), count \(count)")
            }
        }
    }

    /// The same on the Neural Engine (`diarization_compute_units: neural_engine`): its own analysis,
    /// clustered as its own full pass.
    @Test(.enabled(if: DiarizationRegressionTests.canRun))
    func clusteringAKeptAnalysisOnTheNeuralEngineGivesItsFullPassClusters() async throws {
        let fixture = try #require(Self.amiFixture, "AMI fixture missing — run scripts/fetch-diarization-fixtures.sh")
        guard try await TestModels.ensureDiarization() else { return }
        let samples = try AudioDecode.mono16kHzFloat(contentsOf: fixture)
        let diarizer = FluidAudioDiarizer(computeUnits: .neuralEngine)
        let prepared = try await diarizer.prepare(audio: samples, speakerCountHint: 4, progress: nil)
        for count in [4, 3] {
            try await Self.expectSameClusters(diarizer, prepared, samples, count, "neural engine, count \(count)")
        }
    }

    private static func expectSameClusters(_ diarizer: FluidAudioDiarizer, _ prepared: PreparedSpeakerAnalysis,
                                           _ samples: [Float], _ count: Int, _ label: String) async throws {
        let kept = try await diarizer.cluster(prepared, numSpeakers: count)
        let full = try await diarizer.diarize(audio: samples, numSpeakers: count, progress: nil)
        #expect(!full.segments.isEmpty, "\(label)")
        #expect(kept.segments.map(row) == full.segments.map(row), "\(label)")
        #expect(kept.speakerDatabase == full.speakerDatabase, "\(label)")
    }

    private static func row(_ s: DiarizedSegment) -> String {
        "\(s.start) \(s.end) \(s.speaker) \(s.qualityScore.map { String($0) } ?? "-")"
    }
}

/// Model-free guards that DO run in CI.
///
/// The ground-truth AMI tests above cannot run in CI: the fixture is git-ignored and the ML models
/// are not downloaded there, so both conditions are false and the suite reports green while
/// asserting nothing. Without the assertions below, reverting `excludeOverlap` to `false` — the bug
/// that collapsed every speaker into one for months — would ship with 700+ tests passing.
///
/// These take microseconds, need no models, and catch exactly that revert.
@Suite struct DiarizationDefaultsTests {

    @Test func shippingDefaultExcludesOverlap() {
        #expect(
            FluidAudioDiarizer().excludeOverlapSetting,
            "excludeOverlap MUST default to true. false blends overlapping voices into every embedding and collapses all speakers into one cluster (AMI ES2004a: 1 speaker instead of 4)."
        )
    }

    /// The config path must resolve nil to true as well — a default that only holds when constructed
    /// directly is not a default.
    ///
    /// This asserts the RESOLVED property that the runner actually consumes. Previously the runner
    /// wrote `config.diarizationExcludeOverlap ?? true` inline: a regression to `?? false` lives in
    /// the app target, which this suite cannot reach, so it would have shipped with every test green
    /// — the exact shape of the original bug. Resolution now lives in Config, where it is testable.
    @Test func configDefaultResolvesToExcludeOverlap() {
        let config = Config.default
        #expect(config.diarizationExcludeOverlap == nil, "must be unset by default")
        #expect(config.resolvedDiarizationExcludeOverlap, "an unset flag MUST resolve to true")
    }

    /// An explicit false is still honoured (it's a documented diagnostic escape hatch, and the app
    /// logs a warning) — but it must be explicit, never the default.
    @Test func explicitFalseIsHonoured() {
        var config = Config.default
        config.diarizationExcludeOverlap = false
        #expect(!config.resolvedDiarizationExcludeOverlap)
    }

    /// The wiring itself: the value Config resolves is the value the diarizer is built with. A
    /// regression anywhere along that path fails here rather than in a CI job that may be skipped.
    @Test func configResolutionReachesTheDiarizer() {
        let diarizer = FluidAudioDiarizer(
            excludeOverlap: Config.default.resolvedDiarizationExcludeOverlap
        )
        #expect(diarizer.excludeOverlapSetting)
    }
}
