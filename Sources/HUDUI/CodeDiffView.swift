import AppKit
import GlanceCore
import SwiftUI

struct CodeDiffView: View {
    let session: HUDSession
    let navigation: CodeNavigation
    @Environment(\.glanceAppearance) private var appearance
    @Environment(\.glancePalette) private var palette
    @Environment(\.colorScheme) private var colorScheme
    @State private var rowFrames: [CodeNavigation.RowID: CGRect] = [:]
    @State private var dragOrigin: CodeNavigation.RowID?
    @State private var inlineHighlights: [Int: [Int: [NSRange]]] = [:]

    private static let coordinateSpace = "glanceCodeRows"

    private var presentation: CodeRowPresentation {
        CodeRowPresentation(session: session, navigation: navigation, appearance: appearance,
                            palette: palette, colorScheme: colorScheme)
    }

    private func highlights(for id: CodeNavigation.RowID) -> [NSRange] {
        guard case let .change(hunk, offset) = id else { return [] }
        return inlineHighlights[hunk]?[offset] ?? []
    }

    private var codeInset: CGFloat {
        (presentation.gutterWidth + 3) * (navigation.isDiff ? 2 : 1) + 21
    }

    private var widestRowWidth: CGFloat {
        // Measure the longest few lines with the active monospace font so horizontal ScrollView gets exact content width.
        var longest: [(utf16: Int, text: String)] = []
        for row in navigation.rows {
            guard let text = row.line?.displayText else { continue }
            let count = text.utf16.count
            if longest.count < 3 {
                longest.append((count, text))
                longest.sort { $0.utf16 > $1.utf16 }
            } else if count > longest[2].utf16 {
                longest[2] = (count, text)
                longest.sort { $0.utf16 > $1.utf16 }
            }
        }
        let attrs: [NSAttributedString.Key: Any] = [.font: presentation.resolvedNSFont]
        let maxTextWidth = longest.map { ceil(($0.text as NSString).size(withAttributes: attrs).width) }.max() ?? 0
        return ceil(codeInset + maxTextWidth + 28)
    }

    var body: some View {
        GeometryReader { geometry in
            let viewportWidth = geometry.size.width
            let contentWidth = session.wrapLines ? viewportWidth : max(viewportWidth, widestRowWidth)
            ScrollViewReader { proxy in
                ScrollView(session.wrapLines ? [.vertical] : [.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(navigation.rows) { row in
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(session.callouts(above: row)) { callout in
                                    presentation.calloutCard(callout, width: viewportWidth, inset: codeInset)
                                }
                                rowView(row, width: contentWidth, viewportWidth: viewportWidth)
                            }
                            .id(row.id)
                        }
                    }
                    .padding(.vertical, 7)
                    .coordinateSpace(name: Self.coordinateSpace)
                    .onPreferenceChange(LineFrames.self) { rowFrames = $0 }
                    .frame(width: contentWidth, alignment: .leading)
                }
                .defaultScrollAnchor(.topLeading)
                .onAppear {
                    if session.queue.draft != nil, session.composerRow != nil {
                        revealComposer(using: proxy)
                    } else {
                        revealCursor(using: proxy)
                    }
                }
                .onChange(of: session.scrollRequest) { revealCursor(using: proxy) }
                .onChange(of: session.queue.draft?.id) { revealComposer(using: proxy) }
            }
        }
        .font(presentation.codeFont)
        .foregroundStyle(presentation.contentColor)
        .background(presentation.terminalBackground)
        .task(id: navigation.hunks) {
            let hunks = navigation.hunks
            let highlights = await Task.detached { InlineDiff.unifiedHighlights(for: hunks) }.value
            if !Task.isCancelled { inlineHighlights = highlights }
        }
    }

    private func revealCursor(using proxy: ScrollViewProxy) {
        if let cursor = navigation.cursor {
            proxy.scrollTo(cursor, anchor: .leading)
        }
    }

    private func revealComposer(using proxy: ScrollViewProxy) {
        guard session.queue.draft != nil, let row = session.composerRow else { return }
        proxy.scrollTo(row, anchor: .bottomLeading)
        proxy.scrollTo(CodeRowPresentation.composerID, anchor: .bottomLeading)
    }

    @ViewBuilder
    private func rowView(_ row: CodeNavigation.Row, width: CGFloat, viewportWidth: CGFloat) -> some View {
        switch row.id {
        case let .hunk(index):
            presentation.hunkHeader(navigation.hunks[index], width: width)
        case let .fold(range):
            presentation.foldButton(row.id, range: range, width: width)
        case .file, .change:
            if let line = row.line {
                lineView(row, line: line, width: width)
                presentation.rowNotes(row, line: line, width: viewportWidth, inset: codeInset)
            }
        }
    }

    private func lineView(_ row: CodeNavigation.Row, line: DiffLine, width: CGFloat) -> some View {
        HStack(alignment: .top, spacing: 0) {
            if navigation.isDiff { presentation.gutter(line.oldLineNumber) }
            presentation.gutter(line.newLineNumber)
            Text(line.kind == .addition ? "+" : line.kind == .deletion ? "−" : "")
                .foregroundStyle(presentation.markerColor(line.kind))
                .frame(width: 20)
            presentation.highlightedText(line, id: row.id, ranges: highlights(for: row.id))
                .fixedSize(horizontal: !session.wrapLines, vertical: true)
                .frame(maxWidth: session.wrapLines ? .infinity : nil, alignment: .leading)
                .padding(.trailing, 14)
        }
        .frame(width: width, alignment: .leading)
        .frame(minHeight: 19)
        .background(presentation.lineBackground(line.kind, id: row.id))
        .contentShape(Rectangle())
        .background {
            GeometryReader { geometry in
                Color.clear.preference(key: LineFrames.self,
                                       value: [row.id: geometry.frame(in: .named(Self.coordinateSpace))])
            }
        }
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.coordinateSpace))
            .onChanged { value in
                if dragOrigin == nil {
                    dragOrigin = row.id
                    session.navigation?.select(row.id, extending: false)
                }
                if let hit = rowFrames.first(where: { _, frame in
                    value.location.y >= frame.minY && value.location.y < frame.maxY
                })?.key, hit != session.navigation?.cursor {
                    session.navigation?.select(hit, extending: true)
                }
            }
            .onEnded { _ in dragOrigin = nil })
        .onTapGesture(count: 2) {
            session.navigation?.select(row.id, extending: false)
            session.composeSelection()
        }
        .accessibilityAction(named: Text("Select line")) {
            session.navigation?.select(row.id, extending: false)
        }
    }

    private struct LineFrames: PreferenceKey {
        static let defaultValue: [CodeNavigation.RowID: CGRect] = [:]
        static func reduce(value: inout [CodeNavigation.RowID: CGRect], nextValue: () -> [CodeNavigation.RowID: CGRect]) {
            value.merge(nextValue(), uniquingKeysWith: { _, next in next })
        }
    }
}

