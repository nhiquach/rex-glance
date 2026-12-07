import Foundation

public enum UnifiedDiffParser {

    public static func parse(_ diff: String) -> [DiffHunk] {
        let header = /@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@[ \t]*(.*)/
        var hunks: [DiffHunk] = []
        var oldRemaining = 0
        var newRemaining = 0
        var oldLine = 0
        var newLine = 0

        // Split on LF only so a CR in the source line remains part of its text.
        for line in diff.components(separatedBy: "\n") {
            if let match = line.wholeMatch(of: header),
               let oldStart = Int(match.1), let newStart = Int(match.3),
               let oldCount = match.2.map({ Int($0) }) ?? 1,
               let newCount = match.4.map({ Int($0) }) ?? 1 {
                hunks.append(DiffHunk(
                    oldStart: oldStart, oldCount: oldCount, newStart: newStart, newCount: newCount,
                    headerContext: match.5.isEmpty ? nil : String(match.5), lines: []
                ))
                oldLine = oldStart
                newLine = newStart
                oldRemaining = oldCount
                newRemaining = newCount
                continue
            }
            guard oldRemaining > 0 || newRemaining > 0, let prefix = line.first else { continue }
            let text = String(line.dropFirst())
            let parsed: DiffLine
            switch prefix {
            case " " where oldRemaining > 0 && newRemaining > 0:
                parsed = DiffLine(kind: .context, oldLineNumber: oldLine, newLineNumber: newLine, text: text)
                oldRemaining -= 1
                newRemaining -= 1
            case "+" where newRemaining > 0:
                parsed = DiffLine(kind: .addition, oldLineNumber: nil, newLineNumber: newLine, text: text)
                newRemaining -= 1
            case "-" where oldRemaining > 0:
                parsed = DiffLine(kind: .deletion, oldLineNumber: oldLine, newLineNumber: nil, text: text)
                oldRemaining -= 1
            default:
                continue
            }
            if parsed.oldLineNumber != nil, oldRemaining > 0, oldLine < Int.max { oldLine += 1 }
            if parsed.newLineNumber != nil, newRemaining > 0, newLine < Int.max { newLine += 1 }
            hunks[hunks.count - 1].lines.append(parsed)
        }
        return hunks
    }

    public static func detectContentKind(path: String, sizeBytes: Int, limitBytes: Int) -> ContentKind {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "png", "jpg", "jpeg", "webp", "svg", "gif", "bmp", "tiff", "ico", "heic", "avif":
            guard sizeBytes <= limitBytes else {
                return .binaryTooLarge(sizeBytes: sizeBytes, limitBytes: limitBytes)
            }
            let mimeTypes = ["jpg": "jpeg", "svg": "svg+xml", "ico": "x-icon"]
            return .image(mimeType: "image/\(mimeTypes[ext] ?? ext)")
        case "json", "jsonl": return .json
        case "md", "markdown": return .markdown
        default:
            let languages = [
                "swift": "swift", "go": "go", "rs": "rust", "py": "python",
                "ts": "typescript", "tsx": "tsx", "js": "javascript", "jsx": "jsx",
                "sh": "bash", "bash": "bash", "zsh": "bash", "lua": "lua",
                "c": "c", "h": "c", "cpp": "cpp", "hpp": "cpp", "java": "java",
                "rb": "ruby", "html": "html", "css": "css", "xml": "xml",
                "yml": "yaml", "yaml": "yaml", "toml": "toml", "sql": "sql"
            ]
            if sizeBytes > limitBytes, languages[ext] == nil {
                return .binaryTooLarge(sizeBytes: sizeBytes, limitBytes: limitBytes)
            }
            return .code(language: languages[ext])
        }
    }
}
