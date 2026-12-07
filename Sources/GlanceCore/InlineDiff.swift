import Foundation

public enum InlineDiff {
    public struct HighlightedRanges: Sendable, Equatable {
        public let removed: [NSRange]
        public let added: [NSRange]
    }

    public enum PairedHunkLine: Sendable, Equatable {
        case context(offset: Int, line: DiffLine)
        case pair(oldOffset: Int?, old: DiffLine?, newOffset: Int?, new: DiffLine?, inline: HighlightedRanges?)
    }

    public static func diff(old: String, new: String) -> HighlightedRanges {
        let empty = HighlightedRanges(removed: [], added: [])
        guard !old.isEmpty, !new.isEmpty, old != new else { return empty }
        let before = tokenize(old)
        let after = tokenize(new)
        var prefix = 0
        var sharedTokens = 0
        while prefix < min(before.count, after.count), before[prefix].text == after[prefix].text {
            if before[prefix].kind != .whitespace { sharedTokens += 1 }
            prefix += 1
        }

        var oldEnd = before.count
        var newEnd = after.count
        while oldEnd > prefix, newEnd > prefix, before[oldEnd - 1].text == after[newEnd - 1].text {
            oldEnd -= 1
            newEnd -= 1
            if before[oldEnd].kind != .whitespace { sharedTokens += 1 }
        }

        let oldMiddle = before[prefix..<oldEnd]
        let newMiddle = after[prefix..<newEnd]
        let mostTokens = max(before.count { $0.kind != .whitespace }, after.count { $0.kind != .whitespace })
        guard mostTokens > 0 else { return empty }
        let minimumShared = (mostTokens + 4) / 5

        // Large middles get a single span on each side. Count shared tokens without a DP table.
        if oldMiddle.isEmpty || newMiddle.isEmpty
            || old.utf16.count > 4_000 || new.utf16.count > 4_000
            || oldMiddle.count > 16_384 / newMiddle.count {
            if sharedTokens < minimumShared {
                var available: [Substring: Int] = [:]
                for token in oldMiddle where token.kind != .whitespace {
                    available[token.text, default: 0] += 1
                }
                for token in newMiddle where token.kind != .whitespace && available[token.text, default: 0] > 0 {
                    available[token.text, default: 0] -= 1
                    sharedTokens += 1
                    if sharedTokens >= minimumShared { break }
                }
            }
            guard sharedTokens >= minimumShared else { return empty }
            return HighlightedRanges(removed: span(oldMiddle).map { [$0] } ?? [],
                                     added: span(newMiddle).map { [$0] } ?? [])
        }

        var removed: [NSRange] = []
        var added: [NSRange] = []
        var oldStart = prefix
        var newStart = prefix
        for (oldMatch, newMatch) in matches(oldMiddle, newMiddle) {
            if let range = span(before[oldStart..<oldMatch]) { removed.append(range) }
            if let range = span(after[newStart..<newMatch]) { added.append(range) }
            if before[oldMatch].kind != .whitespace { sharedTokens += 1 }
            oldStart = oldMatch + 1
            newStart = newMatch + 1
        }
        guard sharedTokens >= minimumShared else { return empty }
        if let range = span(before[oldStart..<oldEnd]) { removed.append(range) }
        if let range = span(after[newStart..<newEnd]) { added.append(range) }
        return HighlightedRanges(removed: removed, added: added)
    }

