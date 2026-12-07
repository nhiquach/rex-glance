import GlanceCore
import SwiftUI

struct ReviewInboxPopoverView: View {
    let items: [InboxItem]
    let activeID: UUID?
    let onSelect: (UUID) -> Void
    let onJump: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Review Inbox")
                .font(.headline)
            if items.isEmpty {
                Text("No pending reviews.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(items) { item in
                    Button(item.label) { onSelect(item.id) }
                        .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .frame(minWidth: 320)
    }
}
