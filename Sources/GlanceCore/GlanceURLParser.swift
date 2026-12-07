import Foundation

public enum GlanceURLParser {
    public static func parse(_ url: URL) -> GlanceTarget? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == GlanceConstants.urlScheme,
              components.host?.lowercased() == "open",
              components.path.isEmpty || components.path == "/" else { return nil }

        func query(_ name: String) -> String? {
            components.queryItems?.first(where: { $0.name == name })?.value
        }
        let literalPath = ["1", "true"].contains(query("literal")?.lowercased() ?? "")
        let path = query("path")
        let mode = query("mode").flatMap(TargetMode.init(rawValue:)) ?? .auto
        let location = literalPath || mode == .web ? nil : path.map(splitLocation)
        let baseRef: String?
        if let baseItem = components.queryItems?.first(where: { $0.name == "base" }) {
            guard let value = baseItem.value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            baseRef = value
        } else {
            baseRef = nil
        }
        let before = query("before")
        let isWebTarget = mode == .web || path.map(hasWebScheme) == true
        if isWebTarget {
            guard let raw = path, validatedWebURL(raw) != nil, baseRef == nil, before == nil else {
                return nil
            }
        } else if let before, hasWebScheme(before) {
            return nil
        }
        return GlanceTarget(
            server: query("server"),
            blockID: query("block"),
            sessionID: query("session"),
            path: location?.path ?? path,
            line: query("line").flatMap(positiveInteger) ?? location?.line,
            column: query("col").flatMap(positiveInteger) ?? location?.column,
            pwd: query("pwd"),
            mode: mode,
            fallbackClipboard: ["1", "true", "yes"].contains(query("clipboard")?.lowercased() ?? ""),
            literalPath: literalPath,
            compareBeforePath: before,
            diffBaseRef: baseRef
        )
    }

    public static func encode(_ target: GlanceTarget) -> URL {
        var components = URLComponents()
        components.scheme = GlanceConstants.urlScheme
        components.host = "open"
        let values: [(String, String?)] = [
            ("server", target.server), ("block", target.blockID), ("session", target.sessionID),
            ("path", target.path), ("line", target.line.map(String.init)),
            ("col", target.column.map(String.init)), ("pwd", target.pwd),
            ("mode", target.mode == .auto ? nil : target.mode.rawValue),
            ("clipboard", target.fallbackClipboard ? "1" : nil),
            ("literal", target.literalPath ? "1" : nil),
            ("before", target.compareBeforePath), ("base", target.diffBaseRef)
        ]
        let items = values.compactMap { name, value in value.map { URLQueryItem(name: name, value: $0) } }
        if !items.isEmpty { components.queryItems = items }
        // Escape literal plus signs for query readers that treat them as spaces.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url!
    }

    static func positiveInteger(_ value: String) -> Int? {
        guard let number = Int(value), number > 0 else { return nil }
        return number
    }

    public static func hasWebScheme(_ value: String) -> Bool {
        let prefix = value.prefix(8).lowercased()
        return prefix.hasPrefix("http://") || prefix.hasPrefix("https://")
    }

    public static func validatedWebURL(_ value: String) -> URL? {
        guard hasWebScheme(value),
              value.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              let url = URL(string: value, encodingInvalidCharacters: false),
              let host = url.host(percentEncoded: false), !host.isEmpty,
              host.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
            return nil
        }
        return url
    }

    static func splitLocation(_ value: String) -> (path: String, line: Int?, column: Int?) {
        guard !hasWebScheme(value), let last = value.lastIndex(of: ":"), last != value.startIndex,
              let number = positiveInteger(String(value[value.index(after: last)...])) else {
            return (value, nil, nil)
        }
        let prefix = value[..<last]
        if let previous = prefix.lastIndex(of: ":"), previous != prefix.startIndex,
           let line = positiveInteger(String(prefix[prefix.index(after: previous)...])) {
            return (String(prefix[..<previous]), line, number)
        }
        return (String(prefix), number, nil)
    }
}