@MainActor
struct CodeRowPresentation {
    let session: HUDSession
    let navigation: CodeNavigation
    let appearance: HUDAppearanceSettings
    let palette: RexThemePalette?
    let colorScheme: ColorScheme

    static let composerID = "glanceCodeComposer"
    private static let inlineChanged = NSAttributedString.Key("GlanceInlineChanged")
    private var isDark: Bool { colorScheme == .dark }

    var codeFont: Font {
        RexThemeLoader.swiftUIFont(family: appearance.fontFamily, size: appearance.fontSize)
    }
    var resolvedNSFont: NSFont {
        let family = RexThemeLoader.resolveFontFamily(appearance.fontFamily)
        if family == HUDAppearanceSettings.systemFontFamily {
            return NSFont.monospacedSystemFont(ofSize: appearance.fontSize, weight: .regular)
        }
        return NSFont(name: family, size: appearance.fontSize)
            ?? NSFont.monospacedSystemFont(ofSize: appearance.fontSize, weight: .regular)
    }
    var gutterWidth: CGFloat { max(44, 4 * max(10, appearance.fontSize - 1)) }
    var contentColor: Color {
        palette?.content.swiftUIColor
            ?? (isDark ? Color.white.opacity(0.92) : Color(red: 0.12, green: 0.14, blue: 0.18))
    }
    var terminalBackground: Color {
        palette?.terminalBackground.swiftUIColor ?? (isDark ? .black.opacity(0.22) : .white)
    }
    var secondaryColor: Color { palette?.contentSecondary.swiftUIColor ?? .secondary }
    var raisedBackground: Color {
        palette?.surfaceRaised.swiftUIColor
            ?? (isDark ? Color.accentColor.opacity(0.12) : Color(red: 0.93, green: 0.96, blue: 1.0))
    }
    private var accentColor: Color { palette?.accent.swiftUIColor ?? .accentColor }

