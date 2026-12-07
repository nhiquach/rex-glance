import AppCore
import Darwin
import Foundation
import GlanceCore
import HUDUI
import RemoteTransport

enum SettingsTests {
    static func register(_ runner: TestRunner) {
        runner.test("settings", "Appearance normalizes input and round-trips through JSON") {
            let small = HUDAppearanceSettings(fontFamily: " \n", fontSize: 1, diffContextLines: -2)
            try expectEqual(small.fontFamily, HUDAppearanceSettings.matchRexFontFamily)
            try expectEqual(small.fontSize, 10)
            try expectEqual(small.diffContextLines, 1)
            let large = HUDAppearanceSettings(fontFamily: "Menlo", fontSize: 21, theme: .dark, diffContextLines: 26)
            try expectEqual(large.fontSize, 20)
            try expectEqual(large.diffContextLines, 15)
            try expectEqual(HUDAppearanceSettings.clampFontSize(.nan), HUDAppearanceSettings.defaultFontSize)
            try expectEqual(HUDAppearanceSettings.clampFontSize(.infinity), HUDAppearanceSettings.defaultFontSize)
            try expectEqual(JSONDecoder().decode(HUDAppearanceSettings.self, from: JSONEncoder().encode(large)), large)
        }

        runner.test("settings", "Shortcut validation, symbols, and persistence format") {
            let defaultHotkey = HotkeySpec.defaultInboxHotkey
            try expect(defaultHotkey.enabled)
            try expect(defaultHotkey.hasRequiredModifier)
            try expectEqual(defaultHotkey.displayString, "⌃⌥G")
            let custom = HotkeySpec(keyCode: 40, modifiers: HotkeySpec.commandModifier | HotkeySpec.shiftModifier, enabled: false)
            try expect(custom.hasRequiredModifier)
            try expectEqual(custom.displayString, "⌘⇧K")
            try expectEqual(JSONDecoder().decode(HotkeySpec.self, from: JSONEncoder().encode(custom)), custom)
            try expect(!HotkeySpec(keyCode: 5, modifiers: 0).hasRequiredModifier)
            try expect(!HotkeySpec(keyCode: 5, modifiers: HotkeySpec.shiftModifier).hasRequiredModifier)
            try expect(HotkeySpec(keyCode: 5, modifiers: HotkeySpec.controlModifier).hasRequiredModifier)
            try expect(HotkeySpec(keyCode: 5, modifiers: HotkeySpec.optionModifier).hasRequiredModifier)
            try expectEqual(HotkeySpec(keyCode: 123, modifiers: HotkeySpec.optionModifier).displayString, "⌥←")
        }

        runner.test("settings", "Coordinator persists settings and applies appearance on initialize and change") {
            try await testPersistence()
        }

        runner.test("settings", "Coordinator supplies a default diff context and preserves explicit overrides") {
            try await testFetchSettings()
        }

        runner.test("settings", "Local and SSH adapters honor diff context for regular and branch diffs") {
            let directory = try makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let file = directory.appendingPathComponent("context.swift")
            var lines = (1...35).map { "let line\($0) = \($0)" }
            try Data(lines.joined(separator: "\n").appending("\n").utf8).write(to: file)
            try await git(["init", "-q"], in: directory)
            try await git(["add", "--", file.lastPathComponent], in: directory)
            try await git([
                "-c", "user.name=Glance Tests", "-c", "user.email=glance@example.test",
                "-c", "commit.gpgsign=false", "commit", "-qm", "Fixture"
            ], in: directory)
            lines[17] = "let line18 = 0"
            try Data(lines.joined(separator: "\n").appending("\n").utf8).write(to: file)

            let ssh = directory.appendingPathComponent("mock-ssh")
            let fixture = """
            #!/bin/sh
            for script do :; done
            exec /bin/sh -c "$script"
            """
            try Data(fixture.utf8).write(to: ssh)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ssh.path)

            let sources: [(String?, any RemoteSource)] = [
                (nil, LocalAdapter()),
                ("example.test", SSHControlMasterAdapter(executable: ssh.path)),
            ]
            for (server, source) in sources {
                for base: String? in [nil, "HEAD"] {
                    let defaultLines = base == nil ? 11 : 7
                    let cases: [(context: Int?, count: Int)] = [(nil, defaultLines), (1, 3), (8, 17), (0, 3), (99, 31)]
                    for (context, count) in cases {
                        let document = try await source.fetch(target: GlanceTarget(
                            server: server, path: file.path, mode: .diff, diffBaseRef: base, diffContextLines: context
                        ))
                        try expectEqual(document.diffHunks.count, 1)
                        try expectEqual(
                            document.diffHunks.first?.oldCount, count,
                            "\(source.kind), base \(base ?? "nil"), context \(String(describing: context))"
                        )
                        try expectEqual(document.diffHunks.first?.newCount, count)
                    }
                }
            }
        }

