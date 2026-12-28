import Foundation
import Observation

/// What the menu bar and the menu say about screenshots (#209, §3.5), discreetly: no window, no toast, no sound.
/// - Taken: the icon shows a small filled frame for about a second.
/// - Refused: a dot badge that stays until the menu is opened, and a menu row naming the reason.
@MainActor
@Observable
public final class ScreenshotIndicator {
    /// How long the "taken" glyph shows.
    public static let flashSeconds: Double = 1
    public static let takenSymbol = "camera.viewfinder"
    public static let badgeSymbol = "circle.fill"

    public private(set) var taken = 0
    public private(set) var marks = 0
    /// Refusals in this recording that the user is told about (`too_soon` is not one: a held key).
    public private(set) var notTaken = 0
    public private(set) var lastRefusal: ScreenshotRefusalReason?
    /// The dot on the icon: set by a refusal, cleared by opening the menu.
    public private(set) var badge = false
    public private(set) var flashing = false
    private var flashGeneration = 0

    public init() {}

    /// The menu-bar symbol: the recording's own, or for a second after a shot the taken glyph. The badge is drawn by the
    /// menu-bar label beside the symbol (`badge`), so the recording state stays readable.
    public func icon(base: String) -> String { flashing ? Self.takenSymbol : base }

    /// A press's outcome. `sleep` is injected so tests do not wait.
    public func record(_ outcome: ScreenshotPressOutcome, sleep: @escaping @Sendable (Double) async -> Void = {
        try? await Task.sleep(for: .seconds($0))
    }) {
        switch outcome {
        case .taken:
            taken += 1
            flashing = true
            flashGeneration += 1
            let generation = flashGeneration
            Task { @MainActor [weak self] in
                await sleep(Self.flashSeconds)
                guard let self, self.flashGeneration == generation else { return }
                self.flashing = false
            }
        case .refused(let reason):
            guard reason != .tooSoon else { return }
            notTaken += 1
            lastRefusal = reason
            badge = true
        }
    }

    public func recordMark(_ result: ParleyScriptResult) {
        if case .marked(let n) = result { marks = n }
    }

    /// Opening the menu is looking at it: the dot goes.
    public func menuOpened() { badge = false }

    /// A new recording starts from what its folder already holds (a resume continues).
    public func reset(taken: Int = 0, marks: Int = 0) {
        self.taken = taken
        self.marks = marks
        notTaken = 0
        lastRefusal = nil
        badge = false
        flashing = false
    }

    /// "Take Screenshot ⌃⌥⌘S · 3 taken", "(needs Screen Recording)" without the grant.
    public func menuTitle(shortcut: String, granted: Bool) -> String {
        guard granted else { return "Take Screenshot (needs Screen Recording)" }
        var title = "Take Screenshot \(shortcut)"
        if taken > 0 { title += " · \(taken) taken" }
        return title
    }

    /// "1 not taken: Screen Recording is off"; nil when nothing was refused.
    public var refusalLine: String? {
        guard notTaken > 0, let lastRefusal else { return nil }
        return "\(notTaken) not taken: \(lastRefusal.menuPhrase)"
    }
}
