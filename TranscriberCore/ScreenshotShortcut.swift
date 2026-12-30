import Foundation

/// The screenshot shortcut (§3.2): a key and its modifiers, the config string (`ctrl+opt+cmd+s`), its validation and its
/// display string (⌃⌥⌘S). Pure. The app turns `keyCode` and the modifiers into a Carbon `RegisterEventHotKey` call.
public struct ScreenshotShortcut: Equatable, Hashable, Sendable {

    public struct Modifiers: OptionSet, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }

        public static let control = Modifiers(rawValue: 1 << 0)
        public static let option = Modifiers(rawValue: 1 << 1)
        public static let shift = Modifiers(rawValue: 1 << 2)
        public static let command = Modifiers(rawValue: 1 << 3)
    }

    /// One uppercase ASCII letter or digit.
    public let key: Character
    public let modifiers: Modifiers

    /// ⌃⌥⌘S (Decided).
    public static let `default` = ScreenshotShortcut(key: "S", modifiers: [.control, .option, .command])!

    /// nil unless `key` is an ASCII letter or digit.
    public init?(key: Character, modifiers: Modifiers) {
        let upper = Character(key.uppercased())
        guard upper.isASCII, upper.isLetter || upper.isNumber, Self.keyCodes[upper] != nil else { return nil }
        self.key = upper
        self.modifiers = modifiers
    }

    // MARK: - Validation

    public enum Problem: Equatable, Sendable {
        /// Since macOS 15, a hotkey whose only modifiers are ⌥ or ⌥⇧ is refused (a keylogging guard); ⌘ or ⌃ is required.
        case needsCommandOrControl
        /// ⌘⇧3/4/5/6: the system's own screenshot shortcuts.
        case systemScreenshot
        /// ⌘Q, ⌘W, ⌘Tab, ⌘Space and the like: the user would lose them in every app while recording.
        case reserved
    }

    /// Why this combination cannot be the shortcut; nil when it can.
    public var problem: Problem? {
        guard modifiers.contains(.command) || modifiers.contains(.control) else { return .needsCommandOrControl }
        if modifiers == [.command, .shift], ["3", "4", "5", "6"].contains(key) { return .systemScreenshot }
        if modifiers == [.command], ["Q", "W", "H", "M", "C", "V", "X", "Z", "A", "S", "N", "T", "P", "F"].contains(key) {
            return .reserved
        }
        return nil
    }

    public var isValid: Bool { problem == nil }

    // MARK: - Config string

    /// `ctrl+opt+cmd+s`: the modifiers in the order ctrl, opt, shift, cmd, then the key in lower case.
    public var configString: String {
        var parts: [String] = []
        if modifiers.contains(.control) { parts.append("ctrl") }
        if modifiers.contains(.option) { parts.append("opt") }
        if modifiers.contains(.shift) { parts.append("shift") }
        if modifiers.contains(.command) { parts.append("cmd") }
        parts.append(String(key).lowercased())
        return parts.joined(separator: "+")
    }

    /// The combination a config string names; nil for anything it cannot read (an unknown token, no key, two keys, a
    /// repeated modifier). Any order of the modifiers is accepted; case and white space are ignored.
    public init?(configString: String) {
        let tokens = configString.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard tokens.count >= 2 else { return nil }
        var modifiers: Modifiers = []
        for token in tokens.dropLast() {
            let modifier: Modifiers
            switch token {
            case "ctrl", "control": modifier = .control
            case "opt", "option", "alt": modifier = .option
            case "shift": modifier = .shift
            case "cmd", "command": modifier = .command
            default: return nil
            }
            guard !modifiers.contains(modifier) else { return nil }
            modifiers.insert(modifier)
        }
        guard let last = tokens.last, last.count == 1, let key = last.first else { return nil }
        self.init(key: key, modifiers: modifiers)
    }

    /// The shortcut config.json names: a readable, valid one, else the default. A hand-edited value can never leave the
    /// feature without a shortcut, nor register one the system refuses.
    public static func resolved(configString: String?) -> ScreenshotShortcut {
        guard let configString, let shortcut = ScreenshotShortcut(configString: configString), shortcut.isValid else {
            return .default
        }
        return shortcut
    }

    // MARK: - Display

    /// ⌃⌥⇧⌘S: Apple's modifier order.
    public var displayString: String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        return text + String(key)
    }

    // MARK: - Key codes

    /// The ANSI virtual key code of `key` (`kVK_ANSI_*`, Carbon's `Events.h`), what `RegisterEventHotKey` takes.
    public var keyCode: UInt32 { Self.keyCodes[key]! }

    static let keyCodes: [Character: UInt32] = [
        "A": 0x00, "S": 0x01, "D": 0x02, "F": 0x03, "H": 0x04, "G": 0x05, "Z": 0x06, "X": 0x07, "C": 0x08, "V": 0x09,
        "B": 0x0B, "Q": 0x0C, "W": 0x0D, "E": 0x0E, "R": 0x0F, "Y": 0x10, "T": 0x11, "1": 0x12, "2": 0x13, "3": 0x14,
        "4": 0x15, "6": 0x16, "5": 0x17, "9": 0x19, "7": 0x1A, "8": 0x1C, "0": 0x1D, "O": 0x1F, "U": 0x20, "I": 0x22,
        "P": 0x23, "L": 0x25, "J": 0x26, "K": 0x28, "N": 0x2D, "M": 0x2E,
    ]
}
