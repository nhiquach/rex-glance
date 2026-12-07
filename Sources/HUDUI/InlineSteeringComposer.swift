import GlanceCore
import SwiftUI

struct InlineSteeringComposer: View {
    @Bindable var session: HUDSession
    @FocusState private var focused: Bool

    var body: some View {
        HStack(alignment: .bottom, spacing: 10) {
            Image(systemName: "text.bubble")
                .foregroundStyle(.secondary)
                .padding(.bottom, 4)
            VStack(alignment: .leading, spacing: 5) {
                if let element = session.queue.draft?.element, !element.summary.isEmpty {
                    Label(element.summary, systemImage: "viewfinder")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(.primary.opacity(0.07), in: Capsule())
                        .help(elementTooltip(element))
                }
                TextField("Add a steering note…", text: $session.queue.draftText, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...5)
                    .focused($focused)
                    .onSubmit { session.queue.commit() }
                    .accessibilityLabel("Steering note")
            }
            Button("Queue") { session.queue.commit() }
                .buttonStyle(.borderless)
                .disabled(session.queue.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help("Queue note (Return). Use Shift–Return for a new line.")
        }
        .font(.system(size: 12))
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.accentColor.opacity(0.65), lineWidth: 1)
        }
        .task(id: session.queue.draft?.id) { focused = true }
    }

    private func elementTooltip(_ element: DOMElementInfo) -> String {
        let selector = element.selector.isEmpty ? element.tag : element.selector
        guard let rect = element.rect else { return selector }
        return "\(selector)\n(x: \(rect.x), y: \(rect.y), \(rect.width) × \(rect.height) px)"
    }
}

struct InlineNoteBadge: View {
    var note: SteeringNote
    var edit: () -> Void

    var body: some View {
        Button(action: edit) {
            Label(note.note, systemImage: "text.bubble.fill")
                .font(.system(size: 11))
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .foregroundStyle(.primary)
                .background(Color.accentColor.opacity(0.15), in: Capsule())
        }
        .buttonStyle(.plain)
        .help(note.element.map(\.summary).flatMap { $0.isEmpty ? nil : "Edit queued note\n\($0)" } ?? "Edit queued note")
    }
}

struct ReviewRequestChangesButton: View {
    let session: HUDSession

    var body: some View {
        Button(session.requestChangesTitle, action: session.requestChangesReview)
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()
            .help("Request changes. Command–Return uses the queued notes and draft if present.")
    }
}

struct NoteTray: View {
    @Bindable var session: HUDSession

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(session.queue.notes) { note in
                            HStack(spacing: 5) {
                                Text(URL(fileURLWithPath: note.path).lastPathComponent)
                                    .fontWeight(.semibold)
                                    .lineLimit(1)
                                Text(note.note)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .frame(maxWidth: 145, alignment: .leading)
                                Button {
                                    session.queue.delete(note.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8, weight: .bold))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Delete note")
                            }
                            .font(.system(size: 11))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(.primary.opacity(0.07), in: Capsule())
                            .help(note.note)
                        }
                    }
                }
                .scrollIndicators(.hidden)

                if let review = session.review {
                    if review.actions.contains(.requestChanges) {
                        ReviewRequestChangesButton(session: session)
                    }
                } else {
                    Toggle("Press Enter after sending", isOn: $session.queue.autoEnter)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 11))
                        .fixedSize()
                    Button("Send All (⌘↩)", action: session.submit)
                        .controlSize(.small)
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(!session.hasNotesToSubmit)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }
}
