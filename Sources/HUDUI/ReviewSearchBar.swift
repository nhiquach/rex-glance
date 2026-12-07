import SwiftUI

struct ReviewSearchBar: View {
    let session: HUDSession
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Find in code", text: Binding(
                get: { session.searchQuery }, set: { session.updateSearchQuery($0) }))
                .textFieldStyle(.plain)
                .focused($focused)
            Text(session.searchMatches.isEmpty ? "0 matches" :
                    "\(session.activeSearchMatchIndex + 1) / \(session.searchMatches.count)")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .fixedSize()
            button("Previous match (⇧↩)", icon: "chevron.up", action: session.previousSearchMatch)
                .disabled(session.searchMatches.isEmpty)
            button("Next match (↩)", icon: "chevron.down", action: session.nextSearchMatch)
                .disabled(session.searchMatches.isEmpty)
            button("Close search (Esc)", icon: "xmark", action: session.closeSearch)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.regularMaterial)
        .onAppear { focused = !session.isSwitcherOpen }
        .onChange(of: focused) { session.isSearchFieldFocused = focused }
        .onChange(of: session.searchFocusRequest) { focused = true }
        .onChange(of: session.isSwitcherOpen) { focused = !session.isSwitcherOpen }
        .onDisappear { session.isSearchFieldFocused = false }
    }

    private func button(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: icon).labelStyle(.iconOnly) }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(title)
    }
}
