import AppCore
import Darwin
import Foundation
import GlanceCore
import RemoteTransport
import os

enum RemoteForwardTests {
    private static let serverA = "devbox-a.example.test"
    private static let serverB = "devbox-b.example.test"
    private static let dashboard = "http://localhost:3000/dashboard"

    static func register(_ runner: TestRunner) {
        runner.test("RemoteForward", "Rex arguments and bound URL parsing") {
            let prefix = ["-S", serverA, "forward", "open", "--url-only", "-b", "127.0.0.1", "-p", "0"]
            let cases: [(String, String?, [String])] = [
                ("http://localhost:3000/home", nil, ["http://localhost:3000"]),
                ("http://127.0.0.1", "", ["http://127.0.0.1:80"]),
                ("http://0.0.0.0:80", nil, ["http://127.0.0.1:80"]),
                ("https://[::1]/home", "session-1", ["-s", "session-1", "https://[::1]:443"])
            ]
            for (input, sessionID, suffix) in cases {
                let url = try require(URL(string: input))
                let key = try RemoteForwardKey(
                    server: serverA, remoteHost: require(url.host(percentEncoded: false)),
                    remotePort: require(GlanceURLParser.effectivePort(for: url))
                )
                try expectEqual(RexForwardBackend.forwardArguments(
                    key: key, scheme: require(url.scheme), sessionID: sessionID
                ), prefix + suffix)
            }
            try expectEqual(RexForwardBackend.parseBoundPort(from: "http://127.0.0.1:49152"), 49_152)
            try expectEqual(RexForwardBackend.parseBoundPort(from: "http://localhost:49152\n"), 49_152)
            try expectEqual(RexForwardBackend.parseBoundPort(from: "https://127.0.0.1:443\r\n"), 443)
            for invalid in ["", "Listening on http://127.0.0.1:3000", "http://example.com:3000",
                            "http://127.0.0.1", "http://localhost", "ftp://127.0.0.1:3000", "http://127.0.0.1:0",
                            "https://127.0.0.1:65536", "http://127.0.0.1:bad", "http://127.0.0.1:3000\nextra"] {
                try expectEqual(RexForwardBackend.parseBoundPort(from: invalid), nil, invalid)
            }
        }

        runner.test("RemoteForward", "Rex retries a missing session and reads a live bound URL") {
            try await withRexScript("""
                if [ "${10}" = "-s" ]; then
                    echo 'session was removed' >&2
                    exit 3
                fi
                printf 'http://localhost:49152\\n'
                exec /bin/sleep 30
                """) { executable, _ in
                let manager = RemoteForwardManager(backend: RexForwardBackend(locateExecutable: { executable }))
                let target = GlanceTarget(server: serverA, sessionID: "session-1")
                let origin = try await manager.acquire(for: try require(URL(string: dashboard)), target: target, ownerID: UUID())
                try expectEqual(origin.localPort, 49_152)
                try expectEqual(origin.sessionID, nil)
                try expectEqual(await manager.activeForwardsSnapshot().count, 1)
                await manager.shutdownAll()
                try expectEqual(await manager.activeForwardsSnapshot(), [])
            }
        }

        runner.test("RemoteForward", "Rex reports stderr when startup exits") {
            try await withRexScript("echo 'bind refused' >&2\nexit 1") { executable, _ in
                let backend = RexForwardBackend(locateExecutable: { executable })
                do {
                    _ = try await backend.startForward(
                        key: RemoteForwardKey(server: serverA, remoteHost: "localhost", remotePort: 3000),
                        scheme: "http", sessionID: nil
                    )
                    throw failure("Expected rex to fail")
                } catch let TransportError.forwardFailed(server, port, detail) {
                    try expectEqual(server, serverA)
                    try expectEqual(port, 3000)
                    try expectEqual(detail, "bind refused")
                }
            }
        }

        runner.test("RemoteForward", "Synchronous shutdown signals Rex during startup") {
            try await withRexScript("""
                printf '%s\\n' "$$" > "$0.pid"
                exec /bin/sleep 30
                """) { executable, pidFile in
                let manager = RemoteForwardManager(backend: RexForwardBackend(locateExecutable: { executable }))
                let start = Task {
                    try await manager.acquire(
                        for: try require(URL(string: dashboard)), target: GlanceTarget(server: serverA), ownerID: UUID()
                    )
                }
                defer {
                    manager.terminateAllImmediately()
                    start.cancel()
                }
                try await eventually {
                    (try? String(contentsOf: pidFile, encoding: .utf8))?.hasSuffix("\n") == true
                }
                let pidText = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
                let pid = try require(Int32(pidText))
                manager.terminateAllImmediately()
                try await eventually { kill(pid, 0) == -1 && errno == ESRCH }
                await manager.shutdownAll()
                if case .success = await start.result { throw failure("Shutdown allowed startup to succeed") }
            }
        }

        runner.test("RemoteForward", "Coalesces startup and rewrites paths while isolating servers") {
            let backend = TestForwardBackend(blocked: true)
            let manager = RemoteForwardManager(backend: backend)
            let targetA = GlanceTarget(server: "  \(serverA) ", sessionID: "session-1")
            let targetB = GlanceTarget(server: serverB)
            let url = try require(URL(string: "http://LOCALHOST:3000/home"))
            let settings = try require(URL(string: "http://localhost:3000/settings?tab=2#top"))
            async let first = manager.acquire(for: url, target: targetA, ownerID: UUID())
            async let second = manager.acquire(for: settings, target: targetA, ownerID: UUID())
            try await eventually { await backend.startCount >= 1 }
            await backend.unblock()
            let (home, tab) = try await (first, second)
            let other = try await manager.acquire(for: settings, target: targetB, ownerID: UUID())
            try expectEqual(await backend.startCount, 2)
            try expectEqual(home.originHost, serverA)
            try expectEqual(home.originalURL, url)
            try expectEqual(home.remoteHost, "localhost")
            try expectEqual(home.sessionID, "session-1")
            try expectEqual(home.forwardedURL.absoluteString, "http://127.0.0.1:\(home.localPort)/home")
            try expectEqual(tab.forwardedURL.absoluteString, "http://127.0.0.1:\(home.localPort)/settings?tab=2#top")
            try expectEqual(other.originHost, serverB)
            try expectEqual(other.remotePort, 3000)
            try expect(other.localPort != home.localPort)
            try expectEqual(await manager.activeForwardsSnapshot().map(\.key.server), [serverA, serverB])
            await manager.shutdownAll()
            try expectEqual(await backend.runningCount, 0)
        }

        runner.test("RemoteForward", "Replaces dead handles and prunes dead endpoints from status") {
            let backend = TestForwardBackend()
            let manager = RemoteForwardManager(backend: backend)
            let url = try require(URL(string: "https://[::1]/dashboard"))
            let target = GlanceTarget(server: serverA)
            let owner = UUID()
            let first = try await manager.acquire(for: url, target: target, ownerID: owner)
            try expectEqual(first.remoteHost, "::1")
            try expectEqual(first.remotePort, 443)
            let firstHandle = try require(await backend.handles.first)
            firstHandle.terminate()
            let second = try await manager.acquire(for: url, target: target, ownerID: owner)
            try expect(second.localPort != first.localPort)
            let secondHandle = try require(await backend.handles.last)
            secondHandle.terminate()
            try expectEqual(await manager.activeForwardsSnapshot(), [])
            try expectEqual(await backend.startCount, 2)
        }

        runner.test("RemoteForward", "Explicit reconnect keeps every owner until their last release") {
            let backend = TestForwardBackend()
            let manager = RemoteForwardManager(backend: backend)
            let url = try require(URL(string: dashboard))
            let target = GlanceTarget(server: serverB)
            let ownerA = UUID()
            let ownerB = UUID()
            let first = try await manager.acquire(for: url, target: target, ownerID: ownerA)
            let shared = try await manager.acquire(for: url, target: target, ownerID: ownerB)
            try expectEqual(first, shared)
            let next = try await manager.reconnect(for: url, target: target, ownerID: ownerB)
            try expect(next.localPort != first.localPort)
            let handles = await backend.handles
            try expectEqual(handles.map(\.isRunning), [false, true])
            await manager.release(ownerID: ownerB)
            try expect(handles[1].isRunning)
            await manager.release(ownerID: ownerA)
            try expectEqual(handles.map(\.isRunning), [false, false])
            try expectEqual(await manager.activeForwardsSnapshot(), [])
        }

        runner.test("RemoteForward", "A failed reconnect preserves a still-healthy tunnel and existing leases") {
            let backend = TestForwardBackend()
            let manager = RemoteForwardManager(backend: backend)
            let url = try require(URL(string: dashboard))
            let target = GlanceTarget(server: serverB)
            let waitingOwner = UUID()
            let recoveringOwner = UUID()
            let initial = try await manager.acquire(for: url, target: target, ownerID: waitingOwner)
            await backend.failNextStart()
            do {
                _ = try await manager.reconnect(for: url, target: target, ownerID: recoveringOwner)
                throw failure("Expected reconnect to fail")
            } catch TransportError.forwardFailed {}
            // Healthy existing tunnel must remain active after a failed replacement attempt
            let active = await manager.activeForwardsSnapshot()
            try expectEqual(active.count, 1)
            try expectEqual(active.first?.localPort, initial.localPort)
            let reused = try await manager.acquire(for: url, target: target, ownerID: recoveringOwner)
            try expectEqual(reused.localPort, initial.localPort)
            await manager.release(ownerID: recoveringOwner)
            try expectEqual(await backend.runningCount, 1)
            await manager.release(ownerID: waitingOwner)
            try expectEqual(await backend.runningCount, 0)
        }

        runner.test("RemoteForward", "Normalizes 0.0.0.0 wildcard alias to share tunnel with 127.0.0.1") {
            let backend = TestForwardBackend()
            let manager = RemoteForwardManager(backend: backend)
            let ownerA = UUID()
            let ownerB = UUID()
            let first = try await manager.acquire(
                for: try require(URL(string: "http://0.0.0.0:3000/a")), target: GlanceTarget(server: serverA), ownerID: ownerA
            )
            let second = try await manager.acquire(
                for: try require(URL(string: "http://127.0.0.1:3000/b")), target: GlanceTarget(server: serverA), ownerID: ownerB
            )
            try expectEqual(first.localPort, second.localPort)
            try expectEqual(await backend.startCount, 1)
            await manager.shutdownAll()
        }

        runner.test("RemoteForward", "Cancellation, owner release and shutdown dispose of late startup handles") {
            let url = try require(URL(string: dashboard))
            let target = GlanceTarget(server: serverA)
            for action in ["cancel", "release", "shutdown"] {
                let backend = TestForwardBackend(blocked: true)
                let manager = RemoteForwardManager(backend: backend)
                let owner = UUID()
                let start = Task { try await manager.acquire(for: url, target: target, ownerID: owner) }
                try await eventually { await backend.startCount == 1 }
                switch action {
                case "cancel": start.cancel()
                case "release": await manager.release(ownerID: owner)
                default: await manager.shutdownAll()
                }
                do {
                    _ = try await start.value
                    throw failure("Expected cancellation after \(action)")
                } catch is CancellationError {}
                await backend.unblock()
                try await eventually {
                    let handles = await backend.handles
                    return handles.count == 1 && handles.allSatisfy { !$0.isRunning }
                }
                try expectEqual(await manager.activeForwardsSnapshot(), [])
            }
        }

        runner.test("RemoteForward", "Startup failure leaves an empty registry and can be retried") {
            let backend = TestForwardBackend(failures: 1)
            let manager = RemoteForwardManager(backend: backend)
            let url = try require(URL(string: dashboard))
            let target = GlanceTarget(server: serverB)
            let owner = UUID()
            do {
                _ = try await manager.acquire(for: url, target: target, ownerID: owner)
                throw failure("Expected startup to fail")
            } catch let TransportError.forwardFailed(server, port, detail) {
                try expectEqual(server, serverB)
                try expectEqual(port, 3000)
                try expectEqual(detail, "bind refused")
            }
            try expectEqual(await manager.activeForwardsSnapshot(), [])
            _ = try await manager.acquire(for: url, target: target, ownerID: owner)
            manager.terminateAllImmediately()
            try expectEqual(await backend.runningCount, 0)
            await manager.shutdownAll()
        }

        runner.test("RemoteForward", "Review forwards, reconnects, and keeps original paths for notes and manifest") {
            try await reviewForward()
        }
        runner.test("RemoteForward", "Review dismissal and expiry release owned forwards") {
            try await reviewCleanup()
        }
        runner.test("RemoteForward", "Forward failure surfaces in the HUD and preserves an existing review on reconnect") {
            try await coordinatorFailure()
        }
        runner.test("RemoteForward", "Local and remote public URLs bypass forwarding") {
            try await directPreviews()
        }
        runner.test("RemoteForward", "Non-review forwards release on replacement, close, dismiss, and shutdown") {
            try await openCleanup()
        }
        runner.test("RemoteForward", "Dismissing a loading HUD cancels its pending forward") {
            try await dismissedDuringStartup()
        }
    }

