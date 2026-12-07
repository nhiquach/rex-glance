import Foundation
import GlanceCore
@testable import AppCore

enum ReceiptClientTests {
    private static let suite = "receipt-client"

    static func register(_ runner: TestRunner) {
        runner.test(suite, "CLI review trims and validates idempotency keys") {
            for key in ["retry-1", "  retry-1\n"] {
                let parsed = try CLIArguments.parse(["review", "foo.swift", "--idempotency-key", key, "--wait"])
                guard case let .review(review, _, _) = parsed else {
                    throw AssertionFailure(message: "Expected a review request", file: #filePath, line: #line)
                }
                try expectEqual(review.idempotencyKey, "retry-1")
                try expect(review.wait)
            }
            for key in ["", " \t\n"] {
                try expectUsageError(["review", "foo.swift", "--idempotency-key", key], containing: "Missing value for --idempotency-key.")
            }
        }

        runner.test(suite, "CLI review status parses UUID, key and flags") {
            let id = UUID()
            try expectEqual(
                try CLIArguments.parse(["review", "status", id.uuidString, "--wait", "--timeout", "30", "--json"]),
                .reviewStatus(reviewID: id, idempotencyKey: nil, wait: true, timeoutSeconds: 30, json: true, launch: true)
            )
            try expectEqual(
                try CLIArguments.parse(["review", "status", "--idempotency-key", "retry-1"]),
                .reviewStatus(reviewID: nil, idempotencyKey: "retry-1", wait: false, timeoutSeconds: nil, json: false, launch: true)
            )
            try expectEqual(
                try CLIArguments.parse(["review", "status", "--no-launch", "--idempotency-key", " retry-1 "]),
                .reviewStatus(reviewID: nil, idempotencyKey: "retry-1", wait: false, timeoutSeconds: nil, json: false, launch: false)
            )
        }

        runner.test(suite, "CLI distinguishes review paths from the status subcommand") {
            for path in ["status.swift", "status"] {
                let pathArguments = path == "status" ? ["--", path] : [path]
                let parsed = try CLIArguments.parse(["review"] + pathArguments)
                guard case let .review(review, _, _) = parsed else {
                    throw AssertionFailure(message: "Expected a file review", file: #filePath, line: #line)
                }
                try expectEqual(review.targets.map(\.path), [path])
            }
        }

        runner.test(suite, "CLI review status rejects invalid selectors and timeouts") {
            let prefix = ["review", "status"]
            let id = UUID().uuidString
            try expectUsageError(prefix, containing: "Provide exactly one review ID or --idempotency-key")
            try expectUsageError(prefix + ["not-a-uuid"], containing: "Expected a UUID")
            try expectUsageError(prefix + [id, "--idempotency-key", "retry-1"], containing: "Provide exactly one")
            try expectUsageError(prefix + ["--idempotency-key", ""], containing: "Missing value for --idempotency-key.")
            for timeout in ["0", "-1", "NaN", "inf", "1e12", "invalid"] {
                try expectUsageError(prefix + [id, "--timeout", timeout], containing: "requires a positive duration")
            }
        }

        runner.test(suite, "MCP advertises review key and status schemas") {
            let response = try rpc(GlanceMCPServer(), method: "tools/list")
            let result = try require(response["result"] as? [String: Any])
            let tools = try require(result["tools"] as? [[String: Any]])
            try expectEqual(tools.compactMap { $0["name"] as? String }, [
                "glance_request_review", "glance_show_preview", "glance_inbox_list", "glance_review_status",
            ])
            let review = try require(tools.first { $0["name"] as? String == "glance_request_review" })
            let reviewSchema = try require(review["inputSchema"] as? [String: Any])
            let reviewProperties = try require(reviewSchema["properties"] as? [String: [String: Any]])
            try expectEqual(reviewProperties["idempotency_key"]?["type"] as? String, "string")
            try expectEqual(reviewProperties["idempotency_key"]?["minLength"] as? Int, 1)

            let status = try require(tools.first { $0["name"] as? String == "glance_review_status" })
            let statusSchema = try require(status["inputSchema"] as? [String: Any])
            try expectEqual(statusSchema["anyOf"] as? [[String: [String]]], [
                ["required": ["review_id"]], ["required": ["idempotency_key"]],
            ])
            let statusProperties = try require(statusSchema["properties"] as? [String: [String: Any]])
            try expectEqual(statusProperties["review_id"]?["minLength"] as? Int, 1)
            try expectEqual(statusProperties["idempotency_key"]?["minLength"] as? Int, 1)
            try expectEqual(statusProperties["wait"]?["default"] as? Bool, false)
            try expectEqual(statusProperties["timeout_seconds"]?["exclusiveMinimum"] as? Int, 0)
        }

        runner.test(suite, "MCP review forwards idempotency keys and preserves response shapes") {
            let receipt = ReviewReceipt(reviewID: UUID(), idempotencyKey: "retry-1", state: .pending)
            let decision = ReviewResult(reviewID: receipt.reviewID, decision: .approved)
            let server = GlanceMCPServer { request in
                try expectEqual(request.command, .review)
                let review = try require(request.review)
                try expectEqual(review.idempotencyKey, "retry-1")
                if review.question == "Changed request" {
                    return IPCResponse(ok: false, message: "Idempotency key conflict.", conflict: true)
                }
                if review.wait { return IPCResponse(ok: true, reviewResult: decision) }
                return IPCResponse(ok: true, reviewID: receipt.reviewID, reviewReceipt: receipt)
            }

            var arguments: [String: Any] = ["paths": ["foo.swift"], "idempotency_key": " retry-1 ", "wait": false]
            let reply = try toolCall(server, "glance_request_review", arguments)
            let envelope = try JSONDecoder().decode(IPCResponse.self, from: toolContent(reply))
            try expectEqual(envelope.reviewID, receipt.reviewID)
            try expectEqual(envelope.reviewReceipt, receipt)

            arguments.removeValue(forKey: "wait")
            let waiting = try toolCall(server, "glance_request_review", arguments)
            try expectEqual(try JSONDecoder().decode(ReviewResult.self, from: toolContent(waiting)), decision)

            arguments["question"] = "Changed request"
            let conflict = try toolCall(server, "glance_request_review", arguments)
            try expectEqual(String(decoding: try toolContent(conflict, isError: true), as: UTF8.self), "Idempotency key conflict.")

            for key in ["", " \t\n", "retry\u{0}1"] {
                let invalid = try toolCall(server, "glance_request_review", ["paths": ["foo.swift"], "idempotency_key": key])
                try expectInvalidArguments(invalid, containing: key.utf8.contains(0) ? "NUL bytes" : "idempotency_key")
            }
        }

        runner.test(suite, "MCP review status queries by UUID or key and returns receipts with attachments") {
            let pending = ReviewReceipt(reviewID: UUID(), idempotencyKey: "retry-1", state: .pending)
            let decision = ReviewResult(reviewID: pending.reviewID, decision: .changesRequested, failedCropCount: 1)
            let completed = ReviewReceipt(
                reviewID: pending.reviewID, idempotencyKey: "retry-1", state: .completed,
                completedAt: Date(), result: decision,
                attachmentStatus: [CropAttachmentSummary(noteID: UUID(), status: .uploadFailed, error: "Upload failed.")]
            )
            let server = GlanceMCPServer { request in
                try expectEqual(request.command, .reviewStatus)
                if request.reviewID == pending.reviewID {
                    try expectEqual(request, IPCRequest(command: .reviewStatus, reviewID: pending.reviewID, wait: false))
                    return IPCResponse(ok: true, reviewReceipt: pending)
                }
                if request.idempotencyKey == "missing" {
                    return IPCResponse(ok: false, message: "Review not found.")
                }
                try expectEqual(request, IPCRequest(
                    command: .reviewStatus, idempotencyKey: "retry-1", wait: true, timeoutSeconds: 30
                ))
                return IPCResponse(ok: true, reviewReceipt: completed)
            }

            let byID = try toolCall(server, "glance_review_status", ["review_id": pending.reviewID.uuidString])
            try expectEqual(try JSONDecoder().decode(ReviewReceipt.self, from: toolContent(byID)), pending)
            let byKey = try toolCall(server, "glance_review_status", [
                "idempotency_key": " retry-1 ", "wait": true, "timeout_seconds": 30,
            ])
            try expectEqual(try JSONDecoder().decode(ReviewReceipt.self, from: toolContent(byKey)), completed)
            let missing = try toolCall(server, "glance_review_status", ["idempotency_key": "missing"])
            try expectEqual(String(decoding: try toolContent(missing, isError: true), as: UTF8.self), "Review not found.")
        }

        runner.test(suite, "MCP review status rejects invalid arguments before transport") {
            let server = GlanceMCPServer { _ in IPCResponse(ok: false, message: "Unexpected transport call.") }
            let invalidInputs: [([String: Any], String)] = [
                ([:], "Provide review_id or idempotency_key"),
                (["review_id": "not-a-uuid"], "valid UUID"),
                (["review_id": "not-a-uuid", "idempotency_key": "retry-1"], "valid UUID"),
                (["review_id": UUID().uuidString, "idempotency_key": "retry-1"], "not both"),
                (["idempotency_key": ""], "idempotency_key"),
                (["idempotency_key": " \n"], "idempotency_key"),
                (["idempotency_key": "bad\u{0}key"], "NUL bytes"),
                (["idempotency_key": "retry-1", "timeout_seconds": 0], "positive supported duration"),
                (["idempotency_key": "retry-1", "timeout_seconds": -1], "positive supported duration"),
                (["idempotency_key": "retry-1", "timeout_seconds": 1e12], "positive supported duration"),
            ]
            for (arguments, message) in invalidInputs {
                try expectInvalidArguments(try toolCall(server, "glance_review_status", arguments), containing: message)
            }
        }

        runner.test(suite, "CLI review status waits for a receipt over a Unix socket") {
            let receipt = ReviewReceipt(
                reviewID: UUID(), idempotencyKey: "retry-1", state: .pending,
                deadlineAt: Date().addingTimeInterval(60), hasParkedDraft: true
            )
            let request = IPCRequest(command: .reviewStatus, reviewID: receipt.reviewID, wait: true, timeoutSeconds: 0.25)
            let response = IPCResponse(ok: true, reviewID: receipt.reviewID, reviewReceipt: receipt)
            let directory = "/tmp/glance-receipt-\(UUID())"
            let path = directory + "/hud.sock"
            let server = UnixSocketServer(path: path) { received in
                guard received == request else { return IPCResponse(ok: false, message: "Unexpected status request.") }
                // Exceed the ordinary socket deadline while staying within the wait deadline plus grace period.
                try? await Task.sleep(for: .milliseconds(2_100))
                return response
            }
            defer {
                server.stop()
                try? FileManager.default.removeItem(atPath: directory)
            }
            try server.start()
            let (reply, _) = try await Task.detached {
                try GlanceCLI.send(request, launch: false, socketPath: path)
            }.value
            try expectEqual(reply, response)
        }
    }

    private static func expectUsageError(_ arguments: [String], containing message: String) throws {
        do {
            _ = try CLIArguments.parse(arguments)
            try expect(false, "Expected a usage error for \(arguments)")
        } catch let error as CLIArguments.UsageError {
            try expect(error.message.contains(message), error.message)
        }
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

    private static func toolContent(_ response: [String: Any], isError: Bool = false) throws -> Data {
        let result = try require(response["result"] as? [String: Any])
        try expectEqual(result["isError"] as? Bool, isError)
        let text = try require((result["content"] as? [[String: String]])?.first?["text"])
        return Data(text.utf8)
    }

    private static func expectInvalidArguments(_ response: [String: Any], containing message: String) throws {
        let error = try require(response["error"] as? [String: Any])
        try expectEqual(error["code"] as? Int, -32602)
        try expect((error["message"] as? String)?.contains(message) == true, "Expected error containing \(message)")
    }

    private static func require<T>(_ value: T?, line: UInt = #line) throws -> T {
        guard let value else { throw AssertionFailure(message: "Expected a value", file: #filePath, line: line) }
        return value
    }
}
