import AppKit
import QuartzCore

@MainActor
final class GlancePanel: NSPanel {
    static let defaultSize = CGSize(width: 880, height: 560)
    var handleKey: ((NSEvent) -> Bool)?
    private(set) var isExpanded = false
    private var preferredSize = GlancePanel.defaultSize
    private var sizeBeforeExpand: CGSize?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: NSRect(origin: .zero, size: Self.defaultSize),
                   styleMask: [.nonactivatingPanel, .borderless, .resizable, .fullSizeContentView],
                   backing: .buffered, defer: false)
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .none
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovable = true
        minSize = NSSize(width: 620, height: 380)
        setAccessibilityLabel("Rex Glance")
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, handleKey?(event) == true { return }
        super.sendEvent(event)
    }

    func rememberSize() {
        guard isVisible else { return }
        preferredSize = frame.size
    }

    @discardableResult
    func toggleExpand() -> Bool {
        guard let screen = self.screen ?? NSScreen.main else { return isExpanded }
        let visible = screen.visibleFrame.insetBy(dx: 28, dy: 28)
        let targetFrame: CGRect
        if isExpanded {
            let restore = sizeBeforeExpand ?? Self.defaultSize
            let width = min(max(restore.width, minSize.width), visible.width)
            let height = min(max(restore.height, minSize.height), visible.height)
            let x = min(max(frame.midX - width / 2, visible.minX), visible.maxX - width)
            let y = min(max(frame.midY - height / 2, visible.minY), visible.maxY - height)
            targetFrame = CGRect(x: x.rounded(), y: y.rounded(), width: width.rounded(), height: height.rounded())
            isExpanded = false
            preferredSize = targetFrame.size
        } else {
            sizeBeforeExpand = frame.size
            targetFrame = visible
            isExpanded = true
            preferredSize = visible.size
        }
        setFrame(targetFrame, display: true, animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        return isExpanded
    }

    func summon(over anchor: CGRect?) {
        if !isVisible, let frame = Self.position(over: anchor, preferredSize: preferredSize) {
            setFrame(frame, display: false)
        }
        guard !isVisible else { return }
        let animate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        alphaValue = animate ? 0 : 1
        makeKeyAndOrderFront(nil)
        guard animate else { return }
        let spring = CASpringAnimation(keyPath: "transform.scale")
        spring.fromValue = 0.97
        spring.toValue = 1
        spring.mass = 0.75
        spring.stiffness = 660
        spring.damping = 28
        spring.duration = 0.14
        contentView?.layer?.add(spring, forKey: "glanceEntrance")
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.14
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 1
        }
    }

    private static func position(over anchor: CGRect?, preferredSize: CGSize) -> CGRect? {
        let screens = NSScreen.screens
        let mouse = NSEvent.mouseLocation
        let underMouse = screens.first { $0.frame.contains(mouse) }
        let anchorScreen = anchor.flatMap { anchor in
            screens.max { first, second in
                area(first.frame.intersection(anchor)) < area(second.frame.intersection(anchor))
            }.flatMap { area($0.frame.intersection(anchor)) > 0 ? $0 : nil }
        }
        guard let screen = anchorScreen ?? underMouse ?? NSScreen.main else { return nil }
        let visible = screen.visibleFrame.insetBy(dx: 12, dy: 12)
        let center = anchorScreen == nil ? visible : anchor ?? visible
        let width = min(preferredSize.width, visible.width)
        let height = min(preferredSize.height, visible.height)
        let x = min(max(center.midX - width / 2, visible.minX), visible.maxX - width)
        let y = min(max(center.midY - height / 2, visible.minY), visible.maxY - height)
        return CGRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
    }

    private static func area(_ rect: CGRect) -> CGFloat {
        rect.isNull ? 0 : rect.width * rect.height
    }
}
