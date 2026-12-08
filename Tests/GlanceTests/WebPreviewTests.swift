import AppCore
import Foundation
import GlanceCore
import RemoteTransport

enum WebPreviewTests {
    private static let page = "http://localhost:3000/settings?tab=1"

    static func register(_ runner: TestRunner) {
        runner.test("web", "validates HTTP URLs and rejects malformed URLs and Git options") {
            for path in [page, "https://127.0.0.1:5173", "HTTP://localhost:3000", "http://[::1]:8080"] {
                let target = GlanceTarget(path: path)
                try expectEqual(try WebURLAdapter.validatedURL(for: target)?.absoluteString, path)
            }
            let fileURL = try WebURLAdapter.validatedURL(for: GlanceTarget(path: "file:///tmp/image.png"))
            try expectEqual(fileURL, nil)
            for path in [nil, "", "file:///etc/passwd", "javascript:alert(1)", "data:text/html,hi",
                         "ftp://localhost", "http:///settings", "https://", "http://%00",
                         "http://localhost:3000/\u{0}", "https://localhost/\nx", "http://localhost/\t"] {
                try rejects("HTTP or HTTPS") {
                    try WebURLAdapter.validatedURL(for: GlanceTarget(path: path, mode: .web))
                }
            }
            try rejects("--base") {
                try WebURLAdapter.validatedURL(for: GlanceTarget(path: page, diffBaseRef: "main"))
            }
            try rejects("--compare") {
                try WebURLAdapter.validatedURL(for: GlanceTarget(path: page, compareBeforePath: "before.png"))
            }
        }

        runner.test("web", "router uses the local web transport and preserves the remote crop destination") {
            let target = GlanceTarget(server: "devbox", blockID: "pane", sessionID: "shell", path: page)
            let router = TransportRouter()
            try expect(router.canHandle(target: target))
            let document = try await router.fetch(target: target)
            try expectEqual(document.displayPath, page)
            try expectEqual(document.resolvedPath, page)
            try expectEqual(document.kind, .webURL(try require(URL(string: page))))
            try expectEqual(document.transportUsed, .local)
            try expectEqual(document.target.mode, .web)
            try expectEqual(document.target.server, "devbox")
            try expectEqual(document.target.blockID, "pane")
            try expectEqual(document.target.sessionID, "shell")
            try expectEqual(document.target.path, page)
            try expectEqual(document.binaryData, nil)
            do {
                _ = try await router.fetch(target: GlanceTarget(server: "devbox", path: page, diffBaseRef: "main"))
                throw AssertionFailure(message: "The router accepted --base for a web URL", file: #filePath, line: #line)
            } catch let error as TransportError {
                try expect(error.localizedDescription.contains("--base"))
            }
        }

        runner.test("web", "URL scheme preserves ports, escapes, and numeric suffixes") {
            for path in ["http://localhost:3000", "http://localhost:3000/app", "HTTPS://localhost:3000/a%20b?tab=1:42"] {
                let target = GlanceTarget(path: path)
                try expectEqual(GlanceURLParser.parse(GlanceURLParser.encode(target)), target)
            }
            let target = GlanceTarget(path: page, line: 7, column: 8, mode: .web)
            try expectEqual(GlanceURLParser.parse(GlanceURLParser.encode(target)), target)
        }

        runner.test("web", "CLI accepts positional URLs, --url, and --mode web") {
            let root = "http://localhost:3000"
            for arguments in [["open", root], ["open", "--url", root], ["open", "--mode", "web", root]] {
                guard case let .request(.open, target?, _, _) = try CLIArguments.parse(arguments, environment: [:]) else {
                    throw invalidResult(arguments)
                }
                try expectEqual(target.path, root)
                try expectEqual(target.line, nil)
                try expectEqual(target.mode, arguments.count == 2 ? .auto : .web)
                try expectEqual(target.literalPath, arguments.contains("--url"))
            }
            guard case let .review(review, true, true) = try CLIArguments.parse(
                ["review", "--url", page, "--wait", "--json"], environment: [:]
            ) else { throw invalidResult(["review"]) }
            try expect(review.wait)
            try expectEqual(review.targets, [GlanceTarget(path: page, mode: .web, literalPath: true)])

            for arguments in [["url", "--url", page], ["url", page]] {
                guard case let .url(target) = try CLIArguments.parse(arguments, environment: [:]) else {
                    throw invalidResult(arguments)
                }
                try expectEqual(target.path, page)
                try expectEqual(GlanceURLParser.parse(GlanceURLParser.encode(target)), target)
            }
            guard case let .review(mixed, _, _) = try CLIArguments.parse(
                ["review", root, "app.swift:12", "--url", page], environment: [:]
            ) else { throw invalidResult(["review", root, "app.swift:12"]) }
            try expectEqual(mixed.targets.map(\.path), [root, "app.swift", page])
            try expectEqual(mixed.targets.map(\.line), [nil, 12, nil])
        }

        runner.test("web", "CLI rejects empty URLs, disallowed schemes, and Git or asset comparisons") {
            for (arguments, error) in [
                (["review", "--url", ""], "--url"), (["open", "--url", " \n"], "--url"),
                (["url", "--url"], "--url"), (["open", "--mode", "unknown"], "web"),
                (["url", "--url", "file:///tmp/page"], "HTTP or HTTPS"),
                (["open", "--compare", "a.png", "b.png", "--url", page], "--compare"),
                (["review", "--compare", "a.png", page], "--compare"),
                (["review", "--compare", page, "a.png"], "--compare"),
                (["open", "--url", page, "--base", "main"], "--base"),
            ] {
                try rejects(error) { try CLIArguments.parse(arguments, environment: [:]) }
            }
        }

        runner.test("web", "MCP advertises and forwards web previews and reviews") {
            let server = GlanceMCPServer { request in
                let target: GlanceTarget
                if request.command == .review {
                    let review = try require(request.review)
                    try expectEqual(review.wait, false)
                    try expectEqual(review.targets.count, 1)
                    target = try require(review.targets.first)
                } else {
                    try expectEqual(request.command, .open)
                    target = try require(request.target)
                }
                try expectEqual(target.path, page)
                try expectEqual(target.server, "devbox")
                try expectEqual(target.line, nil)
                try expectEqual(target.mode, target.literalPath ? .web : .auto)
                return IPCResponse(ok: true, message: "forwarded")
            }
            let discovery = try rpc(server, method: "tools/list")
            let result = try require(discovery["result"] as? [String: Any])
            let tools = try require(result["tools"] as? [[String: Any]])
            for name in ["glance_show_preview", "glance_request_review"] {
                let tool = try require(tools.first { $0["name"] as? String == name })
                let schema = try require(tool["inputSchema"] as? [String: Any])
                let properties = try require(schema["properties"] as? [String: [String: Any]])
                try expectEqual(properties["url"]?["minLength"] as? Int, 1)
                if name == "glance_show_preview" {
                    try expect((properties["mode"]?["enum"] as? [String])?.contains("web") == true)
                } else {
                    try expect((schema["anyOf"] as? [[String: [String]]])?.contains(["required": ["url"]]) == true)
                }

                let isReview = name == "glance_request_review"
                for key in ["url", isReview ? "paths" : "path"] {
                    var arguments: [String: Any] = [key: key == "paths" ? [page] as Any : page, "server": "devbox"]
                    if isReview { arguments["wait"] = false }
                    let reply = try call(server, name, arguments)
                    let content = try require(reply["result"] as? [String: Any])
                    try expectEqual(content["isError"] as? Bool, false)
                }
            }
        }

        runner.test("web", "MCP rejects invalid URL arguments before IPC") {
            let server = GlanceMCPServer { _ in IPCResponse(ok: true, message: "unexpected IPC") }
            for name in ["glance_show_preview", "glance_request_review"] {
                for (arguments, error): ([String: Any], String) in [
                    (["url": " \n"], "nonempty"),
                    (["url": "http://localhost/\u{0}"], "NUL"),
                    (["url": "https://"], "HTTP or HTTPS"),
                    (["url": "data:text/html,hi"], "HTTP or HTTPS"),
                    (["url": page, "base": "main"], "base"),
                    (["url": page, "compare_before": "a.png"], "compare_before"),
                ] {
                    let reply = try call(server, name, arguments)
                    let rpcError = try require(reply["error"] as? [String: Any])
                    try expectEqual(rpcError["code"] as? Int, -32602)
                    try expect((rpcError["message"] as? String)?.contains(error) == true)
                }
            }
            let reply = try call(server, "glance_show_preview", ["path": "javascript:alert(1)", "mode": "web"])
            try expectEqual((reply["error"] as? [String: Any])?["code"] as? Int, -32602)
        }

        runner.test("web", "captured PNG reaches review enrichment with its remote target") {
            try await reviewSnapshot()
        }

        runner.test("web", "deep-link parser rejects invalid web targets and conflicting query items synchronously") {
            let invalidLinks = [
                "glance://open?mode=web",
                "glance://open?mode=web&path=",
                "glance://open?mode=web&path=file%3A%2F%2F%2Fetc%2Fpasswd",
                "glance://open?mode=web&path=javascript%3Aalert(1)",
                "glance://open?mode=web&path=data%3Atext%2Fhtml%2Chi",
                "glance://open?mode=web&path=http%3A%2F%2F%2Fno-host",
                "glance://open?mode=web&path=http%3A%2F%2Flocalhost%3A3000%0Aevil",
                "glance://open?mode=web&path=http%3A%2F%2Flocalhost%3A3000%00evil",
                "glance://open?path=http%3A%2F%2Flocalhost%3A3000&base=main",
                "glance://open?path=http%3A%2F%2Flocalhost%3A3000&before=old.png",
                "glance://open?path=after.png&before=http%3A%2F%2Flocalhost%3A3000",
            ]
            for raw in invalidLinks {
                let url = try require(URL(string: raw))
                try expectEqual(GlanceURLParser.parse(url), nil, "Expected nil for \(raw)")
            }
        }

        runner.test("web", "duplicate-URL review candidates keep distinct snapshots, navigated paths, and remote crop servers") {
            try await duplicateURLCandidatesReview()
        }
    }

    @MainActor
    private static func reviewSnapshot() async throws {
        let png = try require(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aWJ8AAAAASUVORK5CYII="
        ))
        let suite = "WebPreviewTests-\(UUID())"
        let defaults = try require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let hud = SnapshotHUD()
        let crop = "/tmp/web-preview-crop.png"
        let coordinator = AppCoordinator(
            source: TransportRouter(forwardManager: RemoteForwardManager(backend: StubForwardBackend())),
            hud: hud, injector: UnusedInjector(), defaults: defaults, anchor: { nil },
            enrichNotes: { notes, document, target in
                guard document.binaryData == png, document.resolvedPath == page,
                      case .webURL = document.kind, target.server == "devbox" else { return notes }
                return notes.map {
                    var note = $0
                    note.cropPath = crop
                    return note
                }
            }
        )
        defer { coordinator.shutdown() }
        let review = ReviewRequest(targets: [.init(server: "devbox", path: page)], wait: true, timeoutSeconds: 3)
        let pending = Task { await coordinator.handle(.init(command: .review, review: review)) }
        let deadline = ContinuousClock.now + .seconds(2)
        while hud.completeReview == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let completion = try require(hud.completeReview)
        let captured = try require(hud.onCaptureSnapshot)
        captured(page, png)
        let note = SteeringNote(path: page, anchor: .imagePin(x: 0, y: 0), note: "Adjust this")
        completion(.changesRequested, [note])
        let result = await pending.value.reviewResult
        try expectEqual(result?.decision, .changesRequested)
        try expectEqual(result?.notes.first?.cropPath, crop)
    }

