import Foundation
import FluidAudio

/// The seam between a model row and what puts the model on this Mac (spec §4.2). The app's download
/// center (M2) runs installers; nothing in this PR calls one, so today's Setup and Settings paths are
/// unchanged.
public protocol ModelInstaller: Sendable {
    var model: ModelID { get }
    func isInstalled() async -> Bool
    /// Bytes Delete would free.
    func sizeOnDisk() async -> Int64
    /// Fetches what is missing, or with `replacing` every part again (#349: an update, or a model that
    /// failed verification), staged where a model is replaced. Every part runs inside a download scope
    /// (`ModelDownloadGate.withScope`, #351): a part needs the `DownloadScope` only the gate makes.
    /// `progress` gets the overall fraction, or nil when unknown.
    func download(replacing: Bool, progress: @escaping @Sendable (Double?) -> Void) async throws
    /// Runs the model once, so the Core ML / Neural Engine compile is paid here, not in the first meeting.
    func prepare() async throws
    func delete() async throws
}

extension ModelInstaller {
    /// Fetches only what is missing (Setup's first download).
    public func download(progress: @escaping @Sendable (Double?) -> Void) async throws {
        try await download(replacing: false, progress: progress)
    }
}

public enum ModelInstallerError: Error, Equatable {
    /// macOS owns this model: Parley neither downloads nor deletes it.
    case managedByMacOS
    case notInstalled
    /// Every part downloaded, yet the model is still not complete on disk.
    case incomplete
}

/// Overall progress over parts weighted by their size: a 24 MB part never moves the bar as much as a
/// 476 MB one.
public struct WeightedProgress: Sendable {
    public let weights: [Int64]

    public init(weights: [Int64]) { self.weights = weights }

    /// Progress with every part before `part` done and `part` at `fraction`. A part that reports no
    /// fraction holds the bar at what is done rather than turning it into a spinner. Nil when the parts
    /// weigh nothing.
    public func overall(part: Int, fraction: Double?) -> Double? {
        let total = weights.reduce(0, +)
        guard total > 0, weights.indices.contains(part) else { return nil }
        let done = weights[..<part].reduce(0, +)
        let within = fraction.map { $0.isNaN ? 0 : min(max($0, 0), 1) } ?? 0
        return (Double(done) + within * Double(weights[part])) / Double(total)
    }
}

/// One separately downloaded piece of a model (Parakeet's ASR model; the diarization and VAD models).
public struct InstallPart: Sendable {
    public let name: String
    public let bytes: Int64
    public let isInstalled: @Sendable () -> Bool
    public let download: @Sendable (_ scope: DownloadScope, _ progress: @escaping @Sendable (Double?) -> Void) async throws -> Void

    public init(name: String, bytes: Int64, isInstalled: @escaping @Sendable () -> Bool,
                download: @escaping @Sendable (_ scope: DownloadScope, _ progress: @escaping @Sendable (Double?) -> Void) async throws -> Void) {
        self.name = name
        self.bytes = bytes
        self.isInstalled = isInstalled
        self.download = download
    }
}

/// A model Parley downloads, as parts. Parts already on disk are skipped (the diarization and VAD models
/// are shared by every speech model). Delete removes only the folders this model owns.
public struct PartedModelInstaller: ModelInstaller {
    public let model: ModelID
    let parts: [InstallPart]
    let ownedFolders: [URL]
    let prepareModel: @Sendable () async throws -> Void
    let gate: ModelDownloadGate
    let manifests: ModelManifestService
    let manifestRepos: [String]

    public init(model: ModelID, parts: [InstallPart], ownedFolders: [URL],
                gate: ModelDownloadGate? = nil,
                manifests: ModelManifestService = .shared, manifestRepos: [String] = [],
                prepareModel: @escaping @Sendable () async throws -> Void) {
        self.gate = gate ?? FluidAudioRuntime.downloads
        self.manifests = manifests
        self.manifestRepos = manifestRepos
        self.model = model
        self.parts = parts
        self.ownedFolders = ownedFolders
        self.prepareModel = prepareModel
    }

    public func isInstalled() async -> Bool {
        parts.allSatisfy { $0.isInstalled() }
    }

    public func sizeOnDisk() async -> Int64 {
        ownedFolders.reduce(0) { $0 + Self.folderSize($1) }
    }

    public func download(replacing: Bool, progress: @escaping @Sendable (Double?) -> Void) async throws {
        let weights = WeightedProgress(weights: parts.map(\.bytes))
        for (index, part) in parts.enumerated() {
            try Task.checkCancellation()
            guard replacing || !part.isInstalled() else { continue }
            try await gate.withScope { scope in
                try await part.download(scope) { fraction in progress(weights.overall(part: index, fraction: fraction)) }
            }
        }
        try Task.checkCancellation()
        guard await isInstalled() else { throw ModelInstallerError.incomplete }
        progress(1)
    }