    @MainActor
    private static func reviewForward() async throws {
        let fixture = CoordinatorFixture()
        let enrichments = EnrichmentLog()
        let coordinator = fixture.coordinator { notes, document, target in
            await enrichments.record(notes: notes, document: document, target: target)
            return notes
        }
        let request = ReviewRequest(targets: [GlanceTarget(server: serverB, path: dashboard)])
        let response = Task { await coordinator.handle(IPCRequest(command: .review, review: request)) }
        defer {
            response.cancel()
            coordinator.shutdown()
        }
        try await waitOnHUD { fixture.hud.document != nil }
        let initial = try require(fixture.hud.document)
        let origin = try require(initial.webOrigin)
        try expectEqual(origin.forwardedURL.absoluteString, "http://127.0.0.1:\(origin.localPort)/dashboard")
        try expectEqual(origin.originalURL.absoluteString, dashboard)
        try expectEqual(initial.resolvedPath, dashboard)
        try expectEqual(initial.displayPath, dashboard)
        let status = await coordinator.handle(IPCRequest(command: .status))
        try expectEqual(status.activeForwards, ["\(serverB) 127.0.0.1:\(origin.localPort) → localhost:3000"])

        let note = SteeringNote(path: dashboard, anchor: .imagePin(x: 20, y: 30), note: "Review dashboard controls")
        fixture.hud.notes = [note]
        fixture.hud.onBindNote?(note.id, dashboard)
        fixture.hud.onCaptureSnapshot?(dashboard, Data([1, 2, 3]))
        let reconnect = try require(fixture.hud.onReconnectWebForward)
        reconnect()
        try await waitOnHUD { fixture.hud.reloadCount == 1 }
        let reconnected = try require(fixture.hud.document?.webOrigin)
        try expect(reconnected.localPort != origin.localPort)
        try expectEqual(fixture.hud.notes, [note])
        let handles = await fixture.backend.handles
        try expectEqual(handles.map(\.isRunning), [false, true])

        let reload = try require(fixture.hud.onReloadDocument)
        reload()
        try await waitOnHUD { fixture.hud.reloadCount == 2 }
        try expectEqual(fixture.hud.document?.webOrigin, reconnected)
        try expectEqual(await fixture.backend.startCount, 2)
        let complete = try require(fixture.hud.completeReview)
        complete(.approved, fixture.hud.notes)
        let result = try require(await response.value.reviewResult)
        try expectEqual(result.decision, .approved)
        try expectEqual(result.notes, [note])
        let artifact = try require(result.reviewedManifest?.viewedArtifacts.first)
        try expectEqual(artifact.host, serverB)
        try expectEqual(artifact.path, dashboard)
        let enrichment = try require(await enrichments.last)
        try expectEqual(enrichment.server, serverB)
        try expectEqual(enrichment.targetPath, dashboard)
        try expectEqual(enrichment.notes, [note])
        try expectEqual(enrichment.documentPath, dashboard)
        try expectEqual(enrichment.forwardedPort, reconnected.localPort)
        try await eventually { await fixture.backend.runningCount == 0 }
        let completedStatus = await coordinator.handle(IPCRequest(command: .status))
        try expectEqual(completedStatus.activeForwards, nil)
    }

