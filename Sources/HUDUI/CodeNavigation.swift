import Foundation
import GlanceCore

extension DiffLine {
    var displayText: String {
        text.last == "\r" ? String(text.dropLast()) : text
    }
}

public struct CodeNavigation {
    public enum RowID: Hashable, Sendable {
        case file(Int)
        case hunk(Int)
        case change(hunk: Int, offset: Int)
        case fold(ClosedRange<Int>)
    }

    public struct Row: Identifiable, Equatable, Sendable {
        public let id: RowID
        public let line: DiffLine?

        public var lineNumber: Int? { line?.newLineNumber ?? line?.oldLineNumber }
    }

    public let fileLines: [String]
    public let hunks: [DiffHunk]
    public private(set) var isDiff: Bool
    public private(set) var rows: [Row] = []
    public private(set) var cursor: RowID?
    public private(set) var selectionStart: RowID?
    public private(set) var hasExplicitSelection = false
    private var expandedFolds: Set<ClosedRange<Int>> = []
    private var indices: [RowID: Int] = [:]

    public init(fileLines: [String], hunks: [DiffHunk], showDiff: Bool, targetLine: Int?) {
        self.fileLines = fileLines
        self.hunks = hunks
        self.isDiff = showDiff && !hunks.isEmpty
        rebuildRows()
        if let targetLine {
            let target = fileLines.isEmpty ? targetLine : min(max(targetLine, 1), fileLines.count)
            if let fold = rows.first(where: {
                if case let .fold(range) = $0.id { return range.contains(target) }
                return false
            }) {
                expand(fold.id)
            }
            cursor = rows.first { $0.line?.newLineNumber == target }?.id
        }
        if cursor == nil { cursor = rows.first { $0.line != nil }?.id ?? rows.first?.id }
    }

    public mutating func toggleMode() {
        guard !hunks.isEmpty else { return }
        let line = cursor.flatMap { id in indices[id].flatMap { rows[$0].lineNumber } }
        let folds = expandedFolds
        self = CodeNavigation(fileLines: fileLines, hunks: hunks, showDiff: !isDiff, targetLine: line)
        expandedFolds.formUnion(folds)
        rebuildRows()
    }

    public mutating func expand(_ id: RowID) {
        guard case let .fold(range) = id else { return }
        expandedFolds.insert(range)
        rebuildRows()
        if cursor == id { cursor = .file(range.lowerBound) }
    }

    public func isExpanded(_ id: RowID) -> Bool {
        guard case let .fold(range) = id else { return false }
        return expandedFolds.contains(range)
    }

    public mutating func toggleFold(_ id: RowID) {
        guard case let .fold(range) = id else { return }
        if expandedFolds.remove(range) == nil {
            cursor = id
            expand(id)
        } else {
            if case let .file(line) = cursor, range.contains(line) { cursor = id }
            if case let .file(line) = selectionStart, range.contains(line) { selectionStart = nil }
            rebuildRows()
        }
    }

    public mutating func move(by delta: Int) {
        guard let cursor, let index = indices[cursor], delta != 0 else { return }
        let next = delta > 0 ? rows.dropFirst(index + 1).first(where: isNavigable)
            : rows.prefix(index).reversed().first(where: isNavigable)
        if let next {
            self.cursor = next.id
            hasExplicitSelection = true
        }
    }

    public mutating func jumpHunk(forward: Bool) {
        guard isDiff, let cursor, let index = indices[cursor] else { return }
        let starts = rows.enumerated().compactMap { offset, row -> (header: Int, first: RowID)? in
            guard case .hunk = row.id, offset + 1 < rows.count,
                  case .change = rows[offset + 1].id else { return nil }
            return (offset, rows[offset + 1].id)
        }
        let currentHunk: Int?
        if case let .change(hunk, _) = cursor {
            currentHunk = indices[.hunk(hunk)]
        } else {
            currentHunk = nil
        }
        let destination = forward ? starts.first { $0.header > index }
            : starts.last { $0.header < (currentHunk ?? index) }
        if let destination {
            self.cursor = destination.first
            hasExplicitSelection = true
        }
    }