    public static func align(_ hunk: DiffHunk) -> [PairedHunkLine] {
        let lines = hunk.lines
        var pairs: [PairedHunkLine] = []
        pairs.reserveCapacity(lines.count)
        var offset = 0
        while offset < lines.count {
            if lines[offset].kind == .context {
                pairs.append(.context(offset: offset, line: lines[offset]))
                offset += 1
                continue
            }

            let deletionStart = offset
            while offset < lines.count, lines[offset].kind == .deletion { offset += 1 }
            let additionStart = offset
            while offset < lines.count, lines[offset].kind == .addition { offset += 1 }
            for index in 0..<max(additionStart - deletionStart, offset - additionStart) {
                let oldOffset = deletionStart + index < additionStart ? deletionStart + index : nil
                let newOffset = additionStart + index < offset ? additionStart + index : nil
                let old = oldOffset.map { lines[$0] }
                let new = newOffset.map { lines[$0] }
                let inline = old.flatMap { old in new.map { diff(old: old.text, new: $0.text) } }
                pairs.append(.pair(oldOffset: oldOffset, old: old, newOffset: newOffset, new: new, inline: inline))
            }
        }
        return pairs
    }

    public static func unifiedHighlights(for hunks: [DiffHunk]) -> [Int: [Int: [NSRange]]] {
        var highlights: [Int: [Int: [NSRange]]] = [:]
        for (index, hunk) in hunks.enumerated() {
            for row in align(hunk) {
                guard case let .pair(oldOffset?, _, newOffset?, _, inline?) = row else { continue }
                if !inline.removed.isEmpty { highlights[index, default: [:]][oldOffset] = inline.removed }
                if !inline.added.isEmpty { highlights[index, default: [:]][newOffset] = inline.added }
            }
        }
        return highlights
    }

    private struct Token {
        enum Kind { case word, whitespace, single }

        let text: Substring
        let kind: Kind
        let range: NSRange
    }

    private static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var index = text.startIndex
        var utf16Offset = 0
        while index < text.endIndex {
            let start = index
            let startOffset = utf16Offset
            var character = text[index]
            let kind = tokenKind(character)
            repeat {
                utf16Offset += character.utf16.count
                text.formIndex(after: &index)
                if index == text.endIndex || kind == .single { break }
                character = text[index]
            } while tokenKind(character) == kind
            tokens.append(Token(text: text[start..<index], kind: kind,
                                range: NSRange(location: startOffset, length: utf16Offset - startOffset)))
        }
        return tokens
    }

    private static func tokenKind(_ character: Character) -> Token.Kind {
        if let ascii = character.asciiValue {
            switch ascii {
            case 48...57, 65...90, 95, 97...122: return .word
            default: break
            }
        }
        return character.isWhitespace ? .whitespace : .single
    }

    private static func span(_ tokens: ArraySlice<Token>) -> NSRange? {
        guard let first = tokens.first, let last = tokens.last else { return nil }
        return NSRange(location: first.range.location, length: NSMaxRange(last.range) - first.range.location)
    }

    private static func matches(_ before: ArraySlice<Token>, _ after: ArraySlice<Token>) -> [(Int, Int)] {
        let width = after.count + 1
        var lengths = [Int](repeating: 0, count: (before.count + 1) * width)
        for oldIndex in before.indices.reversed() {
            let row = (oldIndex - before.startIndex) * width
            for newIndex in after.indices.reversed() {
                let cell = row + newIndex - after.startIndex
                if before[oldIndex].text == after[newIndex].text {
                    // Prefer a shared non-whitespace token when whitespace could align instead.
                    let weight = before[oldIndex].kind == .whitespace ? 1 : before.count + after.count
                    lengths[cell] = lengths[cell + width + 1] + weight
                } else {
                    lengths[cell] = max(lengths[cell + 1], lengths[cell + width])
                }
            }
        }

        var result: [(Int, Int)] = []
        var oldIndex = before.startIndex
        var newIndex = after.startIndex
        while oldIndex < before.endIndex, newIndex < after.endIndex {
            let cell = (oldIndex - before.startIndex) * width + newIndex - after.startIndex
            if before[oldIndex].text == after[newIndex].text {
                result.append((oldIndex, newIndex))
                oldIndex += 1
                newIndex += 1
            } else if lengths[cell + width] >= lengths[cell + 1] {
                oldIndex += 1
            } else {
                newIndex += 1
            }
        }
        return result
    }
}
