import Foundation
import GlanceCore
@testable import AppCore

enum DeltaClientTests {
    private static let suite = "delta-client"

    static func register(_ runner: TestRunner) {
        runner.test(suite, "CLI parses both forms of --parent") {
            let parent = UUID()
            let value = " \(parent.uuidString.lowercased())\n"
            for flags in [["--parent", value], ["--parent=\(value)"]] {
                let (request, json, launch) = try parseReview(["review", "Sources/App.swift"] + flags + ["--json", "--no-launch"])
                try expectEqual(request.parentReviewID, parent)
                try expectEqual(request.targets.map(\.path), ["Sources/App.swift"])
                try expect(json)
                try expect(!launch)
            }
        }

        runner.test(suite, "CLI rejects missing and invalid --parent values") {
            for (flags, message) in [
                (["--parent"], "Missing value for --parent"),
                (["--parent", "--wait"], "Missing value for --parent"),
                (["--parent", " \t"], "Missing value for --parent"),
                (["--parent="], "Missing value for --parent"),
                (["--parent", "not-a-uuid"], "--parent requires a valid review UUID"),
                (["--parent=not-a-uuid"], "--parent requires a valid review UUID"),
            ] {
                do {
                    _ = try CLIArguments.parse(["review"] + flags)
                    try expect(false, "Expected a usage error for \(flags)")
                } catch let error as CLIArguments.UsageError {
                    try expect(error.message.contains(message), error.message)
                }
            }
        }

        runner.test(suite, "MCP advertises an optional parent review UUID") {
            let response = try rpc(GlanceMCPServer(), method: "tools/list")
            let result = try require(response["result"] as? [String: Any])
            let tools = try require(result["tools"] as? [[String: Any]])
            let review = try require(tools.first { $0["name"] as? String == "glance_request_review" })
            let schema = try require(review["inputSchema"] as? [String: Any])
            let properties = try require(schema["properties"] as? [String: [String: Any]])
            try expectEqual(properties["parent_review_id"]?["type"] as? String, "string")
            try expectEqual(schema["anyOf"] as? [[String: [String]]], [
                ["required": ["paths"]], ["required": ["base"]], ["required": ["url"]],
            ])
            try expect(schema["required"] == nil)
        }

        runner.test(suite, "MCP forwards parent IDs and returns manifests in results and receipts") {
            let (result, receipt) = makeReview(parent: UUID())
            let parent = try require(result.reviewedManifest?.parentReviewID)
            let server = GlanceMCPServer { request in
                if request.command == .reviewStatus {
                    try expectEqual(request.reviewID, result.reviewID)
                    return IPCResponse(ok: true, reviewReceipt: receipt)
                }
                try expectEqual(request.command, .review)
                let review = try require(request.review)
                try expectEqual(review.parentReviewID, parent)
                if review.wait { return IPCResponse(ok: true, reviewResult: result) }
                return IPCResponse(ok: true, reviewID: receipt.reviewID, reviewReceipt: receipt)
            }
            var arguments: [String: Any] = [
                "paths": ["Sources/App.swift"], "parent_review_id": " \(parent.uuidString.lowercased())\n",
            ]
            let decision = try toolCall(server, "glance_request_review", arguments)
            try expectEqual(try JSONDecoder().decode(ReviewResult.self, from: toolContent(decision)), result)

            arguments["wait"] = false
            let queued = try toolCall(server, "glance_request_review", arguments)
            let envelope = try JSONDecoder().decode(IPCResponse.self, from: toolContent(queued))
            try expectEqual(envelope.reviewReceipt, receipt)

            let status = try toolCall(server, "glance_review_status", ["review_id": result.reviewID.uuidString])
            try expectEqual(try JSONDecoder().decode(ReviewReceipt.self, from: toolContent(status)), receipt)
        }

        runner.test(suite, "MCP rejects invalid parent IDs before transport") {
            let server = GlanceMCPServer { _ in return IPCResponse(ok: false, message: "Unexpected transport call.") }
            let invalid: [(Any, String)] = [
                ("", "valid UUID"), (" \n", "valid UUID"), ("not-a-uuid", "valid UUID"),
                (42, "string"), (false, "string"), (NSNull(), "string"),
            ]
            for (value, message) in invalid {
                let reply = try toolCall(server, "glance_request_review", [
                    "paths": ["Sources/App.swift"], "parent_review_id": value,
                ])
                let error = try require(reply["error"] as? [String: Any])
                try expectEqual(error["code"] as? Int, -32602)
                try expect((error["message"] as? String)?.contains("parent_review_id") == true)
                try expect((error["message"] as? String)?.contains(message) == true)
            }
        }

        runner.test(suite, "Result and receipt JSON round-trip the reviewed manifest") {
            let parent = UUID()
            let (result, receipt) = makeReview(parent: parent)
            let encoder = JSONEncoder()
            let decoder = JSONDecoder()
            let resultJSON = try encoder.encode(result)
            let receiptJSON = try encoder.encode(receipt)
            try expectEqual(try decoder.decode(ReviewResult.self, from: resultJSON), result)
            try expectEqual(try decoder.decode(ReviewReceipt.self, from: receiptJSON), receipt)

            let object = try require(try JSONSerialization.jsonObject(with: resultJSON) as? [String: Any])
            let manifest = try require(object["reviewedManifest"] as? [String: Any])
            try expectEqual(manifest["parentReviewID"] as? String, parent.uuidString)
            try expectEqual(manifest["scopePaths"] as? [String], ["Sources/App.swift", "Sources/Helper.swift"])
            let artifact = try require((manifest["viewedArtifacts"] as? [[String: Any]])?.first)
            var expected: [String: AnyHashable] = [
                "host": "local", "worktree": "/repo", "base": "main", "path": "Sources/App.swift",
                "diffSide": "working", "contentDigest": "content", "diffDigest": "diff", "frameDigest": "frame",
            ]
            expected["viewed"] = true
            try expectEqual(artifact as? [String: AnyHashable], expected)
        }

        runner.test(suite, "CLI submits a delta review over a Unix socket and receives a manifest") {
            let parent = UUID()
            let (request, _, launch) = try parseReview([
                "review", "Sources/App.swift", "--parent", parent.uuidString, "--wait", "--json", "--no-launch",
            ])
            let (result, _) = makeReview(parent: parent, id: request.reviewID)
            let directory = "/tmp/glance-delta-\(UUID())"
            let path = directory + "/hud.sock"
            let server = UnixSocketServer(path: path) { received in
                guard received.command == .review, received.review == request, received.review?.parentReviewID == parent else {
                    return IPCResponse(ok: false, message: "Unexpected delta review request.")
                }
                return IPCResponse(ok: true, reviewResult: result)
            }
            defer {
                server.stop()
                try? FileManager.default.removeItem(atPath: directory)
            }
            try server.start()
            let (reply, _) = try await Task.detached {
                try GlanceCLI.send(IPCRequest(command: .review, review: request), launch: launch, socketPath: path)
            }.value
            try expect(reply.ok, reply.message ?? "Expected a successful response")
            try expectEqual(reply.reviewResult, result)
        }
    }

