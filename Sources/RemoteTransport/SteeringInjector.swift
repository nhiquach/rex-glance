import AppKit
import Foundation
import GlanceCore

public struct SteeringInjector: SteeringInjectorProtocol {
    public init() {}

    public func inject(notes: [SteeringNote], target: GlanceTarget, autoEnter: Bool) async throws -> InjectionResult {
        let payload = SteeringFormatter.format(notes)
        if let block = target.blockID, !target.fallbackClipboard {
            let server = RexScreen.server(for: target)
            let session = target.sessionID ?? block
            let modes = try? await RexScreen.call("modes", block: block, session: session, server: server)
            try Task.checkCancellation()
            let bracketed = payload.contains("\n") && modes.map(Self.bracketedPasteEnabled) == true
            // When bracketed paste is unavailable and autoEnter is off, avoid raw LF bytes that
            // interactive line editors or shells may interpret as immediate submission.
            let safeText: String
            if bracketed {
                safeText = "\u{1B}[200~\(payload)\u{1B}[201~"
            } else if !autoEnter && payload.contains("\n") {
                safeText = payload
                    .components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
            } else {
                safeText = payload
            }
            let input = Data(safeText.utf8)

            do {
                _ = try await RexCLI.run(["send", "-s", session, "-b", block], server: server, stdin: input)
            } catch {
                try Task.checkCancellation()
                // Fall through to clipboard only when the text itself was not delivered.
                return try await copyToClipboard(payload)
            }
            if autoEnter {
                _ = try? await RexCLI.run(["send-key", "-s", session, "-b", block, "enter"], server: server)
            }
            return InjectionResult(channel: .rexSend, payload: payload, bytesSent: input.count)
        }

        return try await copyToClipboard(payload)
    }

    private func copyToClipboard(_ payload: String) async throws -> InjectionResult {
        try Task.checkCancellation()
        try await MainActor.run {
            try Task.checkCancellation()
            let clipboard = NSPasteboard.general
            clipboard.clearContents()
            guard clipboard.setString(payload, forType: .string) else { throw TransportError.clipboardUnavailable }
        }
        return InjectionResult(channel: .clipboard, payload: payload, bytesSent: payload.utf8.count)
    }

    public static func bracketedPasteEnabled(_ output: String) -> Bool {
        guard let json = RexScreen.json(from: output) else { return false }
        return hasBracketedPaste(json)
    }

    private static func hasBracketedPaste(_ value: Any) -> Bool {
        if let object = value as? [String: Any] {
            if let set = object["set"] as? Bool {
                if let name = object["name"] as? String, isBracketedPaste(name) {
                    return set
                }
                if let number = object["number"] as? Int, number == 2004 {
                    return set
                }
            }
            return object.contains { key, value in
                if isBracketedPaste(key) {
                    if let boolean = value as? Bool { return boolean }
                    if let status = value as? String {
                        return ["true", "enabled", "on", "set", "1"].contains(status.lowercased())
                    }
                }
                return hasBracketedPaste(value)
            }
        }
        if let list = value as? [Any] {
            return list.contains { member in
                if let mode = member as? String { return isBracketedPaste(mode) }
                return hasBracketedPaste(member)
            }
        }
        return false
    }

    private static func isBracketedPaste(_ key: String) -> Bool {
        let name = key.lowercased().filter { $0.isLetter || $0.isNumber }
        return ["bracketedpaste", "bracketedpasteenabled", "bracketedpastemode", "2004"].contains(name)
    }
}
