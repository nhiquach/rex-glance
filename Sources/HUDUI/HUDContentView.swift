import AppKit
import GlanceCore
import SwiftUI

struct HUDContentView: View {
    let session: HUDSession

    var body: some View {
        VStack(spacing: 0) {
            header
            if let review = session.review { reviewBanner(review) }
            if session.candidates.count > 1 { candidateStrip }
            Divider()
            Group {
                switch session.phase {
                case let .loading(message):
                    HUDStatusView(icon: nil, title: message, detail: nil)
                case let .empty(title, detail):
                    HUDStatusView(icon: "doc.text.magnifyingglass", title: title, detail: detail)
                case let .error(message):
                    HUDStatusView(icon: "exclamationmark.circle", title: "Can’t open preview", detail: message)
                case let .document(document):
                    content(document)
                        .id(session.activeViewID)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if session.document != nil {
                ForEach(session.notes(matching: .file)) { note in
                    InlineNoteBadge(note: note) { session.edit(note) }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 4)
                }
                if session.isComposing(.file) {
                    InlineSteeringComposer(session: session)
                        .padding(10)
                }
            }
            if !session.queue.notes.isEmpty || session.queue.draft != nil {
                NoteTray(session: session)
            } else if session.document != nil {
                actionFooter
            }
        }
    }

    private var header: some View {
        HStack(spacing: 9) {
            Image(systemName: headerIcon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            if let document = session.document {
                Text(document.displayPath)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(document.resolvedPath)
                metadata(transportLabel(document.transportUsed))
                Text(document.fetchDurationMs, format: .number.precision(.fractionLength(0)))
                    .monospacedDigit()
                + Text("ms")
            } else {
                Text(session.candidates.indices.contains(session.candidateIndex)
                     ? session.candidates[session.candidateIndex].rawPath : "Rex Glance")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 4)
            if !session.queue.notes.isEmpty {
                metadata("\(session.queue.notes.count) \(session.queue.notes.count == 1 ? "note" : "notes")")
            }
            if let navigation = session.navigation {
                if !navigation.hunks.isEmpty {
                    modeButton("Diff", selected: session.usesCode && navigation.isDiff, help: "Show diff (D)", action: session.showDiff)
                }
                modeButton("File", selected: session.usesCode && !navigation.isDiff, help: "Show raw file", action: session.showFile)
                if session.canSplitDiff {
                    modeButton("Split", selected: session.splitDiff, help: "Toggle split diff (S)") {
                        session.splitDiff.toggle()
                    }
                }
                if session.usesCode {
                    modeButton("Wrap", selected: session.wrapLines, help: "Toggle line wrap (W)") {
                        session.wrapLines.toggle()
                    }
                }
                if session.canPreview {
                    let isJSON = session.document?.kind == .json
                    modeButton(isJSON ? "Tree" : "Preview", selected: session.showsPreview,
                               help: isJSON || navigation.isDiff ? "Toggle preview" : "Toggle preview (P)",
                               action: session.togglePreview)
                }
            }
            if session.onToggleExpand != nil {
                Button(action: { session.onToggleExpand?() }) {
                    Image(systemName: session.isExpanded
                        ? "arrow.down.right.and.arrow.up.left"
                        : "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 22, height: 22)
                        .background(.primary.opacity(0.07), in: Circle())
                }
                .buttonStyle(.plain)
                .help(session.isExpanded ? "Restore HUD size" : "Expand HUD")
                .accessibilityLabel(session.isExpanded ? "Restore HUD size" : "Expand HUD")
            }
            if session.onOpenSettings != nil {
                Button(action: { session.onOpenSettings?() }) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 22, height: 22)
                        .background(.primary.opacity(0.07), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Settings (⌘,)")
                .accessibilityLabel("Settings")
            }
            Button(action: { session.close?() }) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .background(.primary.opacity(0.07), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(session.review == nil ? "Close preview" : "Dismiss review")
        }
        .font(.system(size: 11))
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(WindowDragArea())
    }

    private func reviewBanner(_ review: ReviewContext) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.shield")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Agent Review")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.primary.opacity(0.07), in: Capsule())
                if let question = review.question, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(question)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(question)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if review.actions.contains(.requestChanges) {
                ReviewRequestChangesButton(session: session)
            }
            if review.actions.contains(.approve) {
                Button("Approve (⌘⇧A)", action: session.approveReview)
                    .fontWeight(.semibold)
                    .buttonStyle(.bordered)
                    .tint(.green)
                    .controlSize(.small)
                    .fixedSize()
                    .help("Approve review (Command–Shift–A)")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.accentColor.opacity(0.15))
                .allowsHitTesting(false)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private var candidateStrip: some View {
        HStack {
            ScrollView(.horizontal) {
                HStack(spacing: 5) {
                    ForEach(session.candidates.indices, id: \.self) { index in
                        let candidate = session.candidates[index]
                        Button {
                            session.selectCandidate(index)
                        } label: {
                            HStack(spacing: 5) {
                                Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary)
                                Text(session.candidateLabel(candidate)).lineLimit(1)
                            }
                            .font(.system(size: 11, weight: index == session.candidateIndex ? .semibold : .regular))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(index == session.candidateIndex ? Color.accentColor.opacity(0.21) :
                                            .primary.opacity(0.055), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(candidate.resolvedPath)
                    }
                }
            }
            .scrollIndicators(.hidden)
            Text("⇥ / ⇧⇥")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .help("Tab and Shift–Tab cycle files")
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 7)
    }

    @ViewBuilder
    private func content(_ document: LoadedDocument) -> some View {
        switch document.kind {
        case .image:
            ImageAnnotatorView(session: session, data: document.binaryData, beforeData: document.beforeBinaryData)
        case let .webURL(url):
            WebPreviewView(session: session, url: url)
        case let .binaryUnsupported(size):
            let actual = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
            HUDStatusView(icon: "doc.fill", title: "Binary file",
                          detail: "\(actual) · Text preview unavailable")
        case let .binaryTooLarge(size, limit):
            let actual = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
            let maximum = ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file)
            HUDStatusView(icon: "doc.zipper", title: "File is too large to preview",
                          detail: "\(actual) · Preview limit \(maximum)")
        case .code, .markdown, .json:
            if session.showsPreview, let root = session.preview?.json {
                JSONTreeView(session: session, root: root)
            } else if session.showsPreview, let markdown = session.preview?.markdown {
                MarkdownPreviewView(markdown: markdown)
            } else if let navigation = session.navigation {
                if session.usesSplitDiff {
                    SplitDiffView(session: session, navigation: navigation)
                } else {
                    CodeDiffView(session: session, navigation: navigation)
                }
            } else {
                HUDStatusView(icon: nil, title: "Preparing preview…", detail: nil)
            }
        }
    }

    private var headerIcon: String {
        switch session.document?.kind {
        case .image: "photo"
        case .webURL: "globe"
        case .json: "curlybraces"
        case .markdown: "doc.richtext"
        case .code: "chevron.left.forwardslash.chevron.right"
        default: "doc"
        }
    }

    private func transportLabel(_ transport: TransportKind) -> String {
        switch transport {
        case .local: "Local"
        case .sshControlMaster: "SSH"
        case .rexTransport: "Rex"
        }
    }

    private func metadata(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(.primary.opacity(0.07), in: Capsule())
            .fixedSize()
    }

    private var actionFooter: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                Button(action: session.composeSelection) {
                    Label("Add Note (↩)", systemImage: "text.bubble")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Add a steering note on the current selection (Return)")
                Spacer(minLength: 8)
                Text("↩ Note · ⌘↩ Send · ⌘, Settings · Esc Close")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
    }

    private func modeButton(_ title: String, selected: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: selected ? .semibold : .regular))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(selected ? Color.accentColor.opacity(0.20) : .clear, in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

private struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class DragView: NSView {
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}

struct HUDStatusView: View {
    var icon: String?
    var title: String
    var detail: String?

    var body: some View {
        VStack(spacing: 9) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(title).font(.system(size: 13, weight: .semibold))
            if let detail {
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .multilineTextAlignment(.center)
        .padding(24)
    }
}
