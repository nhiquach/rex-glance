import Darwin
import Foundation
import GlanceCore
@testable import AppCore

enum RemoteWebClientTests {
    private static let suite = "remote-web-client"
    private static let host = "devbox-b.example.test"
    private static let url = "http://localhost:3000"
    private static let labels = [
        "devbox-b.example.test 127.0.0.1:49152 → localhost:3000",
        "devbox-a.example.test 127.0.0.1:49153 → localhost:5173",
    ]

    static func register(_ runner: TestRunner) {
        runner.test(suite, "IPC status round-trips optional web forwards") {
            for forwards in [nil, [], labels] as [[String]?] {
                let response = IPCResponse(ok: true, activeForwards: forwards)
                let json = try JSONEncoder().encode(response)
                let fields = try require(JSONSerialization.jsonObject(with: json) as? [String: Any])
                try expectEqual(fields.keys.contains("activeForwards"), forwards != nil)
                try expectEqual(fields["activeForwards"] as? [String], forwards)
                try expectEqual(try JSONDecoder().decode(IPCResponse.self, from: json), response)
            }
        }

        runner.test(suite, "CLI status renders active forwards in text and JSON") {
            let directory = "/tmp/glance-\(UUID())"
            let socketPath = directory + "/hud.sock"
            defer { try? FileManager.default.removeItem(atPath: directory) }

            for forwards in [nil, [], labels] as [[String]?] {
                let response = IPCResponse(
                    ok: true, message: "Ready — hud.sock active", recentTargets: ["src/app.ts"],
                    activeForwards: forwards
                )
                let server = UnixSocketServer(path: socketPath) { request in
                    guard request.command == .status else { return IPCResponse(ok: false, message: "Expected status") }
                    return response
                }
                try server.start()
                defer { server.stop() }

                let baseText = "Ready — hud.sock active\nRecent targets\n  src/app.ts\n"
                let forwardText = forwards == labels
                    ? "Web forwards (2):\n  - \(labels[0])\n  - \(labels[1])\n"
                    : ""
                let text = try runStatus(["--text"], socketPath: socketPath)
                try expectEqual(text, baseText + forwardText)

                let json = try runStatus(["--json"], socketPath: socketPath)
                let fields = try require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
                try expectEqual(fields.keys.contains("activeForwards"), forwards != nil)
                try expectEqual(fields["activeForwards"] as? [String], forwards)
                try expectEqual(try JSONDecoder().decode(IPCResponse.self, from: Data(json.utf8)), response)
                try expectEqual(try runStatus([], socketPath: socketPath), json)
            }
        }

        runner.test(suite, "MCP lists four tools and describes managed loopback forwards") {
            let server = GlanceMCPServer()
            let result = try rpc(server, method: "tools/list")
            let tools = try require(result["tools"] as? [[String: Any]])
            try expectEqual(tools.compactMap { $0["name"] as? String }, [
                "glance_request_review", "glance_show_preview", "glance_inbox_list", "glance_review_status",
            ])
            for tool in tools.prefix(2) {
                let schema = try require(tool["inputSchema"] as? [String: Any])
                let properties = try require(schema["properties"] as? [String: [String: Any]])
                let description = try require(properties["url"]?["description"] as? String)
                for phrase in [url, "server", "SSH -L", "original URL", "remote crop upload origin"] {
                    try expect(description.contains(phrase), "Expected URL description to mention \(phrase)")
                }
            }
        }

        runner.test(suite, "MCP preview and review forward remote loopback URLs verbatim") {
            for (name, command): (String, IPCCommand) in [
                ("glance_show_preview", .open), ("glance_request_review", .review),
            ] {
                let server = GlanceMCPServer { request in
                    try expectEqual(request.command, command)
                    if command == .review { try expectEqual(request.review?.targets.count, 1) }
                    let target = try require(request.target ?? request.review?.targets.first)
                    try expectEqual(target.server, host)
                    try expectEqual(target.sessionID, "session:demo")
                    try expectEqual(target.path, url)
                    try expectEqual(target.mode, .web)
                    return IPCResponse(ok: true, message: "Received remote URL")
                }
                var arguments: [String: Any] = ["url": url, "server": host, "session": "session:demo"]
                if command == .review { arguments["wait"] = false }
                let result = try rpc(server, method: "tools/call", params: ["name": name, "arguments": arguments])
                try expectEqual(result["isError"] as? Bool, false)
            }
        }

        runner.test(suite, "skill documents origin-aware remote web previews") {
            for phrase in [
                "origin-aware remote dev-server", "glance-remote open \(url)",
                "glance-remote review \(url) --wait", "Mac loopback SSH `-L` forward per (host, port)",
                "remote host badge", "notes and crops tied to the originating remote host",
                "cleans up forwards automatically",
            ] {
                try expect(GlanceSkill.contents.contains(phrase), "Expected skill to mention \(phrase)")
            }
        }
    }

    private static func runStatus(_ flags: [String], socketPath: String) throws -> String {
        let output = Pipe()
        fflush(nil)
        let original = dup(STDOUT_FILENO)
        try expect(original >= 0, "Could not duplicate stdout")
        defer { close(original) }
        try expect(dup2(output.fileHandleForWriting.fileDescriptor, STDOUT_FILENO) >= 0, "Could not redirect stdout")
        let code = GlanceCLI.run(["status"] + flags, socketPath: socketPath)
        fflush(nil)
        try expect(dup2(original, STDOUT_FILENO) >= 0, "Could not restore stdout")
        try output.fileHandleForWriting.close()
        try expectEqual(code, 0)
        return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    private static func rpc(
        _ server: GlanceMCPServer, method: String, params: [String: Any] = [:]
    ) throws -> [String: Any] {
        let request = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": method, "params": params,
        ])
        let response = try require(server.response(to: String(decoding: request, as: UTF8.self)))
        let envelope = try require(JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
        return try require(envelope["result"] as? [String: Any])
    }

    private static func require<T>(_ value: T?, line: UInt = #line) throws -> T {
        guard let value else { throw AssertionFailure(message: "Expected a value", file: #filePath, line: line) }
        return value
    }
}
