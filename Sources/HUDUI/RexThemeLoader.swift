import AppKit
import Foundation
import GlanceCore
import SwiftUI

public struct RexThemeColor: Sendable, Equatable {
    public let red: Double
    public let green: Double
    public let blue: Double
    public let alpha: Double
    public let isDisplayP3: Bool

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1, isDisplayP3: Bool = false) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
        self.isDisplayP3 = isDisplayP3
    }

    public init?(hex: String) {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard digits.count == 6 || digits.count == 8, let value = UInt64(digits, radix: 16) else { return nil }
        if digits.count == 6 {
            red = Double((value >> 16) & 0xFF) / 255
            green = Double((value >> 8) & 0xFF) / 255
            blue = Double(value & 0xFF) / 255
            alpha = 1
        } else {
            red = Double((value >> 24) & 0xFF) / 255
            green = Double((value >> 16) & 0xFF) / 255
            blue = Double((value >> 8) & 0xFF) / 255
            alpha = Double(value & 0xFF) / 255
        }
        isDisplayP3 = false
    }

    public var nsColor: NSColor {
        if isDisplayP3 {
            return NSColor(displayP3Red: red, green: green, blue: blue, alpha: alpha)
        }
        return NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    public var swiftUIColor: Color {
        Color(isDisplayP3 ? .displayP3 : .sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }
}

public struct RexSyntaxPalette: Sendable, Equatable {
    public let keyword: RexThemeColor
    public let string: RexThemeColor
    public let comment: RexThemeColor
    public let type: RexThemeColor
    public let function: RexThemeColor
    public let number: RexThemeColor
    public let property: RexThemeColor

    public func color(for styleRawValue: String) -> RexThemeColor? {
        switch styleRawValue {
        case "keyword": keyword
        case "string": string
        case "comment": comment
        case "type": type
        case "function": function
        case "number": number
        case "property": property
        default: nil
        }
    }
}

public struct RexThemePalette: Sendable, Equatable {
    public let id: String
    public let name: String
    public let isDark: Bool
    public let canvas: RexThemeColor
    public let surface: RexThemeColor
    public let surfaceRaised: RexThemeColor
    public let terminalBackground: RexThemeColor
    public let stroke: RexThemeColor
    public let content: RexThemeColor
    public let contentSecondary: RexThemeColor
    public let accent: RexThemeColor
    public let success: RexThemeColor
    public let successContainer: RexThemeColor
    public let danger: RexThemeColor
    public let dangerContainer: RexThemeColor
    public let syntax: RexSyntaxPalette
}

public enum RexThemeLoader {
    public static let rexBundleID = "com.superlogical.rex"
    public static let rexDefaultFontFamily = "Menlo"
    private static let defaultDarkThemeID = "merino-dark"
    private static let defaultLightThemeID = "alpine-milk"
    private static let rexFontKeys = [
        "Workspace.terminalFontFamily",
        "Workspace.fontFamily",
        "Terminal.fontFamily",
        "fontFamily",
    ]

    public static func resolveFontFamily(
        _ configured: String,
        defaults: UserDefaults? = UserDefaults(suiteName: rexBundleID),
        availableFamilies: Set<String>? = nil
    ) -> String {
        guard configured == HUDAppearanceSettings.matchRexFontFamily else {
            return configured
        }
        let installed = availableFamilies ?? Set(NSFontManager.shared.availableFontFamilies)
        for key in rexFontKeys {
            if let value = defaults?.string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty, installed.contains(value) {
                return value
            }
        }
        return installed.contains(rexDefaultFontFamily) ? rexDefaultFontFamily : HUDAppearanceSettings.systemFontFamily
    }

    public static func swiftUIFont(
        family configured: String,
        size: Double,
        defaults: UserDefaults? = UserDefaults(suiteName: rexBundleID)
    ) -> Font {
        let resolved = resolveFontFamily(configured, defaults: defaults)
        if resolved == HUDAppearanceSettings.systemFontFamily {
            return .system(size: size, design: .monospaced)
        }
        return .custom(resolved, size: size)
    }

    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var path: String?
        private var modifiedAt: Date?
        private var themes: [String: RexThemePalette] = [:]

        func themes(at url: URL) -> [String: RexThemePalette] {
            let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
            let cached: [String: RexThemePalette]? = lock.withLock {
                if path == url.path && modifiedAt == mtime && !themes.isEmpty {
                    return themes
                }
                return nil
            }
            if let cached { return cached }
            guard let data = try? Data(contentsOf: url),
                  let parsed = try? parseThemes(from: data) else {
                return [:]
            }
            lock.withLock {
                path = url.path
                modifiedAt = mtime
                themes = parsed
            }
            return parsed
        }
    }

    private static let cache = Cache()

    public static func defaultThemesFileURL() -> URL? {
        let relative = "Contents/Resources/SuperUI_SuperDesignTokens.bundle/Contents/Resources/themes.json"
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: rexBundleID) {
            let candidate = appURL.appendingPathComponent(relative)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        let fallback = URL(fileURLWithPath: "/Applications/Rex.app").appendingPathComponent(relative)
        return FileManager.default.fileExists(atPath: fallback.path) ? fallback : nil
    }

    public static func resolve(
        override: ThemeOverride,
        systemIsDark: Bool,
        defaults: UserDefaults? = UserDefaults(suiteName: rexBundleID),
        themesFileURL: URL? = nil
    ) -> (isDark: Bool, palette: RexThemePalette?) {
        let rexAppearance = defaults?.string(forKey: "Workspace.appearance")?.lowercased()
        let isDark: Bool
        switch override {
        case .dark: isDark = true
        case .light: isDark = false
        case .system: isDark = systemIsDark
        case .rex:
            switch rexAppearance {
            case "dark": isDark = true
            case "light": isDark = false
            default: isDark = systemIsDark
            }
        }
        guard let url = themesFileURL ?? defaultThemesFileURL() else {
            return (isDark, nil)
        }
        let themes = cache.themes(at: url)
        guard !themes.isEmpty else { return (isDark, nil) }
        let preferredID = isDark
            ? (defaults?.string(forKey: "Workspace.darkThemeID") ?? defaultDarkThemeID)
            : (defaults?.string(forKey: "Workspace.lightThemeID") ?? defaultLightThemeID)
        let palette = themes[preferredID]
            ?? themes[isDark ? defaultDarkThemeID : defaultLightThemeID]
            ?? themes.values.first { $0.isDark == isDark }
        return (isDark, palette)
    }

    public static func parseThemes(from data: Data) throws -> [String: RexThemePalette] {
        let rawThemes = try JSONDecoder().decode([RawTheme].self, from: data)
        var result: [String: RexThemePalette] = [:]
        for raw in rawThemes {
            if let palette = raw.toPalette() {
                result[palette.id] = palette
            }
        }
        return result
    }

    private struct RawColor: Decodable {
        let colorSpace: String?
        let red: Double
        let green: Double
        let blue: Double
        let alpha: Double?

        var themeColor: RexThemeColor {
            RexThemeColor(
                red: red, green: green, blue: blue, alpha: alpha ?? 1,
                isDisplayP3: colorSpace?.lowercased() == "display-p3"
            )
        }
    }

    private struct RawSource: Decodable {
        let background: String?
        let foreground: String?
        let cursor: String?
        let ansi: [String]?
    }

    private struct RawTheme: Decodable {
        let id: String
        let name: String
        let appearance: String
        let source: RawSource?
        let semantic: [String: RawColor]?

        func toPalette() -> RexThemePalette? {
            let isDark = appearance.lowercased() == "dark"
            let bgFallback = source?.background.flatMap(RexThemeColor.init(hex:))
                ?? (isDark ? RexThemeColor(red: 0.11, green: 0.12, blue: 0.14) : RexThemeColor(red: 0.98, green: 0.98, blue: 0.98))
            let fgFallback = source?.foreground.flatMap(RexThemeColor.init(hex:))
                ?? (isDark ? RexThemeColor(red: 0.92, green: 0.93, blue: 0.95) : RexThemeColor(red: 0.15, green: 0.17, blue: 0.20))
            let accentFallback = source?.cursor.flatMap(RexThemeColor.init(hex:))
                ?? RexThemeColor(red: 0.27, green: 0.51, blue: 0.97)

            func token(_ key: String, fallback: RexThemeColor) -> RexThemeColor {
                semantic?[key]?.themeColor ?? fallback
            }

            let ansi = (source?.ansi ?? []).compactMap(RexThemeColor.init(hex:))
            func ansiColor(_ index: Int, fallback: RexThemeColor) -> RexThemeColor {
                ansi.indices.contains(index) ? ansi[index] : fallback
            }

            let canvas = token("canvas", fallback: bgFallback)
            let surface = token("surface", fallback: canvas)
            let surfaceRaised = token("surfaceRaised", fallback: surface)
            let terminalBackground = token("terminalBackground", fallback: bgFallback)
            let stroke = token("stroke", fallback: isDark
                ? RexThemeColor(red: 1, green: 1, blue: 1, alpha: 0.18)
                : RexThemeColor(red: 0, green: 0, blue: 0, alpha: 0.14))
            let content = token("content", fallback: fgFallback)
            let contentSecondary = token("contentSecondary", fallback: RexThemeColor(
                red: content.red, green: content.green, blue: content.blue, alpha: 0.62, isDisplayP3: content.isDisplayP3
            ))
            let accent = token("accent", fallback: accentFallback)
            let success = token("success", fallback: ansiColor(2, fallback: RexThemeColor(red: 0.25, green: 0.68, blue: 0.30)))
            let successContainer = token("successContainer", fallback: RexThemeColor(
                red: success.red, green: success.green, blue: success.blue, alpha: isDark ? 0.16 : 0.14, isDisplayP3: success.isDisplayP3
            ))
            let danger = token("danger", fallback: ansiColor(1, fallback: RexThemeColor(red: 0.85, green: 0.32, blue: 0.28)))
            let dangerContainer = token("dangerContainer", fallback: RexThemeColor(
                red: danger.red, green: danger.green, blue: danger.blue, alpha: isDark ? 0.18 : 0.14, isDisplayP3: danger.isDisplayP3
            ))

            let syntax = RexSyntaxPalette(
                keyword: ansiColor(5, fallback: accent),
                string: ansiColor(2, fallback: success),
                comment: ansiColor(8, fallback: contentSecondary),
                type: ansiColor(6, fallback: accent),
                function: ansiColor(4, fallback: accent),
                number: ansiColor(3, fallback: danger),
                property: ansiColor(12, fallback: ansiColor(4, fallback: accent))
            )

            return RexThemePalette(
                id: id,
                name: name,
                isDark: isDark,
                canvas: canvas,
                surface: surface,
                surfaceRaised: surfaceRaised,
                terminalBackground: terminalBackground,
                stroke: stroke,
                content: content,
                contentSecondary: contentSecondary,
                accent: accent,
                success: success,
                successContainer: successContainer,
                danger: danger,
                dangerContainer: dangerContainer,
                syntax: syntax
            )
        }
    }
}
