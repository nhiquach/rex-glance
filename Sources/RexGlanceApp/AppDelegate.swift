import AppCore
import AppKit
import Carbon
import GlanceCore
import RemoteTransport

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let coordinator: AppCoordinator
    private let socket: UnixSocketServer
    private let hotkeyManager = GlobalHotkeyManager()
    private var hotkeyError: String?
    private var recordingShortcut = false
    private lazy var settingsController = SettingsWindowController(coordinator: coordinator) { [weak self] recording in
        guard let self else { return }
        recordingShortcut = recording
        if recording {
            hotkeyManager.unregister()
        } else {
            registerInboxHotkey(coordinator.inboxHotkey)
        }
    }
    private let inboxWatcher = RexInboxWatcher()
    private var statusUpdates: Task<Void, Never>?
    private var socketScanTask: Task<Void, Never>?
    private var cachedSocketNames: [String] = []
    private var cachedForwardLabels: [String] = []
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
        coordinator.onHotkeyChange = { [weak self] spec in self?.registerInboxHotkey(spec) }
        coordinator.onOpenSettings = { [weak self] in self?.settingsController.show() }
        registerInboxHotkey(coordinator.inboxHotkey)
        refreshCachedSockets()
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
        hotkeyManager.unregister()
        socket.stop()
        inboxWatcher.stop()
        statusUpdates?.cancel()
        socketScanTask?.cancel()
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
        let shortcut = coordinator.inboxHotkey
        let shortcutHint = shortcut.enabled && hotkeyError == nil && !recordingShortcut ? " (\(shortcut.displayString))" : ""
        waiting.addItem(action("Open Next Waiting Agent" + shortcutHint, #selector(openNextInboxItem(_:))))
        for item in coordinator.inbox.items {
            let entry = action("\(item.label) [\(item.status)]", #selector(openInboxItem(_:)))
            entry.representedObject = item.id
            entry.toolTip = item.question
            waiting.addItem(entry)
        }
        inbox.submenu = waiting
        inbox.isEnabled = true
        menu.addItem(inbox)

        let cache = disabled("")
        updateTransportCacheItem(cache)
        menu.addItem(cache)
        refreshCachedSockets(updating: cache)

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
        menu.addItem(action("Settings…", #selector(showSettings(_:)), key: ","))
        let quit = action("Quit Rex Glance", #selector(NSApplication.terminate(_:)), key: "q")
        quit.target = NSApp
        menu.addItem(quit)
    }

    private func registerInboxHotkey(_ spec: HotkeySpec) {
        guard !recordingShortcut else { return }
        hotkeyError = hotkeyManager.register(spec) { [weak coordinator] in
            coordinator?.openNextInboxItem()
        }
        settingsController.updateHotkeyStatus(error: hotkeyError)
    }

    private func updateTransportCacheItem(_ item: NSMenuItem) {
        let sockets = cachedSocketNames
        let forwards = cachedForwardLabels
        var title = "Active Transport Cache — \(sockets.count) SSH"
        if !forwards.isEmpty {
            let label = forwards.count == 1 ? "web forward" : "web forwards"
            title += " · \(forwards.count) \(label)"
        }
        item.title = title
        let labels = sockets + forwards
        if labels.isEmpty {
            item.submenu = nil
            item.isEnabled = false
        } else {
            let submenu = NSMenu()
            for label in labels { submenu.addItem(disabled(label)) }
            item.submenu = submenu
            item.isEnabled = true
        }
    }

    private func refreshCachedSockets(updating item: NSMenuItem? = nil) {
        socketScanTask?.cancel()
        socketScanTask = Task { [weak self, coordinator, weak item] in
            async let sockets = SSHControlMasterAdapter.loadControlSocketNames()
            async let forwards = coordinator.activeForwardLabels()
            let (names, labels) = await (sockets, forwards)
            guard !Task.isCancelled, let self else { return }
            guard names != cachedSocketNames || labels != cachedForwardLabels else { return }
            self.cachedSocketNames = names
            self.cachedForwardLabels = labels
            if let item { updateTransportCacheItem(item) }
        }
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

    @objc private func showSettings(_ item: NSMenuItem) {
        settingsController.show()
    }
}
