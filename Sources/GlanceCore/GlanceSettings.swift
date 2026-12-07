import Foundation

public enum ThemeOverride: String, Codable, Sendable, CaseIterable, Equatable, Hashable {
    case rex
    case system
    case dark
    case light

    public var displayName: String {
        switch self {
        case .rex: "Match Rex"
        case .system: "System"
        case .dark: "Dark"
        case .light: "Light"
        }
    }
}

public struct HotkeySpec: Codable, Sendable, Equatable, Hashable {
    // Carbon modifier flags (cmdKey = 0x0100, shiftKey = 0x0200, optionKey = 0x0800, controlKey = 0x1000).
    public static let commandModifier: UInt32 = 0x0100
    public static let shiftModifier: UInt32 = 0x0200
    public static let optionModifier: UInt32 = 0x0800
    public static let controlModifier: UInt32 = 0x1000

    // Default: Ctrl+Option+G (kVK_ANSI_G = 5) so it does not collide with Rex's in-app Cmd+Ctrl+G.
    public static let defaultInboxHotkey = HotkeySpec(
        keyCode: 5,
        modifiers: controlModifier | optionModifier,
        enabled: true
    )

    public var keyCode: UInt32
    public var modifiers: UInt32
    public var enabled: Bool

    public init(keyCode: UInt32, modifiers: UInt32, enabled: Bool = true) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.enabled = enabled
    }

    public var hasRequiredModifier: Bool {
        (modifiers & (Self.commandModifier | Self.controlModifier | Self.optionModifier)) != 0
    }

    public var displayString: String {
        var parts = ""
        if (modifiers & Self.commandModifier) != 0 { parts += "⌘" }
        if (modifiers & Self.controlModifier) != 0 { parts += "⌃" }
        if (modifiers & Self.optionModifier) != 0 { parts += "⌥" }
        if (modifiers & Self.shiftModifier) != 0 { parts += "⇧" }
        parts += Self.keyLabel(for: keyCode)
        return parts
    }

    public static func keyLabel(for keyCode: UInt32) -> String {
        let map: [UInt32: String] = [
            0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V",
            11: "B", 12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T",
            18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9",
            26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "O", 32: "U", 33: "[",
            34: "I", 35: "P", 37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\",
            36: "↩", 43: ",", 44: "/", 45: "N", 46: "M", 47: ".", 48: "⇥", 49: "Space", 50: "`", 51: "⌫",
            53: "⎋", 115: "↖", 116: "⇞", 117: "⌦", 119: "↘", 121: "⇟",
            123: "←", 124: "→", 125: "↓", 126: "↑",
            122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
            98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
        ]
        return map[keyCode] ?? "Key \(keyCode)"
    }
}

public struct HUDAppearanceSettings: Codable, Sendable, Equatable, Hashable {
    public static let matchRexFontFamily = "Match Rex"
    public static let systemFontFamily = "System Mono"
    public static let defaultFontSize: Double = 12
    public static let fontSizeRange: ClosedRange<Double> = 10...20
    public static let defaultDiffContextLines = 5
    public static let diffContextRange: ClosedRange<Int> = 1...15

    public var fontFamily: String
    public var fontSize: Double
    public var theme: ThemeOverride
    public var diffContextLines: Int

    public init(
        fontFamily: String = Self.matchRexFontFamily,
        fontSize: Double = Self.defaultFontSize,
        theme: ThemeOverride = .rex,
        diffContextLines: Int = Self.defaultDiffContextLines
    ) {
        self.fontFamily = fontFamily.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? Self.matchRexFontFamily : fontFamily
        self.fontSize = Self.clampFontSize(fontSize)
        self.theme = theme
        self.diffContextLines = Self.clampDiffContextLines(diffContextLines)
    }

    public static func clampFontSize(_ value: Double) -> Double {
        guard value.isFinite else { return defaultFontSize }
        return min(max(value, fontSizeRange.lowerBound), fontSizeRange.upperBound)
    }

    public static func clampDiffContextLines(_ value: Int) -> Int {
        min(max(value, diffContextRange.lowerBound), diffContextRange.upperBound)
    }
}
