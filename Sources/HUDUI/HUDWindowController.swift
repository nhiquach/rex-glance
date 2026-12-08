import AppKit
import GlanceCore
import Observation
import SwiftUI

private struct GlanceAppearanceKey: EnvironmentKey {
    static let defaultValue = HUDAppearanceSettings()
}

private struct GlancePaletteKey: EnvironmentKey {
    static let defaultValue: RexThemePalette? = nil
}

extension EnvironmentValues {
    var glanceAppearance: HUDAppearanceSettings {
        get { self[GlanceAppearanceKey.self] }
        set { self[GlanceAppearanceKey.self] = newValue }
    }

    var glancePalette: RexThemePalette? {
        get { self[GlancePaletteKey.self] }
        set { self[GlancePaletteKey.self] = newValue }
    }
}

@MainActor
@Observable
private final class PanelContent {
    var session: HUDSession?
    var appearance = HUDAppearanceSettings()
    var palette: RexThemePalette?
    var resolvedIsDark = true
    var status: String?
}

private struct PanelRootView: View {
    let content: PanelContent

    var body: some View {
        if let session = content.session {
            ThemedHUDContainer(session: session)
                .id(ObjectIdentifier(session))
                .environment(\.glanceAppearance, content.appearance)
                .environment(\.glancePalette, content.palette)
                .preferredColorScheme(content.resolvedIsDark ? .dark : .light)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if let status = content.status {
                        HStack {
                            Image(systemName: "exclamationmark.circle")
                            Text(status)
                                .textSelection(.enabled)
                            Spacer()
                            Button("Close", systemImage: "xmark") { content.status = nil }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                        }
                        .font(.callout)
                        .padding(10)
                        .background(.regularMaterial)
                    }
                }
        }
    }
}

private struct ThemedHUDContainer: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.glancePalette) private var palette
    let session: HUDSession

    var body: some View {
        HUDContentView(session: session)
            .foregroundStyle(palette?.content.swiftUIColor ?? .primary)
            .tint(palette?.accent.swiftUIColor)
            .background(backdrop)
    }

    private var backdrop: Color {
        if let palette {
            return palette.canvas.swiftUIColor
        }
        return colorScheme == .light ? Color(red: 0.97, green: 0.97, blue: 0.98) : .clear
    }
}

@MainActor
public final class HUDWindowController: HUDPresenting {
    private let content = PanelContent()
    private var panel: GlancePanel?
    private var effectView: NSVisualEffectView?
    private var anchor: CGRect?
    private var parkedSessions: [UUID: HUDSession] = [:]
    private var draftsToRestore: [UUID: (draft: ParkedDraftSnapshot, snapshots: [String: Data])] = [:]
    private var inboxItems: [InboxItem] = []
    private var activeInboxID: UUID?
    private var managesReviewLifecycle = false
    public var onCaptureSnapshot: (@MainActor (String, Data) -> Void)?
    public var onBindNote: (@MainActor (UUID, String) -> Void)?
    public var onOpenSettings: (@MainActor () -> Void)?
    public var onParkReview: (@MainActor (UUID) -> Void)?
    public var onDismissLoadingReview: (@MainActor (UUID) -> Void)?
    public var onSelectInboxItem: (@MainActor (UUID) -> Void)?
    public var onJumpToOrigin: (@MainActor (UUID?) -> Void)?
    public var onReloadDocument: (@MainActor () -> Void)?
    public var onReconnectWebForward: (@MainActor () -> Void)? {
        didSet { activeSession?.onReconnectWebForward = onReconnectWebForward }
    }
    public var onValidateApprove: (@MainActor (UUID) async -> ApprovalValidationResult)? {
        didSet { activeSession?.onValidateApprove = onValidateApprove }
    }
    public var onCopyRecoverablePayload: (@MainActor (String) -> Void)?
    public var onFirstSelectableReady: (@MainActor (String, String?) -> Void)?

    public init() {}

    public var isVisible: Bool { panel?.isVisible == true }
    var activeSession: HUDSession? { content.session }
    var statusNotice: String? { content.status }

    public func applyAppearance(_ appearance: HUDAppearanceSettings) {
        content.appearance = appearance
        updatePanelTheme()
    }

