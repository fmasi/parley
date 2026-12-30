import CoreGraphics
import Foundation

/// Which window a screenshot takes (§2.3, Decided: pointer first, then the call app's window), pure.
///
/// 1. The topmost normal window (layer 0, on screen, not Parley's) under the pointer.
/// 2. When the pointer is on Parley's own UI, the desktop, the menu bar or the Dock (the menu row always lands here): the
///    largest on-screen normal window of the meeting app holding the mic; when nothing holds it or sensing is off, of any
///    `MeetingApps` family.
/// 3. Otherwise the whole display under the pointer (Parley's windows excluded by the capture).
public enum ScreenshotTargetPicker {

    /// A window smaller than this on either side is an overlay (a tooltip, a badge, an invisible helper window), never a
    /// target.
    static let minimumSide: CGFloat = 64

    public struct Inputs: Equatable, Sendable {
        public let snapshot: WindowSnapshot
        /// The pointer in Quartz global coordinates (`ScreenGeometry.quartzPoint`).
        public let pointer: CGPoint
        public let parleyPID: Int32
        /// Bundle ids holding the mic (`CaptureSnapshot.capturingBundleIDs`); nil when sensing is off.
        public let micHolders: Set<String>?

        public init(snapshot: WindowSnapshot, pointer: CGPoint, parleyPID: Int32, micHolders: Set<String>?) {
            self.snapshot = snapshot
            self.pointer = pointer
            self.parleyPID = parleyPID
            self.micHolders = micHolders
        }
    }

    public static func pick(_ inputs: Inputs) -> ScreenshotTarget? {
        let windows = inputs.snapshot.windows
        func isParley(_ window: WindowSnapshot.Window) -> Bool {
            window.ownerPID == inputs.parleyPID
                || (window.ownerBundleID.map { $0.hasPrefix(MeetingApps.ownPrefix) } ?? false)
        }
        func isNormal(_ window: WindowSnapshot.Window) -> Bool {
            window.isOnScreen && window.layer == 0 && !isParley(window)
                && window.frame.width >= minimumSide && window.frame.height >= minimumSide
        }

        // Rule 1: the first window under the pointer, front to back. Parley's own windows, menus, the menu bar and the
        // Dock are in front of what they cover: landing on one of them sends the press to rule 2, never to what is behind.
        let hit = windows.first { window in
            window.isOnScreen && ScreenGeometry.contains(window.frame, inputs.pointer)
                && window.frame.width >= minimumSide && window.frame.height >= minimumSide
        }
        if let hit, isNormal(hit) {
            return ScreenshotTarget(kind: .window(hit.id), rule: .pointer, appBundleID: hit.ownerBundleID)
        }

        // Rule 2: the meeting app. The family holding the mic first, then any meeting family.
        func family(_ window: WindowSnapshot.Window) -> String? {
            window.ownerBundleID.flatMap(MeetingApps.classify(bundleID:))?.id
        }
        let holding = Set((inputs.micHolders ?? []).compactMap { MeetingApps.classify(bundleID: $0)?.id })
        func largest(where keep: (String) -> Bool) -> WindowSnapshot.Window? {
            windows.filter { isNormal($0) && (family($0).map(keep) ?? false) }
                .max { area($0.frame) < area($1.frame) }   // max keeps the FIRST of equal areas: the frontmost
        }
        if !holding.isEmpty, let window = largest(where: holding.contains) {
            return ScreenshotTarget(kind: .window(window.id), rule: .meetingApp, appBundleID: window.ownerBundleID)
        }
        if let window = largest(where: { _ in true }) {
            return ScreenshotTarget(kind: .window(window.id), rule: .meetingApp, appBundleID: window.ownerBundleID)
        }

        // Rule 3: the display under the pointer; the first display when the pointer is off every one.
        guard let display = ScreenGeometry.display(at: inputs.pointer, in: inputs.snapshot.displays)
                ?? inputs.snapshot.displays.first else { return nil }
        return ScreenshotTarget(kind: .display(display.id), rule: .display, appBundleID: nil)
    }

    private static func area(_ rect: CGRect) -> CGFloat { rect.width * rect.height }
}