    public func prepare() async throws {
        guard await isInstalled() else { throw ModelInstallerError.notInstalled }
        try await prepareModel()
    }

    public func delete() async throws {
        let fm = FileManager.default
        for folder in ownedFolders where fm.fileExists(atPath: folder.path) {
            try fm.removeItem(at: folder)
        }
        // So the manifest never vouches for a model that is no longer on disk.
        for repo in manifestRepos {
            try await manifests.removeManifest(for: repo)
        }
    }

    static func folderSize(_ folder: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }
}

extension PartedModelInstaller {
    /// Parakeet: today's three downloads as two parts weighted by their measured size (473 MB ASR; 21 MB
    /// diarizer + 3 MB VAD), reusing the engine's staged re-download and the diarizer's pre-download, both
    /// inside `FluidAudioRuntime.allowingDownloads`. Prepared by the engine preflight on the synthetic second
    /// plus one diarizer and VAD load. Delete removes the ASR folder only: the diarizer and VAD are shared.
    public static func parakeet(diarizationComputeUnits: DiarizationComputeUnits = .all) -> PartedModelInstaller {
        PartedModelInstaller(
            model: .parakeetV3,
            parts: [
                InstallPart(name: "Parakeet", bytes: 476_000_000,
                            isInstalled: { FluidAudioEngine.isModelCached() },
                            download: { _, progress in
                                try await FluidAudioEngine.redownloadModel(progress: { progress($0) })
                            }),
                InstallPart(name: "Diarization and VAD", bytes: 24_000_000,
                            isInstalled: { FluidAudioDiarizer.isFullyReady() },
                            download: { _, progress in
                                progress(nil)
                                try await FluidAudioDiarizer.preDownloadModels()
                            }),
            ],
            ownedFolders: [AsrModels.defaultCacheDirectory()],
            manifestRepos: [FluidAudioEngine.parakeetRepoSlug],
            prepareModel: {
                try await EnginePreflight.run(engine: FluidAudioEngine())
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("parley-prepare-\(UUID().uuidString).wav")
                defer { try? FileManager.default.removeItem(at: url) }
                try SyntheticWAV.write(to: url, seconds: 1)
                do {
                    _ = try await FluidAudioDiarizer(computeUnits: diarizationComputeUnits)
                        .diarize(audioPath: url, numSpeakers: nil)
                } catch where DiarizerThrow.isTooLittleSpeech(error) {
                    // A tone is not speech: the models loaded, which is all preparing needs.
                }
                _ = try await VadSpeechMap().analyze(audioPath: url)
            })
    }
}

/// A model macOS owns (Apple Intelligence): it only reports whether it can be used.
public struct SystemManagedModelInstaller: ModelInstaller {
    public let model: ModelID
    let status: @Sendable () -> AppleIntelligenceStatus

    public init(model: ModelID, status: @escaping @Sendable () -> AppleIntelligenceStatus) {
        self.model = model
        self.status = status
    }

    public func isInstalled() async -> Bool { status() == .available }
    public func sizeOnDisk() async -> Int64 { 0 }
    public func download(replacing: Bool, progress: @escaping @Sendable (Double?) -> Void) async throws {
        throw ModelInstallerError.managedByMacOS
    }
    /// macOS prepares its own model.
    public func prepare() async throws {}
    public func delete() async throws { throw ModelInstallerError.managedByMacOS }
}

/// What a Delete in Manage Models does (spec §2.3). Pure.
public enum ModelDeletion {
    public enum Decision: Equatable, Sendable {
        /// Parley is recording, transcribing or re-detecting.
        case refusedWhileBusy
        /// macOS or the user's server holds it: no Delete.
        case refusedManagedByMacOS
        case notInstalled
        /// `fallback`: when the model in use goes, the installed model of its class that takes over, or nil
        /// ("Recordings will be kept but not transcribed until a model is downloaded").
        case delete(inUse: Bool, fallback: ModelID?)
    }

    public static func decide(_ model: ModelID, inUse: ModelID?, installed: Set<ModelID>, appIdle: Bool,
                              machine: MachineProfile, catalog: [CatalogModel] = ModelCatalog.all) -> Decision {
        guard let row = catalog.first(where: { $0.id == model }) else { return .notInstalled }
        guard row.downloadBytes > 0 else { return .refusedManagedByMacOS }
        guard installed.contains(model) else { return .notInstalled }
        guard appIdle else { return .refusedWhileBusy }
        guard inUse == model else { return .delete(inUse: false, fallback: nil) }
        let fallback = catalog.first {
            $0.modelClass == row.modelClass && $0.id != model && installed.contains($0.id)
                && ModelFit.cannotRunReason($0, on: machine) == nil
        }
        return .delete(inUse: true, fallback: fallback?.id)
    }
}
