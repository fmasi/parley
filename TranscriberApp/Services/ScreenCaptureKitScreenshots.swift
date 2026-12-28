import AppKit
import CoreGraphics
import ScreenCaptureKit
import TranscriberCore

/// The `ScreenshotCapturing` seam over ScreenCaptureKit (#209, §2). Runs in the app process, off the main actor, never on
/// the capture helper or an audio queue. Called only with Screen Recording granted (the policy checks first), so neither
/// call can raise a prompt mid-recording. Never reads a window's title (`kCGWindowName` is not asked for).
struct ScreenCaptureKitScreenshots: ScreenshotCapturing {
    func windows() async throws -> WindowSnapshot {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        var bundleIDs: [Int32: String?] = [:]
        let windows = list.compactMap { info -> WindowSnapshot.Window? in
            guard let number = info[kCGWindowNumber as String] as? UInt32,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  let pid = info[kCGWindowOwnerPID as String] as? Int32 else { return nil }
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            let onScreen = info[kCGWindowIsOnscreen as String] as? Bool ?? true
            if bundleIDs[pid] == nil { bundleIDs[pid] = .some(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier) }
            return WindowSnapshot.Window(id: number, frame: bounds, layer: layer, ownerBundleID: bundleIDs[pid] ?? nil,
                                         ownerPID: pid, isOnScreen: onScreen)
        }
        var count: UInt32 = 0
        _ = CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        _ = CGGetActiveDisplayList(count, &ids, &count)
        let displays = ids.prefix(Int(count)).map { WindowSnapshot.Display(id: $0, frame: CGDisplayBounds($0)) }
        return WindowSnapshot(windows: windows, displays: Array(displays))
    }

    func capture(_ target: ScreenshotTarget, maxLongEdge: Int) async throws -> CGImage {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let filter: SCContentFilter
            switch target.kind {
            case .window(let id):
                guard let window = content.windows.first(where: { $0.windowID == id }) else { throw ScreenshotCaptureError.failed }
                filter = SCContentFilter(desktopIndependentWindow: window)
            case .display(let id):
                guard let display = content.displays.first(where: { $0.displayID == id }) else { throw ScreenshotCaptureError.failed }
                // Parley's own windows (the menu panel, the island) are never in a whole-display shot.
                let own = content.applications.filter { $0.processID == getpid() }
                filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
            }
            let configuration = SCStreamConfiguration()
            configuration.showsCursor = false
            configuration.ignoreShadowsSingleWindow = true
            configuration.captureResolution = .best
            let size = ScreenGeometry.pixelSize(points: filter.contentRect.size, scale: CGFloat(filter.pointPixelScale),
                                                maxLongEdge: maxLongEdge)
            configuration.width = size.width
            configuration.height = size.height
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        } catch let error as ScreenshotCaptureError {
            throw error
        } catch {
            let ns = error as NSError
            if ns.domain == SCStreamErrorDomain, ns.code == SCStreamError.Code.userDeclined.rawValue {
                throw ScreenshotCaptureError.notPermitted
            }
            throw ScreenshotCaptureError.failed
        }
    }
}
