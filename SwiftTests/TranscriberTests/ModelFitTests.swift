import Testing
import Foundation
@testable import TranscriberCore

/// Which catalog models this Mac can run, and which one is Recommended (spec §4.2).
struct ModelFitTests {
    private static let gb: UInt64 = 1 << 30

    private func mac(ramGB: UInt64 = 16, freeGB: Double? = 100, os: MacOSVersion = MacOSVersion(26, 4),
                     ai: AppleIntelligenceStatus = .available) -> MachineProfile {
        MachineProfile(ramBytes: ramGB * Self.gb,
                       freeDiskBytes: freeGB.map { Int64($0 * 1_000_000_000) },
                       os: os, appleIntelligence: ai)
    }

    /// The catalog as it will be once Cohere Nano ships (vocabulary spec L2), with a 16 GB floor to exercise RAM.
    private func catalogWithCohereShipped(minRAMGB: Int = 16) -> [CatalogModel] {
        ModelCatalog.all.map { model in
            var m = model
            if m.id == .cohereNano { m.usableEndToEnd = true; m.minRAMGB = minRAMGB }
            return m
        }
    }

    private func recommended(_ results: [ModelFitResult]) -> [ModelID] {
        results.filter(\.isRecommended).map(\.model)
    }

    // MARK: Recommendation

    @Test(arguments: [UInt64(8), 16, 32])
    func exactlyOneTranscriptionRecommendedToday(ramGB: UInt64) {
        let results = ModelFit.evaluate(.transcription, machine: mac(ramGB: ramGB), installed: [])
        #expect(recommended(results) == [.parakeetV3])
    }

    @Test(arguments: [UInt64(8), 16, 32])
    func exactlyOneRecommendedOnceCohereShips(ramGB: UInt64) {
        let results = ModelFit.evaluate(.transcription, machine: mac(ramGB: ramGB), installed: [],
                                        catalog: catalogWithCohereShipped())
        #expect(recommended(results) == [ramGB >= 16 ? .cohereNano : .parakeetV3])
    }

    @Test(arguments: [UInt64(8), 16, 32])
    func summaryHasNoBadgeUntilTheEvalGatesPass(ramGB: UInt64) {
        let results = ModelFit.evaluate(.summary, machine: mac(ramGB: ramGB), installed: [])
        #expect(recommended(results).isEmpty)
    }

    @Test func summaryRecommendsAppleIntelligenceOnceRecommendable() {
        let catalog = ModelCatalog.all.map { model -> CatalogModel in
            var m = model
            if m.id == .appleIntelligence { m.recommendable = true }
            return m
        }
        for ram in [UInt64(8), 16, 32] {
            let results = ModelFit.evaluate(.summary, machine: mac(ramGB: ram), installed: [], catalog: catalog)
            #expect(recommended(results) == [.appleIntelligence])
        }
        // Apple Intelligence off: no Recommended at all — "your own model" is never badged.
        let off = ModelFit.evaluate(.summary, machine: mac(ai: .notEnabled), installed: [], catalog: catalog)
        #expect(recommended(off).isEmpty)
    }

    @Test func recommendationIgnoresDiskSoTheButtonCanSayHowMuchIsNeeded() throws {
        let results = ModelFit.evaluate(.transcription, machine: mac(freeGB: 0.3), installed: [])
        let parakeet = try #require(results.first { $0.model == .parakeetV3 })
        #expect(parakeet.isRecommended)
        #expect(parakeet.verdict == .notEnoughDisk(neededBytes: 1_500_000_000, freeBytes: 300_000_000))
    }

    @Test func nothingIsHidden() {
        let machine = mac(ramGB: 8, freeGB: 0.1, os: MacOSVersion(15, 5), ai: .deviceNotEligible)
        for cls in ModelClass.allCases {
            let results = ModelFit.evaluate(cls, machine: machine, installed: [])
            #expect(results.map(\.model) == ModelCatalog.models(of: cls).map(\.id))
        }
    }

