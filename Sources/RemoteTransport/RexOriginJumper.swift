import Foundation
import GlanceCore

public struct RexOriginJumper: RexOriginJumperProtocol {
    private let runRex: @Sendable ([String], String?) async throws -> String

    public init() {
        self.init(runRex: { try await RexCLI.run($0, server: $1).stdoutText })
    }

    public init(runRex: @escaping @Sendable ([String], String?) async throws -> String) {
        self.runRex = runRex
    }

    public func jump(server: String?, sessionID: String?, blockID: String) async -> PaneJumpResult {
        let server = RexScreen.server(for: GlanceTarget(server: server))
        var destination = [server, sessionID ?? blockID, blockID].compactMap { $0 }.joined(separator: " · ")
        var operation = "Look up originating Rex pane"
        do {
            guard let pane = try await findPane(blockID, sessionID: sessionID, server: server) else {
                return .failed(destination: destination, reason: "Originating pane \(blockID) is closed or no longer exists")
            }
            try Task.checkCancellation()
            destination = [server, pane.sessionID, blockID].compactMap { $0 }.joined(separator: " · ")

            // Resolve and disambiguate the owning client BEFORE mutating server focus.
            operation = "List connected Rex clients"
            let rows = try await list("clients", arguments: ["client", "list", "--json"], server: server)
            try Task.checkCancellation()
            let clients = rows.compactMap(Client.init)
            guard !clients.isEmpty else {
                return .failed(destination: destination, reason: "No connected macOS Rex client found")
            }
            let attached = clients.filter { $0.sessionIDs.contains(pane.sessionID) || $0.activeSessionID == pane.sessionID }
            let owner = clients.first { $0.id == pane.owner }
                ?? (attached.count == 1 ? attached.first : nil)
                ?? (clients.count == 1 ? clients.first : nil)
            guard let owner else {
                return .failed(
                    destination: destination,
                    reason: "Multiple connected Rex clients found; cannot select session unambiguously"
                )
            }

            try Task.checkCancellation()
            operation = "Focus Rex block \(blockID)"
            _ = try await runRex(["focus", "-s", pane.sessionID, blockID], server)

            if owner.activeSessionID != pane.sessionID {
                try Task.checkCancellation()
                operation = "Select Rex session \(pane.sessionID) on client \(owner.id)"
                _ = try await runRex(
                    ["-C", owner.id, "do", "session.select", "session_id=\(pane.sessionID)", "window_id=\(pane.windowID)"],
                    server
                )
            }
            return .focused(destination: destination)
        } catch {
            return .failed(destination: destination, reason: "\(operation) failed: \(error.localizedDescription)")
        }
    }

    private struct Pane {
        let sessionID: String
        let windowID: String
        let owner: String?
    }

    private struct Client {
        let id: String
        let sessionIDs: [String]
        let activeSessionID: String?

        init?(_ row: [String: Any]) {
            guard let id = row["client_id"] as? String, !id.isEmpty,
                  let info = row["info"] as? [String: Any],
                  info["kind"] as? String == "app", info["platform"] as? String == "macos",
                  row["connection_state"] as? String == "connected" else { return nil }
            self.id = id
            sessionIDs = row["session_ids"] as? [String] ?? []
            activeSessionID = row["active_session_id"] as? String
        }
    }

    private func findPane(_ blockID: String, sessionID: String?, server: String?) async throws -> Pane? {
        let sessions: [String]
        if let sessionID {
            sessions = [sessionID]
        } else {
            let rows = try await list("sessions", arguments: ["session", "list", "--json"], server: server)
            sessions = rows.compactMap { $0["session_id"] as? String }
        }
        for session in sessions {
            let blocks: [[String: Any]]
            do {
                blocks = try await list("blocks", arguments: ["block", "list", "-s", session, "--json"], server: server)
            } catch ProcessRunnerError.failed(_, _, let stderr)
                where stderr.contains("session target") && stderr.contains("not found") {
                // The session can close between listing sessions and listing its blocks.
                continue
            }
            if let block = blocks.first(where: { $0["block_id"] as? String == blockID }),
               block["placement"] as? String != "detached",
               let window = block["window_id"] as? String, !window.isEmpty {
                return Pane(sessionID: session, windowID: window, owner: block["owner"] as? String)
            }
        }
        return nil
    }

    private func list(_ key: String, arguments: [String], server: String?) async throws -> [[String: Any]] {
        let output = try await runRex(arguments, server)
        let reply = RexScreen.json(from: output) as? [String: Any]
        guard let rows = reply?[key] as? [[String: Any]] else {
            throw ListError(key: key)
        }
        return rows
    }

    private struct ListError: LocalizedError {
        let key: String
        var errorDescription: String? { "Rex returned an invalid \(key) list" }
    }
}
