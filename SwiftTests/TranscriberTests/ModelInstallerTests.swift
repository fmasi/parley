import Testing
import Foundation
@testable import TranscriberCore

/// The installer seam (spec §4.2) with scripted parts, the Apple Intelligence installer, and deletion.
struct ModelInstallerTests {

    /// Thread-safe log of what the fake parts were asked to do, and of the progress reported.
    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [String] = []
        private var _progress: [Double?] = []
        private var _installed: Set<String> = []
        init(installed: Set<String> = []) { _installed = installed }
        func call(_ s: String) { lock.withLock { _calls.append(s) } }
        func report(_ p: Double?) { lock.withLock { _progress.append(p) } }
        func install(_ name: String) { _ = lock.withLock { _installed.insert(name) } }
        func isInstalled(_ name: String) -> Bool { lock.withLock { _installed.contains(name) } }
        var calls: [String] { lock.withLock { _calls } }
        var progress: [Double?] { lock.withLock { _progress } }
    }

    struct Boom: Error, Equatable {}

    private func part(_ name: String, bytes: Int64, _ rec: Recorder, fractions: [Double?] = [0.5, 1],
                      fails: Bool = false, installs: Bool = true) -> InstallPart {
        InstallPart(name: name, bytes: bytes,
                    isInstalled: { rec.isInstalled(name) },
                    download: { _, progress in
                        rec.call("download \(name)")
                        for f in fractions { progress(f) }
                        if fails { throw Boom() }
                        if installs { rec.install(name) }
                    })
    }

    private func installer(_ parts: [InstallPart], _ rec: Recorder, folders: [URL] = [],
                           gate: ModelDownloadGate? = nil, manifests: ModelManifestService = .shared,
                           manifestRepos: [String] = [],
                           prepareFails: Bool = false) -> PartedModelInstaller {
        PartedModelInstaller(model: .parakeetV3, parts: parts, ownedFolders: folders, gate: gate,
                             manifests: manifests, manifestRepos: manifestRepos, prepareModel: {
            rec.call("prepare")
            if prepareFails { throw Boom() }
        })
    }

    // MARK: Weighted progress

    @Test func progressIsWeightedBySize() {
        let w = WeightedProgress(weights: [400, 100])
        #expect(w.overall(part: 0, fraction: 0.5) == 0.4)
        #expect(w.overall(part: 0, fraction: 1) == 0.8)
        // A part that reports no fraction holds the bar at what is done rather than turning it into a spinner.
        #expect(w.overall(part: 1, fraction: nil) == 0.8)
        #expect(w.overall(part: 1, fraction: 1) == 1)
        #expect(w.overall(part: 0, fraction: 7) == 0.8)
        #expect(w.overall(part: 0, fraction: -1) == 0)
    }

    @Test func progressWithNoWeightReportsNothing() {
        #expect(WeightedProgress(weights: []).overall(part: 0, fraction: 0.5) == nil)
        #expect(WeightedProgress(weights: [0, 0]).overall(part: 0, fraction: 0.5) == nil)
    }

    // MARK: Download

    @Test func downloadsEveryMissingPartInOrderWithOverallProgress() async throws {
        let rec = Recorder()
        let sut = installer([part("asr", bytes: 400, rec), part("diar", bytes: 100, rec, fractions: [nil])], rec)
        #expect(await sut.isInstalled() == false)
        try await sut.download { rec.report($0) }
        #expect(rec.calls == ["download asr", "download diar"])
        #expect(rec.progress == [0.4, 0.8, 0.8, 1.0])
        #expect(await sut.isInstalled())
    }

    @Test func aPartAlreadyInstalledIsSkippedAndCountsAsDone() async throws {
        // The diarizer and VAD are shared by every speech model: a second model does not fetch them again.
        let rec = Recorder(installed: ["diar"])
        let sut = installer([part("asr", bytes: 400, rec), part("diar", bytes: 100, rec)], rec)
        try await sut.download { rec.report($0) }
        #expect(rec.calls == ["download asr"])
        #expect(rec.progress.last == 1.0)
    }

    @Test func aFailedPartStopsTheDownloadAndThrows() async {
        let rec = Recorder()
        let sut = installer([part("asr", bytes: 400, rec, fails: true), part("diar", bytes: 100, rec)], rec)
        await #expect(throws: Boom.self) { try await sut.download { _ in } }
        #expect(rec.calls == ["download asr"])
        #expect(await sut.isInstalled() == false)
    }

    @Test func aReDownloadFetchesEveryPartEvenWhenInstalled() async throws {
        // #349: a re-download of a ready model replaces it (staged); it must not be a no-op that reports 1.
        let rec = Recorder(installed: ["asr", "diar"])
        let sut = installer([part("asr", bytes: 400, rec), part("diar", bytes: 100, rec, fractions: [nil])], rec)
        try await sut.download(replacing: true) { rec.report($0) }
        #expect(rec.calls == ["download asr", "download diar"])
        #expect(rec.progress == [0.4, 0.8, 0.8, 1.0])
    }

    @Test func eachPartDownloadsInsideAnOpenScopeAndTheScopeCloses() async throws {
        // The airgap rule (#351): FluidAudio is online only inside a download scope. A part can only be
        // run with a `DownloadScope`, which only the gate makes, and the gate is open while it runs.
        let offline = OfflineLog()
        let gate = ModelDownloadGate { offline.set($0) }
        let rec = Recorder()
        let parts = ["asr", "diar"].map { name in
            InstallPart(name: name, bytes: 1, isInstalled: { rec.isInstalled(name) }, download: { _, _ in
                rec.call("\(name) allowing=\(gate.isAllowing)")
                rec.install(name)
            })
        }
        try await installer(parts, rec, gate: gate).download { _ in }
        #expect(rec.calls == ["asr allowing=true", "diar allowing=true"])
        #expect(gate.isAllowing == false)
        #expect(offline.last == true)
    }

    @Test func aFailedPartClosesTheScope() async {
        let offline = OfflineLog()
        let gate = ModelDownloadGate { offline.set($0) }
        let rec = Recorder()
        let sut = installer([part("asr", bytes: 1, rec, fails: true)], rec, gate: gate)
        await #expect(throws: Boom.self) { try await sut.download { _ in } }
        #expect(gate.isAllowing == false)
        #expect(offline.last == true)
    }

    final class OfflineLog: @unchecked Sendable {
        private let lock = NSLock()
        private var _last: Bool?
        func set(_ v: Bool) { lock.withLock { _last = v } }
        var last: Bool? { lock.withLock { _last } }
    }

    @Test func aDownloadThatLeavesAPartMissingIsIncomplete() async {
        let rec = Recorder()
        let sut = installer([part("asr", bytes: 400, rec, installs: false)], rec)
        await #expect(throws: ModelInstallerError.incomplete) { try await sut.download { _ in } }
    }

    @Test func aCancelledDownloadStopsBetweenParts() async {
        let rec = Recorder()
        let sut = installer([
            InstallPart(name: "asr", bytes: 1, isInstalled: { rec.isInstalled("asr") }, download: { _, _ in
                rec.call("download asr"); rec.install("asr")
                withUnsafeCurrentTask { $0?.cancel() }
            }),
            part("diar", bytes: 1, rec),
        ], rec)
        await #expect(throws: CancellationError.self) { try await sut.download { _ in } }
        #expect(rec.calls == ["download asr"])
    }

    @Test func aFailedDownloadNeverDeletesTheWorkingModel() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let folder = dir.appendingPathComponent("parakeet")
        try writeFile(folder.appendingPathComponent("weights.bin"), bytes: 10)
        let rec = Recorder()
        let sut = installer([part("asr", bytes: 400, rec, fails: true)], rec, folders: [folder])
        await #expect(throws: Boom.self) { try await sut.download { _ in } }
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("weights.bin").path))
    }

    // MARK: Prepare

    @Test func prepareRunsOnlyOnAnInstalledModel() async throws {
        let rec = Recorder()
        let sut = installer([part("asr", bytes: 1, rec)], rec)
        await #expect(throws: ModelInstallerError.notInstalled) { try await sut.prepare() }
        #expect(rec.calls.isEmpty)
        try await sut.download { _ in }
        try await sut.prepare()
        #expect(rec.calls == ["download asr", "prepare"])
    }

    @Test func aPrepareFailureIsThrown() async throws {
        let rec = Recorder(installed: ["asr"])
        let sut = installer([part("asr", bytes: 1, rec)], rec, prepareFails: true)
        await #expect(throws: Boom.self) { try await sut.prepare() }
    }

    // MARK: Size and delete

    @Test func sizeOnDiskSumsTheOwnedFolders() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a"), b = dir.appendingPathComponent("b")
        try writeFile(a.appendingPathComponent("x.bin"), bytes: 1_000)
        try writeFile(a.appendingPathComponent("sub/y.bin"), bytes: 500)
        try writeFile(b.appendingPathComponent("z.bin"), bytes: 250)
        let sut = installer([], Recorder(), folders: [a, b, dir.appendingPathComponent("missing")])
        #expect(await sut.sizeOnDisk() == 1_750)
    }

    @Test func deleteRemovesOnlyTheOwnedFolders() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let owned = dir.appendingPathComponent("parakeet"), shared = dir.appendingPathComponent("diarizer")
        try writeFile(owned.appendingPathComponent("x.bin"), bytes: 10)
        try writeFile(shared.appendingPathComponent("y.bin"), bytes: 10)
        let sut = installer([], Recorder(), folders: [owned, dir.appendingPathComponent("missing")])
        try await sut.delete()
        #expect(!FileManager.default.fileExists(atPath: owned.path))
        #expect(FileManager.default.fileExists(atPath: shared.path))
        #expect(await sut.sizeOnDisk() == 0)
    }

    @Test func deleteDropsTheManifestRecordToo() async throws {
        // So ModelManifestService never vouches for a model that is no longer on disk.
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let manifestDir = dir.appendingPathComponent("model-manifests")
        let repo = "Example/model-coreml"
        let record = manifestDir.appendingPathComponent(ModelManifestService.slug(for: repo) + ".json")
        let other = manifestDir.appendingPathComponent(ModelManifestService.slug(for: "Example/other") + ".json")
        try writeFile(record, bytes: 2)
        try writeFile(other, bytes: 2)
        let sut = installer([], Recorder(), folders: [dir.appendingPathComponent("model")],
                            manifests: ModelManifestService(manifestDir: manifestDir), manifestRepos: [repo])
        try await sut.delete()
        #expect(!FileManager.default.fileExists(atPath: record.path))
        #expect(FileManager.default.fileExists(atPath: other.path))
        // Nothing to drop is not an error.
        try await sut.delete()
    }

    @Test func theParakeetInstallerOwnsOnlyItsASRFolder() {
        let live = PartedModelInstaller.parakeet()
        #expect(live.model == .parakeetV3)
        #expect(live.parts.map(\.name) == ["Parakeet", "Diarization and VAD"])
        #expect(live.parts.map(\.bytes).reduce(0, +) == ModelCatalog.model(.parakeetV3).downloadBytes)
        #expect(live.ownedFolders.count == 1)
        #expect(live.ownedFolders.first?.lastPathComponent == "parakeet-tdt-0.6b-v3")
        #expect(live.manifestRepos == [FluidAudioEngine.parakeetRepoSlug])
    }

    // MARK: Models macOS owns

    @Test func appleIntelligenceOnlyReportsAvailability() async {
        let ready = SystemManagedModelInstaller(model: .appleIntelligence) { .available }
        let off = SystemManagedModelInstaller(model: .appleIntelligence) { .notEnabled }
        #expect(await ready.isInstalled())
        #expect(await off.isInstalled() == false)
        #expect(await ready.sizeOnDisk() == 0)
        await #expect(throws: ModelInstallerError.managedByMacOS) { try await off.download { _ in } }
        await #expect(throws: ModelInstallerError.managedByMacOS) { try await ready.download(replacing: true) { _ in } }
        await #expect(throws: ModelInstallerError.managedByMacOS) { try await ready.delete() }
        // Nothing to compile on Parley's side: macOS prepares its own model.
        try? await ready.prepare()
    }

    // MARK: Delete decisions

    private let mac = MachineProfile(ramBytes: 16 << 30, freeDiskBytes: nil, os: MacOSVersion(26, 4), appleIntelligence: .available)

    private func catalogWithCohereShipped() -> [CatalogModel] {
        ModelCatalog.all.map { model in
            var m = model
            if m.id == .cohereNano { m.usableEndToEnd = true }
            return m
        }
    }

    @Test func deletingAModelNotInUseHasNoFallback() {
        let d = ModelDeletion.decide(.parakeetV3, inUse: .cohereNano, installed: [.parakeetV3, .cohereNano],
                                     appIdle: true, machine: mac, catalog: catalogWithCohereShipped())
        #expect(d == .delete(inUse: false, fallback: nil))
    }

    @Test func deletingTheModelInUsePicksAnotherInstalledOne() {
        let d = ModelDeletion.decide(.cohereNano, inUse: .cohereNano, installed: [.parakeetV3, .cohereNano],
                                     appIdle: true, machine: mac, catalog: catalogWithCohereShipped())
        #expect(d == .delete(inUse: true, fallback: .parakeetV3))
    }

    @Test func deletingTheOnlyModelInUseHasNone() {
        let d = ModelDeletion.decide(.parakeetV3, inUse: .parakeetV3, installed: [.parakeetV3],
                                     appIdle: true, machine: mac)
        #expect(d == .delete(inUse: true, fallback: nil))
    }

    @Test func theFallbackMustBeRunnableAndOfTheSameClass() {
        // Cohere Nano is not usable today, so it cannot take over even when its files are on disk.
        let d = ModelDeletion.decide(.parakeetV3, inUse: .parakeetV3,
                                     installed: [.parakeetV3, .cohereNano, .appleIntelligence],
                                     appIdle: true, machine: mac)
        #expect(d == .delete(inUse: true, fallback: nil))
    }

    @Test func deleteIsRefusedWhileBusy() {
        let d = ModelDeletion.decide(.parakeetV3, inUse: .parakeetV3, installed: [.parakeetV3],
                                     appIdle: false, machine: mac)
        #expect(d == .refusedWhileBusy)
    }

    @Test func aModelMacOSOwnsIsNeverDeleted() {
        #expect(ModelDeletion.decide(.appleIntelligence, inUse: nil, installed: [.appleIntelligence],
                                     appIdle: true, machine: mac) == .refusedManagedByMacOS)
        #expect(ModelDeletion.decide(.ownEndpoint, inUse: .ownEndpoint, installed: [],
                                     appIdle: true, machine: mac) == .refusedManagedByMacOS)
    }

    @Test func aModelNotOnDiskHasNothingToDelete() {
        #expect(ModelDeletion.decide(.parakeetV3, inUse: nil, installed: [],
                                     appIdle: true, machine: mac) == .notInstalled)
    }

    // MARK: Helpers

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("model-installer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeFile(_ url: URL, bytes: Int) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: bytes).write(to: url)
    }
}
