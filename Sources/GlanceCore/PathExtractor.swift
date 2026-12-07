import Foundation

public enum PathExtractor {
    private struct Pattern {
        let regex: NSRegularExpression
        let source: String
        let weight: Int
        init(_ expression: String, _ source: String, _ weight: Int) {
            regex = try! NSRegularExpression(pattern: expression)
            self.source = source
            self.weight = weight
        }
    }

    private static let patterns = [
        Pattern(#"["']([^"']+)["'],\s*line\s+(\d+)"#, "traceback", 35),
        Pattern(#"`+([^`\r\n]+)`+"#, "backticks", 22),
        Pattern(#""([^"\r\n]+\.[a-zA-Z0-9_+-]{1,16})"(?::(\d+)(?::(\d+))?)?"#, "quoted path", 20),
        Pattern(#"'([^'\r\n]+\.[a-zA-Z0-9_+-]{1,16})'(?::(\d+)(?::(\d+))?)?"#, "quoted path", 20),
        Pattern(#"["']([^"'\r\n]+\.[a-zA-Z0-9_+-]{1,16}:\d+(?::\d+)?)["']"#, "quoted path", 20),
        Pattern(#"(?:^|\s|["'`(])((?:file://)?[^\s:"'`<>|()\[\]{}]+):(\d+)(?::(\d+))?(?=$|[\s:)"'`,\]])"#, "location", 35),
        Pattern(#"(?:^|[\s="'`(,\[])((?:file://)?(?:\.[a-zA-Z0-9_-]{2,24}|[^\s:"'`<>|()\[\]{}=,]+\.[a-zA-Z0-9_+-]{1,16}))(?=$|[\s:"'`<>|()\[\]{},;!?]|\.(?:\s|$))"#, "screen", 8)
    ]

    private static let controlSequences = try! NSRegularExpression(
        pattern: #"\x1B(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1B]*(?:\x07|\x1B\\))"#
    )
    private static let gitHeader = try! NSRegularExpression(
        pattern: #"^diff --git (?:"(a/[^"]+)"|(a/.+?)) (?:"(b/[^"]+)"|(b/.+))$"#
    )
    public static func extract(_ capture: String, pwd: String? = nil) -> [ExtractedCandidate] {
        let gitStatus = /^([ MADRCUT?!]{2}) (.+)/
        let gitStat = /^\s*(\S.*?) \|\s+(?:\d|Bin\b)/
        let clean = controlSequences.stringByReplacingMatches(
            in: capture, range: NSRange(capture.startIndex..., in: capture), withTemplate: ""
        )
        let rows = clean.components(separatedBy: .newlines)
        var byPath: [String: ExtractedCandidate] = [:]

        let normalizedPwd: String? = pwd.flatMap {
            let resolved = resolve($0)
            return resolved.isEmpty ? nil : (resolved.hasSuffix("/") ? resolved : resolved + "/")
        }

        for (index, row) in rows.enumerated() {
            let recency = max(0, 100 - (rows.count - index - 1) / 2)
            let range = NSRange(row.startIndex..., in: row)
            func add(_ value: String, line: Int? = nil, column: Int? = nil, source: String, weight: Int) {
                let raw = value.trimmingCharacters(in: .whitespaces)
                guard !raw.isEmpty, raw != "/dev/null",
                      !raw.contains("://") || raw.hasPrefix("file://"),
                      !Self.isNoiseToken(raw) else { return }
                let resolved = resolve(raw, pwd: pwd)
                let inWorkspaceBonus = normalizedPwd.map { resolved.hasPrefix($0) ? 45 : 0 } ?? 0
                let score = recency + weight + inWorkspaceBonus + (line == nil ? 0 : 90) + (column == nil ? 0 : 15)
                let candidate = ExtractedCandidate(
                    rawPath: raw, resolvedPath: resolved, line: line,
                    column: column, sourceHint: source, score: score
                )
                if byPath[resolved].map({ $0.score <= score }) ?? true {
                    byPath[resolved] = candidate
                }
            }

            if let diff = gitHeader.firstMatch(in: row, range: range) {
                for groups in [[1, 2], [3, 4]] {
                    if let path = groups.compactMap({ captureGroup($0, in: row, match: diff) }).first {
                        add(String(path.dropFirst(2)), source: "git diff", weight: 25)
                    }
                }
                continue
            }
            if let status = row.prefixMatch(of: gitStatus), status.1 != "  " {
                add(gitDestination(String(status.2)), source: "git status", weight: 24)
                continue
            }
            if let stat = row.prefixMatch(of: gitStat) {
                add(gitDestination(String(stat.1)), source: "git stat", weight: 23)
                continue
            }
            var matchedPaths: [NSRange] = []
            for pattern in patterns {
                for match in pattern.regex.matches(in: row, range: range) {
                    let pathRange = match.range(at: 1)
                    guard !matchedPaths.contains(where: { NSIntersectionRange($0, pathRange).length > 0 }) else {
                        continue
                    }
                    guard let path = captureGroup(1, in: row, match: match) else { continue }
                    let location = GlanceURLParser.splitLocation(path)
                    let line = captureGroup(2, in: row, match: match).flatMap(GlanceURLParser.positiveInteger) ?? location.line
                    let column = captureGroup(3, in: row, match: match).flatMap(GlanceURLParser.positiveInteger) ?? location.column
                    // Inline code can contain commands and symbols as well as file names.
                    if ["backticks", "location"].contains(pattern.source), !location.path.contains("/"),
                       (location.path as NSString).pathExtension.isEmpty,
                       !location.path.hasPrefix("."),
                       !["Makefile", "Dockerfile", "README", "LICENSE"].contains(location.path) { continue }
                    add(location.path, line: line, column: column, source: pattern.source, weight: pattern.weight)
                    matchedPaths.append(pathRange)
                }
            }
        }
        return byPath.values.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.resolvedPath < $1.resolvedPath
        }
    }

    public static func resolve(_ path: String, pwd: String? = nil) -> String {
        var path = fileURLPath(path)
        if !path.hasPrefix("/"), !path.hasPrefix("~/"), let pwd, !pwd.isEmpty {
            let directory = fileURLPath(pwd)
            path = directory + (directory.hasSuffix("/") ? "" : "/") + path
        }

        let absolute = path.hasPrefix("/")
        var parts: [Substring] = []
        for part in path.split(separator: "/") {
            switch part {
            case ".": continue
            case ".." where parts.last.map({ $0 != ".." && $0 != "~" }) == true:
                parts.removeLast()
            case ".." where absolute: continue
            default: parts.append(part)
            }
        }
        let result = (absolute ? "/" : "") + parts.joined(separator: "/")
        return result.isEmpty ? "." : result
    }

    private static func fileURLPath(_ value: String) -> String {
        guard value.hasPrefix("file://") else { return value }
        return URLComponents(string: value)?.path ?? String(value.dropFirst("file://".count))
    }

    private static let ignoredExtensions: Set<String> = [
        "sock", "app", "dylib", "so", "o", "a", "pcm", "dsym",
        "swiftmodule", "swiftinterface", "swiftdoc", "framework", "xcframework", "lock", "pid"
    ]

    private static func isNoiseToken(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        if let at = raw.firstIndex(of: "@"), at != raw.startIndex, raw[raw.index(before: at)] != "/" {
            return true
        }
        let ext = (lower as NSString).pathExtension
        if ignoredExtensions.contains(ext) { return true }
        if !ext.isEmpty, ext.allSatisfy(\.isNumber) { return true }
        if !raw.contains("/"), raw.split(separator: ".").count >= 3,
           ["com.", "org.", "io.", "net."].contains(where: { lower.hasPrefix($0) }) {
            return true
        }
        return false
    }

    private static func gitDestination(_ path: String) -> String {
        var destination = path
        if let arrow = path.range(of: " => ", options: .backwards) {
            if let opening = path[..<arrow.lowerBound].lastIndex(of: "{"),
               let closing = path[arrow.upperBound...].firstIndex(of: "}") {
                destination = String(path[..<opening] + path[arrow.upperBound..<closing] + path[path.index(after: closing)...])
            } else {
                destination = String(path[arrow.upperBound...])
            }
        } else if let arrow = path.range(of: " -> ", options: .backwards) {
            destination = String(path[arrow.upperBound...])
        }
        return destination.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    private static func captureGroup(_ group: Int, in text: String, match: NSTextCheckingResult) -> String? {
        guard group < match.numberOfRanges, let range = Range(match.range(at: group), in: text) else {
            return nil
        }
        return String(text[range])
    }
}