    @Test func recommendedHelperMatchesEvaluate() {
        #expect(ModelFit.recommended(.transcription, machine: mac()) == .parakeetV3)
        #expect(ModelFit.recommended(.summary, machine: mac()) == nil)
    }

    // MARK: Cannot run

    @Test func appleSpeechIsNotUsableYet() {
        #expect(ModelFit.cannotRunReason(ModelCatalog.model(.appleSpeech), on: mac()) == .notUsableYet)
        #expect(ModelFit.cannotRunReason(ModelCatalog.model(.cohereNano), on: mac()) == .notUsableYet)
    }

    @Test func osFloorComesFirst() {
        let old = mac(os: MacOSVersion(15, 5))
        #expect(ModelFit.cannotRunReason(ModelCatalog.model(.appleSpeech), on: old) == .needsMacOS(MacOSVersion(26, 0)))
        #expect(ModelFit.cannotRunReason(ModelCatalog.model(.appleIntelligence), on: old) == .needsMacOS(MacOSVersion(26, 0)))
        #expect(ModelFit.cannotRunReason(ModelCatalog.model(.parakeetV3), on: old) == nil)
        // Exactly at the floor runs.
        #expect(ModelFit.cannotRunReason(ModelCatalog.model(.appleIntelligence), on: mac(os: MacOSVersion(26, 0))) == nil)
    }

    @Test func memoryFloor() {
        var model = ModelCatalog.model(.parakeetV3)
        model.minRAMGB = 16
        #expect(ModelFit.cannotRunReason(model, on: mac(ramGB: 8)) == .needsMemory(gb: 16))
        #expect(ModelFit.cannotRunReason(model, on: mac(ramGB: 16)) == nil)
        // A 16 GB Mac reports a little under 16 GiB of usable RAM in some configurations: still 16 GB.
        let almost = MachineProfile(ramBytes: 16 * Self.gb - 64 * (1 << 20), freeDiskBytes: nil,
                                    os: MacOSVersion(26, 4), appleIntelligence: .available)
        #expect(ModelFit.cannotRunReason(model, on: almost) == nil)
    }

    @Test(arguments: [
        (AppleIntelligenceStatus.notEnabled, CannotRunReason.appleIntelligenceOff),
        (.notReady, .appleIntelligenceNotReady),
        (.deviceNotEligible, .deviceNotEligible),
    ])
    func appleIntelligenceReasons(status: AppleIntelligenceStatus, reason: CannotRunReason) {
        #expect(ModelFit.cannotRunReason(ModelCatalog.model(.appleIntelligence), on: mac(ai: status)) == reason)
        // Only a model that needs Apple Intelligence cares.
        #expect(ModelFit.cannotRunReason(ModelCatalog.model(.parakeetV3), on: mac(ai: status)) == nil)
        #expect(ModelFit.cannotRunReason(ModelCatalog.model(.ownEndpoint), on: mac(ai: status)) == nil)
    }

    @Test func cannotRunIsTheVerdictEvenWithNoDisk() {
        let results = ModelFit.evaluate(.transcription, machine: mac(freeGB: 0), installed: [])
        #expect(results.first { $0.model == .appleSpeech }?.verdict == .cannotRun(.notUsableYet))
        #expect(results.first { $0.model == .appleSpeech }?.isRecommended == false)
    }

    @Test func everyReasonHasCopy() {
        let reasons: [CannotRunReason] = [.needsMacOS(MacOSVersion(26, 0)), .needsMemory(gb: 16), .notUsableYet,
                                          .appleIntelligenceOff, .appleIntelligenceNotReady, .deviceNotEligible]
        #expect(CannotRunReason.needsMacOS(MacOSVersion(26, 0)).message == "Needs macOS 26.")
        #expect(CannotRunReason.needsMemory(gb: 16).message == "Needs 16 GB of memory.")
        #expect(CannotRunReason.notUsableYet.message == "Not usable in Parley yet.")
        #expect(Set(reasons.map(\.message)).count == reasons.count)
    }

