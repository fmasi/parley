import Foundation
import os

/// Why loaded speech models (ASR, diarizer, VAD) are let go. They reload from the local cache on the next pass,
/// FluidAudio offline (#351): about 135 ms for the diarizer and under half a second for the ASR, never a download.
public enum ModelReleaseReason: String, Sendable {
    /// Nothing is being processed: a recording's last chunk in flight ended (between chunks of a call, or after its
    /// last), a single-file run ended, or a session was finalized.
    case pipelineIdle = "the pipeline is idle"
    /// The system reported memory pressure (warning or critical).
    case memoryPressure = "memory pressure"
    /// The rename dialog's re-detect ended; its own diarizer is idle until the next one.
    case redetectEnded = "the re-detect ended"
    /// The rename dialog closed.
    case dialogClosed = "the rename dialog closed"
    /// Speaker memory's work on its own diarizer ended: a Save's learning, or the back-fill (#68).
    case voicesLearned = "the voices were learned"
}

/// Something that holds loaded models and can let them go: `FluidAudioEngine`, `FluidAudioDiarizer`, `VadSpeechMap`.
/// A release asked for while a pass holds the models waits for that pass (`ModelResidency`).
public protocol ModelReleasing: AnyObject, Sendable {
    func releaseModels(_ reason: ModelReleaseReason) async
}

/// The passes on one holder's models, and a release that waits for them. Pure: the holder (an actor) begins and ends
/// each pass here and drops its models when told to.
///
/// - A release asked for with no pass in flight happens now.
/// - Asked for during a pass, it happens when the last pass in flight ends — passes that begin meanwhile included. A
///   pass never loses its models, and never loads a second copy beside the one a release dropped under it.
/// - A pass that begins after a release reloads; nothing is kept from before.
struct ModelResidency: Equatable, Sendable {
    /// Passes in flight on the holder's models.
    private(set) var passes = 0
    /// A release waiting for the passes in flight; nil when none waits.
    private(set) var pendingRelease: ModelReleaseReason?

    /// A pass begins.
    mutating func began() { passes += 1 }

    /// A pass ended. The reason to release now, when a release was waiting for the last pass in flight; nil otherwise.
    mutating func ended() -> ModelReleaseReason? {
        passes = max(0, passes - 1)
        guard passes == 0, let reason = pendingRelease else { return nil }
        pendingRelease = nil
        return reason
    }

    /// A release is asked for. True: release now. False: it waits for the passes in flight (the first reason asked
    /// for is the one the release reports).
    mutating func requestRelease(_ reason: ModelReleaseReason) -> Bool {
        guard passes > 0 else {
            pendingRelease = nil
            return true
        }
        if pendingRelease == nil { pendingRelease = reason }
        return false
    }
}

/// Every model holder alive in the process, and the memory-pressure watch that releases them all (the pattern of
/// `SpeakerAnalysisCache`'s). Holders register themselves when they are made; the list holds them weakly.
public enum ResidentModels {
    private final class Weak: @unchecked Sendable {
        // Set once at init; a weak load is atomic, and the list holding the boxes is behind the lock below.
        weak var holder: (any ModelReleasing)?
        init(_ holder: any ModelReleasing) { self.holder = holder }
    }
    private static let held = OSAllocatedUnfairLock(initialState: [Weak]())

    /// `holder` is released with every other one on memory pressure, for as long as it lives.
    public static func register(_ holder: any ModelReleasing) {
        held.withLock { list in
            list.removeAll { $0.holder == nil }
            list.append(Weak(holder))
        }
        if watchesMemoryPressure { _ = memoryPressureWatch }
    }

    /// Off in the test process (`KeychainStore.isTestProcess`): a real pressure warning on a CI runner would drop the
    /// models a test is looking at. The tests release through `releaseAll(.memoryPressure)` themselves.
    static let watchesMemoryPressure = !KeychainStore.isTestProcess

    /// The holders alive now.
    static var holders: [any ModelReleasing] {
        held.withLock { list in
            list.removeAll { $0.holder == nil }
            return list.compactMap(\.holder)
        }
    }

    /// Release the models of every holder alive, for `reason`; each waits for its own passes in flight. Returns once
    /// every holder has taken the request (released, or deferred to the end of its pass).
    public static func releaseAll(_ reason: ModelReleaseReason) async {
        for holder in holders { await holder.releaseModels(reason) }
    }

    /// Watches the system's memory pressure for as long as the process runs, from the first holder made: a warning or
    /// worse releases every holder's models (`SpeakerAnalysisCache.releasesOnPressure`, one rule).
    private static let memoryPressureWatch: DispatchSourceMemoryPressure = {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler {
            guard SpeakerAnalysisCache.releasesOnPressure(source.data) else { return }
            Logger.transcription.info("Memory pressure: releasing the loaded speech models")
            Task { await releaseAll(.memoryPressure) }
        }
        source.resume()
        return source
    }()
}
