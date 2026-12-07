import AppCore
import AppKit
import Carbon
import GlanceCore
import HUDUI
import Observation
import RemoteTransport
import SwiftUI
import WebKit

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let model: SettingsModel
    private lazy var window: NSWindow = {
        let size = NSSize(width: 500, height: 440)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable],
            backing: .buffered, defer: false
        )
        window.title = "Rex Glance Settings"
        window.isReleasedWhenClosed = false
        // Float above the HUD panel so Settings is immediately usable and shows live HUD appearance changes.
        window.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: SettingsView(model: model))
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(size)
        window.delegate = self
        return window
    }()

    init(coordinator: AppCoordinator, onRecordingChange: @escaping @MainActor (Bool) -> Void) {
        let model = SettingsModel(coordinator: coordinator, onRecordingChange: onRecordingChange)
        self.model = model
        super.init()
        coordinator.onSettingsChange = { [weak model] in model?.syncAppearance() }
    }

    func show() {
        model.refreshSockets()
        NSApp.activate()
        if !window.isVisible { window.center() }
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
    }

    func updateHotkeyStatus(error: String?) {
        model.updateHotkeyStatus(error: error)
    }

    func windowDidResignKey(_ notification: Notification) {
        model.stopRecording()
    }

    func windowWillClose(_ notification: Notification) {
        model.stopRecording()
    }
}

@MainActor
@Observable
private final class SettingsModel {
    private let coordinator: AppCoordinator
    private let onRecordingChange: @MainActor (Bool) -> Void
    private var monitorToken: LocalEventMonitorToken?
    private var socketRefreshTask: Task<Void, Never>?

    private(set) var appearance: HUDAppearanceSettings
    private(set) var hotkey: HotkeySpec
    private(set) var hotkeyError: String?
    private(set) var recordingError: String?
    private(set) var isRecording = false
    private(set) var copied = false
    private(set) var clearingWebData = false
    private(set) var clearedWebData = false
    private(set) var socketNames: [String] = []
    private(set) var resettingSockets = false
    private(set) var socketError: String?

    var autoEnter: Bool {
        didSet { coordinator.autoEnter = autoEnter }
    }

    var maxBinaryAssetMB: Int {
        didSet { coordinator.maxBinaryAssetMB = maxBinaryAssetMB }
    }

    init(coordinator: AppCoordinator, onRecordingChange: @escaping @MainActor (Bool) -> Void) {
        self.coordinator = coordinator
        self.onRecordingChange = onRecordingChange
        appearance = coordinator.appearance
        hotkey = coordinator.inboxHotkey
        autoEnter = coordinator.autoEnter
        maxBinaryAssetMB = min(coordinator.maxBinaryAssetMB, 100)
    }

    func syncAppearance() {
        appearance = coordinator.appearance
    }

    func updateAppearance<Value>(_ path: WritableKeyPath<HUDAppearanceSettings, Value>, to value: Value) {
        coordinator.appearance[keyPath: path] = value
    }

    func updateHotkeyStatus(error: String?) {
        hotkey = coordinator.inboxHotkey
        hotkeyError = error
    }

    func setHotkeyEnabled(_ enabled: Bool) {
        var spec = hotkey
        spec.enabled = enabled
        coordinator.inboxHotkey = spec
    }

    func resetShortcut() {
        var spec = HotkeySpec.defaultInboxHotkey
        spec.enabled = hotkey.enabled
        coordinator.inboxHotkey = spec
        stopRecording()
    }

