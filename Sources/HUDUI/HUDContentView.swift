import AppKit
import GlanceCore
import SwiftUI

struct HUDContentView: View {
    @Bindable var session: HUDSession

    var body: some View {
        mainContent
            .allowsHitTesting(!session.isSwitcherOpen)
            .accessibilityHidden(session.isSwitcherOpen)
            .overlay(alignment: .top) {
                if session.isSwitcherOpen {
                    Color.black.opacity(0.22)
                        .onTapGesture(perform: session.closeSwitcher)
                        .accessibilityHidden(true)
                    QuickSwitcherView(session: session)
                }
            }
    }

    private var mainContent: some View {
        VStack(spacing: 0) {
            header
            if let review = session.review { reviewBanner(review) }
            if let notice = session.deliveryNotice { deliveryBanner(notice) }
            if session.candidates.count > 1 ||
                session.candidates.first.flatMap({ session.candidateDeltaTag(for: $0) }) != nil {
                candidateStrip
            }
            if session.document != nil, !session.activePriorNotes.isEmpty { priorNoteStrip }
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
                    // A web candidate keeps its view across reconnects and has its own view even when URLs match.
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
                displacedNotes
                if session.isComposing(.file) || hasUnplacedLineDraft {
                    if let draft = session.queue.draft, session.displacedNoteIDs.contains(draft.id) {
                        Label("Draft anchor displaced — line changed on reload", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                    }
                    InlineSteeringComposer(session: session)
                        .padding(10)
                }
            }
            if let notice = session.approvalBlockNotice { approvalBanner(notice) }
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
            if session.usesCode, session.document != nil {
                headerButton("Find in code (⌘F)", icon: "magnifyingglass", action: session.openSearch)
            }
            if session.canReloadDocument {
                headerButton("Reload document (⌘R)", icon: "arrow.clockwise") { session.onReloadDocument?() }
            }
            if session.canJumpToOrigin {
                headerButton("Jump to origin (⌘J)", icon: "arrow.up.right.square") {
                    session.onJumpToOrigin?(session.activeInboxID)
                }
            }
            if !session.inboxItems.isEmpty {
                Button {
                    session.showsInboxPopover.toggle()
                } label: {
                    Label("\(session.inboxItems.count)", systemImage: "tray.full")
                        .monospacedDigit()
                        .fixedSize()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Review inbox, \(session.inboxItems.count) items")
                .help("Review inbox")
                .popover(isPresented: $session.showsInboxPopover) {
                    ReviewInboxPopoverView(items: session.inboxItems, activeID: session.activeInboxID,
                        onSelect: { id in
                            session.showsInboxPopover = false
                            session.onSelectInboxItem?(id)
                        }, onJump: { id in
                            session.showsInboxPopover = false
                            session.onJumpToOrigin?(id)
                        })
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
            let parksOnClose = session.onParkReview != nil || session.isLoadingReview
            Button(action: { session.close?() }) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .background(.primary.opacity(0.07), in: Circle())
            }
            .buttonStyle(.plain)
            .help(parksOnClose ? "Park review (Esc)" : "Close preview (Esc)")
            .accessibilityLabel(parksOnClose ? "Park review" : "Close preview")
        }
        .font(.system(size: 11))
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(WindowDragArea())
    }

    private func reviewBanner(_ review: ReviewContext) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.shield")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(review.originLabel ?? "Agent Review")
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                        if session.isFollowUpReview { metadata("Follow-up") }
                        if session.isReviewExpired {
                            expiredBadge
                        } else if let deadline = review.deadlineAt {
                            TimelineView(.periodic(from: .now, by: 1)) { context in
                                if context.date >= deadline {
                                    expiredBadge
                                } else {
                                    Text(deadline, style: .timer)
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                        .accessibilityLabel(Text("Time remaining") + Text(" ") + Text(deadline, style: .timer))
                                }
                            }
                            .font(.caption)
                            .fixedSize()
                        }
                    }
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
            }
            if session.isFollowUpReview { deltaScopeControls }
            HStack(spacing: 7) {
                Button("Park (Esc)", action: session.parkReview)
                Button("Dismiss (⇧Esc)", action: session.dismissReview)
                Spacer(minLength: 4)
                if review.actions.contains(.requestChanges) {
                    ReviewRequestChangesButton(session: session)
                }
                if review.actions.contains(.approve) {
                    Button(action: session.approveReview) {
                        if session.isValidatingApproval {
                            HStack(spacing: 5) {
                                ProgressView().controlSize(.mini)
                                Text("Checking…")
                            }
                        } else {
                            Text("Approve (⌘⇧A)")
                        }
                    }
                        .fontWeight(.semibold)
                        .buttonStyle(.bordered)
                        .tint(.green)
                        .controlSize(.small)
                        .fixedSize()
                        .disabled(!session.canApproveReview)
                        .help("Approve review (Command–Shift–A)")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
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

    private var deltaScopeControls: some View {
        HStack(spacing: 8) {
            Picker("Review scope", selection: Binding(
                get: { session.showDeltaOnly },
                set: { if $0 != session.showDeltaOnly { session.toggleDeltaScope() } }
            )) {
                Text("Delta").tag(true)
                Text("Full Scope").tag(false)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()

            if session.showDeltaOnly, let document = session.document, session.activeDeltaHunks.isEmpty {
                let tag = session.review?.followUp?.candidateTags[document.resolvedPath]
                if tag == .unchangedSinceParent || (tag == nil && session.canReloadDocument) {
                    Text("Unchanged since parent")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help("No changes since parent")
                }
            }
        }
    }

    private func approvalBanner(_ notice: ApprovalBlockNotice) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(notice.title).fontWeight(.semibold)
                let detail = Text(verbatim: notice.detail)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                ViewThatFits(in: .vertical) {
                    detail.fixedSize(horizontal: false, vertical: true)
                    ScrollView { detail }
                }
                .frame(maxHeight: 84)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Group {
                switch notice {
                case let .drifted(changed, _, _):
                    HStack(spacing: 5) {
                        if let firstOther = changed.first(where: { $0 != session.document?.resolvedPath }),
                           let index = session.candidates.firstIndex(where: { $0.resolvedPath == firstOther }) {
                            Button("Open \(URL(fileURLWithPath: firstOther).lastPathComponent)") {
                                session.selectCandidate(index)
                            }
                            .buttonStyle(.bordered)
                        }
                        if session.canReloadDocument {
                            Button("Reload (⌘R)") { session.onReloadDocument?() }
                                .disabled(session.onReloadDocument == nil)
                        }
                    }
                case .unreachable:
                    Button("Retry Approve", action: session.approveReview)
                        .disabled(!session.canApproveReview)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            Button {
                session.approvalBlockNotice = nil
            } label: {
                Image(systemName: "xmark").padding(4)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss approval notice")
        }
        .font(.system(size: 11))
        .padding(8)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var priorNoteStrip: some View {
        let unresolved = session.unresolvedPriorNotes
        let unresolvedIDs = Set(unresolved.map(\.id))
        let fileNotes = session.fileLevelPriorNotes
        let resolved = session.activePriorNotes.filter {
            $0.resolvedStartLine != nil && !unresolvedIDs.contains($0.id)
        }
        return VStack(alignment: .leading, spacing: 6) {
            if !fileNotes.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(fileNotes) { resolution in
                        HStack(alignment: .top, spacing: 6) {
                            Label("Prior file note", systemImage: "doc.text")
                                .fontWeight(.semibold)
                            Text(verbatim: resolution.note.note)
                                .textSelection(.enabled)
                        }
                        .font(.system(size: 11))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(7)
                        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
            if !unresolved.isEmpty {
                ViewThatFits(in: .vertical) {
                    unresolvedPriorNoteCards(unresolved).fixedSize(horizontal: false, vertical: true)
                    ScrollView { unresolvedPriorNoteCards(unresolved) }
                }
                .frame(maxHeight: 150)
            }
            if !resolved.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 5) {
                        ForEach(resolved) { resolution in
                            if let line = resolution.resolvedStartLine {
                                Button("Prior note · L\(line)") { session.jumpToPriorNote(resolution) }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(session.navigation == nil)
                                    .help(resolution.note.note)
                            }
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 7)
    }

    private func unresolvedPriorNoteCards(_ notes: [PriorNoteResolution]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(notes) { resolution in
                VStack(alignment: .leading, spacing: 4) {
                    Label(resolution.kind == .deleted ? "Prior note anchor deleted" : "Ambiguous prior anchor",
                          systemImage: "text.bubble")
                        .fontWeight(.semibold)
                    Text(verbatim: resolution.note.note).textSelection(.enabled)
                    if resolution.kind == .deleted {
                        let snippet = resolution.originalAnchorLines.prefix(3).joined(separator: "\n")
                        if !snippet.isEmpty {
                            Text(verbatim: snippet).monospaced().foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    } else {
                        ScrollView(.horizontal) {
                            HStack(spacing: 5) {
                                ForEach(resolution.candidateStartLines, id: \.self) { line in
                                    Button("Line \(line)") {
                                        session.selectAmbiguousPriorAnchor(noteID: resolution.id, startLine: line)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(session.navigation == nil)
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(7)
                .background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .font(.system(size: 11))
    }

    private var expiredBadge: some View {
        Text("Expired — draft preserved")
            .font(.caption)
            .foregroundStyle(.orange)
            .fixedSize()
    }

    private func headerButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).labelStyle(.iconOnly)
        }
        .buttonStyle(.plain)
        .help(title)
    }

    private func deliveryBanner(_ notice: DeliveryOutcome) -> some View {
        HStack(spacing: 8) {
            Image(systemName: notice.isRecoverableFailure ? "exclamationmark.triangle" : "checkmark.circle")
                .foregroundStyle(notice.isRecoverableFailure ? Color.orange : Color.green)
                .accessibilityHidden(true)
            Text(notice.summary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            if case let .clipboardFallback(_, payload) = notice {
                Button("Copy Payload") { session.onCopyRecoverablePayload?(payload) }
                    .controlSize(.small)
            }
            headerButton("Dismiss delivery notice", icon: "xmark") { session.deliveryNotice = nil }
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 7))
        .padding(.horizontal, 12)
        .padding(.bottom, 7)
    }

    private var hasUnplacedLineDraft: Bool {
        guard session.composerRow == nil, let draft = session.queue.draft,
              case .lines = draft.anchor else { return false }
        return session.isComposing(draft.anchor)
    }

    private var displacedNotes: some View {
        ForEach(session.displacedNotes) { note in
            HStack(spacing: 7) {
                InlineNoteBadge(note: note) { session.edit(note) }
                Label("Anchor displaced", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.bottom, 4)
        }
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
                                if session.candidates.count > 1 {
                                    Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary)
                                }
                                Text(session.candidateLabel(candidate)).lineLimit(1)
                                if let tag = session.candidateDeltaTag(for: candidate) {
                                    deltaCandidateBadge(tag)
                                }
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
            if session.candidates.count > 1 {
                Text("⇥ / ⇧⇥")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .help("Tab and Shift–Tab cycle files")
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 7)
    }

    private func deltaCandidateBadge(_ tag: DeltaCandidateTag) -> some View {
        let (title, color): (String, Color) = switch tag {
        case .requestedFix: ("Fix", .green)
        case .incidentalEdit: ("Incidental", .orange)
        case .newFile: ("New", .teal)
        case .unchangedSinceParent: ("Same", .secondary)
        }
        return Text(title)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(color.opacity(0.13), in: Capsule())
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
                VStack(spacing: 0) {
                    if session.isSearching { ReviewSearchBar(session: session) }
                    if session.usesSplitDiff {
                        SplitDiffView(session: session, navigation: navigation)
                    } else {
                        CodeDiffView(session: session, navigation: navigation)
                    }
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