    public mutating func toggleVisualSelection() {
        guard let cursor, isLine(cursor) else { return }
        selectionStart = selectionStart == nil ? cursor : nil
        hasExplicitSelection = true
    }

    public mutating func select(_ id: RowID, extending: Bool) {
        guard isLine(id) else { return }
        selectionStart = extending ? selectionStart ?? cursor : nil
        cursor = id
        hasExplicitSelection = true
    }

    mutating func selectFileLines(_ range: ClosedRange<Int>) {
        let folds = rows.compactMap { row -> ClosedRange<Int>? in
            guard case let .fold(gap) = row.id, gap.overlaps(range), !expandedFolds.contains(gap) else { return nil }
            return gap
        }
        if !folds.isEmpty {
            expandedFolds.formUnion(folds)
            rebuildRows()
        }
        let matches: (Row) -> Bool = { row in
            row.line?.newLineNumber.map { range.contains($0) } ?? false
        }
        guard let start = rows.first(where: matches), let end = rows.last(where: matches) else { return }
        select(start.id, extending: false)
        if end.id != start.id { select(end.id, extending: true) }
    }

    public mutating func clearSelection() {
        selectionStart = nil
        hasExplicitSelection = false
    }

    public func isSelected(_ id: RowID) -> Bool {
        guard isLine(id), let selectedIndices, let index = indices[id] else { return false }
        return selectedIndices.contains(index)
    }

    func hasRow(_ id: RowID) -> Bool { indices[id] != nil }

    public var selectedRows: ArraySlice<Row> {
        guard let selectedIndices else { return [] }
        return rows[selectedIndices]
    }

    public var selectionEnd: RowID? { selectedRows.last(where: { $0.line != nil })?.id }

    private var selectedIndices: ClosedRange<Int>? {
        guard let cursor, let end = indices[cursor], rows[end].line != nil else { return nil }
        let start = selectionStart.flatMap { indices[$0] } ?? end
        return min(start, end)...max(start, end)
    }

    private func isLine(_ id: RowID) -> Bool {
        guard let index = indices[id] else { return false }
        return rows[index].line != nil
    }

    private func isNavigable(_ row: Row) -> Bool {
        if case .hunk = row.id { return false }
        if selectionStart != nil { return row.line != nil }
        return true
    }

    private mutating func rebuildRows() {
        rows.removeAll(keepingCapacity: true)
        if isDiff {
            var nextFileLine = 1
            for (index, hunk) in hunks.enumerated() {
                let start = min(max(hunk.newStart, 0), fileLines.count + 1)
                let firstLine = max(1, start + (hunk.newCount == 0 ? 1 : 0))
                appendGap(from: nextFileLine, through: min(firstLine - 1, fileLines.count))
                rows.append(Row(id: .hunk(index), line: nil))
                for (offset, line) in hunk.lines.enumerated() {
                    rows.append(Row(id: .change(hunk: index, offset: offset), line: line))
                }
                nextFileLine = max(nextFileLine, firstLine + min(max(hunk.newCount, 0), fileLines.count))
            }
            appendGap(from: nextFileLine, through: fileLines.count)
        } else if !fileLines.isEmpty {
            appendFileLines(1...fileLines.count)
        }
        indices = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($0.element.id, $0.offset) })
    }

    private mutating func appendGap(from start: Int, through end: Int) {
        guard start <= end else { return }
        let range = start...end
        rows.append(Row(id: .fold(range), line: nil))
        if expandedFolds.contains(range) {
            appendFileLines(range)
        }
    }

    private mutating func appendFileLines(_ range: ClosedRange<Int>) {
        for line in range {
            rows.append(Row(id: .file(line), line: DiffLine(kind: .context, oldLineNumber: nil,
                                                           newLineNumber: line, text: fileLines[line - 1])))
        }
    }
}
