import AppKit
import ApplicationServices

public enum WindowPositioner {
    public static func appKitFrame(fromTopLeft frame: CGRect, primaryScreenTop: CGFloat) -> CGRect {
        CGRect(x: frame.minX, y: primaryScreenTop - frame.maxY, width: frame.width, height: frame.height)
    }

    @MainActor
    public static func anchorFrame() -> CGRect? {
        guard let primaryScreenTop = NSScreen.screens.first?.frame.maxY else { return nil }
        let frontmost = NSWorkspace.shared.frontmostApplication
        if let frontmost, frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier,
           let frame = focusedWindow(of: frontmost.processIdentifier) {
            return appKitFrame(fromTopLeft: frame, primaryScreenTop: primaryScreenTop)
        }

        guard let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return nil }

        let terminals = Set(NSWorkspace.shared.runningApplications.compactMap { app -> pid_t? in
            let identifiers = ["rex", "terminal", "ghostty", "iterm2", "alacritty", "wezterm"]
            let bundleID = app.bundleIdentifier?.lowercased().split(separator: ".").last
            let name = app.localizedName?.lowercased()
            return identifiers.contains { $0 == bundleID.map(String.init) || $0 == name }
                ? app.processIdentifier : nil
        })

        var terminalFrame: CGRect?
        for window in windows {
            guard window[kCGWindowLayer as String] as? Int == 0,
                  let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                  pid != ProcessInfo.processInfo.processIdentifier,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), !rect.isEmpty else { continue }
            let frame = appKitFrame(fromTopLeft: rect, primaryScreenTop: primaryScreenTop)
            if pid == frontmost?.processIdentifier { return frame }
            if terminalFrame == nil, terminals.contains(pid) { terminalFrame = frame }
        }
        return terminalFrame
    }

    private static func focusedWindow(of pid: pid_t) -> CGRect? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.01)
        var reference: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &reference) == .success,
              let reference, CFGetTypeID(reference) == AXUIElementGetTypeID() else { return nil }

        let window = reference as! AXUIElement
        AXUIElementSetMessagingTimeout(window, 0.01)
        var position = CGPoint.zero
        var size = CGSize.zero
        guard read(kAXPositionAttribute, from: window, type: .cgPoint, into: &position),
              read(kAXSizeAttribute, from: window, type: .cgSize, into: &size),
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: position, size: size)
    }

    private static func read<T>(_ attribute: String, from element: AXUIElement, type: AXValueType, into value: inout T) -> Bool {
        var reference: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &reference) == .success,
              let reference, CFGetTypeID(reference) == AXValueGetTypeID() else { return false }
        return withUnsafeMutablePointer(to: &value) {
            AXValueGetValue(reference as! AXValue, type, $0)
        }
    }
}