    // MARK: Disk

    @Test func diskForAFirstDownloadIsSizePlusOneGB() {
        let parakeet = ModelCatalog.model(.parakeetV3)
        #expect(ModelFit.diskNeeded(parakeet, redownload: false) == 1_500_000_000)
    }

    @Test func diskForARedownloadIsTwiceTheSizePlusOneGB() {
        // The staged copy sits beside the old one until the swap (ModelRedownload).
        #expect(ModelFit.diskNeeded(ModelCatalog.model(.parakeetV3), redownload: true) == 2_000_000_000)
    }

    @Test func nothingToDownloadNeedsNoDisk() {
        #expect(ModelFit.diskNeeded(ModelCatalog.model(.appleIntelligence), redownload: false) == 0)
        #expect(ModelFit.diskNeeded(ModelCatalog.model(.ownEndpoint), redownload: true) == 0)
        let results = ModelFit.evaluate(.summary, machine: mac(freeGB: 0), installed: [])
        #expect(results.allSatisfy { $0.verdict == .ok })
    }

    @Test func diskBoundary() {
        let parakeet = ModelCatalog.model(.parakeetV3)
        #expect(ModelFit.verdict(parakeet, on: mac(freeGB: 1.5), installed: false) == .ok)
        let oneByteShort = MachineProfile(ramBytes: 16 * Self.gb, freeDiskBytes: 1_499_999_999,
                                          os: MacOSVersion(26, 4), appleIntelligence: .available)
        #expect(ModelFit.verdict(parakeet, on: oneByteShort, installed: false)
                == .notEnoughDisk(neededBytes: 1_500_000_000, freeBytes: 1_499_999_999))
    }

    @Test func anInstalledModelNeedsNoDiskUnlessRedownloaded() {
        let parakeet = ModelCatalog.model(.parakeetV3)
        #expect(ModelFit.verdict(parakeet, on: mac(freeGB: 0.1), installed: true) == .ok)
        #expect(ModelFit.verdict(parakeet, on: mac(freeGB: 1.6), installed: true, redownload: true)
                == .notEnoughDisk(neededBytes: 2_000_000_000, freeBytes: 1_600_000_000))
        let results = ModelFit.evaluate(.transcription, machine: mac(freeGB: 0.1), installed: [.parakeetV3])
        #expect(results.first { $0.model == .parakeetV3 }?.verdict == .ok)
    }

    @Test func unknownFreeDiskDoesNotBlock() {
        // The volume did not answer: the download itself reports a real shortage.
        #expect(ModelFit.verdict(ModelCatalog.model(.parakeetV3), on: mac(freeGB: nil), installed: false) == .ok)
    }

    @Test func diskCopy() {
        let verdict = ModelFit.Verdict.notEnoughDisk(neededBytes: 1_500_000_000, freeBytes: 300_000_000)
        #expect(verdict.message == "Needs about 1.5 GB free; this Mac has 0.3 GB.")
        #expect(ModelFit.Verdict.ok.message == nil)
        #expect(ModelFit.Verdict.cannotRun(.notUsableYet).message == "Not usable in Parley yet.")
    }

    // MARK: Machine

    @Test func machineProfileReadsThisMac() {
        let dir = FileManager.default.temporaryDirectory
        let profile = MachineProfile.current(appleIntelligence: .notEnabled, modelCacheDirectory: dir)
        #expect(profile.ramBytes == ProcessInfo.processInfo.physicalMemory)
        #expect(profile.os == MacOSVersion.current)
        #expect(profile.appleIntelligence == .notEnabled)
        #expect((profile.freeDiskBytes ?? 0) > 0)
    }

    @Test func freeDiskIsReadOnTheNearestExistingFolder() {
        // The model cache folder does not exist before the first download: read its volume through its parent.
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("parley-no-such-\(UUID().uuidString)/Models/x")
        #expect((MachineProfile.freeDiskBytes(near: missing) ?? 0) > 0)
    }
}