    func markerColor(_ kind: DiffLineKind) -> Color {
        switch kind {
        case .context: secondaryColor
        case .addition:
            palette?.success.swiftUIColor ?? (isDark ? .green : Color(red: 0.10, green: 0.50, blue: 0.22))
        case .deletion:
            palette?.danger.swiftUIColor ?? (isDark ? .red : Color(red: 0.78, green: 0.14, blue: 0.16))
        }
    }

    func lineBackground(_ kind: DiffLineKind, id: CodeNavigation.RowID) -> Color {
        if navigation.isSelected(id) {
            return accentColor.opacity(navigation.hasExplicitSelection ? 0.22 : 0.10)
        }
        switch kind {
        case .context: return .clear
        case .addition:
            return palette?.successContainer.swiftUIColor
                ?? (isDark ? Color.green.opacity(0.13) : Color(red: 0.88, green: 0.98, blue: 0.90))
        case .deletion:
            return palette?.dangerContainer.swiftUIColor
                ?? (isDark ? Color.red.opacity(0.14) : Color(red: 1.0, green: 0.91, blue: 0.91))
        }
    }

    func hunkHeader(_ hunk: DiffHunk, width: CGFloat) -> some View {
        Text("@@ -\(hunk.oldStart),\(hunk.oldCount) +\(hunk.newStart),\(hunk.newCount) @@  \(hunk.headerContext ?? "")")
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(secondaryColor)
            .padding(.horizontal, 12)
            .frame(width: width, alignment: .leading)
            .frame(minHeight: 24)
            .background(raisedBackground)
    }

