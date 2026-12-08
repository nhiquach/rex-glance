import CoreFoundation
import Foundation
import GlanceCore
import RemoteTransport

public struct GlanceMCPServer: Sendable {
    public typealias Transport = @Sendable (IPCRequest) throws -> IPCResponse
    private let transport: Transport

    public init(transport: Transport? = nil) {
        self.transport = transport ?? { try GlanceCLI.send($0, launch: $0.command != .inbox).0 }
    }

    public func run() {
        let workers = DispatchGroup()
        let output = DispatchQueue(label: "glance.mcp.stdout")
        while let line = readLine() {
            DispatchQueue.global().async(group: workers) {
                guard let response = response(to: line) else { return }
                output.sync { FileHandle.standardOutput.write(Data((response + "\n").utf8)) }
            }
        }
        workers.wait()
    }

    public func response(to line: String) -> String? {
        let response: Any
        do {
            let message = try JSONSerialization.jsonObject(with: Data(line.utf8), options: .fragmentsAllowed)
            if let batch = message as? [Any], !batch.isEmpty {
                let replies = batch.compactMap(handle)
                guard !replies.isEmpty else { return nil }
                response = replies
            } else {
                guard let reply = handle(message) else { return nil }
                response = reply
            }
        } catch {
            response = Self.error(.init(code: -32700, message: "Parse error"), id: NSNull())
        }
        guard let data = try? JSONSerialization.data(withJSONObject: response, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func handle(_ message: Any) -> [String: Any]? {
        guard let request = message as? [String: Any], request["jsonrpc"] as? String == "2.0",
              let method = request["method"] as? String else {
            return Self.error(.init(code: -32600, message: "Invalid Request"), id: NSNull())
        }
        // Notifications have no ID and never produce a response.
        guard let id = request["id"] else { return nil }
        let numericID = (id as? NSNumber).map { CFGetTypeID($0) != CFBooleanGetTypeID() } ?? false
        guard id is String || numericID else {
            return Self.error(.init(code: -32600, message: "Invalid Request ID"), id: NSNull())
        }
        do {
            let params = try Self.object(request["params"])
            let result: [String: Any]
            switch method {
            case "initialize":
                result = [
                    "protocolVersion": "2024-11-05",
                    "capabilities": ["tools": [String: Any]()],
                    "serverInfo": ["name": "rex-glance", "version": "1.0.0"],
                ]
            case "ping":
                result = [:]
            case "tools/list":
                result = ["tools": Tool.allCases.map(\.definition)]
            case "tools/call":
                result = try callTool(params)
            default:
                throw RPCError(code: -32601, message: "Method not found: \(method)")
            }
            return ["jsonrpc": "2.0", "id": id, "result": result]
        } catch let error as RPCError {
            return Self.error(error, id: id)
        } catch {
            return Self.error(.init(code: -32603, message: "Internal error"), id: id)
        }
    }

    private func callTool(_ params: [String: Any]) throws -> [String: Any] {
        guard let name = params["name"] as? String else { throw RPCError.invalid("A tool name is required.") }
        guard let tool = Tool(rawValue: name) else { throw RPCError.invalid("Unknown tool: \(name)") }
        let arguments = try Self.object(params["arguments"])
        guard Set(arguments.keys).isSubset(of: Set(tool.properties.keys)) else {
            throw RPCError.invalid("Unexpected arguments for \(name).")
        }
        let parentReviewID: UUID?
        if let value = arguments["parent_review_id"] {
            guard let value = value as? String else {
                throw RPCError.invalid("parent_review_id must be a string.")
            }
            guard let id = UUID(uuidString: value.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw RPCError.invalid("parent_review_id must be a valid UUID.")
            }
            parentReviewID = id
        } else {
            parentReviewID = nil
        }
        guard !arguments.values.contains(where: { $0 is NSNull }) else {
            throw RPCError.invalid("Omit optional arguments instead of passing null.")
        }
        let input: ToolInput
        do {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            input = try decoder.decode(ToolInput.self, from: JSONSerialization.data(withJSONObject: arguments))
        } catch {
            throw RPCError.invalid("Invalid argument types or values for \(name).")
        }
        func containsNul(_ value: String?) -> Bool { value?.utf8.contains(0) == true }
        if containsNul(input.base) || containsNul(input.pwd) || containsNul(input.path) ||
           containsNul(input.compareBefore) || containsNul(input.server) ||
           containsNul(input.block) || containsNul(input.session) || containsNul(input.url) ||
           containsNul(input.idempotencyKey) ||
           (input.paths?.contains(where: { $0.utf8.contains(0) }) == true) {
            throw RPCError.invalid("String arguments must not contain NUL bytes.")
        }
        let idempotencyKey = input.idempotencyKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        if idempotencyKey == "" { throw RPCError.invalid("idempotency_key must be nonempty.") }
        if let timeout = input.timeoutSeconds, !ReviewTiming.isValid(timeout) {
            throw RPCError.invalid("timeout_seconds must be a positive supported duration.")
        }
        if let base = input.base, base.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw RPCError.invalid("base must be nonempty.")
        }
        if input.pwd == "" { throw RPCError.invalid("pwd must be nonempty.") }
        if let url = input.url {
            guard !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw RPCError.invalid("url must be nonempty.")
            }
            guard input.compareBefore == nil, input.base == nil else {
                throw RPCError.invalid("url cannot be combined with compare_before or base.")
            }
        }
        if let before = input.compareBefore,
           input.mode == .web || ([before] + (input.paths ?? []) + [input.path].compactMap { $0 })
               .contains(where: GlanceURLParser.hasWebScheme) {
            throw RPCError.invalid("compare_before cannot be combined with a web URL.")
        }
        func validateWebTarget(_ target: GlanceTarget) throws {
            do { _ = try WebURLAdapter.validatedURL(for: target) }
            catch { throw RPCError.invalid(error.localizedDescription) }
        }
        let request: IPCRequest
        switch tool {
        case .inbox:
            request = IPCRequest(command: .inbox)
        case .preview:
            if input.url != nil, input.path != nil { throw RPCError.invalid("Provide either path or url.") }
            if let line = input.line, line <= 0 { throw RPCError.invalid("line must be positive.") }
            if input.path == "" || input.compareBefore == "" || (input.compareBefore != nil && input.path == nil) {
                throw RPCError.invalid("A comparison requires nonempty path and compare_before values.")
            }
            var target = input.targetWithEnvironmentDefaults
            target.line = input.line
            target.mode = input.mode ?? .auto
            if let url = input.url {
                target = CLIArguments.makeWebTarget(target, url: url)
            } else {
                target = CLIArguments.makeTarget(target, path: input.path, before: input.compareBefore)
            }
            try validateWebTarget(target)
            request = IPCRequest(command: .open, target: target)
        case .review:
            if let suppliedPaths = input.paths {
                if suppliedPaths.isEmpty {
                    throw RPCError.invalid("paths must not be empty; omit paths to review all files changed against base.")
                }
                if suppliedPaths.contains(where: \.isEmpty) {
                    throw RPCError.invalid("paths entries must be nonempty.")
                }
            } else if input.base == nil, input.url == nil {
                throw RPCError.invalid("Provide at least one nonempty path, a base ref, or a url.")
            }
            let paths = input.paths ?? []
            if let before = input.compareBefore, before.isEmpty || paths.count != 1 {
                throw RPCError.invalid("compare_before requires exactly one after path and a nonempty before path.")
            }
            let callouts: [AgentCallout]
            do {
                callouts = try (input.callouts ?? []).map(CLIArguments.parseCallout)
            } catch {
                throw RPCError.invalid(error.localizedDescription)
            }
            let actions = input.actions ?? [.approve, .requestChanges]
            guard !actions.isEmpty else { throw RPCError.invalid("actions must contain at least one review action.") }
            let target = input.targetWithEnvironmentDefaults
            let reviewPaths = paths.isEmpty && input.url == nil ? [nil] : paths.map(Optional.some)
            var targets = reviewPaths.map {
                CLIArguments.makeTarget(target, path: $0, before: input.compareBefore, callouts: callouts)
            }
            if let url = input.url { targets.append(CLIArguments.makeWebTarget(target, url: url, callouts: callouts)) }
            try targets.forEach(validateWebTarget)
            let review = ReviewRequest(
                targets: targets, question: input.question, actions: actions, wait: input.wait ?? true,
                timeoutSeconds: input.timeoutSeconds, idempotencyKey: idempotencyKey, parentReviewID: parentReviewID
            )
            request = IPCRequest(command: .review, review: review)
        case .reviewStatus:
            let reviewID: UUID?
            if let value = input.reviewId {
                guard let id = UUID(uuidString: value) else {
                    throw RPCError.invalid("review_id must be a valid UUID.")
                }
                reviewID = id
            } else {
                reviewID = nil
            }
            guard (reviewID != nil) != (idempotencyKey != nil) else {
                throw RPCError.invalid(
                    reviewID != nil && idempotencyKey != nil
                        ? "Provide either review_id or idempotency_key, not both."
                        : "Provide review_id or idempotency_key."
                )
            }
            request = IPCRequest(
                command: .reviewStatus, reviewID: reviewID, idempotencyKey: idempotencyKey,
                wait: input.wait ?? false, timeoutSeconds: input.timeoutSeconds
            )
        }
        do {
            let response = try transport(request)
            if !response.ok { return Self.content(response.message ?? "Rex Glance request failed.", isError: true) }
            switch tool {
            case .review:
                if let result = response.reviewResult { return try Self.jsonContent(result) }
                if request.review?.wait == true {
                    return Self.content("Rex Glance did not return a review decision.", isError: true)
                }
                return try Self.jsonContent(response)
            case .reviewStatus:
                guard let receipt = response.reviewReceipt else {
                    return Self.content("Rex Glance did not return a review receipt.", isError: true)
                }
                return try Self.jsonContent(receipt)
            case .preview:
                return Self.content(response.message ?? "HUD summoned")
            case .inbox:
                return try Self.jsonContent(response.inboxItems ?? [])
            }
        } catch {
            return Self.content(error.localizedDescription, isError: true)
        }
    }