    @MainActor
    private static func reviewCleanup() async throws {
        let fixture = CoordinatorFixture()
        let coordinator = fixture.coordinator()
        defer { coordinator.shutdown() }
        let target = GlanceTarget(server: serverB, path: dashboard)
        let request = ReviewRequest(targets: [target], wait: false)
        _ = await coordinator.handle(IPCRequest(command: .review, review: request))
        try await waitOnHUD { fixture.hud.document?.webOrigin != nil }
        let dismiss = try require(fixture.hud.completeReview)
        dismiss(.dismissed, [])
        try await eventually { await fixture.backend.runningCount == 0 }

        let expiring = ReviewRequest(targets: [target], wait: false, timeoutSeconds: 0.5)
        _ = await coordinator.handle(IPCRequest(command: .review, review: expiring))
        try await waitOnHUD { fixture.hud.document?.webOrigin != nil }
        fixture.hud.notes = [SteeringNote(path: dashboard, anchor: .file, note: "Save this draft")]
        coordinator.open(GlanceTarget(path: "https://example.com"))
        try await waitOnHUD { fixture.hud.document?.resolvedPath == "https://example.com" }
        try expect(fixture.hud.hasParkedState(for: expiring.reviewID))
        try await eventually { await fixture.backend.runningCount == 0 }
        try expect(fixture.hud.hasParkedState(for: expiring.reviewID))
    }

