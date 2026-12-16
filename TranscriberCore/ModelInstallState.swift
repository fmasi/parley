import Foundation

/// One model row's install state (spec §4.2), as a pure reducer: `absent → downloading → preparing → ready`,
/// `failed` with Retry, `blocked` while the disk is short. The same for every class; views render it and
/// hold no download state of their own. An event that does not fit the current state is ignored.
public enum ModelInstallState: Equatable, Sendable {
    /// Which step failed, so Retry repeats that step.
    /// `redownload`: a re-download of a ready model failed. It is staged, so the old model is still in place.
    public enum Stage: Equatable, Sendable { case download, prepare, redownload }

    public enum Event: Equatable, Sendable {
        /// A look at the disk (launch, after a delete). Never interrupts a download or a preparation.
        case discovered(installed: Bool)
        case diskShort(neededBytes: Int64, freeBytes: Int64)
        case diskEnough
        case downloadStarted
        /// nil: the downloader reports no fraction (a spinner).
        case progress(Double?)
        case downloadFinished
        case prepareFinished
        case failed(String)
        case retry
        case cancelled
        case deleted
    }

    case absent
    case downloading(fraction: Double?)
    /// A ready model being downloaded again (#349). Staged (`ModelRedownload`): the old one keeps working.
    case redownloading(fraction: Double?)
    /// The one-time Core ML / Neural Engine compile, paid in Setup rather than in the first meeting.
    case preparing
    case ready
    case failed(reason: String, stage: Stage)
    case blocked(neededBytes: Int64, freeBytes: Int64)

    public func reduced(by event: Event) -> ModelInstallState {
        switch (self, event) {
        // A scan or a disk check only touches an idle row.
        case (.downloading, .discovered), (.redownloading, .discovered), (.preparing, .discovered):
            return self
        case (_, .discovered(let installed)):
            return installed ? .ready : .absent
        case (.absent, .diskShort(let needed, let free)), (.blocked, .diskShort(let needed, let free)),
             (.failed(_, .download), .diskShort(let needed, let free)):
            return .blocked(neededBytes: needed, freeBytes: free)
        case (.blocked, .diskEnough):
            return .absent

        case (.ready, .downloadStarted), (.failed(_, .redownload), .downloadStarted):
            return .redownloading(fraction: nil)
        case (.absent, .downloadStarted), (.failed, .downloadStarted):
            return .downloading(fraction: nil)
        case (.downloading(let current), .progress(let reported)):
            return .downloading(fraction: Self.merge(current, reported))
        case (.redownloading(let current), .progress(let reported)):
            return .redownloading(fraction: Self.merge(current, reported))
        case (.downloading, .downloadFinished), (.redownloading, .downloadFinished):
            return .preparing
        case (.redownloading, .failed(let reason)):
            return .failed(reason: reason, stage: .redownload)
        case (.redownloading, .cancelled):
            // Staged: the swap never happened, the old model is still in place.
            return .ready
        case (.downloading, .failed(let reason)):
            return .failed(reason: reason, stage: .download)
        case (.downloading, .cancelled):
            // A download is staged: nothing new is on disk.
            return .absent

        case (.preparing, .prepareFinished):
            return .ready
        case (.preparing, .failed(let reason)):
            return .failed(reason: reason, stage: .prepare)
        case (.preparing, .cancelled):
            // The model is on disk; the compile is paid at its first use instead.
            return .ready

        case (.failed(_, .download), .retry):
            return .downloading(fraction: nil)
        case (.failed(_, .prepare), .retry):
            return .preparing
        case (.failed(_, .redownload), .retry):
            return .redownloading(fraction: nil)

        case (.ready, .deleted), (.failed, .deleted), (.blocked, .deleted):
            return .absent

        default:
            return self
        }
    }

    /// A download or a preparation is running.
    public var isBusy: Bool {
        switch self {
        case .downloading, .redownloading, .preparing: return true
        default: return false
        }
    }

    /// Whether the row's Download (or re-download) button may start one.
    public var canStartDownload: Bool {
        switch self {
        case .absent, .ready, .failed: return true
        case .downloading, .redownloading, .preparing, .blocked: return false
        }
    }

    /// Clamped to 0...1 and never backwards; a nil or NaN report keeps what is known.
    private static func merge(_ current: Double?, _ reported: Double?) -> Double? {
        guard let reported, !reported.isNaN else { return current }
        let clamped = min(max(reported, 0), 1)
        return max(current ?? 0, clamped)
    }
}
