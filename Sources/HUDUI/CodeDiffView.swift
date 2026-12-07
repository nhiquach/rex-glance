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

    private static let coordinateSpace = "glanceCodeRows"
    private static let composerID = "glanceCodeComposer"

    private var codeFont: Font {
        RexThemeLoader.swiftUIFont(family: appearance.fontFamily, size: appearance.fontSize)
    }

    private var gutterWidth: CGFloat {
        max(44, 4 * max(10, appearance.fontSize - 1))
    }

    private var codeInset: CGFloat {
        (gutterWidth + 3) * (navigation.isDiff ? 2 : 1) + 21
    }

    private var resolvedNSFont: NSFont {
        let family = RexThemeLoader.resolveFontFamily(appearance.fontFamily)
        if family == HUDAppearanceSettings.systemFontFamily {
            return NSFont.monospacedSystemFont(ofSize: appearance.fontSize, weight: .regular)
        }
        return NSFont(name: family, size: appearance.fontSize)
            ?? NSFont.monospacedSystemFont(ofSize: appearance.fontSize, weight: .regular)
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
        let attrs: [NSAttributedString.Key: Any] = [.font: resolvedNSFont]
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
                                    calloutCard(callout, width: viewportWidth)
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
                .onAppear { revealCursor(using: proxy) }
                .onChange(of: session.scrollRequest) { revealCursor(using: proxy) }
                .onChange(of: session.queue.draft?.id) {
                    guard session.composerRow != nil, session.queue.draft != nil else { return }
                    proxy.scrollTo(Self.composerID, anchor: .bottomLeading)
                }
            }
        }
        .font(codeFont)
        .foregroundStyle(palette?.content.swiftUIColor
            ?? (colorScheme == .dark ? Color.white.opacity(0.92) : Color(red: 0.12, green: 0.14, blue: 0.18)))
        .background(palette?.terminalBackground.swiftUIColor
            ?? (colorScheme == .dark ? Color.black.opacity(0.22) : Color.white))
    }

    private func calloutCard(_ callout: AgentCallout, width: CGFloat) -> some View {
        let appearance: (icon: String, tint: Color) = switch callout.severity {
        case .info: ("sparkles", .blue)
        case .warning: ("exclamationmark.triangle", .orange)
        case .question: ("questionmark.circle", .purple)
        }
        let span = callout.startLine == callout.endLine
            ? "L\(callout.startLine)" : "L\(callout.startLine)–\(callout.endLine)"
        let inset = codeInset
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

    private func revealCursor(using proxy: ScrollViewProxy) {
        if let cursor = navigation.cursor {
            proxy.scrollTo(cursor, anchor: .leading)
        }
    }

    @ViewBuilder
    private func rowView(_ row: CodeNavigation.Row, width: CGFloat, viewportWidth: CGFloat) -> some View {
        switch row.id {
        case let .hunk(index):
            let hunk = navigation.hunks[index]
            Text("@@ -\(hunk.oldStart),\(hunk.oldCount) +\(hunk.newStart),\(hunk.newCount) @@  \(hunk.headerContext ?? "")")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(palette?.contentSecondary.swiftUIColor ?? .secondary)
                .padding(.horizontal, 12)
                .frame(width: width, alignment: .leading)
                .frame(minHeight: 24)
                .background(palette?.surfaceRaised.swiftUIColor
                    ?? (colorScheme == .dark ? Color.accentColor.opacity(0.12) : Color(red: 0.93, green: 0.96, blue: 1.0)))
        case let .fold(range):
            let expanded = navigation.isExpanded(row.id)
            let label = "\(range.count) unchanged \(range.count == 1 ? "line" : "lines")"
            Button { session.toggleFold(row.id) } label: {
                Text(expanded ? "Hide \(label)" : "⋯ \(label) ⋯")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 13)
                    .frame(width: width, alignment: .leading)
                    .frame(minHeight: 24)
                    .background(navigation.cursor == row.id ? Color.accentColor.opacity(0.23) : .primary.opacity(0.045))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(expanded ? "Collapse unchanged lines (Space)" : "Expand unchanged lines (Space)")
        case .file, .change:
            if let line = row.line {
                lineView(row, line: line, width: width)
                rowNotes(row, line: line, width: viewportWidth)
            }
        }
    }

    private func lineView(_ row: CodeNavigation.Row, line: DiffLine, width: CGFloat) -> some View {
        HStack(alignment: .top, spacing: 0) {
            if navigation.isDiff { gutter(line.oldLineNumber) }
            gutter(line.newLineNumber)
            Text(line.kind == .addition ? "+" : line.kind == .deletion ? "−" : "")
                .foregroundStyle(line.kind == .deletion
                    ? (palette?.danger.swiftUIColor ?? (colorScheme == .dark ? Color.red : Color(red: 0.78, green: 0.14, blue: 0.16)))
                    : (palette?.success.swiftUIColor ?? (colorScheme == .dark ? Color.green : Color(red: 0.10, green: 0.50, blue: 0.22))))
                .frame(width: 20)
            highlightedText(line, id: row.id)
                .fixedSize(horizontal: !session.wrapLines, vertical: true)
                .frame(maxWidth: session.wrapLines ? .infinity : nil, alignment: .leading)
                .padding(.trailing, 14)
        }
        .frame(width: width, alignment: .leading)
        .frame(minHeight: 19)
        .background {
            if navigation.isSelected(row.id) {
                (palette?.accent.swiftUIColor ?? Color.accentColor)
                    .opacity(navigation.hasExplicitSelection ? 0.22 : 0.10)
            } else if line.kind == .addition {
                palette?.successContainer.swiftUIColor
                    ?? (colorScheme == .dark ? Color.green.opacity(0.13) : Color(red: 0.88, green: 0.98, blue: 0.90))
            } else if line.kind == .deletion {
                palette?.dangerContainer.swiftUIColor
                    ?? (colorScheme == .dark ? Color.red.opacity(0.14) : Color(red: 1.0, green: 0.91, blue: 0.91))
            }
        }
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

    private func gutter(_ number: Int?) -> some View {
        Text(number.map(String.init) ?? "")
            .font(.system(size: max(10, appearance.fontSize - 1), design: .monospaced))
            .foregroundStyle(palette?.contentSecondary.swiftUIColor ?? .secondary)
            .monospacedDigit()
            .frame(width: gutterWidth, alignment: .trailing)
            .padding(.trailing, 3)
            .accessibilityHidden(true)
    }

    private func highlightedText(_ line: DiffLine, id: CodeNavigation.RowID) -> Text {
        let attributed: NSAttributedString?
        if let number = line.newLineNumber, number > 0, session.code.indices.contains(number - 1),
           session.code[number - 1].string == line.displayText {
            attributed = session.code[number - 1]
        } else {
            attributed = session.deletedCode[id]
        }
        guard let attributed else { return Text(verbatim: line.displayText) }
        let resolvedAppearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
        var text = AttributedString()
        let source = attributed.string as NSString
        attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length)) { attrs, range, _ in
            var span = AttributedString(source.substring(with: range))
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
            text.append(span)
        }
        return Text(text)
    }

    @ViewBuilder
    private func rowNotes(_ row: CodeNavigation.Row, line: DiffLine, width: CGFloat) -> some View {
        let notes = session.queue.notes.filter { note in
            guard note.path == session.document?.resolvedPath, case let .lines(_, end, _) = note.anchor else { return false }
            if let original = session.noteRows[note.id], navigation.hasRow(original) {
                return original == row.id
            }
            return end == line.newLineNumber ||
                (end == line.oldLineNumber && line.kind == .deletion &&
                 !navigation.rows.contains { $0.line?.newLineNumber == end })
        }
        if !notes.isEmpty || (session.composerRow == row.id && session.queue.draft != nil) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(notes) { note in
                    InlineNoteBadge(note: note) { session.edit(note, row: row.id) }
                }
                if session.composerRow == row.id, session.queue.draft != nil {
                    InlineSteeringComposer(session: session)
                        .id(Self.composerID)
                }
            }
            .frame(width: max(120, width - codeInset - 13), alignment: .leading)
            .padding(.leading, codeInset)
            .padding(.vertical, 4)
        }
    }

    private struct LineFrames: PreferenceKey {
        static let defaultValue: [CodeNavigation.RowID: CGRect] = [:]
        static func reduce(value: inout [CodeNavigation.RowID: CGRect], nextValue: () -> [CodeNavigation.RowID: CGRect]) {
            value.merge(nextValue(), uniquingKeysWith: { _, next in next })
        }
    }
}
