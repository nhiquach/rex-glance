import Darwin
import Foundation
import GlanceCore

public enum GlanceCLI {
    public static func run(_ arguments: [String]) -> Int32 {
        do {
            let command: CLIArguments
            if arguments == ["status", "--text"] {
                command = .request(.status, target: nil, json: false, launch: false)
            } else {
                command = try CLIArguments.parse(arguments)
            }
            switch command {
            case .help:
                print(CLIArguments.helpText)
                print("\nStatus options\n  --text  Show human-readable status, summon timings, and the last delivery.")
            case .skill(let action):
                try GlanceSkill.run(action)
            case .mcp:
                GlanceMCPServer().run()
            case .url(let target):
                print(GlanceURLParser.encode(target).absoluteString)
            case let .review(review, json, launch):
                return try execute(IPCRequest(command: .review, review: review), json: json, launch: launch)
            case let .request(command, target, json, launch):
                return try execute(IPCRequest(command: command, target: target), json: json, launch: launch)
            }
            return 0
        } catch let error as CLIArguments.UsageError {
            printError(error.message + " Run 'glance --help' for usage.")
            return 2
        } catch {
            printError(error.localizedDescription)
            return 1
        }
    }

    private static func execute(_ request: IPCRequest, json: Bool, launch: Bool) throws -> Int32 {
        var request = request
        request.sentAtEpochMs = Date().timeIntervalSince1970 * 1_000
        let (response, roundTripMs) = try send(request, launch: launch)
        if request.command == .review, response.ok, let result = response.reviewResult {
            if json {
                try printJSON(result)
                return 0
            }
            switch result.decision {
            case .approved: print("Approved")
            case .changesRequested: print("Changes requested")
            case .dismissed: print("Review dismissed")
            case .timedOut: print("Review timed out")
            }
            if !result.formattedNotes.isEmpty { print(result.formattedNotes) }
            let failedCropCount = result.failedCropCount ?? 0
            if failedCropCount > 0 {
                let crops = failedCropCount == 1 ? "visual crop" : "visual crops"
                printError("Warning: Upload failed for \(failedCropCount) \(crops). No local Mac path was sent for the failed uploads.")
            }
            return result.decision == .dismissed || result.decision == .timedOut ? 2 : 0
        }
        if response.ok, request.review?.wait == true {
            throw CLIError.missingReviewResult
        }
        if json {
            try printJSON(response)
        } else if !response.ok {
            printError(response.message ?? "Request failed.")
        } else if request.command == .ping {
            print(String(format: "%.2f ms", roundTripMs))
        } else if request.command == .status {
            printStatus(response)
        } else if request.command == .inbox, let items = response.inboxItems {
            if items.isEmpty { print("Review Inbox is empty.") }
            for item in items {
                let question = item.question.map { " — \($0)" } ?? ""
                print("\(item.label) [\(item.status)]\(question)")
            }
        } else if let latency = response.latencyMs, request.command == .open {
            print(String(format: "%@ (%.2f ms)", response.message ?? "HUD summoned", latency))
        } else if let message = response.message {
            print(message)
        }
        return response.ok ? 0 : 1
    }

    private static func printStatus(_ response: IPCResponse) {
        if let message = response.message { print(message) }
        if let targets = response.recentTargets, !targets.isEmpty {
            print("Recent targets")
            for target in targets { print("  \(target)") }
        }
        if let metrics = response.summonMetrics {
            print(String(format: "shortcut-to-panel %.2f ms", metrics.shortcutToPanelMs))
            let firstSelectable = metrics.shortcutToFirstSelectableMs.map { String(format: "%.2f ms", $0) }
            print("shortcut-to-first-selectable \(firstSelectable ?? "unavailable")")
            if let label = metrics.missingDiffLabel { print("Missing diff — \(label)") }
        }
        if let outcome = response.lastDelivery { print("Last delivery — \(outcome.summary)") }
    }

    private static func printJSON(_ value: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        print(String(decoding: try encoder.encode(value), as: UTF8.self))
    }

    static func send(_ request: IPCRequest, launch: Bool) throws -> (IPCResponse, Double) {
        let timeout: TimeInterval
        if request.command == .review, let review = request.review, review.wait {
            timeout = (review.timeoutSeconds ?? ReviewTiming.defaultSeconds) + 5
        } else {
            timeout = 2
        }

        do {
            return try roundTrip(request, timeout: timeout)
        } catch let error where isUnavailable(error) {
            guard launch else { throw CLIError.notListening }
            try launchApp()

            let deadline = DispatchTime.now().uptimeNanoseconds + 1_500_000_000
            while DispatchTime.now().uptimeNanoseconds < deadline {
                let remaining = Double(deadline - min(deadline, DispatchTime.now().uptimeNanoseconds)) / 1_000_000_000
                do {
                    _ = try roundTrip(IPCRequest(command: .ping), timeout: remaining)
                } catch let error where isUnavailable(error) {
                    Thread.sleep(forTimeInterval: min(0.025, remaining))
                    continue
                }
                return try roundTrip(request, timeout: timeout)
            }
            throw CLIError.launchTimeout
        }
    }

    private static func roundTrip(_ request: IPCRequest, timeout: TimeInterval) throws -> (IPCResponse, Double) {
        let start = DispatchTime.now().uptimeNanoseconds
        let response = try UnixSocketClient.send(request, timeout: timeout)
        return (response, Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
    }

    private static func isUnavailable(_ error: any Error) -> Bool {
        guard case let UnixSocketError.systemCall(operation, code) = error else { return false }
        return operation == "connect" && (code == ENOENT || code == ECONNREFUSED)
    }

    private static func launchApp() throws {
        let appName = "\(GlanceConstants.appName).app"
        let files = FileManager.default
        let current = URL(fileURLWithPath: files.currentDirectoryPath, isDirectory: true)
        var candidates = [
            current.appendingPathComponent("dist").appendingPathComponent(appName),
            URL(fileURLWithPath: "/Applications", isDirectory: true).appendingPathComponent(appName),
        ]
        if let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            let bundle = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            if bundle.lastPathComponent == appName { candidates.insert(bundle, at: 0) }
        }

        guard let app = candidates.first(where: {
            files.isExecutableFile(atPath: $0.appendingPathComponent("Contents/MacOS/RexGlanceApp").path)
        }) else { throw CLIError.appNotFound }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-g", "-a", app.path]
        try process.run()
    }

    private static func printError(_ message: String) {
        FileHandle.standardError.write(Data("glance: \(message)\n".utf8))
    }

    private enum CLIError: LocalizedError {
        case notListening
        case appNotFound
        case launchTimeout
        case missingReviewResult

        var errorDescription: String? {
            switch self {
            case .notListening: "Rex Glance is not listening on hud.sock."
            case .appNotFound: "Rex Glance.app was not found. Package it under dist or install it in /Applications."
            case .launchTimeout: "Rex Glance did not start listening within 1.5 seconds."
            case .missingReviewResult: "Rex Glance did not return a review decision."
            }
        }
    }
}
