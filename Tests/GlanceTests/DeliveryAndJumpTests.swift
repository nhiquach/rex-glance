import AppCore
import Foundation
import GlanceCore
@testable import RemoteTransport

enum DeliveryAndJumpTests {
    static func register(_ runner: TestRunner) {
        registerCrops(runner)
        registerSteering(runner)
        registerJump(runner)
        runner.test("delivery", "README commands parse and the first-review recipe opens line 56 with a ranged callout") {
            try await verifyREADME()
        }
    }

    private static func registerCrops(_ runner: TestRunner) {
        runner.test("delivery", "local crop attaches a PNG without invoking the uploader") {
            let result = try await attachCrop(target: GlanceTarget(server: "local")) { _, _, _ in
                nil
            }
            let path = try require(result.cropPath)
            defer { try? FileManager.default.removeItem(atPath: path) }
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            try expectEqual(Array(data.prefix(8)), [137, 80, 78, 71, 13, 10, 26, 10])
            try expectEqual(result.cropStatus, .attached)
            try expectEqual(result.cropError, nil)
        }

        runner.test("delivery", "remote crop publishes the uploaded path") {
            let result = try await attachCrop(target: GlanceTarget(server: "devbox", sessionID: "session:review")) {
                crop, server, session in
                defer { try? FileManager.default.removeItem(at: crop) }
                guard server == "devbox", session == "session:review",
                      FileManager.default.fileExists(atPath: crop.path) else { return nil }
                return "/tmp/glance-review.png"
            }
            try expectEqual(result.cropPath, "/tmp/glance-review.png")
            try expectEqual(result.cropStatus, .attached)
            try expectEqual(result.cropError, nil)
        }

        runner.test("delivery", "failed remote crop never exposes the local path in notes or steering text") {
            let result = try await attachCrop(target: GlanceTarget(server: "devbox")) { crop, _, _ in
                try? FileManager.default.removeItem(at: crop)
                return nil
            }
            try expectEqual(result.cropPath, nil)
            try expectEqual(result.cropStatus, .uploadFailed)
            try expectEqual(result.cropError, "Could not upload visual crop to devbox")
            try expect(!SteeringFormatter.format([result]).contains("[crop:"))
        }
    }