    @MainActor
    private static func coordinatorFailure() async throws {
        let fixture = CoordinatorFixture(backend: TestForwardBackend(failures: 1))
        let coordinator = fixture.coordinator()
        defer { coordinator.shutdown() }
        let request = ReviewRequest(targets: [GlanceTarget(server: serverB, path: dashboard)], wait: false)
        _ = await coordinator.handle(IPCRequest(command: .review, review: request))
        try await waitOnHUD { fixture.hud.error != nil }
        try expectEqual(fixture.hud.error, "Could not forward \(serverB) port 3000: bind refused")
        try expectEqual(await coordinator.activeForwardLabels(), [])

        let retry = ReviewRequest(targets: request.targets, wait: false)
        _ = await coordinator.handle(IPCRequest(command: .review, review: retry))
        try await waitOnHUD { fixture.hud.document?.webOrigin != nil }
        let original = fixture.hud.document
        let note = SteeringNote(path: dashboard, anchor: .file, note: "Keep this draft")
        fixture.hud.notes = [note]
        await fixture.backend.failNextStart()
        fixture.hud.onReconnectWebForward?()
        try await waitOnHUD { fixture.hud.error != nil }
        try expectEqual(fixture.hud.document?.webOrigin, original?.webOrigin)
        try expectEqual(fixture.hud.notes, [note])
        let originalPort = try require(original?.webOrigin?.localPort)
        try expectEqual(await coordinator.activeForwardLabels(), ["\(serverB) 127.0.0.1:\(originalPort) → localhost:3000"])
    }

