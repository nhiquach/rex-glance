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
        let location = literalPath ? nil : path.map(splitLocation)
        let baseRef: String?
        if let baseItem = components.queryItems?.first(where: { $0.name == "base" }) {
            guard let value = baseItem.value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            baseRef = value
        } else {
            baseRef = nil
        }
        return GlanceTarget(
            server: query("server"),
            blockID: query("block"),
            sessionID: query("session"),
            path: location?.path ?? path,
            line: query("line").flatMap(positiveInteger) ?? location?.line,
            column: query("col").flatMap(positiveInteger) ?? location?.column,
            pwd: query("pwd"),
            mode: query("mode").flatMap(TargetMode.init(rawValue:)) ?? .auto,
            fallbackClipboard: ["1", "true", "yes"].contains(query("clipboard")?.lowercased() ?? ""),
            literalPath: literalPath,
            compareBeforePath: query("before"),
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

    static func splitLocation(_ value: String) -> (path: String, line: Int?, column: Int?) {
        guard let last = value.lastIndex(of: ":"), last != value.startIndex,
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