        runner.test("settings", "Socket reset removes stale managed SSH sockets only and leaves live or unrelated sockets untouched") {
            let directory = try makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let staleA = "ssh-0123456789abcdef0123456789abcdef01234567"
            let staleB = "ssh-fedcba9876543210fedcba9876543210fedcba98"
            let liveManaged = "ssh-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
            let unrelatedLive = "ssh-unrelated"
            for name in [staleA, staleB, "hud.sock", "other.sock"] {
                try makeStaleSocket(at: directory.appendingPathComponent(name))
            }
            let liveManagedFD = try makeListeningSocket(at: directory.appendingPathComponent(liveManaged))
            defer { close(liveManagedFD) }
            let unrelatedLiveFD = try makeListeningSocket(at: directory.appendingPathComponent(unrelatedLive))
            defer { close(unrelatedLiveFD) }

            let plainFile = directory.appendingPathComponent("ssh-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
            let link = directory.appendingPathComponent("ssh-cccccccccccccccccccccccccccccccccccccccc")
            let nested = directory.appendingPathComponent("ssh-nested", isDirectory: true)
            try Data("keep".utf8).write(to: plainFile)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory.appendingPathComponent("hud.sock"))
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
            let nestedSocket = nested.appendingPathComponent(staleA)
            try makeStaleSocket(at: nestedSocket)

            let expectedBefore = [staleA, liveManaged, staleB].sorted()
            try expectEqual(SSHControlMasterAdapter.controlSocketNames(in: directory), expectedBefore)
            try expectEqual(await SSHControlMasterAdapter.loadControlSocketNames(in: directory), expectedBefore)
            try await SSHControlMasterAdapter.resetControlSockets(in: directory)
            try await SSHControlMasterAdapter.resetControlSockets(in: directory)
            // Live managed socket remains because it is actively listening; stale ones are removed.
            try expectEqual(SSHControlMasterAdapter.controlSocketNames(in: directory), [liveManaged])
            for name in [staleA, staleB] {
                try expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path))
            }
            for path in [
                directory.appendingPathComponent(liveManaged),
                directory.appendingPathComponent(unrelatedLive),
                directory.appendingPathComponent("hud.sock"),
                directory.appendingPathComponent("other.sock"),
                nestedSocket,
            ] {
                let type = try FileManager.default.attributesOfItem(atPath: path.path)[.type] as? FileAttributeType
                try expectEqual(type, .typeSocket)
            }
            try expectEqual(Data(contentsOf: plainFile), Data("keep".utf8))
            let linkType = try FileManager.default.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType
            try expectEqual(linkType, .typeSymbolicLink)
        }

        runner.test("settings", "LocalEventMonitorToken removes monitor automatically on teardown") {
            var removedCount = 0
            do {
                let token = LocalEventMonitorToken(token: NSObject()) { _ in removedCount += 1 }
                try expect(token != nil)
                try expectEqual(removedCount, 0)
            }
            try expectEqual(removedCount, 1)

            var explicitRemoved = 0
            let token = LocalEventMonitorToken(token: NSObject()) { _ in explicitRemoved += 1 }
            token?.invalidate()
            token?.invalidate()
            try expectEqual(explicitRemoved, 1)
        }

        runner.test("settings", "RexThemeLoader parses Rex themes and resolves Match Rex, System, Dark, and Light") {
            let dir = try makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let themesURL = dir.appendingPathComponent("themes.json")
            let fixture = """
            [
              {
                "id": "merino-dark",
                "name": "Merino Dark",
                "appearance": "dark",
                "source": {
                  "background": "#0d1117",
                  "foreground": "#e6edf3",
                  "cursor": "#2f81f7",
                  "ansi": ["#111111","#ff5555","#50fa7b","#f1fa8c","#6272a4","#ff79c6","#8be9fd","#f8f8f2","#6272a4","#ff6e6e","#69ff94","#ffffa5","#d6acff","#ff92df","#a4ffff","#ffffff"]
                },
                "semantic": {
                  "canvas": {"colorSpace":"display-p3","red":0.05,"green":0.06,"blue":0.07,"alpha":1},
                  "terminalBackground": {"colorSpace":"display-p3","red":0.06,"green":0.07,"blue":0.09,"alpha":1},
                  "content": {"colorSpace":"display-p3","red":0.91,"green":0.93,"blue":0.95,"alpha":1}
                }
              },
              {
                "id": "alpine-milk",
                "name": "Alpine Milk",
                "appearance": "light",
                "source": {
                  "background": "#fafafa",
                  "foreground": "#333940",
                  "cursor": "#4a90d9",
                  "ansi": ["#333940","#c94f46","#4a9256","#b28422","#3d7cc9","#8a5fb0","#2e8fa0","#d7dade","#757d86","#e0655b","#58ab66","#c9982e","#5292dd","#a075c6","#3ba6b8","#ffffff"]
                }
              }
            ]
            """
            try Data(fixture.utf8).write(to: themesURL)

            let suite = "Glance.RexThemeTests.\(UUID())"
            let rexDefaults = try requireDefaults(suite)
            defer { rexDefaults.removePersistentDomain(forName: suite) }
            rexDefaults.set("dark", forKey: "Workspace.appearance")
            rexDefaults.set("merino-dark", forKey: "Workspace.darkThemeID")
            rexDefaults.set("alpine-milk", forKey: "Workspace.lightThemeID")

            let matchRex = RexThemeLoader.resolve(override: .rex, systemIsDark: false, defaults: rexDefaults, themesFileURL: themesURL)
            try expect(matchRex.isDark)
            try expectEqual(matchRex.palette?.id, "merino-dark")
            try expectEqual(matchRex.palette?.name, "Merino Dark")
            try expect(matchRex.palette?.canvas.isDisplayP3 == true)

            let forcedLight = RexThemeLoader.resolve(override: .light, systemIsDark: true, defaults: rexDefaults, themesFileURL: themesURL)
            try expect(!forcedLight.isDark)
            try expectEqual(forcedLight.palette?.id, "alpine-milk")
            try expectEqual(forcedLight.palette?.name, "Alpine Milk")

            rexDefaults.set("light", forKey: "Workspace.appearance")
            let matchRexLight = RexThemeLoader.resolve(override: .rex, systemIsDark: true, defaults: rexDefaults, themesFileURL: themesURL)
            try expect(!matchRexLight.isDark)
            try expectEqual(matchRexLight.palette?.id, "alpine-milk")

            let missing = RexThemeLoader.resolve(
                override: .dark, systemIsDark: false, defaults: rexDefaults,
                themesFileURL: dir.appendingPathComponent("missing.json")
            )
            try expect(missing.isDark)
            try expectEqual(missing.palette, nil)

            let available: Set<String> = ["Menlo", "JetBrains Mono", "SF Mono"]
            try expectEqual(
                RexThemeLoader.resolveFontFamily(HUDAppearanceSettings.matchRexFontFamily, defaults: rexDefaults, availableFamilies: available),
                "Menlo"
            )
            rexDefaults.set("JetBrains Mono", forKey: "Workspace.terminalFontFamily")
            try expectEqual(
                RexThemeLoader.resolveFontFamily(HUDAppearanceSettings.matchRexFontFamily, defaults: rexDefaults, availableFamilies: available),
                "JetBrains Mono"
            )
            try expectEqual(
                RexThemeLoader.resolveFontFamily("SF Mono", defaults: rexDefaults, availableFamilies: available),
                "SF Mono"
            )
        }
    }

    @MainActor
    private static func testPersistence() throws {
        let suite = "Glance.SettingsTests.\(UUID())"
        let defaults = try requireDefaults(suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let hud = SettingsHUD()
        let source = SettingsSource()
        let coordinator = AppCoordinator(source: source, hud: hud, injector: UnusedInjector(), defaults: defaults)
        try expectEqual(hud.appearances, [HUDAppearanceSettings()])
        try expectEqual(coordinator.inboxHotkey, .defaultInboxHotkey)

        var settingsChanges = 0
        var hotkeyChanges: [HotkeySpec] = []
        coordinator.onSettingsChange = { settingsChanges += 1 }
        coordinator.onHotkeyChange = { hotkeyChanges.append($0) }

        var appearance = HUDAppearanceSettings(fontFamily: "Menlo", theme: .light)
        appearance.fontSize = 37
        appearance.diffContextLines = -1
        coordinator.appearance = appearance
        let normalized = HUDAppearanceSettings(fontFamily: "Menlo", fontSize: 20, theme: .light, diffContextLines: 1)
        try expectEqual(coordinator.appearance, normalized)
        try expectEqual(hud.appearances, [HUDAppearanceSettings(), normalized])
        coordinator.appearance = normalized
        try expectEqual(settingsChanges, 1)

        let hotkey = HotkeySpec(keyCode: 40, modifiers: HotkeySpec.commandModifier, enabled: false)
        coordinator.inboxHotkey = hotkey
        coordinator.inboxHotkey = hotkey
        try expectEqual(hotkeyChanges, [hotkey])
        let hotkeyData = try requireData(defaults.data(forKey: "inboxHotkey"))
        try expectEqual(JSONDecoder().decode(HotkeySpec.self, from: hotkeyData), hotkey)
        coordinator.autoEnter = true
        coordinator.maxBinaryAssetMB = 64

        let restoredHUD = SettingsHUD()
        let restored = AppCoordinator(source: source, hud: restoredHUD, injector: UnusedInjector(), defaults: defaults)
        try expectEqual(restored.appearance, normalized)
        try expectEqual(restoredHUD.appearances, [normalized])
        try expectEqual(restored.inboxHotkey, hotkey)
        try expect(restored.autoEnter)
        try expectEqual(restored.maxBinaryAssetMB, 64)

        defaults.set(try JSONEncoder().encode(appearance), forKey: "hudAppearance")
        try expectEqual(restored.appearance, normalized)
        defaults.set(Data("invalid".utf8), forKey: "inboxHotkey")
        try expectEqual(restored.inboxHotkey, .defaultInboxHotkey)
    }

    @MainActor
    private static func testFetchSettings() async throws {
        let suite = "Glance.SettingsTests.\(UUID())"
        let defaults = try requireDefaults(suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = SettingsSource()
        let coordinator = AppCoordinator(
            source: source, hud: SettingsHUD(), injector: UnusedInjector(), defaults: defaults, anchor: { nil }
        )
        defer { coordinator.shutdown() }
        coordinator.appearance.diffContextLines = 8
        coordinator.open(GlanceTarget(path: "default.swift"))
        let first = try await source.waitForTargets(1).first
        try expectEqual(first?.diffContextLines, 8)
        coordinator.open(GlanceTarget(path: "explicit.swift", diffContextLines: 1))
        let second = try await source.waitForTargets(2).last
        try expectEqual(second?.diffContextLines, 1)
    }

    private static func requireDefaults(_ suite: String) throws -> UserDefaults {
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw AssertionFailure(message: "Could not create test defaults", file: #fileID, line: #line)
        }
        return defaults
    }

    private static func requireData(_ data: Data?) throws -> Data {
        guard let data else {
            throw AssertionFailure(message: "Missing settings data", file: #fileID, line: #line)
        }
        return data
    }

    private static func makeTemporaryDirectory() throws -> URL {
        let short = String(UUID().uuidString.prefix(8))
        let path = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent("gs-\(short)")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        return path
    }

    private static func git(_ arguments: [String], in directory: URL) async throws {
        let result = try await ProcessRunner.run("/usr/bin/git", arguments: arguments, workingDirectory: directory)
        try expectEqual(result.exitCode, 0, result.stderrText)
    }

    private static func makeListeningSocket(at url: URL) throws -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let size = MemoryLayout<sockaddr_un>.size
        address.sun_len = UInt8(size)
        let path = Array(url.path.utf8CString)
        try expect(path.count <= MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.map { UInt8(bitPattern: $0) }) }
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(size)) }
        }
        guard status == 0, listen(descriptor, 16) == 0 else {
            let err = errno
            close(descriptor)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        return descriptor
    }

    private static func makeStaleSocket(at url: URL) throws {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let size = MemoryLayout<sockaddr_un>.size
        address.sun_len = UInt8(size)
        let path = Array(url.path.utf8CString)
        try expect(path.count <= MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.map { UInt8(bitPattern: $0) }) }
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(size)) }
        }
        guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

