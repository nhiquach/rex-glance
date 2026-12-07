import AppKit
import GlanceCore
import Observation
import SwiftUI

@MainActor
@Observable
private final class PanelContent {
    var session: HUDSession?
}

private struct PanelRootView: View {
    let content: PanelContent

    var body: some View {
        if let session = content.session {
            HUDContentView(session: session)
                .id(ObjectIdentifier(session))
        }
    }
}

@MainActor
public final class HUDWindowController: HUDPresenting {
    private let content = PanelContent()
    private var panel: GlancePanel?
    private var anchor: CGRect?
    public var onCaptureSnapshot: (@MainActor (String, Data) -> Void)?

    public init() {}

    public var isVisible: Bool { panel?.isVisible == true }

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
        session.fail(message)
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
        let session = reviewSession(for: review)
        session.onSelect = onSelectCandidate
        session.onCompleteReview = onCompleteReview
        session.present(document)
        showPanel(over: anchorFrame)
    }

    public func dismiss() {
        guard let session = content.session else { return }
        anchor = nil
        panel?.handleKey = nil
        panel?.orderOut(nil)
        content.session = nil
        if session.review != nil {
            session.dismissReview()
        } else {
            session.onDismiss?()
        }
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

    private func startSessionIfNeeded() -> HUDSession {
        if let session = content.session { return session }
        let session = HUDSession()
        session.onCaptureSnapshot = { [weak self] path, data in
            self?.onCaptureSnapshot?(path, data)
        }
        session.close = { [weak self, weak session] in
            guard let self, let session, self.content.session === session else { return }
            self.dismiss()
        }
        content.session = session
        return session
    }

    private func makePanel() -> GlancePanel {
        let panel = GlancePanel()
        let effect = NSVisualEffectView()
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 14
        effect.layer?.masksToBounds = true
        effect.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.48).cgColor
        effect.layer?.borderWidth = 1 / max(1, panel.backingScaleFactor)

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
        panel.handleKey = { [weak session = content.session] event in
            session?.handleKey(event) ?? false
        }
        anchor = anchorFrame ?? anchor
        panel.summon(over: anchor)
    }
}
