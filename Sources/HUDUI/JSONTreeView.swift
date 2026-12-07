import GlanceCore
import SwiftUI

struct JSONTreeView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.glancePalette) private var palette
    let session: HUDSession
    let root: JSONTreeNode
    @State private var collapsed: Set<String> = []

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(visibleNodes, id: \.node.path) { entry in
                        let node = entry.node
                        let anchor = GlanceCore.SteeringAnchor.jsonPath(node.path)
                        HStack(spacing: 6) {
                            if node.children?.isEmpty == false {
                                Button {
                                    if collapsed.remove(node.path) == nil { collapsed.insert(node.path) }
                                } label: {
                                    Image(systemName: collapsed.contains(node.path) ? "chevron.right" : "chevron.down")
                                        .font(.system(size: 9, weight: .semibold))
                                        .frame(width: 17, height: 22)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(collapsed.contains(node.path) ? "Expand \(node.label)" : "Collapse \(node.label)")
                            } else {
                                Color.clear.frame(width: 17, height: 22).accessibilityHidden(true)
                            }
                            Button {
                                session.annotateJSON(node.path)
                            } label: {
                                HStack(spacing: 8) {
                                    Text(node.label).foregroundStyle(.primary)
                                    Text(node.value).foregroundStyle(.secondary).lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(node.path)
                        }
                        .font(.system(size: 12, design: .monospaced))
                        .padding(.leading, CGFloat(entry.depth) * 16 + 4)
                        .background(session.jsonSelection == node.path ? Color.accentColor.opacity(0.18) : .clear,
                                    in: RoundedRectangle(cornerRadius: 4))

                        let notes = session.notes(matching: anchor)
                        ForEach(notes) { note in
                            InlineNoteBadge(note: note) { session.edit(note) }
                                .padding(.leading, CGFloat(entry.depth) * 16 + 27)
                        }
                        if session.isComposing(anchor) {
                            InlineSteeringComposer(session: session)
                                .padding(.leading, CGFloat(entry.depth) * 16 + 27)
                                .padding(.vertical, 4)
                                .id("composer")
                        }
                    }
                }
                .padding(12)
            }
            .onChange(of: session.queue.draft?.id) {
                if session.jsonSelection != nil && session.queue.draft != nil { proxy.scrollTo("composer", anchor: .bottom) }
            }
        }
        .background(palette?.terminalBackground.swiftUIColor ?? (colorScheme == .dark ? Color.clear : Color.white))
    }

    private var visibleNodes: [(node: JSONTreeNode, depth: Int)] {
        var rows: [(node: JSONTreeNode, depth: Int)] = []
        var remaining = [(node: root, depth: 0)]
        while let entry = remaining.popLast() {
            rows.append(entry)
            if !collapsed.contains(entry.node.path), let children = entry.node.children {
                remaining.append(contentsOf: children.reversed().map { ($0, entry.depth + 1) })
            }
        }
        return rows
    }
}
