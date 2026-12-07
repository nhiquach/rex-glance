import SwiftUI

struct MarkdownPreviewView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.glancePalette) private var palette
    let markdown: AttributedString

    private struct Block: Identifiable {
        let id: Int
        let path: [PresentationIntent.IntentType]
        var text: AttributedString
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 11) {
                ForEach(blocks) { block in
                    blockView(block)
                }
            }
            .frame(maxWidth: 680, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity)
            .textSelection(.enabled)
        }
        .background(palette?.terminalBackground.swiftUIColor ?? (colorScheme == .dark ? Color.clear : Color.white))
    }

    private var blocks: [Block] {
        var blocks: [Block] = []
        for run in markdown.runs {
            let components = run.presentationIntent?.components ?? []
            let id = components.first?.identity ?? -1
            let text = AttributedString(markdown[run.range])
            if blocks.last?.id == id {
                blocks[blocks.count - 1].text.append(text)
            } else {
                blocks.append(Block(id: id, path: components, text: text))
            }
        }
        return blocks
    }

    @ViewBuilder
    private func blockView(_ block: Block) -> some View {
        switch block.path.first?.kind {
        case let .header(level):
            Text(block.text)
                .font(.system(size: max(14, 29 - CGFloat(level) * 3), weight: .semibold))
                .padding(.top, level <= 2 ? 6 : 2)
        case .codeBlock:
            ScrollView(.horizontal) {
                Text(block.text)
                    .font(.system(size: 12, design: .monospaced))
                    .padding(10)
            }
            .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
        case .thematicBreak:
            Divider()
        default:
            let quoted = block.path.contains { if case .blockQuote = $0.kind { return true }; return false }
            let list = block.path.compactMap { component -> Int? in
                if case let .listItem(ordinal) = component.kind { return ordinal }
                return nil
            }
            let ordered = block.path.contains { if case .orderedList = $0.kind { return true }; return false }
            HStack(alignment: .top, spacing: 8) {
                if quoted {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(.secondary.opacity(0.35))
                        .frame(width: 2)
                }
                if let item = list.first {
                    Text(ordered ? "\(item)." : "•")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Text(block.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.system(size: 13))
            .padding(.leading, CGFloat(max(0, list.count - 1)) * 14)
            .foregroundStyle(quoted ? .secondary : .primary)
        }
    }
}
