import Testing
import Foundation
@testable import TranscriberCore

/// The model catalog (zero-setup summaries spec §4.2): one reviewable table for both model classes.
struct ModelCatalogTests {

    @Test func transcriptionModelsInDisplayOrder() {
        // Owner decision 2026-12-16: Cohere Nano is the default speech engine for new installs, so it
        // comes first; Apple Speech is kept only for language coverage, so it comes last.
        #expect(ModelCatalog.models(of: .transcription).map(\.id) == [.cohereNano, .parakeetV3, .appleSpeech])
    }

    @Test func summaryModelsInDisplayOrder() {
        #expect(ModelCatalog.models(of: .summary).map(\.id) == [.appleIntelligence, .ownEndpoint])
    }

    @Test func everyModelIsInExactlyOneClassAndListedOnce() {
        let ids = ModelCatalog.all.map(\.id)
        #expect(Set(ids).count == ids.count)
        #expect(Set(ids) == Set(ModelID.allCases))
        for model in ModelCatalog.all {
            #expect(ModelCatalog.models(of: model.modelClass).contains(model))
        }
    }

    @Test func everyModelHasFiveNonEmptyTraitLines() {
        for model in ModelCatalog.all {
            let lines = model.traits.lines
            #expect(lines.count == 5, "\(model.id)")
            #expect(lines.map(\.label) == ["Accuracy", "Speed", "Languages", "Memory", "Disk"])
            #expect(lines.allSatisfy { !$0.value.trimmingCharacters(in: .whitespaces).isEmpty }, "\(model.id)")
            #expect(!model.name.isEmpty)
        }
    }

    /// Adding, removing or reordering a model must raise `revision`, which drives the once-per-revision
    /// "New models available" prompt (§2.4). Update both lines together.
    @Test func revisionIsRaisedWithTheTable() {
        #expect(ModelCatalog.revision == 1)
        #expect(ModelCatalog.all.map(\.id.rawValue) ==
                ["cohere_nano", "parakeet_v3", "apple_speech", "apple_intelligence", "own_endpoint"])
    }

    @Test func idsMatchTheConfigValues() {
        // §3: `summary_model` stores these strings.
        #expect(ModelID.appleIntelligence.rawValue == "apple_intelligence")
        #expect(ModelID.ownEndpoint.rawValue == "own_endpoint")
    }

    @Test func sourcesSayWhoInstallsTheModel() {
        #expect(ModelCatalog.model(.parakeetV3).source == .download(bytes: 500_000_000))
        #expect(ModelCatalog.model(.cohereNano).downloadBytes > 0)
        #expect(ModelCatalog.model(.appleSpeech).source == .managedByMacOS)
        #expect(ModelCatalog.model(.appleIntelligence).source == .managedByMacOS)
        #expect(ModelCatalog.model(.ownEndpoint).source == .endpoint)
        #expect(ModelCatalog.model(.appleIntelligence).downloadBytes == 0)
    }

    @Test func notYetUsableModelsAreListedWithTheirFlag() {
        // Cohere Nano has no engine in Parley yet (vocabulary spec L2); Apple Speech is blank on the chunk path (#223).
        #expect(ModelCatalog.model(.cohereNano).usableEndToEnd == false)
        #expect(ModelCatalog.model(.appleSpeech).usableEndToEnd == false)
        #expect(ModelCatalog.model(.parakeetV3).usableEndToEnd)
        #expect(ModelCatalog.model(.appleIntelligence).needsAppleIntelligence)
        #expect(ModelCatalog.model(.parakeetV3).needsAppleIntelligence == false)
    }

    @Test func onlyTheDefaultCandidatesAreRecommendable() {
        #expect(ModelCatalog.model(.cohereNano).recommendable)
        #expect(ModelCatalog.model(.parakeetV3).recommendable)
        // Apple Speech: kept for language coverage only. Your own model: needs the user's endpoint.
        #expect(ModelCatalog.model(.appleSpeech).recommendable == false)
        #expect(ModelCatalog.model(.ownEndpoint).recommendable == false)
        // §7: the badge waits for the summary eval gates.
        #expect(ModelCatalog.model(.appleIntelligence).recommendable == false)
    }

    @Test func speechModelsMapToEngines() {
        #expect(ModelCatalog.model(for: .fluidAudio)?.id == .parakeetV3)
        #expect(ModelCatalog.model(for: .speechAnalyzer)?.id == .appleSpeech)
        #expect(ModelCatalog.model(.cohereNano).engine == nil)
        #expect(ModelCatalog.models(of: .summary).allSatisfy { $0.engine == nil })
    }

    /// `EngineDescriptor` reads its size, OS floor and usability from the catalog: one copy of each number.
    @Test func engineDescriptorsReadTheCatalog() throws {
        for engine in EngineID.allCases {
            let model = try #require(ModelCatalog.model(for: engine))
            let d = engine.descriptor
            #expect(d.approximateSizeMB == Int(model.downloadBytes / 1_000_000))
            #expect(d.minimumMacOS == model.minOS.description)
            #expect(d.isUsableEndToEnd == model.usableEndToEnd)
            #expect(d.requiresModelDownload == (model.downloadBytes > 0))
        }
    }

    @Test func macOSVersionOrdersAndPrints() {
        #expect(MacOSVersion(15, 0) < MacOSVersion(26, 0))
        #expect(MacOSVersion(26, 0) < MacOSVersion(26, 4))
        #expect(!(MacOSVersion(26, 4) < MacOSVersion(26, 4)))
        #expect(MacOSVersion(26, 0).description == "26.0")
        #expect(MacOSVersion(parsing: "26.4") == MacOSVersion(26, 4))
        #expect(MacOSVersion(parsing: "15") == MacOSVersion(15, 0))
        #expect(MacOSVersion(parsing: "x") == nil)
    }
}
