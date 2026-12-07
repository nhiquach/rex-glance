import AppKit
import GlanceCore
import SwiftUI

struct SplitDiffView: View {
    let session: HUDSession
    let navigation: CodeNavigation
    @Environment(\.glanceAppearance) private var appearance
    @Environment(\.glancePalette) private var palette
    @Environment(\.colorScheme) private var colorScheme
    @State private var alignment: Alignment?
    @State private var rowFrames: [PaneRowKey: CGRect] = [:]
    @State private var dragPane: DiffSide?

    private static let coordinateSpace = "glanceSplitRows"

    private var presentation: CodeRowPresentation {
        CodeRowPresentation(session: session, navigation: navigation, appearance: appearance,
                            palette: palette, colorScheme: colorScheme)
    }

    private var divider: some View {
        Rectangle()
            .fill(palette?.stroke.swiftUIColor ?? Color.primary.opacity(0.12))
            .frame(width: 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let paneWidth = max(0, (width - 1) / 2)
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    paneHeading("Old", width: paneWidth)
                    divider
                    paneHeading("New", width: paneWidth)
                }
                .frame(height: 24)
                .background(presentation.raisedBackground)
                if let alignment, alignment.hunks == navigation.hunks {
                    rowsView(alignment, width: width, paneWidth: paneWidth)
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .font(presentation.codeFont)
        .foregroundStyle(presentation.contentColor)
        .background(presentation.terminalBackground)
        .task(id: navigation.hunks) {
            let hunks = navigation.hunks
            let next = await Task.detached { Alignment(hunks: hunks) }.value
            if !Task.isCancelled { alignment = next }
        }
    }

    private func paneHeading(_ title: String, width: CGFloat) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(presentation.secondaryColor)
            .padding(.horizontal, 12)
            .frame(width: width, alignment: .leading)
    }

    static func requiredPaneWidth(
        lines: [String],
        gutterWidth: CGFloat,
        font: NSFont,
        paneWidth: CGFloat
    ) -> CGFloat {
        let effectiveGutter = min(gutterWidth, paneWidth / 3)
        let markerWidth = min(20, paneWidth / 6)
        let trailing = min(10, paneWidth / 12)
        var longest: [(utf16: Int, text: String)] = []
        for text in lines {
            let count = text.utf16.count
            if longest.count < 3 {
                longest.append((count, text))
                longest.sort { $0.utf16 > $1.utf16 }
            } else if count > longest[2].utf16 {
                longest[2] = (count, text)
                longest.sort { $0.utf16 > $1.utf16 }
            }
        }
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let maxTextWidth = longest.map { ceil(($0.text as NSString).size(withAttributes: attrs).width) }.max() ?? 0
        return max(paneWidth, ceil(effectiveGutter + 3 + markerWidth + maxTextWidth + trailing + 16))
    }

