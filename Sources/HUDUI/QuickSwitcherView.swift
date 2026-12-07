import SwiftUI

struct QuickSwitcherView: View {
    @Bindable var session: HUDSession
    @FocusState private var focused: Bool

    var body: some View {
        let items = session.quickSwitcherItems
        let selected = min(session.switcherSelectionIndex, items.count - 1)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Find a review, file, or symbol", text: $session.switcherQuery)
                    .textFieldStyle(.plain)
                    .focused($focused)
                Button(action: session.closeSwitcher) {
                    Label("Close switcher (Esc)", systemImage: "xmark").labelStyle(.iconOnly)
                }
                .buttonStyle(.plain)
                .help("Close switcher (Esc)")
            }
            .padding(12)
            Divider()
            if items.isEmpty {
                Text("No results")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(16)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                row(item, selected: index == selected)
                                    .id(item.id)
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: min(210, CGFloat(items.count) * 44 + 12))
                    .onChange(of: items[selected].id) { proxy.scrollTo(items[selected].id) }
                }
            }
            Divider()
            Text("↑↓ · ↩ · Esc")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
        }
        .frame(maxWidth: 440)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.primary.opacity(0.14))
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.26), radius: 16, y: 7)
        .padding(.horizontal, 18)
        .padding(.top, 28)
        .onAppear { focused = true }
    }

    private func row(_ item: QuickSwitcherItem, selected: Bool) -> some View {
        Button {
            session.activateSwitcherItem(item.id)
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).font(.system(size: 12, weight: .medium))
                    Text(item.detail).font(.caption).foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 4)
                if let status = item.status {
                    Text(status).font(.caption).foregroundStyle(.orange)
                }
                Text(item.category)
                    .font(.caption)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.primary.opacity(0.08), in: Capsule())
            }
            .padding(.horizontal, 8)
            .frame(height: 42)
            .background(selected ? Color.accentColor.opacity(0.19) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