    func startRecording() {
        guard !isRecording else { return }
        let raw = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            self.record(event)
            return nil
        }
        guard let token = LocalEventMonitorToken(token: raw) else {
            recordingError = "Could not start shortcut recording."
            return
        }
        monitorToken = token
        isRecording = true
        recordingError = nil
        onRecordingChange(true)
    }

    func stopRecording() {
        monitorToken?.invalidate()
        monitorToken = nil
        recordingError = nil
        guard isRecording else { return }
        isRecording = false
        onRecordingChange(false)
    }

    private func record(_ event: NSEvent) {
        guard !event.isARepeat else { return }
        if event.keyCode == kVK_Escape {
            stopRecording()
            return
        }
        let flags = event.modifierFlags
        var modifiers: UInt32 = 0
        if flags.contains(.command) { modifiers |= HotkeySpec.commandModifier }
        if flags.contains(.control) { modifiers |= HotkeySpec.controlModifier }
        if flags.contains(.option) { modifiers |= HotkeySpec.optionModifier }
        if flags.contains(.shift) { modifiers |= HotkeySpec.shiftModifier }
        let spec = HotkeySpec(keyCode: UInt32(event.keyCode), modifiers: modifiers, enabled: hotkey.enabled)
        guard spec.hasRequiredModifier else {
            recordingError = "Include Command, Control, or Option."
            return
        }
        coordinator.inboxHotkey = spec
        stopRecording()
    }

    func copyLuaSnippet() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        copied = pasteboard.setString("""
        local glance = require("glance")
        glance.setup({
          key = "cmd+g",
          diff_key = "shift+cmd+g",
          inbox_key = "ctrl+cmd+g",
        })
        """, forType: .string)
    }

    func clearWebPreviewData() async {
        guard !clearingWebData else { return }
        clearingWebData = true
        await WKWebsiteDataStore.default().removeData(
            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast
        )
        clearingWebData = false
        clearedWebData = true
    }

    func clearCopyFeedback() async {
        guard copied else { return }
        do {
            try await Task.sleep(for: .seconds(2))
            copied = false
        } catch {}
    }

    func clearWebDataFeedback() async {
        guard clearedWebData else { return }
        do {
            try await Task.sleep(for: .seconds(2))
            clearedWebData = false
        } catch {}
    }

    func refreshSockets() {
        socketError = nil
        socketRefreshTask?.cancel()
        socketRefreshTask = Task { [weak self] in
            let names = await SSHControlMasterAdapter.loadControlSocketNames()
            guard !Task.isCancelled, let self else { return }
            self.socketNames = names
        }
    }

    func resetSockets() async {
        guard !resettingSockets else { return }
        resettingSockets = true
        defer { resettingSockets = false }
        do {
            try await SSHControlMasterAdapter.resetControlSockets()
            socketNames = await SSHControlMasterAdapter.loadControlSocketNames()
            socketError = nil
        } catch {
            socketNames = await SSHControlMasterAdapter.loadControlSocketNames()
            socketError = "Could not reset SSH sockets. \(error.localizedDescription)"
        }
    }
}

private struct SettingsView: View {
    @Bindable var model: SettingsModel