    private func rowsView(_ alignment: Alignment, width: CGFloat, paneWidth: CGFloat) -> some View {
        let rows = splitRows(using: alignment)
        let oldContentWidth = session.wrapLines ? paneWidth
            : Self.requiredPaneWidth(lines: rows.compactMap { $0.old?.row.line?.displayText },
                                     gutterWidth: presentation.gutterWidth, font: presentation.resolvedNSFont,
                                     paneWidth: paneWidth)
        let newContentWidth = session.wrapLines ? paneWidth
            : Self.requiredPaneWidth(lines: rows.compactMap { $0.new?.row.line?.displayText },
                                     gutterWidth: presentation.gutterWidth, font: presentation.resolvedNSFont,
                                     paneWidth: paneWidth)
        let bands = splitBands(from: rows, wrapLines: session.wrapLines)
        return ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(bands) { band in
                        bandView(band, width: width, paneWidth: paneWidth,
                                 oldContentWidth: oldContentWidth, newContentWidth: newContentWidth)
                    }
                }
                .padding(.vertical, 7)
                .coordinateSpace(name: Self.coordinateSpace)
                .onPreferenceChange(SplitLineFrames.self) { rowFrames = $0 }
                .frame(width: width)
            }
            .onAppear {
                if session.queue.draft != nil, session.composerRow != nil {
                    revealComposer(using: proxy, alignment: alignment)
                } else {
                    revealCursor(using: proxy, alignment: alignment, anchor: .center)
                }
            }
            .onChange(of: session.scrollRequest) { revealCursor(using: proxy, alignment: alignment) }
            .onChange(of: session.queue.draft?.id) { revealComposer(using: proxy, alignment: alignment) }
        }
    }

    private func revealCursor(using proxy: ScrollViewProxy, alignment: Alignment, anchor: UnitPoint? = nil) {
        if let cursor = navigation.cursor {
            proxy.scrollTo(alignment.rowID(for: cursor), anchor: anchor)
        }
    }

    private func revealComposer(using proxy: ScrollViewProxy, alignment: Alignment) {
        guard session.queue.draft != nil, let row = session.composerRow else { return }
        // Reveal the containing lazy row before targeting its composer.
        proxy.scrollTo(alignment.rowID(for: row), anchor: .bottom)
        proxy.scrollTo(CodeRowPresentation.composerID, anchor: .bottom)
    }

    @ViewBuilder
    private func bandView(
        _ band: SplitBand,
        width: CGFloat,
        paneWidth: CGFloat,
        oldContentWidth: CGFloat,
        newContentWidth: CGFloat
    ) -> some View {
        switch band {
        case let .single(row):
            rowView(row, width: width, paneWidth: paneWidth)
        case let .callouts(_, targetRow):
            callouts(above: targetRow, width: width)
        case let .notes(_, row):
            let noteInset = min(presentation.gutterWidth + 23, width / 4)
            let noteRows = noteTargetRows(for: row)
            ForEach(noteRows) { noteRow in
                if let line = noteRow.line {
                    presentation.rowNotes(noteRow, line: line, width: width, inset: noteInset)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        case let .codeRun(_, runRows):
            HStack(alignment: .top, spacing: 0) {
                ScrollView(.horizontal) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(runRows) { row in
                            cellView(row.old, width: oldContentWidth, paneWidth: paneWidth, pane: .old, fixedHeight: true)
                                .background(cellBackground(row.old))
                                .id(row.id)
                        }
                    }
                    .frame(width: oldContentWidth, alignment: .leading)
                }
                .defaultScrollAnchor(.topLeading)
                .frame(width: paneWidth)
                divider
                ScrollView(.horizontal) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(runRows) { row in
                            cellView(row.new, width: newContentWidth, paneWidth: paneWidth, pane: .new, fixedHeight: true)
                                .background(cellBackground(row.new))
                        }
                    }
                    .frame(width: newContentWidth, alignment: .leading)
                }
                .defaultScrollAnchor(.topLeading)
                .frame(width: paneWidth)
            }
        }
    }

    @ViewBuilder
    private func rowView(_ row: SplitRow, width: CGFloat, paneWidth: CGFloat) -> some View {
        VStack(spacing: 0) {
            switch row.id {
            case let .hunk(index):
                presentation.hunkHeader(navigation.hunks[index], width: width)
            case let .fold(range):
                callouts(above: CodeNavigation.Row(id: row.id, line: nil), width: width)
                presentation.foldButton(row.id, range: range, width: width)
            case .file, .change:
                let noteInset = min(presentation.gutterWidth + 23, width / 4)
                let noteRows = noteTargetRows(for: row)
                if let new = row.new {
                    callouts(above: new.row, width: width)
                }
                HStack(alignment: .top, spacing: 0) {
                    cellView(row.old, width: paneWidth, paneWidth: paneWidth, pane: .old, fixedHeight: false)
                    Color.clear.frame(width: 1, height: 1)
                    cellView(row.new, width: paneWidth, paneWidth: paneWidth, pane: .new, fixedHeight: false)
                }
                .background {
                    HStack(spacing: 0) {
                        cellBackground(row.old)
                        Color.clear.frame(width: 1)
                        cellBackground(row.new)
                    }
                }
                .overlay { divider }
                ForEach(noteRows) { noteRow in
                    if let line = noteRow.line {
                        presentation.rowNotes(noteRow, line: line, width: width, inset: noteInset)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .id(row.id)
    }

    private func noteTargetRows(for row: SplitRow) -> [CodeNavigation.Row] {
        let oldRow = row.old?.row
        let newRow = row.new?.row
        return [oldRow, oldRow?.id == newRow?.id ? nil : newRow].compactMap { $0 }
    }

    private func hasNotesOrComposer(_ row: SplitRow) -> Bool {
        for noteRow in noteTargetRows(for: row) {
            if session.composerRow == noteRow.id, session.queue.draft != nil { return true }
            guard let line = noteRow.line else { continue }
            let hasMatch = session.queue.notes.contains { note in
                guard note.path == session.document?.resolvedPath,
                      case let .lines(_, end, _, side) = note.anchor else { return false }
                if let original = session.noteRows[note.id], navigation.hasRow(original) {
                    return original == noteRow.id
                }
                if side == .old {
                    return end == line.oldLineNumber && line.kind == .deletion
                }
                return end == line.newLineNumber ||
                    (end == line.oldLineNumber && line.kind == .deletion &&
                     !navigation.rows.contains { $0.line?.newLineNumber == end })
            }
            if hasMatch { return true }
        }
        return false
    }

    private func splitBands(from rows: [SplitRow], wrapLines: Bool) -> [SplitBand] {
        if wrapLines {
            return rows.map(SplitBand.single)
        }
        var bands: [SplitBand] = []
        var run: [SplitRow] = []
        func flushRun() {
            guard let first = run.first else { return }
            bands.append(.codeRun(id: first.id, rows: run))
            run.removeAll(keepingCapacity: true)
        }
        for row in rows {
            switch row.id {
            case .hunk, .fold:
                flushRun()
                bands.append(.single(row))
            case .file, .change:
                if let new = row.new, !session.callouts(above: new.row).isEmpty {
                    flushRun()
                    bands.append(.callouts(id: row.id, row: new.row))
                }
                run.append(row)
                if hasNotesOrComposer(row) {
                    flushRun()
                    bands.append(.notes(id: row.id, row: row))
                }
            }
        }
        flushRun()
        return bands
    }

    private func callouts(above row: CodeNavigation.Row, width: CGFloat) -> some View {
        ForEach(session.callouts(above: row)) { callout in
            presentation.calloutCard(callout, width: width, inset: 12)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func cellBackground(_ cell: Cell?) -> Color {
        guard let cell, let line = cell.row.line else { return .primary.opacity(0.035) }
        return presentation.lineBackground(line.kind, id: cell.row.id)
    }

    @ViewBuilder
    private func cellView(
        _ cell: Cell?,
        width: CGFloat,
        paneWidth: CGFloat,
        pane: DiffSide,
        fixedHeight: Bool
    ) -> some View {
        if let cell, let line = cell.row.line {
            let gutterWidth = min(presentation.gutterWidth, paneWidth / 3)
            let markerWidth = min(20, paneWidth / 6)
            let trailing = min(10, paneWidth / 12)
            let textWidth = max(0, paneWidth - gutterWidth - 3 - markerWidth - trailing)
            HStack(alignment: .top, spacing: 0) {
                presentation.gutter(cell.number, width: gutterWidth)
                Text(line.kind == .deletion ? "−" : line.kind == .addition ? "+" : "")
                    .foregroundStyle(presentation.markerColor(line.kind))
                    .frame(width: markerWidth)
                if fixedHeight {
                    presentation.highlightedText(line, id: cell.row.id, ranges: cell.highlights)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.trailing, trailing)
                } else {
                    presentation.highlightedText(line, id: cell.row.id, ranges: cell.highlights)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: textWidth, alignment: .leading)
                        .clipped()
                }
            }
            .frame(width: width, alignment: .leading)
            .frame(minHeight: 19, maxHeight: fixedHeight ? 19 : nil, alignment: .topLeading)
            .contentShape(Rectangle())
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(
                        key: SplitLineFrames.self,
                        value: [PaneRowKey(pane: pane, id: cell.row.id): geometry.frame(in: .named(Self.coordinateSpace))]
                    )
                }
            }
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.coordinateSpace))
                .onChanged { value in
                    if dragPane == nil {
                        dragPane = pane
                        session.navigation?.select(cell.row.id, extending: false)
                    }
                    guard dragPane == pane else { return }
                    if let hit = rowFrames.first(where: { key, frame in
                        key.pane == pane && value.location.y >= frame.minY && value.location.y < frame.maxY
                    })?.key.id, hit != session.navigation?.cursor {
                        session.navigation?.select(hit, extending: true)
                    }
                }
                .onEnded { _ in dragPane = nil })
            .onTapGesture(count: 2) {
                dragPane = nil
                select(cell.row.id)
                session.composeSelection()
            }
            .accessibilityAction(named: Text("Select line")) { select(cell.row.id) }
            .accessibilityAction(named: Text("Add note")) {
                select(cell.row.id)
                session.composeSelection()
            }
        } else {
            Color.clear.frame(width: width, height: 19)
        }
    }

    private func select(_ id: CodeNavigation.RowID) {
        session.navigation?.select(id, extending: false)
    }

    private struct PaneRowKey: Hashable {
        let pane: DiffSide
        let id: CodeNavigation.RowID
    }

    private struct SplitLineFrames: PreferenceKey {
        static let defaultValue: [PaneRowKey: CGRect] = [:]
        static func reduce(value: inout [PaneRowKey: CGRect], nextValue: () -> [PaneRowKey: CGRect]) {
            value.merge(nextValue(), uniquingKeysWith: { _, next in next })
        }
    }

    private enum SplitBand: Identifiable {
        case single(SplitRow)
        case callouts(id: CodeNavigation.RowID, row: CodeNavigation.Row)
        case codeRun(id: CodeNavigation.RowID, rows: [SplitRow])
        case notes(id: CodeNavigation.RowID, row: SplitRow)

        enum BandID: Hashable {
            case single(CodeNavigation.RowID)
            case callouts(CodeNavigation.RowID)
            case codeRun(CodeNavigation.RowID)
            case notes(CodeNavigation.RowID)
        }

        var id: BandID {
            switch self {
            case let .single(row): .single(row.id)
            case let .callouts(id, _): .callouts(id)
            case let .codeRun(id, _): .codeRun(id)
            case let .notes(id, _): .notes(id)
            }
        }
    }

    private func splitRows(using alignment: Alignment) -> [SplitRow] {
        var rows: [SplitRow] = []
        var precedingHunk: DiffHunk?
        for row in navigation.rows {
            switch row.id {
            case let .hunk(index):
                precedingHunk = navigation.hunks[index]
                rows.append(SplitRow(id: row.id))
                rows.append(contentsOf: alignment.rows[index])
            case .fold:
                rows.append(SplitRow(id: row.id))
            case let .file(number):
                let oldNumber = if let precedingHunk {
                    Self.oldLineNumber(for: number, after: precedingHunk)
                } else {
                    Optional(number)
                }
                rows.append(SplitRow(id: row.id, old: Cell(row: row, number: oldNumber),
                                     new: Cell(row: row, number: number)))
            case .change:
                break
            }
        }
        return rows
    }

    private static func oldLineNumber(for newNumber: Int, after hunk: DiffHunk) -> Int? {
        // For a zero-count side, the header start is the line before the hunk.
        let (oldEnd, oldOverflow) = hunk.oldStart.addingReportingOverflow(max(hunk.oldCount, 1) - 1)
        let (newEnd, newOverflow) = hunk.newStart.addingReportingOverflow(max(hunk.newCount, 1) - 1)
        let (gap, gapOverflow) = newNumber.subtractingReportingOverflow(newEnd)
        let (oldNumber, lineOverflow) = oldEnd.addingReportingOverflow(gap)
        guard !oldOverflow, !newOverflow, !gapOverflow, !lineOverflow, oldNumber > 0 else { return nil }
        return oldNumber
    }

    private struct Cell: Sendable {
        let row: CodeNavigation.Row
        let number: Int?
        var highlights: [NSRange] = []
    }

    private struct SplitRow: Identifiable, Sendable {
        let id: CodeNavigation.RowID
        var old: Cell?
        var new: Cell?
    }

    private struct Alignment: Sendable {
        let hunks: [DiffHunk]
        let rows: [[SplitRow]]
        private let scrollTargets: [CodeNavigation.RowID: CodeNavigation.RowID]

        init(hunks: [DiffHunk]) {
            self.hunks = hunks
            var scrollTargets: [CodeNavigation.RowID: CodeNavigation.RowID] = [:]
            rows = hunks.enumerated().map { index, hunk in
                InlineDiff.align(hunk).compactMap { pair in
                    switch pair {
                    case let .context(offset, line):
                        let id = CodeNavigation.RowID.change(hunk: index, offset: offset)
                        let row = CodeNavigation.Row(id: id, line: line)
                        return SplitRow(id: id, old: Cell(row: row, number: line.oldLineNumber),
                                        new: Cell(row: row, number: line.newLineNumber))
                    case let .pair(oldOffset, oldLine, newOffset, newLine, inline):
                        let old = Self.cell(hunk: index, offset: oldOffset, line: oldLine,
                                            number: oldLine?.oldLineNumber, highlights: inline?.removed ?? [])
                        let new = Self.cell(hunk: index, offset: newOffset, line: newLine,
                                            number: newLine?.newLineNumber, highlights: inline?.added ?? [])
                        guard let id = old?.row.id ?? new?.row.id else { return nil }
                        if let newID = new?.row.id, newID != id { scrollTargets[newID] = id }
                        return SplitRow(id: id, old: old, new: new)
                    }
                }
            }
            self.scrollTargets = scrollTargets
        }

        func rowID(for id: CodeNavigation.RowID) -> CodeNavigation.RowID {
            scrollTargets[id] ?? id
        }

        private static func cell(hunk: Int, offset: Int?, line: DiffLine?, number: Int?,
                                 highlights: [NSRange]) -> Cell? {
            guard let offset, let line else { return nil }
            return Cell(row: CodeNavigation.Row(id: .change(hunk: hunk, offset: offset), line: line),
                        number: number, highlights: highlights)
        }
    }
}