    @MainActor
    private static func duplicateURLCandidatesReview() async throws {
        let pngA = Data([0x89, 0x50, 0x4E, 0x47, 0x0A])
        let pngB = Data([0x89, 0x50, 0x4E, 0x47, 0x0B])
        let suite = "WebPreviewDupTests-\(UUID())"
        let defaults = try require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let hud = SnapshotHUD()
        final class RecordedCrops: @unchecked Sendable {
            private let lock = NSLock()
            var entries: [(notePath: String, server: String?, bytes: Data?)] = []
            func append(_ entry: (String, String?, Data?)) { lock.withLock { entries.append(entry) } }
        }
        let recorded = RecordedCrops()
        let coordinator = AppCoordinator(
            source: TransportRouter(forwardManager: RemoteForwardManager(backend: StubForwardBackend())),
            hud: hud, injector: UnusedInjector(), defaults: defaults, anchor: { nil },
            enrichNotes: { notes, document, target in
                for note in notes {
                    recorded.append((note.path, target.server, document.binaryData))
                }
                return notes.map {
                    var copy = $0
                    copy.cropPath = "/tmp/crop-\(target.server ?? "local").png"
                    return copy
                }
            }
        )
        defer { coordinator.shutdown() }
        let review = ReviewRequest(targets: [
            .init(server: "srv-a", path: page),
            .init(server: "srv-b", path: page),
        ], wait: true, timeoutSeconds: 5)
        let pending = Task { await coordinator.handle(.init(command: .review, review: review)) }
        let deadline = ContinuousClock.now + .seconds(2)
        while hud.completeReview == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let firstCapture = try require(hud.onCaptureSnapshot)
        let bindNote = try require(hud.onBindNote)
        let firstKey = "candidate:0:\(page)"
        firstCapture(firstKey, pngA)
        let navigatedNote = SteeringNote(path: "http://localhost:3000/settings?tab=security", anchor: .imagePin(x: 10, y: 20), note: "Fix padding on srv-a")
        bindNote(navigatedNote.id, firstKey)

        // Switch to candidate 1 (same URL, different server).
        let candidates = try require(hud.lastDocument?.candidates)
        try expectEqual(candidates.count, 2)
        hud.selectCandidate?(candidates[1])
        let switchDeadline = ContinuousClock.now + .seconds(2)
        while hud.presentedCount < 2, ContinuousClock.now < switchDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let secondKey = "candidate:1:\(page)"
        firstCapture(secondKey, pngB)
        let secondNote = SteeringNote(path: page, anchor: .imageBox(x: 5, y: 5, width: 40, height: 30), note: "Check banner on srv-b")
        bindNote(secondNote.id, secondKey)

        let completion = try require(hud.completeReview)
        completion(.changesRequested, [navigatedNote, secondNote])
        let result = await pending.value.reviewResult
        try expectEqual(result?.decision, .changesRequested)
        try expectEqual(result?.notes.map(\.path), ["http://localhost:3000/settings?tab=security", page])
        try expectEqual(result?.notes.map(\.cropPath), ["/tmp/crop-srv-a.png", "/tmp/crop-srv-b.png"])
        try expectEqual(recorded.entries.count, 2)
        try expectEqual(recorded.entries[0].server, "srv-a")
        try expectEqual(recorded.entries[0].bytes, pngA)
        try expectEqual(recorded.entries[1].server, "srv-b")
        try expectEqual(recorded.entries[1].bytes, pngB)
    }