    private static let fontFamilies = [
        HUDAppearanceSettings.matchRexFontFamily,
        HUDAppearanceSettings.systemFontFamily,
    ] + NSFontManager.shared.availableFontFamilies.filter { family in
        (NSFontManager.shared.availableMembers(ofFontFamily: family) ?? []).contains { member in
            guard let name = member.first as? String else { return false }
            return NSFont(name: name, size: 12)?.isFixedPitch == true
        }
    }.sorted()

    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") {
                Form {
                    Section("Review Inbox") {
                        Toggle("Global Review Inbox Hotkey", isOn: Binding(
                            get: { model.hotkey.enabled }, set: { model.setHotkeyEnabled($0) }
                        ))
                        .disabled(model.isRecording)
                        LabeledContent("Shortcut") {
                            Text(model.hotkey.displayString)
                        }
                        HStack {
                            Button(model.isRecording ? "Cancel Recording" : "Record Shortcut…") {
                                if model.isRecording { model.stopRecording() } else { model.startRecording() }
                            }
                            Button("Reset to \(HotkeySpec.defaultInboxHotkey.displayString)", action: model.resetShortcut)
                        }
                        if model.isRecording {
                            Text("Press your shortcut or Esc to cancel.")
                                .foregroundStyle(.secondary)
                        }
                        if let error = model.recordingError ?? (model.isRecording ? nil : model.hotkeyError) {
                            Text(error).foregroundStyle(.red)
                        } else if model.hotkey.enabled, !model.isRecording {
                            Text("Global shortcut registered.").foregroundStyle(.secondary)
                        }
                    }
                    Section("Rex and Web Preview") {
                        Toggle("Auto-press Enter after injecting notes", isOn: $model.autoEnter)
                        HStack {
                            Button("Copy Rex Lua Snippet", action: model.copyLuaSnippet)
                            if model.copied { Text("Copied!").foregroundStyle(.secondary) }
                        }
                        .disabled(model.copied)
                        .task(id: model.copied) { await model.clearCopyFeedback() }
                        HStack {
                            Button("Clear Web Preview Data") { Task { await model.clearWebPreviewData() } }
                            if model.clearedWebData { Text("Cleared!").foregroundStyle(.secondary) }
                        }
                        .disabled(model.clearingWebData || model.clearedWebData)
                        .task(id: model.clearedWebData) { await model.clearWebDataFeedback() }
                    }
                }
                .formStyle(.grouped)
                .onDisappear { model.stopRecording() }
            }
            Tab("Appearance", systemImage: "textformat") {
                Form {
                    Picker("Theme", selection: appearanceBinding(\.theme)) {
                        ForEach(ThemeOverride.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    if let rexPalette = resolvedTheme.palette {
                        Text("Inheriting Rex theme: \(rexPalette.name)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Section("Code") {
                        Picker("Code Font", selection: appearanceBinding(\.fontFamily)) {
                            ForEach(Self.fontFamilies, id: \.self) { Text($0).tag($0) }
                            if !Self.fontFamilies.contains(model.appearance.fontFamily) {
                                Text(model.appearance.fontFamily).tag(model.appearance.fontFamily)
                            }
                        }
                        if model.appearance.fontFamily == HUDAppearanceSettings.matchRexFontFamily {
                            Text("Inheriting Rex font: \(RexThemeLoader.resolveFontFamily(model.appearance.fontFamily))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        let size = appearanceBinding(\.fontSize)
                        LabeledContent("Font Size") {
                            Slider(value: size, in: HUDAppearanceSettings.fontSizeRange, step: 1) { Text("Font Size") }
                                .labelsHidden()
                            Stepper(value: size, in: HUDAppearanceSettings.fontSizeRange, step: 1) {
                                Text("\(model.appearance.fontSize.formatted()) pt").monospacedDigit()
                            }
                            .fixedSize()
                        }
                        Text(verbatim: "let review = inbox.next()")
                            .font(previewFont)
                            .foregroundStyle(resolvedTheme.palette?.content.swiftUIColor ?? .primary)
                            .environment(\.colorScheme, previewColorScheme)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(previewBackground, in: RoundedRectangle(cornerRadius: 6))
                            .overlay {
                                RoundedRectangle(cornerRadius: 6)
                                    .strokeBorder(resolvedTheme.palette?.stroke.swiftUIColor ?? .clear, lineWidth: 1)
                            }
                    }
                    Section("Diffs") {
                        Stepper(value: appearanceBinding(\.diffContextLines), in: HUDAppearanceSettings.diffContextRange) {
                            LabeledContent("Default Diff Context Lines", value: "\(model.appearance.diffContextLines)")
                        }
                    }
                }
                .formStyle(.grouped)
            }
            Tab("Transport", systemImage: "network") {
                Form {
                    LabeledContent("Max Binary Asset Size") {
                        Slider(
                            value: Binding(
                                get: { Double(model.maxBinaryAssetMB) },
                                set: { model.maxBinaryAssetMB = Int($0) }
                            ), in: 1...100, step: 1
                        ) { Text("Max Binary Asset Size") }
                        .labelsHidden()
                        Text("\(model.maxBinaryAssetMB) MB")
                            .monospacedDigit()
                            .frame(minWidth: 54, alignment: .trailing)
                    }
                    Section("Active SSH ControlMaster Sockets") {
                        if model.socketNames.isEmpty {
                            Text("No SSH control sockets.").foregroundStyle(.secondary)
                        }
                        ForEach(model.socketNames, id: \.self) { name in
                            Text(verbatim: name).font(.caption.monospaced()).textSelection(.enabled)
                        }
                        HStack {
                            Button("Refresh", action: model.refreshSockets)
                            Button("Reset Sockets") { Task { await model.resetSockets() } }
                                .disabled(model.socketNames.isEmpty)
                        }
                        .disabled(model.resettingSockets)
                        if let error = model.socketError {
                            Text(error).foregroundStyle(.red)
                        }
                    }
                }
                .formStyle(.grouped)
            }
        }
        .padding(12)
    }

    @Environment(\.colorScheme) private var colorScheme

    private var resolvedTheme: (isDark: Bool, palette: RexThemePalette?) {
        RexThemeLoader.resolve(override: model.appearance.theme, systemIsDark: colorScheme == .dark)
    }

    private var previewColorScheme: ColorScheme {
        resolvedTheme.isDark ? .dark : .light
    }

    private var previewBackground: Color {
        if let palette = resolvedTheme.palette {
            return palette.terminalBackground.swiftUIColor
        }
        return previewColorScheme == .dark ? Color(white: 0.16) : Color(white: 0.94)
    }

    private var previewFont: Font {
        RexThemeLoader.swiftUIFont(family: model.appearance.fontFamily, size: model.appearance.fontSize)
    }

    private func appearanceBinding<Value>(_ path: WritableKeyPath<HUDAppearanceSettings, Value>) -> Binding<Value> {
        Binding(get: { model.appearance[keyPath: path] }, set: { model.updateAppearance(path, to: $0) })
    }
}
