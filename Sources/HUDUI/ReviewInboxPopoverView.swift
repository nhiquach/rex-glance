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
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { timeline in
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(items) { item in
                                row(item, now: timeline.date)
                            }
                        }
                    }
                    .frame(maxHeight: 380)
                }
            }
        }
        .padding(12)
        .frame(width: 350)
    }

    private func row(_ item: InboxItem, now: Date) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Button { onSelect(item.id) } label: {
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: item.kind == .reviewRequest ? "checkmark.shield" : "terminal")
                        .foregroundStyle(item.id == activeID ? Color.accentColor : Color.secondary)
                        .frame(width: 17)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(item.question.flatMap { $0.isEmpty ? nil : $0 } ?? item.label)
                            .font(.callout.weight(.medium))
                            .lineLimit(2)
                        HStack(spacing: 6) {
                            Text(origin(item))
                                .lineLimit(1)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(.quaternary, in: Capsule())
                            Text(item.createdAt, style: .relative)
                                .accessibilityLabel("Age")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            if item.isExpired || item.deadlineAt.map({ $0 <= now }) == true {
                                Text("Expired").foregroundStyle(.orange)
                            } else if let deadline = item.deadlineAt {
                                Text(timerInterval: now...deadline, countsDown: true)
                                    .monospacedDigit()
                                    .accessibilityLabel("Time remaining")
                            }
                            if item.hasParkedDraft {
                                Text("Parked draft").foregroundStyle(.secondary)
                            }
                            if let delivery = item.lastDelivery, delivery.isRecoverableFailure {
                                Label("Delivery issue", systemImage: "exclamationmark.circle")
                                    .foregroundStyle(.orange)
                                    .help(delivery.summary)
                            }
                        }
                        .font(.caption2)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(item.id == activeID ? .isSelected : [])

            if item.blockID != nil || item.target?.blockID != nil {
                Button { onJump(item.id) } label: {
                    Image(systemName: "arrow.up.forward.square")
                }
                .buttonStyle(.borderless)
                .help("Jump to origin")
                .accessibilityLabel("Jump to origin")
            }
        }
        .padding(8)
        .background(item.id == activeID ? Color.accentColor.opacity(0.12) : .clear,
                    in: RoundedRectangle(cornerRadius: 7))
    }

    private func origin(_ item: InboxItem) -> String {
        let originServer = item.server ?? item.target?.server
        let server = [nil, "", "local", "localhost"].contains(originServer?.lowercased()) ? nil : originServer
        let session = item.sessionID ?? item.target?.sessionID
        let block = item.blockID ?? item.target?.blockID
        return ([server ?? "Local"] + [session, block].compactMap { $0 }).joined(separator: " · ")
    }
}
