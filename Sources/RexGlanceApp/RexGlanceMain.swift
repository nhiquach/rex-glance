import AppKit

@main
struct RexGlanceMain {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate(coordinator: AppWiring.makeCoordinator())
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