    @MainActor
    private static func directPreviews() async throws {
        let fixture = CoordinatorFixture()
        let coordinator = fixture.coordinator()
        defer { coordinator.shutdown() }
        for target in [GlanceTarget(path: dashboard), GlanceTarget(server: "local", path: dashboard),
                       GlanceTarget(server: serverB, path: "https://example.com")] {
            coordinator.open(target)
            try await waitOnHUD { fixture.hud.document != nil }
            try expectEqual(fixture.hud.document?.resolvedPath, target.path)
            try expectEqual(fixture.hud.document?.webOrigin, nil)
        }
        try expectEqual(await fixture.backend.startCount, 0)
    }

    @MainActor
    private static func openCleanup() async throws {
        let fixture = CoordinatorFixture()
        let coordinator = fixture.coordinator()
        defer { coordinator.shutdown() }
        let target = GlanceTarget(server: serverA, path: dashboard)
        coordinator.open(target)
        try await waitOnHUD { fixture.hud.document?.webOrigin != nil }
        coordinator.open(GlanceTarget(path: "https://example.com"))
        try await waitOnHUD { fixture.hud.document?.resolvedPath == "https://example.com" }
        try await eventually { await fixture.backend.runningCount == 0 }

        coordinator.open(target)
        try await waitOnHUD { fixture.hud.document?.webOrigin != nil }
        fixture.hud.dismiss()
        try await eventually { await fixture.backend.runningCount == 0 }

        coordinator.open(target)
        try await waitOnHUD { fixture.hud.document?.webOrigin != nil }
        coordinator.close()
        try await eventually { await fixture.backend.runningCount == 0 }

        coordinator.open(target)
        try await waitOnHUD { fixture.hud.document?.webOrigin != nil }
        let lastHandle = try require(await fixture.backend.handles.last)
        coordinator.shutdown()
        try expect(!lastHandle.isRunning)
        try expectEqual(await fixture.backend.startCount, 4)
    }

