import AppKit
import GlanceCore
import Observation
import SwiftUI

private struct GlanceAppearanceKey: EnvironmentKey {
    static let defaultValue = HUDAppearanceSettings()
}

extension EnvironmentValues {
    var glanceAppearance: HUDAppearanceSettings {
        get { self[GlanceAppearanceKey.self] }
        set { self[GlanceAppearanceKey.self] = newValue }
    }
}

@MainActor
@Observable
private final class PanelContent {
    var session: HUDSession?
    var appearance = HUDAppearanceSettings()
}

private extension ThemeOverride {
    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .dark: .dark
        case .light: .light
        }
    }
}

private struct PanelRootView: View {
    let content: PanelContent

    var body: some View {
        if let session = content.session {
            ThemedHUDContainer(session: session)
                .id(ObjectIdentifier(session))
                .environment(\.glanceAppearance, content.appearance)
                .preferredColorScheme(content.appearance.theme.preferredColorScheme)
        }
    }
}

private struct ThemedHUDContainer: View {
    @Environment(\.colorScheme) private var colorScheme
    let session: HUDSession

    var body: some View {
        HUDContentView(session: session)
            .background(colorScheme == .light ? Color(red: 0.97, green: 0.97, blue: 0.98) : .clear)
    }
}

@MainActor
public final class HUDWindowController: HUDPresenting {
    private let content = PanelContent()
    private var panel: GlancePanel?
    private var effectView: NSVisualEffectView?
    private var anchor: CGRect?
    public var onCaptureSnapshot: (@MainActor (String, Data) -> Void)?
    public var onBindNote: (@MainActor (UUID, String) -> Void)?
    public var onOpenSettings: (@MainActor () -> Void)?

    public init() {}

    public var isVisible: Bool { panel?.isVisible == true }

    public func applyAppearance(_ appearance: HUDAppearanceSettings) {
        content.appearance = appearance
        updatePanelTheme()
    }

    private func updatePanelTheme() {
        guard let panel else { return }
        panel.appearance = windowAppearance
        let isDark = panel.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        effectView?.material = isDark ? .hudWindow : .windowBackground
        effectView?.layer?.borderColor = isDark
            ? NSColor.white.withAlphaComponent(0.18).cgColor
            : NSColor.black.withAlphaComponent(0.14).cgColor
    }

    private var windowAppearance: NSAppearance? {
        switch content.appearance.theme {
        case .system: nil
        case .dark: NSAppearance(named: .darkAqua)
        case .light: NSAppearance(named: .aqua)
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
        session.onCaptureSnapshot = { [weak self] key, data in
            self?.onCaptureSnapshot?(key, data)
        }
        session.onBindNote = { [weak self] id, key in
            self?.onBindNote?(id, key)
        }
        session.onOpenSettings = { [weak self] in
            self?.onOpenSettings?()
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
        panel.appearance = windowAppearance
        let effect = NSVisualEffectView()
        let isDark = panel.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        effect.material = isDark ? .hudWindow : .windowBackground
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 14
        effect.layer?.masksToBounds = true
        effect.layer?.borderColor = isDark
            ? NSColor.white.withAlphaComponent(0.18).cgColor
            : NSColor.black.withAlphaComponent(0.14).cgColor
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
        panel.handleKey = { [weak session = content.session] event in
            session?.handleKey(event) ?? false
        }
        anchor = anchorFrame ?? anchor
        panel.summon(over: anchor)
    }
}