    private static func rpc(_ server: GlanceMCPServer, method: String, params: [String: Any] = [:]) throws -> [String: Any] {
        let request = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "method": method, "id": 1, "params": params,
        ])
        let response = try require(server.response(to: String(decoding: request, as: UTF8.self)))
        return try require(JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
    }

    private static func call(_ server: GlanceMCPServer, _ name: String, _ arguments: [String: Any]) throws -> [String: Any] {
        try rpc(server, method: "tools/call", params: ["name": name, "arguments": arguments])
    }

    private static func rejects(_ message: String, file: StaticString = #filePath, line: UInt = #line,
                                _ operation: () throws -> Any?) throws {
        do { _ = try operation() }
        catch {
            try expect(error.localizedDescription.contains(message), error.localizedDescription, file: file, line: line)
            return
        }
        throw AssertionFailure(message: "Expected error containing \(message)", file: file, line: line)
    }

    private static func require<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) throws -> T {
        guard let value else { throw AssertionFailure(message: "Expected a value", file: file, line: line) }
        return value
    }

    private static func invalidResult(_ arguments: [String]) -> AssertionFailure {
        AssertionFailure(message: "Unexpected CLI result for \(arguments)", file: #filePath, line: #line)
    }
}

@MainActor
private final class SnapshotHUD: HUDPresenting {
    private(set) var isVisible = false
    private(set) var presentedCount = 0
    private(set) var lastDocument: LoadedDocument?
    var onCaptureSnapshot: (@MainActor (String, Data) -> Void)?
    var onBindNote: (@MainActor (UUID, String) -> Void)?
    var selectCandidate: (@Sendable (ExtractedCandidate) -> Void)?
    var completeReview: (@Sendable (ReviewDecision, [SteeringNote]) -> Void)?