    private var systemIsDark: Bool {
        NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    private func updatePanelTheme() {
        let resolved = RexThemeLoader.resolve(override: content.appearance.theme, systemIsDark: systemIsDark)
        content.resolvedIsDark = resolved.isDark
        content.palette = resolved.palette
        guard let panel else { return }
        panel.appearance = NSAppearance(named: resolved.isDark ? .darkAqua : .aqua)
        effectView?.material = resolved.isDark ? .hudWindow : .windowBackground
        if let stroke = resolved.palette?.stroke {
            effectView?.layer?.borderColor = stroke.nsColor.cgColor
        } else {
            effectView?.layer?.borderColor = resolved.isDark
                ? NSColor.white.withAlphaComponent(0.18).cgColor
                : NSColor.black.withAlphaComponent(0.14).cgColor
        }
    }

    public func showLoading(message: String, anchorFrame: CGRect?) {
        let session = startSessionIfNeeded()
        session.load(message)
        showPanel(over: anchorFrame)
    }

    public func showEmpty(title: String, detail: String, anchorFrame: CGRect?) {
        let session = startSessionIfNeeded()
        session.empty(title: title, detail: detail)
        showPanel(over: anchorFrame)
    }

    public func showError(_ message: String, anchorFrame: CGRect?) {
        let session = startSessionIfNeeded()
        if session.document != nil {
            content.status = message
        } else {
            session.fail(message)
        }
        showPanel(over: anchorFrame)
    }

    public func present(
        document: LoadedDocument,
        anchorFrame: CGRect?,
        onSelectCandidate: @escaping @Sendable (ExtractedCandidate) -> Void,
        onSubmitNotes: @escaping @Sendable ([SteeringNote], Bool) -> Void,
        onDismiss: @escaping @Sendable () -> Void
    ) {
        if content.session?.review != nil { dismiss() }
        let session = startSessionIfNeeded()
        session.onSelect = onSelectCandidate
        session.onSubmit = onSubmitNotes
        session.onDismiss = onDismiss
        session.present(document)
        showPanel(over: anchorFrame)
    }

    public func presentReview(
        document: LoadedDocument,
        review: ReviewContext,
        anchorFrame: CGRect?,
        onSelectCandidate: @escaping @Sendable (ExtractedCandidate) -> Void,
        onCompleteReview: @escaping @Sendable (ReviewDecision, [SteeringNote]) -> Void
    ) {
        let session = activateReviewSession(for: review)
        session.onSelect = onSelectCandidate
        session.onCompleteReview = onCompleteReview
        let restoring = session.document == document
        if !restoring { session.present(document) }
        if let pending = draftsToRestore.removeValue(forKey: review.reviewID) {
            session.restoreParkedDraft(pending.draft, snapshots: pending.snapshots)
        }
        showPanel(over: anchorFrame)
        if restoring { reportRestoredSelection(in: session, document: document) }
    }

    public func dismiss() {
        guard let session = content.session else { return }
        if (managesReviewLifecycle || session.review == nil), parkActiveReview() { return }
        hidePanel()
        if session.review != nil {
            session.dismissReview()
        } else {
            session.onDismiss?()
        }
    }

    @discardableResult
    public func parkActiveReview() -> Bool {
        guard let session = content.session else { return false }
        let loadingID = inboxItems.first {
            $0.id == activeInboxID && $0.kind == .reviewRequest
        }?.id
        guard let id = session.review?.reviewID ?? loadingID else { return false }
        if session.review != nil {
            parkedSessions[id] = session
        }
        hidePanel()
        onParkReview?(id)
        return true
    }

    public func hasParkedState(for reviewID: UUID) -> Bool {
        parkedSessions[reviewID] != nil
    }

    private func session(for reviewID: UUID) -> HUDSession? {
        if let session = content.session, session.review?.reviewID == reviewID { return session }
        return parkedSessions[reviewID]
    }

    public func hasParkedDraft(for reviewID: UUID) -> Bool {
        exportParkedDraft(for: reviewID)?.hasDraftOrNotes == true
    }

    public func exportParkedDraft(for reviewID: UUID) -> ParkedDraftSnapshot? {
        session(for: reviewID)?.exportParkedDraft()
    }

    public func exportActiveSnapshots(for reviewID: UUID) -> [String: Data] {
        session(for: reviewID)?.exportActiveSnapshots() ?? [:]
    }

    public func restoreParkedDraft(_ draft: ParkedDraftSnapshot, for reviewID: UUID) {
        restoreParkedDraft(draft, snapshots: [:], for: reviewID)
    }

    public func restoreParkedDraft(_ draft: ParkedDraftSnapshot, snapshots: [String: Data], for reviewID: UUID) {
        if let session = session(for: reviewID) {
            session.restoreParkedDraft(draft, snapshots: snapshots)
        } else {
            draftsToRestore[reviewID] = (draft, snapshots)
        }
    }

    public func clearParkedState(for reviewID: UUID) {
        parkedSessions.removeValue(forKey: reviewID)
        draftsToRestore.removeValue(forKey: reviewID)
        if content.session?.review?.reviewID == reviewID {
            content.session?.onCompleteReview = nil
            hidePanel()
        }
    }

    public func markReviewExpired(_ reviewID: UUID) {
        if content.session?.review?.reviewID == reviewID {
            content.session?.markReviewExpired()
            content.session?.review?.actions = []
        }
        if let parked = parkedSessions[reviewID] {
            parked.markReviewExpired()
            if parked.queue.draft == nil && parked.queue.draftText.isEmpty && parked.queue.notes.isEmpty {
                parkedSessions.removeValue(forKey: reviewID)
            }
        }
    }

    public func updateInboxItems(_ items: [InboxItem], activeID: UUID?) {
        inboxItems = items
        activeInboxID = activeID
        content.session?.inboxItems = items
        content.session?.activeInboxID = activeID
    }

    public func updateDeliveryNotice(_ outcome: DeliveryOutcome?) {
        content.session?.deliveryNotice = outcome
    }

    public func updateFollowUpContext(_ followUp: FollowUpReviewContext?, for reviewID: UUID) {
        session(for: reviewID)?.updateFollowUp(followUp)
    }

    public func updateReloadResult(_ document: LoadedDocument) {
        content.status = nil
        content.session?.applyReloadedDocument(document)
    }

    private func hidePanel() {
        content.session?.cancelApprovalValidation()
        panel?.rememberSize()
        anchor = nil
        panel?.handleKey = nil
        panel?.orderOut(nil)
        content.session = nil
        content.status = nil
        managesReviewLifecycle = false
    }

    func reviewSession(for review: ReviewContext) -> HUDSession {
        if let session = content.session, session.review?.reviewID != review.reviewID,
           session.review != nil || session.onDismiss != nil {
            dismiss()
        }
        let session = startSessionIfNeeded()
        session.review = review
        return session
    }

    private func activateReviewSession(for review: ReviewContext) -> HUDSession {
        if let current = content.session, current.review?.reviewID != review.reviewID {
            if current.review != nil {
                parkActiveReview()
            } else if current.onDismiss != nil {
                hidePanel()
                current.onDismiss?()
            }
        }
        if let parked = parkedSessions.removeValue(forKey: review.reviewID) {
            content.session = parked
        }
        let session = startSessionIfNeeded()
        bindCallbacks(to: session)
        session.onParkReview = { [weak self, weak session] _ in
            guard let self, let session, self.activeSession === session else { return }
            self.parkActiveReview()
        }
        session.review = review
        managesReviewLifecycle = true
        return session
    }

    private func startSessionIfNeeded() -> HUDSession {
        if let session = content.session { return session }
        let session = HUDSession()
        content.session = session
        bindCallbacks(to: session)
        return session
    }

    private func bindCallbacks(to session: HUDSession) {
        session.onValidateApprove = onValidateApprove
        session.onReconnectWebForward = onReconnectWebForward
        session.inboxItems = inboxItems
        session.activeInboxID = activeInboxID
        session.onCaptureSnapshot = { [weak self, weak session] key, data in
            guard let self, let session, self.activeSession === session else { return }
            self.onCaptureSnapshot?(key, data)
        }
        session.onBindNote = { [weak self, weak session] id, key in
            guard let self, let session, self.activeSession === session else { return }
            self.onBindNote?(id, key)
        }
        session.onOpenSettings = { [weak self] in
            self?.onOpenSettings?()
        }
        session.onSelectInboxItem = { [weak self] id in self?.onSelectInboxItem?(id) }
        session.onJumpToOrigin = { [weak self] id in self?.onJumpToOrigin?(id) }
        session.onReloadDocument = { [weak self] in self?.onReloadDocument?() }
        session.onCopyRecoverablePayload = { [weak self] payload in self?.onCopyRecoverablePayload?(payload) }
        session.onFirstSelectableReady = { [weak self, weak session] kind, label in
            guard let self, let session, self.content.session === session else { return }
            self.onFirstSelectableReady?(kind, label)
        }
        session.isExpanded = panel?.isExpanded ?? false
        session.onToggleExpand = { [weak self, weak session] in
            guard let self, let expanded = self.panel?.toggleExpand() else { return }
            session?.isExpanded = expanded
        }
        session.close = { [weak self, weak session] in
            guard let self, let session, self.content.session === session else { return }
            if session.review != nil && session.onCompleteReview == nil {
                self.hidePanel()
            } else {
                self.dismiss()
            }
        }
    }

    private func reportRestoredSelection(in session: HUDSession, document: LoadedDocument) {
        switch document.kind {
        case .image: session.onFirstSelectableReady?("image", nil)
        case .webURL: session.onFirstSelectableReady?("web", nil)
        case .code, .markdown, .json:
            guard let navigation = session.navigation else { return }
            let label = !(session.isFollowUpReview && session.showDeltaOnly) &&
                navigation.hunks.isEmpty && document.transportUsed == .rexTransport
                ? "Diff unavailable (file only)" : nil
            session.onFirstSelectableReady?(navigation.isDiff ? "hunk" : "line_file_only", label)
        case .binaryTooLarge, .binaryUnsupported: break
        }
    }

    private func makePanel() -> GlancePanel {
        let panel = GlancePanel()
        let resolved = RexThemeLoader.resolve(override: content.appearance.theme, systemIsDark: systemIsDark)
        content.resolvedIsDark = resolved.isDark
        content.palette = resolved.palette
        panel.appearance = NSAppearance(named: resolved.isDark ? .darkAqua : .aqua)
        let effect = NSVisualEffectView()
        effect.material = resolved.isDark ? .hudWindow : .windowBackground
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 14
        effect.layer?.masksToBounds = true
        if let stroke = resolved.palette?.stroke {
            effect.layer?.borderColor = stroke.nsColor.cgColor
        } else {
            effect.layer?.borderColor = resolved.isDark
                ? NSColor.white.withAlphaComponent(0.18).cgColor
                : NSColor.black.withAlphaComponent(0.14).cgColor
        }
        effect.layer?.borderWidth = 1 / max(1, panel.backingScaleFactor)
        effectView = effect

        let host = NSHostingView(rootView: PanelRootView(content: content))
        host.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            host.topAnchor.constraint(equalTo: effect.topAnchor),
            host.bottomAnchor.constraint(equalTo: effect.bottomAnchor)
        ])
        panel.contentView = effect
        return panel
    }

    private func showPanel(over anchorFrame: CGRect?) {
        let panel = panel ?? makePanel()
        self.panel = panel
        updatePanelTheme()
        panel.handleKey = { [weak self, weak session = content.session] event in
            guard let self, let session else { return false }
            if event.keyCode == 53, session.review == nil, self.activeInboxID != nil,
               !session.isSwitcherOpen, !session.isSearching, !session.showsInboxPopover {
                let loadingReviewID = self.inboxItems.first {
                    $0.id == self.activeInboxID && $0.kind == .reviewRequest
                }?.id
                if event.modifierFlags.contains(.shift) {
                    self.hidePanel()
                    if let loadingReviewID {
                        self.onDismissLoadingReview?(loadingReviewID)
                    }
                    return true
                }
                if self.parkActiveReview() { return true }
            }
            return session.handleKey(event)
        }
        anchor = anchorFrame ?? anchor
        panel.summon(over: anchor)
    }
}