    private static func object(_ value: Any?) throws -> [String: Any] {
        guard let value else { return [:] }
        guard let object = value as? [String: Any] else { throw RPCError.invalid("Expected an object.") }
        return object
    }

    private static func content(_ text: String, isError: Bool = false) -> [String: Any] {
        ["content": [["type": "text", "text": text]], "isError": isError]
    }

    private static func jsonContent(_ value: some Encodable) throws -> [String: Any] {
        let data = try JSONEncoder().encode(value)
        return content(String(decoding: data, as: UTF8.self))
    }

    private static func error(_ error: RPCError, id: Any) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": error.code, "message": error.message]]
    }

    private struct RPCError: Error {
        let code: Int
        let message: String

        static func invalid(_ message: String) -> Self { Self(code: -32602, message: message) }
    }

    private struct ToolInput: Decodable {
        var paths: [String]?
        var path: String?
        var url: String?
        var line: Int?
        var mode: TargetMode?
        var question: String?
        var actions: [ReviewAction]?
        var callouts: [String]?
        var compareBefore: String?
        var base: String?
        var pwd: String?
        var server: String?
        var block: String?
        var session: String?
        var wait: Bool?
        var timeoutSeconds: Double?
        var reviewId: String?
        var idempotencyKey: String?

        var targetWithEnvironmentDefaults: GlanceTarget {
            var environment = ProcessInfo.processInfo.environment
            environment["PWD"] = environment["PWD"] ?? FileManager.default.currentDirectoryPath
            return CLIArguments.withEnvironmentDefaults(
                GlanceTarget(server: server, blockID: block, sessionID: session, pwd: pwd, diffBaseRef: base),
                environment: environment
            )
        }
    }

    private enum Tool: String, CaseIterable {
        case review = "glance_request_review"
        case preview = "glance_show_preview"
        case inbox = "glance_inbox_list"
        case reviewStatus = "glance_review_status"

        var properties: [String: [String: Any]] {
            let string: [String: Any] = ["type": "string"]
            let nonEmptyString: [String: Any] = ["type": "string", "minLength": 1]
            let strings: [String: Any] = ["type": "array", "items": string]
            var properties: [String: [String: Any]] = [
                "server": string, "block": string, "session": string,
                "pwd": [
                    "type": "string", "minLength": 1,
                    "description": "Working directory used to resolve relative paths or locate the Git repository (local path, or remote path when server is set)",
                ],
                "compare_before": nonEmptyString,
                "url": [
                    "type": "string", "minLength": 1,
                    "description": "HTTP or HTTPS URL to preview in the HUD. A loopback URL such as http://localhost:3000 with server set automatically uses a managed SSH -L forward through the named Rex host, preserving the original URL and remote crop upload origin.",
                ],
                "base": [
                    "type": "string", "minLength": 1,
                    "description": "Git base ref to compare the working tree against (e.g. main, origin/main, HEAD~3)",
                ],
            ]
            switch self {
            case .review:
                properties["paths"] = ["type": "array", "items": nonEmptyString, "minItems": 1]
                properties["question"] = string
                properties["actions"] = [
                    "type": "array", "items": ["type": "string", "enum": ["approve", "request-changes"]], "minItems": 1,
                ]
                properties["callouts"] = strings
                properties["wait"] = ["type": "boolean", "default": true]
                properties["timeout_seconds"] = ["type": "number", "exclusiveMinimum": 0]
                properties["idempotency_key"] = nonEmptyString
                properties["parent_review_id"] = [
                    "type": "string",
                    "description": "Optional parent review UUID for a follow-up delta review ('Review the fix').",
                ]
            case .reviewStatus:
                return [
                    "review_id": nonEmptyString,
                    "idempotency_key": nonEmptyString,
                    "wait": ["type": "boolean", "default": false],
                    "timeout_seconds": ["type": "number", "exclusiveMinimum": 0],
                ]
            case .preview:
                properties["path"] = nonEmptyString
                properties["line"] = ["type": "integer", "minimum": 1]
                properties["mode"] = ["type": "string", "enum": ["auto", "diff", "file", "asset", "web"]]
            case .inbox:
                return [:]
            }
            return properties
        }

        var definition: [String: Any] {
            let description: String
            switch self {
            case .review: description = "Request human review of files or a live web page in Rex Glance."
            case .preview: description = "Open a file, a live web page, or a focused pane in the Rex Glance HUD."
            case .inbox: description = "List waiting review and agent status items."
            case .reviewStatus:
                description = "Check the status or retrieve the durable receipt of a Rex Glance review by review_id or idempotency_key."
            }
            var schema: [String: Any] = ["type": "object", "properties": properties, "additionalProperties": false]
            if self == .review {
                schema["anyOf"] = [["required": ["paths"]], ["required": ["base"]], ["required": ["url"]]]
            } else if self == .reviewStatus {
                schema["anyOf"] = [["required": ["review_id"]], ["required": ["idempotency_key"]]]
            }
            return ["name": rawValue, "description": description, "inputSchema": schema]
        }
    }
}