    func showLoading(message: String, anchorFrame: CGRect?) { isVisible = true }
    func showError(_ message: String, anchorFrame: CGRect?) {}
    func dismiss() { isVisible = false }

    func present(document: LoadedDocument, anchorFrame: CGRect?,
                 onSelectCandidate: @escaping @Sendable (ExtractedCandidate) -> Void,
                 onSubmitNotes: @escaping @Sendable ([SteeringNote], Bool) -> Void,
                 onDismiss: @escaping @Sendable () -> Void) {}

    func presentReview(document: LoadedDocument, review: ReviewContext, anchorFrame: CGRect?,
                       onSelectCandidate: @escaping @Sendable (ExtractedCandidate) -> Void,
                       onCompleteReview: @escaping @Sendable (ReviewDecision, [SteeringNote]) -> Void) {
        presentedCount += 1
        lastDocument = document
        selectCandidate = onSelectCandidate
        completeReview = onCompleteReview
    }
}

private struct UnusedInjector: SteeringInjectorProtocol {
    func inject(notes: [SteeringNote], target: GlanceTarget, autoEnter: Bool) async throws -> InjectionResult {
        throw AssertionFailure(message: "Unexpected steering injection", file: #filePath, line: #line)
    }
}

private final class StubForwardHandle: ForwardProcessHandle, @unchecked Sendable {
    let localPort: Int
    var isRunning = true
    init(localPort: Int) { self.localPort = localPort }
    func terminate() { isRunning = false }
}

private final class StubForwardBackend: ForwardProcessBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var nextPort = 52_000

    func startForward(key: RemoteForwardKey, scheme: String, sessionID: String?) async throws -> any ForwardProcessHandle {
        let port = lock.withLock { () -> Int in
            defer { nextPort += 1 }
            return nextPort
        }
        return StubForwardHandle(localPort: port)
    }
}
