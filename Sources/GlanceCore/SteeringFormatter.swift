import Foundation

public enum SteeringFormatter {
    public static func format(_ notes: [SteeringNote]) -> String {
        let bullets = notes.map { note in
            let crop = note.cropPath.map(preservingSpaces).flatMap { $0.isEmpty ? nil : " [crop: \($0)]" } ?? ""
            let summary = note.element.map { preservingSpaces($0.bracketSafeSummary) } ?? ""
            let element = summary.isEmpty ? "" : " [\(summary)]"
            return "- \(preservingSpaces(note.path))\(suffix(for: note.anchor))\(element): \(singleLine(note.note))\(crop)"
        }
        return (["Steering notes:"] + bullets).joined(separator: "\n")
    }

    private static func singleLine(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func preservingSpaces(_ value: String) -> String {
        value.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    private static func suffix(for anchor: SteeringAnchor) -> String {
        switch anchor {
        case let .lines(start, end, symbol, side):
            let range = start == end ? ":\(start)" : ":\(start)-\(end)"
            let cleanedSymbol = symbol.map(singleLine).flatMap { $0.isEmpty ? nil : $0 }
            var qualifiers: [String] = []
            if side == .old { qualifiers.append("old") }
            if let cleanedSymbol { qualifiers.append(cleanedSymbol) }
            guard !qualifiers.isEmpty else { return range }
            return range + " (\(qualifiers.joined(separator: ", ")))"
        case let .imagePin(x, y):
            return " @(x:\(x), y:\(y))"
        case let .imageBox(x, y, width, height):
            return " @(x:\(x), y:\(y), \(width)x\(height))"
        case let .jsonPath(path):
            let path = preservingSpaces(path).trimmingCharacters(in: .whitespaces)
            if path.isEmpty { return " @($)" }
            let rooted = path.hasPrefix("$") ? path : "$" + (path.hasPrefix("[") || path.hasPrefix(".") ? "" : ".") + path
            return " @(\(rooted))"
        case .file:
            return ""
        }
    }
}
