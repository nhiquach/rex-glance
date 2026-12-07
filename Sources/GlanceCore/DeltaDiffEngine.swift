import CryptoKit
import Foundation

/// Computes second-pass delta diffs, SHA-256 artifact digests, and prior-round note anchor resolutions.
public enum DeltaDiffEngine {
    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(_ string: String) -> String {
        sha256Hex(Data(string.utf8))
    }

    public static func diff(oldText: String, newText: String, contextLines: Int = 3) -> [DiffHunk] {
        guard oldText != newText else { return [] }
        let old = lines(in: oldText)
        let new = lines(in: newText)
        let commonLimit = min(old.count, new.count)
        var prefix = 0
        while prefix < commonLimit, old[prefix] == new[prefix] { prefix += 1 }
        guard prefix != old.count || prefix != new.count else { return [] }

        var suffix = 0
        while suffix < commonLimit - prefix, old[old.count - suffix - 1] == new[new.count - suffix - 1] {
            suffix += 1
        }
        let context = max(0, contextLines)
        let leading = min(prefix, context)
        let trailing = min(suffix, context)
        let oldMiddle = old[prefix..<(old.count - suffix)]
        let newMiddle = new[prefix..<(new.count - suffix)]
        let edits = shortestEdits(from: oldMiddle, to: newMiddle)
            ?? (Array(repeating: .deletion, count: oldMiddle.count) +
                Array(repeating: .addition, count: newMiddle.count))

        var oldIndex = prefix - leading
        var newIndex = oldIndex
        var rows: [DiffLine] = []
        func append(_ kind: DiffLineKind) {
            rows.append(DiffLine(
                kind: kind, oldLineNumber: kind == .addition ? nil : oldIndex + 1,
                newLineNumber: kind == .deletion ? nil : newIndex + 1,
                text: kind == .addition ? new[newIndex] : old[oldIndex]
            ))
            if kind != .addition { oldIndex += 1 }
            if kind != .deletion { newIndex += 1 }
        }
        for _ in 0..<leading { append(.context) }
        for kind in edits { append(kind) }
        for _ in 0..<trailing { append(.context) }

        var hunks: [DiffHunk] = []
        var range: Range<Int>?
        func finish(_ range: Range<Int>) {
            let lines = rows[range]
            let oldCount = lines.count { $0.oldLineNumber != nil }
            let newCount = lines.count { $0.newLineNumber != nil }
            // A zero-length side starts at the line preceding the insertion or deletion.
            let oldStart = lines.lazy.compactMap(\.oldLineNumber).first
            let newStart = lines.lazy.compactMap(\.newLineNumber).first
            hunks.append(DiffHunk(
                oldStart: oldStart ?? position(before: range.lowerBound, side: .old),
                oldCount: oldCount,
                newStart: newStart ?? position(before: range.lowerBound, side: .new),
                newCount: newCount, lines: Array(lines)
            ))
        }
        func position(before index: Int, side: DiffSide) -> Int {
            for line in rows[..<index].reversed() {
                if let number = side == .old ? line.oldLineNumber : line.newLineNumber { return number }
            }
            return prefix - leading
        }
        for index in rows.indices where rows[index].kind != .context {
            let start = index - min(index, context)
            let end = index + 1 + min(rows.count - index - 1, context)
            if let previous = range {
                if start <= previous.upperBound {
                    range = previous.lowerBound..<end
                    continue
                }
                finish(previous)
            }
            range = start..<end
        }
        if let range { finish(range) }
        return hunks
    }

    public static func lines(in text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return lines
    }

