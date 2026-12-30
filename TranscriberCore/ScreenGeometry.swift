import CoreGraphics
import Foundation

/// Screen coordinates and pixel sizes for screenshots (§2.4), pure.
///
/// `NSEvent.mouseLocation` is in Cocoa coordinates (origin at the bottom-left of the primary display, y up);
/// `SCWindow.frame` and `SCDisplay.frame` are Quartz global coordinates (origin at the top-left of the primary display,
/// y down). Displays left of or above the primary have negative origins in both.
public enum ScreenGeometry {

    /// A Cocoa point in Quartz global coordinates. `primaryHeight` is the primary display's height in points (the
    /// display whose Cocoa frame has its origin at 0,0).
    public static func quartzPoint(cocoa point: CGPoint, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    /// Whether `point` is inside `rect`, the left and top edges included and the right and bottom edges not, so a point
    /// on the seam between two displays belongs to exactly one.
    public static func contains(_ rect: CGRect, _ point: CGPoint) -> Bool {
        point.x >= rect.minX && point.x < rect.maxX && point.y >= rect.minY && point.y < rect.maxY
    }

    /// The display (by id) whose Quartz frame holds `point`; nil when the point is off every display.
    public static func display(at point: CGPoint, in displays: [WindowSnapshot.Display]) -> WindowSnapshot.Display? {
        displays.first { contains($0.frame, point) }
    }

    /// The pixel size to capture: the content rect in points × the scale `SCShareableContent.info(for:)` reports, the long
    /// edge capped at `maxLongEdge` with the aspect kept. Never below 1×1.
    public static func pixelSize(points: CGSize, scale: CGFloat, maxLongEdge: Int) -> (width: Int, height: Int) {
        let scale = scale.isFinite && scale > 0 ? scale : 1
        let width = max(1, (points.width * scale).rounded())
        let height = max(1, (points.height * scale).rounded())
        return capped(width: Int(width), height: Int(height), maxLongEdge: maxLongEdge)
    }

    /// `width × height` with its long edge at most `maxLongEdge`, aspect kept (rounded, never below 1). Already within the
    /// cap: unchanged.
    public static func capped(width: Int, height: Int, maxLongEdge: Int) -> (width: Int, height: Int) {
        let width = max(1, width), height = max(1, height), cap = max(1, maxLongEdge)
        let long = max(width, height)
        guard long > cap else { return (width, height) }
        let factor = Double(cap) / Double(long)
        if width >= height {
            return (cap, max(1, Int((Double(height) * factor).rounded())))
        }
        return (max(1, Int((Double(width) * factor).rounded())), cap)
    }
}

/// The window list at a press, as `ScreenshotTargetPicker` needs it: no titles, no content.
public struct WindowSnapshot: Equatable, Sendable {
    public struct Window: Equatable, Sendable {
        public let id: UInt32
        /// Quartz global coordinates, in points.
        public let frame: CGRect
        /// `kCGNormalWindowLevel` (0) for an app's ordinary windows; menus, the Dock and the menu bar are higher.
        public let layer: Int
        public let ownerBundleID: String?
        public let ownerPID: Int32
        public let isOnScreen: Bool

        public init(id: UInt32, frame: CGRect, layer: Int, ownerBundleID: String?, ownerPID: Int32, isOnScreen: Bool) {
            self.id = id
            self.frame = frame
            self.layer = layer
            self.ownerBundleID = ownerBundleID
            self.ownerPID = ownerPID
            self.isOnScreen = isOnScreen
        }
    }

    public struct Display: Equatable, Sendable {
        public let id: UInt32
        /// Quartz global coordinates, in points.
        public let frame: CGRect

        public init(id: UInt32, frame: CGRect) {
            self.id = id
            self.frame = frame
        }
    }

    /// Front to back, as `SCShareableContent` / the window server lists them.
    public let windows: [Window]
    public let displays: [Display]

    public init(windows: [Window], displays: [Display]) {
        self.windows = windows
        self.displays = displays
    }
}