    func foldButton(_ id: CodeNavigation.RowID, range: ClosedRange<Int>, width: CGFloat) -> some View {
        let expanded = navigation.isExpanded(id)
        let label = "\(range.count) unchanged \(range.count == 1 ? "line" : "lines")"
        return Button { session.toggleFold(id) } label: {
            Text(expanded ? "Hide \(label)" : "⋯ \(label) ⋯")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(secondaryColor)
                .padding(.horizontal, 13)
                .frame(width: width, alignment: .leading)
                .frame(minHeight: 24)
                .background(navigation.cursor == id ? accentColor.opacity(0.23) : .primary.opacity(0.045))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(expanded ? "Collapse unchanged lines (Space)" : "Expand unchanged lines (Space)")
    }

    func highlightedText(_ line: DiffLine, id: CodeNavigation.RowID, ranges: [NSRange],
                         side: DiffSide? = nil) -> Text {
        let displayText = line.displayText
        var syntax: NSAttributedString?
        if let number = line.newLineNumber, number > 0, session.code.indices.contains(number - 1) {
            syntax = session.code[number - 1]
        } else {
            syntax = session.deletedCode[id]
        }
        if let candidate = syntax, !candidate.string.utf16.elementsEqual(displayText.utf16) { syntax = nil }
        let search = session.searchHighlights(for: id, side: side)
        if syntax == nil, ranges.isEmpty, search.isEmpty { return Text(verbatim: displayText) }

        let source = displayText as NSString
        let bounds = NSRange(location: 0, length: source.length)
        let styled = syntax ?? NSAttributedString(string: displayText)
        let attributes: NSAttributedString
        let searchHighlight = NSAttributedString.Key("GlanceSearchHighlight")
        if ranges.isEmpty, search.isEmpty {
            attributes = styled
        } else {
            let combined = NSMutableAttributedString(attributedString: styled)
            for range in ranges {
                let clipped = NSIntersectionRange(bounds, range)
                if clipped.length > 0 {
                    combined.addAttribute(Self.inlineChanged, value: true, range: clipped)
                }
            }
            for match in search {
                let clipped = NSIntersectionRange(bounds, match.range)
                if clipped.length > 0 {
                    combined.addAttribute(searchHighlight, value: match.active, range: clipped)
                }
            }
            attributes = combined
        }

        let emphasis = markerColor(line.kind).opacity(
            line.kind == .deletion ? (isDark ? 0.34 : 0.24) : (isDark ? 0.32 : 0.22))
        let resolvedAppearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        var text = AttributedString()
        var renderedThrough = 0
        attributes.enumerateAttributes(in: bounds) { attrs, range, _ in
            // A syntax boundary can fall inside a composed character. Emit that character once.
            let end = NSMaxRange(source.rangeOfComposedCharacterSequences(for: range))
            guard end > renderedThrough else { return }
            let segment = NSRange(location: renderedThrough, length: end - renderedThrough)
            renderedThrough = end
            var span = AttributedString(source.substring(with: segment))
            if let palette {
                if let styleName = attrs[.glanceSyntaxStyle] as? String,
                   let tokenColor = palette.syntax.color(for: styleName) {
                    span.foregroundColor = tokenColor.swiftUIColor
                } else {
                    span.foregroundColor = palette.content.swiftUIColor
                }
            } else if let color = attrs[.foregroundColor] as? NSColor {
                var resolved = color
                resolvedAppearance?.performAsCurrentDrawingAppearance {
                    resolved = color.usingColorSpace(.sRGB) ?? color
                }
                span.foregroundColor = Color(nsColor: resolved)
            }
            if attrs[Self.inlineChanged] != nil { span.backgroundColor = emphasis }
            if let active = attrs[searchHighlight] as? Bool {
                span.backgroundColor = Color.yellow.opacity(active ? (isDark ? 0.56 : 0.68) : (isDark ? 0.23 : 0.33))
            }
            text.append(span)
        }
        return Text(text)
    }

    func gutter(_ number: Int?, width: CGFloat? = nil) -> some View {
        Text(number.map(String.init) ?? "")
            .font(.system(size: max(10, appearance.fontSize - 1), design: .monospaced))
            .foregroundStyle(secondaryColor)
            .monospacedDigit()
            .frame(width: width ?? gutterWidth, alignment: .trailing)
            .padding(.trailing, 3)
            .accessibilityHidden(true)
    }

    func calloutCard(_ callout: AgentCallout, width: CGFloat, inset: CGFloat) -> some View {
        let appearance: (icon: String, tint: Color) = switch callout.severity {
        case .info: ("sparkles", .blue)
        case .warning: ("exclamationmark.triangle", .orange)
        case .question: ("questionmark.circle", .purple)
        }
        let span = callout.startLine == callout.endLine
            ? "L\(callout.startLine)" : "L\(callout.startLine)–\(callout.endLine)"
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: appearance.icon)
                .foregroundStyle(appearance.tint)
                .accessibilityLabel(Text(callout.severity.rawValue.capitalized))
            Text(span)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(appearance.tint.opacity(0.14), in: Capsule())
            Text(verbatim: callout.message)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 12))
        .padding(8)
        .frame(width: max(120, width - inset - 13), alignment: .leading)
        .background(appearance.tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { session.selectCallout(callout) })
        .accessibilityAction(named: Text("Select lines")) { session.selectCallout(callout) }
        .help("Select lines for feedback (C)")
        .padding(.leading, inset)
        .padding(.vertical, 4)
    }

    @ViewBuilder
    func rowNotes(_ row: CodeNavigation.Row, line: DiffLine, width: CGFloat, inset: CGFloat) -> some View {
        let priorNotes = line.newLineNumber.map(session.priorNotes(atNewLine:)) ?? []
        let notes = notes(for: row, line: line)
        if !priorNotes.isEmpty || !notes.isEmpty || (session.composerRow == row.id && session.queue.draft != nil) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(priorNotes) { resolution in
                    priorNoteCard(resolution)
                }
                ForEach(notes) { note in
                    InlineNoteBadge(note: note) { session.edit(note, row: row.id) }
                }
                if session.composerRow == row.id, session.queue.draft != nil {
                    InlineSteeringComposer(session: session)
                        .id(Self.composerID)
                }
            }
            .frame(width: max(120, width - inset - 13), alignment: .leading)
            .padding(.leading, inset)
            .padding(.vertical, 4)
        }
    }

    private func priorNoteCard(_ resolution: PriorNoteResolution) -> some View {
        let title: String
        if resolution.kind == .moved, case let .lines(start, _, _, _) = resolution.note.anchor {
            title = "Prior note (moved from L\(start))"
        } else {
            title = "Prior note"
        }
        return VStack(alignment: .leading, spacing: 3) {
            Label(title, systemImage: "clock.arrow.circlepath")
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)
            Text(verbatim: resolution.note.note)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 11))
        .padding(7)
        .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }

    func notes(for row: CodeNavigation.Row, line: DiffLine) -> [SteeringNote] {
        session.queue.notes.filter { note in
            guard session.isNoteInCurrentCandidate(noteID: note.id, path: note.path),
                  !session.displacedNoteIDs.contains(note.id),
                  case let .lines(_, end, _, side) = note.anchor else { return false }
            if let original = session.noteRows[note.id], navigation.hasRow(original) {
                return original == row.id
            }
            if side == .old {
                return end == line.oldLineNumber && line.kind == .deletion
            }
            return end == line.newLineNumber ||
                (end == line.oldLineNumber && line.kind == .deletion &&
                 !navigation.rows.contains { $0.line?.newLineNumber == end })
        }
    }
}
