import AppCore
import AppKit
import Carbon
import GlanceCore
import RemoteTransport

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let coordinator: AppCoordinator
    private let socket: UnixSocketServer
    private let inboxWatcher = RexInboxWatcher()
    private var statusUpdates: Task<Void, Never>?
    private var statusItem: NSStatusItem?
    private var socketError: String?

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        socket = UnixSocketServer { [weak coordinator] request in
            guard let coordinator else { return IPCResponse(ok: false, message: "Rex Glance is shutting down.") }
            return await coordinator.handle(request)
        }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleURLEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "eye", accessibilityDescription: GlanceConstants.appName)
        item.button?.imagePosition = .imageLeading
        item.button?.toolTip = GlanceConstants.appName
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        statusItem = item
        coordinator.onInboxChange = { [weak self] count in self?.updateInboxBadge(count) }
        updateInboxBadge(coordinator.inbox.count)
        let (updates, continuation) = AsyncStream<[InboxItem]>.makeStream()
        statusUpdates = Task { [weak coordinator] in
            for await items in updates { coordinator?.updateProgramStatusItems(items) }
        }
        inboxWatcher.start { continuation.yield($0) }

        do {
            try socket.start()
        } catch {
            socketError = error.localizedDescription
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSAppleEventManager.shared().removeEventHandler(
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL)
        )
        socket.stop()
        inboxWatcher.stop()
        statusUpdates?.cancel()
        coordinator.shutdown()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if let socketError {
            menu.addItem(disabled("hud.sock unavailable — \(socketError)"))
        } else {
            menu.addItem(disabled("Ready — hud.sock active"))
        }
        let lastLatency = coordinator.lastSummonLatencyMs.map { String(format: " · Last %.2f ms", $0) } ?? ""
        menu.addItem(disabled("Warm summons: \(coordinator.warmSummonCount)\(lastLatency)"))
        menu.addItem(.separator())

        let inbox = disabled("Review Inbox (\(coordinator.inbox.count))")
        let waiting = NSMenu()
        waiting.addItem(action("Open Next Waiting Agent", #selector(openNextInboxItem(_:))))
        for item in coordinator.inbox.items {
            let entry = action("\(item.label) [\(item.status)]", #selector(openInboxItem(_:)))
            entry.representedObject = item.id
            entry.toolTip = item.question
            waiting.addItem(entry)
        }
        inbox.submenu = waiting
        inbox.isEnabled = true
        menu.addItem(inbox)

        let sockets = activeControlSockets()
        let cache = disabled("Active Transport Cache — \(sockets.count) SSH")
        if !sockets.isEmpty {
            let submenu = NSMenu()
            for socket in sockets { submenu.addItem(disabled(socket)) }
            cache.submenu = submenu
            cache.isEnabled = true
        }
        menu.addItem(cache)

        let recents = disabled("Recent Inspected Targets")
        if !coordinator.recentTargets.isEmpty {
            let submenu = NSMenu()
            for target in coordinator.recentTargets {
                let entry = action(AppCoordinator.targetLabel(target), #selector(reopen(_:)))
                entry.representedObject = target
                submenu.addItem(entry)
            }
            recents.submenu = submenu
            recents.isEnabled = true
        }
        menu.addItem(recents)
        menu.addItem(.separator())
        menu.addItem(preferencesItem())
        let quit = action("Quit Rex Glance", #selector(NSApplication.terminate(_:)), key: "q")
        quit.target = NSApp
        menu.addItem(quit)
    }

    private func preferencesItem() -> NSMenuItem {
        let autoEnter = action("Auto-press Enter on inject", #selector(toggleAutoEnter(_:)))
        autoEnter.state = coordinator.autoEnter ? .on : .off

        let limit = disabled("Max binary asset MB")
        limit.isEnabled = true
        let sizes = NSMenu()
        let current = coordinator.maxBinaryAssetMB
        let defaultSize = GlanceConstants.defaultMaxBinaryBytes / (1024 * 1024)
        for size in Set([1, 5, 10, defaultSize, 30, 50, 100, current]).sorted() {
            let item = action("\(size) MB", #selector(setBinaryLimit(_:)))
            item.tag = size
            item.state = size == current ? .on : .off
            sizes.addItem(item)
        }
        limit.submenu = sizes

        let submenu = NSMenu()
        submenu.addItem(autoEnter)
        submenu.addItem(limit)
        submenu.addItem(action("Copy Lua snippet", #selector(copyLua(_:))))
        let preferences = disabled("Preferences")
        preferences.isEnabled = true
        preferences.submenu = submenu
        return preferences
    }

    private func activeControlSockets() -> [String] {
        let directory = GlanceConstants.cacheDirectory
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        )) ?? []
        return entries.compactMap { url in
            guard url.lastPathComponent.hasPrefix("ssh-"),
                  let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeSocket else { return nil }
            return url.lastPathComponent
        }.sorted()
    }

    private func action(_ title: String, _ selector: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = self
        return item
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @objc private func handleURLEvent(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        guard let rawURL = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: rawURL), let target = GlanceURLParser.parse(url) else {
            coordinator.showError("Invalid Rex Glance URL.")
            return
        }
        coordinator.open(target)
    }

    @objc private func reopen(_ item: NSMenuItem) {
        guard let target = item.representedObject as? GlanceTarget else { return }
        coordinator.open(target)
    }

    private func updateInboxBadge(_ count: Int) {
        statusItem?.button?.title = count > 0 ? " \(count)" : ""
    }

    @objc private func openNextInboxItem(_ item: NSMenuItem) {
        coordinator.openNextInboxItem()
    }

    @objc private func openInboxItem(_ item: NSMenuItem) {
        guard let id = item.representedObject as? UUID else { return }
        coordinator.openInboxItem(id: id)
    }

    @objc private func toggleAutoEnter(_ item: NSMenuItem) {
        coordinator.autoEnter.toggle()
    }

    @objc private func setBinaryLimit(_ item: NSMenuItem) {
        coordinator.maxBinaryAssetMB = item.tag
    }

    @objc private func copyLua(_ item: NSMenuItem) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString("""
        local glance = require("glance")
        glance.setup({
          key = "cmd+g",
          diff_key = "shift+cmd+g",
          inbox_key = "ctrl+cmd+g",
        })
        """, forType: .string)
    }
}