    private static func parseReview(_ arguments: [String]) throws -> (ReviewRequest, Bool, Bool) {
        guard case let .review(request, json, launch) = try CLIArguments.parse(arguments, environment: [:]) else {
            throw AssertionFailure(message: "Expected a review command", file: #filePath, line: #line)
        }
        return (request, json, launch)
    }

    private static func makeReview(parent: UUID, id: UUID = UUID()) -> (ReviewResult, ReviewReceipt) {
        let manifest = ReviewedManifest(
            parentReviewID: parent, capturedAt: Date(timeIntervalSinceReferenceDate: 100),
            viewedArtifacts: [
                ArtifactSnapshotDigest(
                    host: "local", worktree: "/repo", base: "main", path: "Sources/App.swift", diffSide: "working",
                    contentDigest: "content", diffDigest: "diff", frameDigest: "frame", viewed: true
                ),
                ArtifactSnapshotDigest(host: "local", path: "Sources/Helper.swift", viewed: false),
            ],
            scopePaths: ["Sources/App.swift", "Sources/Helper.swift"]
        )
        let result = ReviewResult(reviewID: id, decision: .approved, reviewedManifest: manifest)
        return (result, ReviewReceipt(reviewID: id, state: .completed, result: result))
    }

    private static func rpc(
        _ server: GlanceMCPServer, method: String, params: [String: Any] = [:]
    ) throws -> [String: Any] {
        let request = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": method, "params": params,
        ])
        let response = try require(server.response(to: String(decoding: request, as: UTF8.self)))
        return try require(JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
    }

    private static func toolCall(
        _ server: GlanceMCPServer, _ name: String, _ arguments: [String: Any]
    ) throws -> [String: Any] {
        try rpc(server, method: "tools/call", params: ["name": name, "arguments": arguments])
    }

    private static func toolContent(_ response: [String: Any]) throws -> Data {
        let result = try require(response["result"] as? [String: Any])
        try expectEqual(result["isError"] as? Bool, false)
        let text = try require((result["content"] as? [[String: String]])?.first?["text"])
        return Data(text.utf8)
    }

    private static func require<T>(_ value: T?, line: UInt = #line) throws -> T {
        guard let value else { throw AssertionFailure(message: "Expected a value", file: #filePath, line: line) }
        return value
    }
}
