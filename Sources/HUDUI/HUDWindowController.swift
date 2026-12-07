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
    public var onCaptureSnapshot: (@MainActor (String, Data) -> Void)?
    public var onBindNote: (@MainActor (UUID, String) -> Void)?
    public var onOpenSettings: (@MainActor () -> Void)?

    public init() {}

    public var isVisible: Bool { panel?.isVisible == true }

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
        panel?.rememberSize()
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
        session.isExpanded = panel?.isExpanded ?? false
        session.onToggleExpand = { [weak self, weak session] in
            guard let self, let expanded = self.panel?.toggleExpand() else { return }
            session?.isExpanded = expanded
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
        panel.handleKey = { [weak session = content.session] event in
            session?.handleKey(event) ?? false
        }
        anchor = anchorFrame ?? anchor
        panel.summon(over: anchor)
    }
}