    @MainActor
    private static func dismissedDuringStartup() async throws {
        let fixture = CoordinatorFixture(backend: TestForwardBackend(blocked: true))
        let coordinator = fixture.coordinator()
        defer { coordinator.shutdown() }
        coordinator.open(GlanceTarget(server: serverA, path: dashboard))
        try await eventually { await fixture.backend.startCount == 1 }
        fixture.hud.dismiss()
        try await eventually { fixture.backend.cancelledCount == 1 }
        await fixture.backend.unblock()
        try await eventually {
            let handles = await fixture.backend.handles
            return handles.count == 1 && handles.allSatisfy { !$0.isRunning }
        }
        try expectEqual(await coordinator.activeForwardLabels(), [])
        try expectEqual(fixture.hud.document, nil)
    }

    private static func require<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) throws -> T {
        guard let value else { throw AssertionFailure(message: "Expected a value", file: file, line: line) }
        return value
    }

    private static func failure(_ message: String, file: StaticString = #filePath, line: UInt = #line) -> AssertionFailure {
        AssertionFailure(message: message, file: file, line: line)
    }

    private static func eventually(isolation: isolated (any Actor)? = #isolation, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await condition()) {
            if ContinuousClock.now >= deadline { throw failure("Condition did not become true") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor
    private static func waitOnHUD(_ condition: @MainActor () -> Bool) async throws {
        try await eventually { condition() }
    }

    private static func withRexScript(_ body: String, test: (String, URL) async throws -> Void) async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let executable = scratch.appendingPathComponent("rex")
        try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try await test(executable.path, scratch.appendingPathComponent("rex.pid"))
    }
}

private final class TestForwardHandle: ForwardProcessHandle {
    let localPort: Int
    private let running = OSAllocatedUnfairLock(initialState: true)

    init(localPort: Int) { self.localPort = localPort }
    var isRunning: Bool { running.withLock { $0 } }
    func terminate() { running.withLock { $0 = false } }
}

private actor TestForwardBackend: ForwardProcessBackend {
    private var blocked: Bool
    private var failures: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private let cancelled = OSAllocatedUnfairLock(initialState: 0)
    private(set) var startCount = 0
    private(set) var handles: [TestForwardHandle] = []

    init(blocked: Bool = false, failures: Int = 0) {
        self.blocked = blocked
        self.failures = failures
    }

    var runningCount: Int { handles.filter(\.isRunning).count }
    nonisolated var cancelledCount: Int { cancelled.withLock { $0 } }

    func startForward(
        key: RemoteForwardKey, scheme: String, sessionID: String?
    ) async throws -> any ForwardProcessHandle {
        startCount += 1
        let port = 40_000 + startCount
        if failures > 0 {
            failures -= 1
            throw TransportError.forwardFailed(server: key.server, remotePort: key.remotePort, detail: "bind refused")
        }
        if blocked {
            // A backend can finish after cancellation. The manager must still dispose of its handle.
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiting.append($0) }
            } onCancel: {
                cancelled.withLock { $0 += 1 }
            }
        }
        let handle = TestForwardHandle(localPort: port)
        handles.append(handle)
        return handle
    }

    func unblock() {
        blocked = false
        for continuation in waiting { continuation.resume() }
        waiting.removeAll()
    }

    func failNextStart() { failures += 1 }
}

