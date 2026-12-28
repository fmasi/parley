import Foundation

/// Settings → Screenshots' words (#209, §3.3, §3.6, §8), in Core so a test reads them.
public enum ScreenshotSettingsText {
    public static let tabTitle = "Screenshots"
    public static let toggle = "Take screenshots during meetings"
    public static let privacy = "Screenshots capture what other people share and show. Take them only where you are allowed to."
    public static let shortcutLabel = "Shortcut"
    public static let shortcutCaption = "Works only while Parley records. Press it with the call window under the pointer."
    public static let granted = "Screen Recording: allowed."
    public static let notGranted = "Screen Recording: off. Screenshots are refused until you allow it."
    public static let grantButton = "Grant…"
    public static let grantOnlyWhenIdle = "You can allow it once Parley is not recording."
    public static let shortcutTaken = "Another app holds this shortcut. Choose another."
    public static let stays = "Screenshots stay on this Mac, beside the recording. An agent you allow can read them; every read is logged."

    public static let mouseTitle = "Using a mouse button (Logi Options+)"
    public static func mouseSteps(shortcut: String) -> [String] {
        ["Open Logi Options+ and choose your mouse.",
         "Pick a button you don't use in calls (not the back and forward buttons, which a call in a browser needs).",
         "Choose \"Keyboard shortcut\" and press \(shortcut). Leave it under \"All applications\".",
         "Optionally put the same shortcut in a slot of the Actions Ring."]
    }

    /// What a typed shortcut gets: nil when it is fine.
    public static func problem(_ configString: String) -> String? {
        guard let shortcut = ScreenshotShortcut(configString: configString) else {
            return "Not a shortcut Parley can use. Example: ctrl+opt+cmd+s"
        }
        switch shortcut.problem {
        case nil: return nil
        case .needsCommandOrControl?: return "Use ⌘ or ⌃ in the shortcut, so typing never takes a screenshot."
        case .systemScreenshot?: return "That is the system's own screenshot shortcut."
        case .reserved?: return "That shortcut belongs to every app (⌘Q, ⌘W, …)."
        }
    }
}