    // Myers' frontier stores the furthest old-line offset reached on each diagonal.
    // Cap the trace at 512 edit steps so highly divergent inputs use a bounded replacement.
    private static func shortestEdits(from old: ArraySlice<String>, to new: ArraySlice<String>) -> [DiffLineKind]? {
        if old.isEmpty { return Array(repeating: .addition, count: new.count) }
        if new.isEmpty { return Array(repeating: .deletion, count: old.count) }
        let limit = 512
        guard abs(old.count - new.count) <= limit else { return nil }
        let origin = limit + 1
        var frontier = Array(repeating: 0, count: 2 * origin + 1)
        var trace: [[Int]] = []
        for distance in 0...limit {
            trace.append(frontier)
            for diagonal in stride(from: -distance, through: distance, by: 2) {
                let index = origin + diagonal
                let insertion = diagonal == -distance ||
                    (diagonal != distance && frontier[index - 1] < frontier[index + 1])
                var x = insertion ? frontier[index + 1] : frontier[index - 1] + 1
                var y = x - diagonal
                while x < old.count, y < new.count, old[old.startIndex + x] == new[new.startIndex + y] {
                    x += 1
                    y += 1
                }
                frontier[index] = x
                if x >= old.count, y >= new.count {
                    var reversed: [DiffLineKind] = []
                    for step in stride(from: distance, through: 0, by: -1) {
                        let diagonal = x - y
                        let index = origin + diagonal
                        let previous = trace[step]
                        let insertion = diagonal == -step ||
                            (diagonal != step && previous[index - 1] < previous[index + 1])
                        let previousDiagonal = diagonal + (insertion ? 1 : -1)
                        let previousX = previous[origin + previousDiagonal]
                        let previousY = previousX - previousDiagonal
                        while x > previousX, y > previousY {
                            reversed.append(.context)
                            x -= 1
                            y -= 1
                        }
                        if step > 0 {
                            reversed.append(insertion ? .addition : .deletion)
                            x = previousX
                            y = previousY
                        }
                    }
                    return Array(reversed.reversed())
                }
            }
        }
        return nil
    }

    public static func contentDigest(for text: String?) -> String? {
        text.map(sha256Hex)
    }

    public static func diffDigest(for hunks: [DiffHunk]) -> String? {
        guard !hunks.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(hunks) else { return nil }
        return sha256Hex(data)
    }

    public static func frameDigest(for pngData: Data?) -> String? {
        pngData.map(sha256Hex)
    }

    private static func normalizedLineForAnchor(_ line: String) -> String {
        line.hasSuffix("\r") ? String(line.dropLast()) : line
    }

    public static func resolvePriorNotes(
        _ notes: [SteeringNote],
        anchorLinesByNoteID: [UUID: [String]],
        currentLines: [String]
    ) -> [PriorNoteResolution] {
        let normalizedCurrent = currentLines.map(normalizedLineForAnchor)
        return notes.map { note in
            guard case let .lines(start, end, _, _) = note.anchor else {
                return PriorNoteResolution(note: note, kind: .exact)
            }
            let original = anchorLinesByNoteID[note.id] ?? []
            guard !original.isEmpty else {
                // Missing anchor text cannot prove an exact match; leave unresolved.
                let inBounds = start >= 1 && end >= start && end <= currentLines.count
                return PriorNoteResolution(
                    note: note, originalAnchorLines: [],
                    kind: inBounds ? .ambiguous : .deleted,
                    candidateStartLines: inBounds ? [start] : []
                )
            }
            let normalizedOriginal = original.map(normalizedLineForAnchor)
            var matches: [Int] = []
            if normalizedOriginal.count <= normalizedCurrent.count {
                for index in 0...(normalizedCurrent.count - normalizedOriginal.count)
                where normalizedCurrent[index..<(index + normalizedOriginal.count)].elementsEqual(normalizedOriginal) {
                    matches.append(index + 1)
                }
            }
            if matches.count == 1, let match = matches.first {
                let isExact = match == start && end == start + original.count - 1
                return PriorNoteResolution(
                    note: note, originalAnchorLines: original,
                    kind: isExact ? .exact : .moved,
                    resolvedStartLine: match, resolvedEndLine: match + original.count - 1,
                    candidateStartLines: matches
                )
            }
            return PriorNoteResolution(
                note: note, originalAnchorLines: original,
                kind: matches.isEmpty ? .deleted : .ambiguous,
                candidateStartLines: matches
            )
        }
    }
}