private actor EnrichmentLog {
    struct Entry {
        let notes: [SteeringNote]
        let server: String?
        let targetPath: String?
        let documentPath: String
        let forwardedPort: Int?
    }

    private(set) var last: Entry?

    func record(notes: [SteeringNote], document: LoadedDocument, target: GlanceTarget) {
        last = Entry(notes: notes, server: target.server, targetPath: target.path,
                     documentPath: document.resolvedPath, forwardedPort: document.webOrigin?.localPort)
    }
}

@MainActor
private struct CoordinatorFixture {
    let backend: TestForwardBackend
    let hud = ForwardTestHUD()

    init(backend: TestForwardBackend = TestForwardBackend()) { self.backend = backend }

    func coordinator(
        enrich: @escaping @Sendable ([SteeringNote], LoadedDocument, GlanceTarget) async -> [SteeringNote] = { notes, _, _ in notes }
    ) -> AppCoordinator {
        let manager = RemoteForwardManager(backend: backend)
        return AppCoordinator(source: TransportRouter(forwardManager: manager), hud: hud, injector: UnusedForwardInjector(),
                              defaults: UserDefaults(suiteName: "RemoteForwardTests.\(UUID())")!, anchor: { nil }, enrichNotes: enrich)
    }
}

@MainActor
private final class ForwardTestHUD: HUDPresenting {
    private(set) var isVisible = false
    private(set) var document: LoadedDocument?
    private(set) var error: String?
    private(set) var reloadCount = 0
    private var reviewID: UUID?
    private var parkedDrafts: [UUID: [SteeringNote]] = [:]
    private var onDismiss: (@Sendable () -> Void)?
    var notes: [SteeringNote] = []
    var completeReview: (@Sendable (ReviewDecision, [SteeringNote]) -> Void)?
    var onCaptureSnapshot: (@MainActor (String, Data) -> Void)?
    var onBindNote: (@MainActor (UUID, String) -> Void)?
    var onReloadDocument: (@MainActor () -> Void)?
    var onReconnectWebForward: (@MainActor () -> Void)?
    var onParkReview: (@MainActor (UUID) -> Void)?

    func showLoading(message: String, anchorFrame: CGRect?) {
        document = nil
        error = nil
        isVisible = true
    }

    func showError(_ message: String, anchorFrame: CGRect?) {
        error = message
        isVisible = true
    }

    func dismiss() {
        let dismiss = onDismiss
        hide()
        dismiss?()
    }

    func parkActiveReview() -> Bool {
        guard let reviewID else { return false }
        parkedDrafts[reviewID] = notes
        hide()
        onParkReview?(reviewID)
        return true
    }

    func hasParkedState(for reviewID: UUID) -> Bool { parkedDrafts[reviewID] != nil }

    func clearParkedState(for reviewID: UUID) { parkedDrafts[reviewID] = nil }

    func present(
        document: LoadedDocument, anchorFrame: CGRect?, onSelectCandidate: @escaping @Sendable (ExtractedCandidate) -> Void,
        onSubmitNotes: @escaping @Sendable ([SteeringNote], Bool) -> Void, onDismiss: @escaping @Sendable () -> Void
    ) {
        self.document = document
        self.onDismiss = onDismiss
    }

    func presentReview(
        document: LoadedDocument, review: ReviewContext, anchorFrame: CGRect?,
        onSelectCandidate: @escaping @Sendable (ExtractedCandidate) -> Void,
        onCompleteReview: @escaping @Sendable (ReviewDecision, [SteeringNote]) -> Void
    ) {
        self.document = document
        reviewID = review.reviewID
        completeReview = onCompleteReview
        if let parked = parkedDrafts.removeValue(forKey: review.reviewID) { notes = parked }
    }

    func updateReloadResult(_ document: LoadedDocument) {
        self.document = document
        error = nil
        reloadCount += 1
    }

    private func hide() {
        isVisible = false
        document = nil
        reviewID = nil
        completeReview = nil
        notes = []
        onDismiss = nil
    }
}

private struct UnusedForwardInjector: SteeringInjectorProtocol {
    func inject(notes: [SteeringNote], target: GlanceTarget, autoEnter: Bool) async throws -> InjectionResult {
        throw AssertionFailure(message: "Unexpected note injection", file: #filePath, line: #line)
    }
}
