import Foundation

/// Apple Intelligence as macOS reports it (`SystemLanguageModel.default.availability`, read by the one file
/// that imports FoundationModels, PR 2). Kept here without that import so the fit logic stays pure.
public enum AppleIntelligenceStatus: Equatable, Sendable {
    case available
    /// The user turned Apple Intelligence off.
    case notEnabled
    /// macOS is still downloading or preparing its model.
    case notReady
    /// This Mac cannot run it, or the OS predates it.
    case deviceNotEligible
}

/// What `ModelFit` needs to know about this Mac.
public struct MachineProfile: Equatable, Sendable {
    public let ramBytes: UInt64
    /// Free space on the model cache's volume; nil when the volume did not answer.
    public let freeDiskBytes: Int64?
    public let os: MacOSVersion
    public let appleIntelligence: AppleIntelligenceStatus

    public init(ramBytes: UInt64, freeDiskBytes: Int64?, os: MacOSVersion, appleIntelligence: AppleIntelligenceStatus) {
        self.ramBytes = ramBytes
        self.freeDiskBytes = freeDiskBytes
        self.os = os
        self.appleIntelligence = appleIntelligence
    }

    /// This Mac. Reads the volume, so call it off the main actor.
    public static func current(appleIntelligence: AppleIntelligenceStatus, modelCacheDirectory: URL) -> MachineProfile {
        MachineProfile(ramBytes: ProcessInfo.processInfo.physicalMemory,
                       freeDiskBytes: freeDiskBytes(near: modelCacheDirectory),
                       os: .current, appleIntelligence: appleIntelligence)
    }

    /// Free bytes on the volume that holds `url`, read on its nearest existing ancestor: before the first
    /// download the model cache folder does not exist yet. Uses `DiskSpaceCheck`'s non-APFS fallback.
    public static func freeDiskBytes(near url: URL) -> Int64? {
        var candidate = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: candidate.path) {
            let parent = candidate.deletingLastPathComponent()
            if parent.path == candidate.path { return nil }
            candidate = parent
        }
        return DiskSpaceCheck.freeBytes(at: candidate).map(Int64.init)
    }
}

/// Why a model this Mac lists cannot be used here. Shown in the chooser beside the greyed model.
public enum CannotRunReason: Equatable, Sendable {
    case needsMacOS(MacOSVersion)
    case needsMemory(gb: Int)
    /// The catalog marks it not usable end to end in Parley (Apple Speech #223, Cohere until its engine lands).
    case notUsableYet
    case appleIntelligenceOff
    case appleIntelligenceNotReady
    case deviceNotEligible

    public var message: String {
        switch self {
        case .needsMacOS(let version):
            return "Needs macOS \(version.minor == 0 ? "\(version.major)" : version.description)."
        case .needsMemory(let gb): return "Needs \(gb) GB of memory."
        case .notUsableYet: return "Not usable in Parley yet."
        case .appleIntelligenceOff: return "Apple Intelligence is turned off."
        case .appleIntelligenceNotReady: return "macOS is still preparing Apple Intelligence."
        case .deviceNotEligible: return "Not available on this Mac."
        }
    }
}

/// One catalog model as this Mac sees it. Every model is listed: none is hidden (spec §2.1).
public struct ModelFitResult: Equatable, Sendable {
    public let model: ModelID
    /// The one badge of its class. Decided by what this Mac can run, not by free disk, so a Recommended
    /// model short of space can say how much it needs.
    public let isRecommended: Bool
    public let verdict: ModelFit.Verdict
}

/// Which models this Mac can run, and which one of each class is Recommended (spec §4.2). Pure.
public enum ModelFit {
    public enum Verdict: Equatable, Sendable {
        case ok
        /// It runs here, but downloading it now needs more free space.
        case notEnoughDisk(neededBytes: Int64, freeBytes: Int64)
        case cannotRun(CannotRunReason)

        public var message: String? {
            switch self {
            case .ok: return nil
            case .notEnoughDisk(let needed, let free):
                return "Needs about \(gigabytes(needed)) GB free; this Mac has \(gigabytes(free)) GB."
            case .cannotRun(let reason): return reason.message
            }
        }

        private func gigabytes(_ bytes: Int64) -> String {
            String(format: "%.1f", Double(bytes) / 1_000_000_000)
        }
    }

    /// Room left on the volume after a download, beyond the model itself.
    public static let diskMarginBytes: Int64 = 1_000_000_000

    /// Nil when this Mac can run `model`. Checked in a fixed order: OS, usable in Parley, Apple
    /// Intelligence, memory.
    public static func cannotRunReason(_ model: CatalogModel, on machine: MachineProfile) -> CannotRunReason? {
        if machine.os < model.minOS { return .needsMacOS(model.minOS) }
        if !model.usableEndToEnd { return .notUsableYet }
        if model.needsAppleIntelligence {
            switch machine.appleIntelligence {
            case .available: break
            case .notEnabled: return .appleIntelligenceOff
            case .notReady: return .appleIntelligenceNotReady
            case .deviceNotEligible: return .deviceNotEligible
            }
        }
        if ramGB(machine.ramBytes) < model.minRAMGB { return .needsMemory(gb: model.minRAMGB) }
        return nil
    }

    /// Free space a download needs: its size plus the margin, or twice its size plus the margin for a
    /// re-download (the staged copy sits beside the old one until the swap, `ModelRedownload`).
    public static func diskNeeded(_ model: CatalogModel, redownload: Bool) -> Int64 {
        let size = model.downloadBytes
        guard size > 0 else { return 0 }
        return (redownload ? 2 * size : size) + diskMarginBytes
    }

    /// An installed model needs no space unless it is downloaded again. Unknown free space never blocks:
    /// the download itself then reports a real shortage.
    public static func verdict(_ model: CatalogModel, on machine: MachineProfile, installed: Bool,
                               redownload: Bool = false) -> Verdict {
        if let reason = cannotRunReason(model, on: machine) { return .cannotRun(reason) }
        guard !installed || redownload else { return .ok }
        let needed = diskNeeded(model, redownload: redownload)
        if needed > 0, let free = machine.freeDiskBytes, free < needed {
            return .notEnoughDisk(neededBytes: needed, freeBytes: free)
        }
        return .ok
    }

    /// Every model of `modelClass`, in catalog order, with its verdict and at most one Recommended.
    public static func evaluate(_ modelClass: ModelClass, machine: MachineProfile, installed: Set<ModelID>,
                                catalog: [CatalogModel] = ModelCatalog.all) -> [ModelFitResult] {
        let pick = recommended(modelClass, machine: machine, catalog: catalog)
        return catalog.filter { $0.modelClass == modelClass }.map { model in
            ModelFitResult(model: model.id, isRecommended: model.id == pick,
                           verdict: verdict(model, on: machine, installed: installed.contains(model.id)))
        }
    }

    /// The first `recommendable` model of the class, in catalog order, that this Mac can run; nil when none.
    public static func recommended(_ modelClass: ModelClass, machine: MachineProfile,
                                   catalog: [CatalogModel] = ModelCatalog.all) -> ModelID? {
        catalog.first {
            $0.modelClass == modelClass && $0.recommendable && cannotRunReason($0, on: machine) == nil
        }?.id
    }

    /// Memory in whole GB, rounded: a 16 GB Mac that reports a little under 16 GiB is still a 16 GB Mac.
    static func ramGB(_ bytes: UInt64) -> Int {
        Int((Double(bytes) / Double(1 << 30)).rounded())
    }
}