private actor SettingsSource: RemoteSource {
    let kind: TransportKind = .local
    private var targets: [GlanceTarget] = []

    nonisolated func canHandle(target: GlanceTarget) -> Bool { true }

    func fetch(target: GlanceTarget) async throws -> LoadedDocument {
        targets.append(target)
        let path = target.path ?? ""
        return LoadedDocument(target: target, displayPath: path, resolvedPath: path, kind: .code(language: "swift"), transportUsed: .local)
    }

    func waitForTargets(_ count: Int) async throws -> [GlanceTarget] {
        let deadline = ContinuousClock.now + .seconds(2)
        while targets.count < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try expectEqual(targets.count, count)
        return targets
    }
}

@MainActor
private final class SettingsHUD: HUDPresenting {
    private(set) var appearances: [HUDAppearanceSettings] = []
    private(set) var isVisible = false

    func applyAppearance(_ appearance: HUDAppearanceSettings) { appearances.append(appearance) }
    func showLoading(message: String, anchorFrame: CGRect?) { isVisible = true }
    func showError(_ message: String, anchorFrame: CGRect?) {}
    func dismiss() { isVisible = false }

    func present(
        document: LoadedDocument,
        anchorFrame: CGRect?,
        onSelectCandidate: @escaping @Sendable (ExtractedCandidate) -> Void,
        onSubmitNotes: @escaping @Sendable ([SteeringNote], Bool) -> Void,
        onDismiss: @escaping @Sendable () -> Void
    ) {}
}

private struct UnusedInjector: SteeringInjectorProtocol {
    func inject(notes: [SteeringNote], target: GlanceTarget, autoEnter: Bool) async throws -> InjectionResult {
        throw AssertionFailure(message: "Unexpected injection", file: #fileID, line: #line)
    }
}