    private static func attachCrop(
        target: GlanceTarget, uploader: @Sendable (URL, String, String?) async -> String?
    ) async throws -> SteeringNote {
        let png = try require(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+j2ioAAAAASUVORK5CYII="
        ))
        let note = SteeringNote(
            path: "after.png", anchor: .imagePin(x: 0, y: 0), note: "Check the alignment.",
            cropError: "Previous attempt failed"
        )
        let results = await CropUploader.attachCrops(to: [note], imageData: png, target: target, uploader: uploader)
        return try require(results.first)
    }

    private static let notes = [SteeringNote(path: "file.swift", anchor: .file, note: "Please revise this.")]

    private static func registerSteering(_ runner: TestRunner) {
        runner.test("delivery", "explicit clipboard fallback and missing block report distinct reasons") {
            let injector = SteeringInjector(
                runRex: { _, _, _ in throw TestError(message: "Unexpected Rex call") },
                writeClipboard: { try expectEqual($0, SteeringFormatter.format(notes)) }
            )
            let explicit = try await injector.inject(
                notes: notes,
                target: GlanceTarget(
                    server: "devbox", blockID: "block:origin", sessionID: "session:review", fallbackClipboard: true
                ),
                autoEnter: false
            )
            try expectEqual(explicit.channel, .clipboard)
            try expectEqual(explicit.fallbackReason, "Clipboard fallback requested")
            try expectEqual(explicit.targetServer, "devbox")
            try expectEqual(explicit.targetSessionID, "session:review")
            try expectEqual(explicit.targetBlockID, "block:origin")
            try expectEqual(explicit.bytesSent, explicit.payload.utf8.count)

            let missing = try await injector.inject(
                notes: notes, target: GlanceTarget(server: "localhost"), autoEnter: false
            )
            try expectEqual(missing.channel, .clipboard)
            try expectEqual(missing.fallbackReason, "No target Rex block ID")
            try expectEqual(missing.targetServer, nil)
            try expectEqual(missing.targetBlockID, nil)
        }

        runner.test("delivery", "Rex send reports actual bracketed paste bytes and resolved target") {
            let injector = SteeringInjector(
                runRex: { arguments, server, stdin in
                    try expectEqual(server, "devbox")
                    if arguments.first == "block" { return #"{"bracketed_paste":true}"# }
                    try expectEqual(arguments, ["send", "-s", "block:origin", "-b", "block:origin"])
                    try expectEqual(stdin, Data("\u{1B}[200~\(SteeringFormatter.format(notes))\u{1B}[201~".utf8))
                    return ""
                },
                writeClipboard: { _ in throw TestError(message: "Unexpected clipboard write") }
            )
            let result = try await injector.inject(
                notes: notes, target: GlanceTarget(server: "devbox", blockID: "block:origin"), autoEnter: false
            )
            try expectEqual(result.channel, .rexSend)
            try expectEqual(result.targetServer, "devbox")
            try expectEqual(result.targetSessionID, "block:origin")
            try expectEqual(result.targetBlockID, "block:origin")
            try expectEqual(result.fallbackReason, nil)
            try expectEqual(result.bytesSent, result.payload.utf8.count + 12)
        }

        runner.test("delivery", "Rex send failure reports the error with clipboard target metadata") {
            let injector = SteeringInjector(
                runRex: { arguments, _, _ in
                    if arguments.first == "send" { throw TestError(message: "Connection refused") }
                    return "{}"
                },
                writeClipboard: { try expectEqual($0, SteeringFormatter.format(notes)) }
            )
            let result = try await injector.inject(
                notes: notes,
                target: GlanceTarget(server: "devbox", blockID: "block:origin", sessionID: "session:review"),
                autoEnter: false
            )
            try expectEqual(result.channel, .clipboard)
            try expectEqual(result.fallbackReason, "rex send to block:origin failed: Connection refused")
            try expectEqual(result.targetServer, "devbox")
            try expectEqual(result.targetSessionID, "session:review")
            try expectEqual(result.targetBlockID, "block:origin")
        }
    }

    private static let blocks = ["block", "list", "-s", "session:review", "--json"]
    private static let focus = ["focus", "-s", "session:review", "block:origin"]
    private static let clients = ["client", "list", "--json"]
    private static let destination = "session:review · block:origin"

    private static func registerJump(_ runner: TestRunner) {
        runner.test("jump", "local fileless OSC 7501 item focuses and selects the session on the Mac") {
            let script = RexScript([
                Step(blocks, output: pane(owner: "client:mac")),
                Step(clients, output: clientList(["client:mac"], includeOtherPlatforms: true)),
                Step(focus),
                Step(select("client:mac"))
            ])
            try await verifyJump(script, expected: .focused(destination: destination))
        }

        runner.test("jump", "remote fileless OSC 7501 item routes focus and client action through the origin host") {
            let script = RexScript([
                Step(blocks, output: pane(owner: "client:mac")),
                Step(clients, output: clientList(["client:mac"], includeOtherPlatforms: true)),
                Step(focus),
                Step(select("client:mac"))
            ], server: "devbox")
            try await verifyJump(script, server: "devbox", expected: .focused(destination: "devbox · \(destination)"))
        }

        runner.test("jump", "missing session ID is resolved from the block and an already active session is preserved") {
            let script = RexScript([
                Step(["session", "list", "--json"], output: #"{"sessions":[{"session_id":"session:other"},{"session_id":"session:review"}]}"#),
                Step(["block", "list", "-s", "session:other", "--json"], output: #"{"blocks":[]}"#),
                Step(blocks, output: pane()),
                Step(clients, output: clientList(["client:mac"], activeSession: "session:review")),
                Step(focus)
            ])
            try await verifyJump(script, sessionID: nil, expected: .focused(destination: destination))
        }

        runner.test("jump", "closed and detached blocks are never focused") {
            for response in [#"{"blocks":[]}"#, pane(placement: "detached")] {
                let script = RexScript([Step(blocks, output: response)])
                try await verifyJump(script, expected: .failed(
                    destination: destination, reason: "Originating pane block:origin is closed or no longer exists"
                ))
            }
        }

        runner.test("jump", "focus failure identifies the block and skips client selection") {
            let script = RexScript([
                Step(blocks, output: pane()),
                Step(clients, output: clientList(["client:mac"])),
                Step(focus, failure: "Block was closed")
            ])
            try await verifyJump(script, expected: .failed(
                destination: destination, reason: "Focus Rex block block:origin failed: Block was closed"
            ))
        }

        runner.test("jump", "two attached clients without a matching owner fail before mutating focus") {
            let script = RexScript([
                Step(blocks, output: pane(owner: "client:gone")),
                Step(clients, output: clientList(["client:first", "client:second"]))
            ])
            try await verifyJump(script, expected: .failed(
                destination: destination, reason: "Multiple connected Rex clients found; cannot select session unambiguously"
            ))
        }

        runner.test("jump", "matching block owner selects the exact client among two attached Macs") {
            let script = RexScript([
                Step(blocks, output: pane(owner: "client:second")),
                Step(clients, output: clientList(["client:first", "client:second"])),
                Step(focus),
                Step(select("client:second"))
            ])
            try await verifyJump(script, expected: .focused(destination: destination))
        }

        runner.test("jump", "refused session selection identifies the session and owning client") {
            let script = RexScript([
                Step(blocks, output: pane(owner: "client:mac")),
                Step(clients, output: clientList(["client:mac"])),
                Step(focus),
                Step(select("client:mac"), failure: "Remote Control is disabled")
            ])
            try await verifyJump(script, expected: .failed(
                destination: destination,
                reason: "Select Rex session session:review on client client:mac failed: Remote Control is disabled"
            ))
        }
    }

    private static func verifyJump(
        _ script: RexScript, server: String? = nil, sessionID: String? = "session:review",
        expected: PaneJumpResult
    ) async throws {
        let jumper = RexOriginJumper(runRex: { try await script.run($0, server: $1) })
        let item = InboxItem(kind: .programStatus, server: server, sessionID: sessionID, blockID: "block:origin",
                             label: "Waiting agent", status: "blocked")
        let result = await jumper.jump(server: item.server, sessionID: item.sessionID, blockID: try require(item.blockID))
        try expectEqual(result, expected)
        let remaining = await script.remaining
        try expectEqual(remaining, 0)
    }

    private static func pane(owner: String = "client:unknown", placement: String = "placed") -> String {
        """
        {"blocks":[{"block_id":"block:origin","window_id":"window:review","owner":"\(owner)","placement":"\(placement)"}]}
        """
    }

    private static func clientList(
        _ ids: [String], activeSession: String? = nil, includeOtherPlatforms: Bool = false
    ) -> String {
        let active = activeSession.map { #","active_session_id":"\#($0)""# } ?? ""
        var rows = ids.map { id in
            """
            {"client_id":"\(id)","connection_state":"connected","info":{"kind":"app","platform":"macos"},"session_ids":["session:review"]\(active)}
            """
        }
        if includeOtherPlatforms {
            rows += [
                #"{"client_id":"client:cli","connection_state":"connected","info":{"kind":"cli","platform":"macos"}}"#,
                #"{"client_id":"client:phone","connection_state":"connected","info":{"kind":"app","platform":"ios"}}"#
            ]
        }
        return "{\"clients\":[\(rows.joined(separator: ","))]}"
    }

    private static func select(_ id: String) -> [String] {
        ["-C", id, "do", "session.select", "session_id=session:review", "window_id=window:review"]
    }

    private struct Step: Sendable {
        let arguments: [String]
        let output: String
        let failure: String?

        init(_ arguments: [String], output: String = "", failure: String? = nil) {
            self.arguments = arguments
            self.output = output
            self.failure = failure
        }
    }

    private actor RexScript {
        private var steps: ArraySlice<Step>
        private let server: String?
        var remaining: Int { steps.count }

        init(_ steps: [Step], server: String? = nil) {
            self.steps = steps[...]
            self.server = server
        }

        func run(_ arguments: [String], server: String?) throws -> String {
            let step = try require(steps.popFirst())
            try expectEqual(server, self.server)
            try expectEqual(arguments, step.arguments)
            if let failure = step.failure { throw TestError(message: failure) }
            return step.output
        }
    }

    private struct TestError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func verifyREADME() async throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let readme = try String(contentsOf: root.appendingPathComponent("README.md"), encoding: .utf8)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("glance-readme-\(UUID())")
        try FileManager.default.createDirectory(at: scratch.appendingPathComponent("src"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fixture = scratch.appendingPathComponent("src/store.ts")
        try (1...70).map { "// line \($0)\n" }.joined().write(to: fixture, atomically: true, encoding: .utf8)

        // Tokenize the documented quoting and continuations without executing README shell code.
        let token = /'([^']*)'|"([^"]*)"|([^\s'"]+)/
        var reviews: [ReviewRequest] = []
        for block in readme.components(separatedBy: "```bash\n").dropFirst() {
            let shell = try require(block.components(separatedBy: "```").first)
            for line in shell.replacingOccurrences(of: "\\\n", with: " ").split(separator: "\n") {
                guard line.hasPrefix("glance ") else { continue }
                let arguments = line.matches(of: token).map { match in
                    String(match.1 ?? match.2 ?? match.3 ?? "")
                }
                let command = try CLIArguments.parse(Array(arguments.dropFirst()), environment: ["PWD": scratch.path])
                if case let .review(review, _, _) = command { reviews.append(review) }
            }
        }
        let recipe = try require(reviews.first { $0.targets.count == 2 })
        let target = try require(recipe.targets.first)
        try expectEqual(target.path, "src/store.ts")
        try expectEqual(target.line, 56)
        let callout = try require(target.callouts.first)
        try expectEqual(callout.startLine, 56)
        try expectEqual(callout.endLine, 70)
        try expectEqual(recipe.targets.last?.callouts, [])
        let document = try await LocalAdapter().fetch(target: target)
        try expectEqual(document.resolvedPath, fixture.standardizedFileURL.path)
        try expectEqual(document.target.line, 56)
    }

    private static func require<Value>(
        _ value: Value?, file: StaticString = #filePath, line: UInt = #line
    ) throws -> Value {
        guard let value else { throw AssertionFailure(message: "Expected a value", file: file, line: line) }
        return value
    }
}
