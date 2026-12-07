import Foundation
import GlanceCore
import RemoteTransport

public enum CLIArguments: Equatable {
    case help
    case skill(GlanceSkill.Action)
    case mcp
    case url(GlanceTarget)
    case review(ReviewRequest, json: Bool, launch: Bool)
    case reviewStatus(reviewID: UUID?, idempotencyKey: String?, wait: Bool, timeoutSeconds: Double?, json: Bool, launch: Bool)
    case request(IPCCommand, target: GlanceTarget?, json: Bool, launch: Bool)

    public struct UsageError: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    public static let helpText = """
    Usage:
      glance open [PATH[:LINE[:COL]]] [target options] [--json] [--no-launch]
      glance url  [PATH[:LINE[:COL]]] [target options]
      glance review [PATH[:LINE[:COL]]...] [target options] [review options]
      glance review status <ID|--idempotency-key KEY> [--wait] [--timeout SECONDS] [--json|--text] [--no-launch]
      glance inbox [next] [--json]
      glance skill [show|setup|remove]
      glance mcp
      glance ping [--json]
      glance status
      glance close [--json]
      glance --help

    Target options:
      --server HOST  --block BLOCK  --session SESSION  --pwd DIR
      --line N       --col N        --mode auto|diff|file|asset|web
      --url URL      Preview a live HTTP or HTTPS page
      --base REF     Diff the working tree against REF. Omit PATH to review all changed files.
      --clipboard    Copy steering notes to the clipboard
      --literal-path Preserve any :LINE or :LINE:COL in the filename

    Open and review options:
      --callout [PATH:]START[-END]:[warn:|question:]MESSAGE (repeatable)
      --compare BEFORE_PATH AFTER_PATH (asset comparison in place of PATH)

    Review options:
      --question TEXT  --actions approve,request-changes
      --idempotency-key KEY  Reuse a review when retrying the same request
      --parent <review-id>  Request a follow-up delta review
      --wait  --timeout SECONDS (default 300 with --wait)
      --json  --text  --no-launch

    REX_BLOCK and PWD supply defaults for --block and --pwd.
    Omit PATH to inspect the focused Rex pane. Use -- before a path starting with '-'.
    """

    public static func parse(
        _ arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> CLIArguments {
        guard let command = arguments.first, !["--help", "-h", "help"].contains(command) else { return .help }
        var options = ArraySlice(arguments.dropFirst())
        if command == "review", options.first == "status" {
            return try parseReviewStatus(options.dropFirst())
        }
        if command == "skill" || command == "mcp" {
            if options == ["--help"] || options == ["-h"] { return .help }
            if command == "skill", options.count <= 1,
               let action = GlanceSkill.Action(rawValue: options.first ?? "show") { return .skill(action) }
            if command == "mcp", options.isEmpty { return .mcp }
            throw UsageError(message: "Invalid arguments for glance \(command).")
        }
        let ipcCommand: IPCCommand?
        if command == "inbox", options.first == "next" {
            options.removeFirst()
            ipcCommand = .inboxNext
        } else {
            ipcCommand = IPCCommand(rawValue: command)
        }
        guard command == "url" || ipcCommand != nil else {
            throw UsageError(message: "Unknown command '\(command)'.")
        }

        let isReview = ipcCommand == .review
        let acceptsTarget = command == "open" || command == "url" || isReview
        var target = GlanceTarget()
        var paths: [String] = []
        var webURL: String?
        var callouts: [AgentCallout] = []
        var comparison: (before: String, after: String)?
        var review = ReviewRequest(targets: [], wait: false)
        var positionalOnly = false
        var json = false
        var launch = true
        while let option = options.popFirst() {
            if !positionalOnly {
                switch option {
                case "-h", "--help":
                    return .help
                case "--" where acceptsTarget:
                    positionalOnly = true
                    continue
                case "--json" where command != "url":
                    json = true
                    continue
                case "--text" where isReview:
                    json = false
                    continue
                case "--no-launch" where command == "open" || isReview:
                    launch = false
                    continue
                case "--clipboard" where acceptsTarget:
                    target.fallbackClipboard = true
                    continue
                case "--literal-path" where acceptsTarget:
                    target.literalPath = true
                    continue
                case "--wait" where isReview:
                    review.wait = true
                    continue
                case "--idempotency-key" where isReview:
                    review.idempotencyKey = try parseIdempotencyKey(from: &options)
                    continue
                case "--parent" where isReview:
                    review.parentReviewID = try parseParentReviewID(optionValue(option, from: &options))
                    continue
                case let flag where isReview && flag.hasPrefix("--parent="):
                    review.parentReviewID = try parseParentReviewID(String(flag.dropFirst("--parent=".count)))
                    continue
                case "--callout" where command == "open" || isReview:
                    callouts.append(try parseCallout(optionValue(option, from: &options)))
                    continue
                case "--compare" where command == "open" || isReview:
                    guard comparison == nil else { throw UsageError(message: "--compare may only be used once.") }
                    comparison = (try optionValue(option, from: &options), try optionValue(option, from: &options))
                    continue
                case "--url" where acceptsTarget:
                    guard webURL == nil else { throw UsageError(message: "--url may only be used once.") }
                    let value = try optionValue(option, from: &options)
                    guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw UsageError(message: "Missing value for --url.")
                    }
                    webURL = value
                    continue
                case "--question", "--actions", "--timeout":
                    guard isReview else { throw UsageError(message: "Unexpected argument '\(option)'.") }
                    let value = try optionValue(option, from: &options)
                    switch option {
                    case "--question":
                        review.question = value
                    case "--actions":
                        let names = value.components(separatedBy: ",")
                        let actions = names.compactMap { ReviewAction(rawValue: $0.trimmingCharacters(in: .whitespaces)) }
                        guard !actions.isEmpty, actions.count == names.count else {
                            throw UsageError(message: "--actions requires approve, request-changes, or both.")
                        }
                        review.actions = actions.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
                    default:
                        review.timeoutSeconds = try parseTimeout(value)
                    }
                    continue
                case "--server", "--block", "--session", "--pwd", "--line", "--col", "--mode", "--base":
                    guard acceptsTarget else { throw UsageError(message: "Unexpected argument '\(option)'.") }
                    let value = try optionValue(option, from: &options)
                    switch option {
                    case "--server": target.server = value
                    case "--block": target.blockID = value
                    case "--session": target.sessionID = value
                    case "--pwd": target.pwd = value
                    case "--base":
                        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            throw UsageError(message: "Missing value for --base.")
                        }
                        target.diffBaseRef = value
                    case "--line": target.line = try position(value, for: option)
                    case "--col": target.column = try position(value, for: option)
                    default:
                        guard let mode = TargetMode(rawValue: value) else {
                            throw UsageError(message: "Invalid mode '\(value)'. Use auto, diff, file, asset, or web.")
                        }
                        target.mode = mode
                    }
                    continue
                default:
                    break
                }
            }
            guard acceptsTarget, isReview || paths.isEmpty, positionalOnly || !option.hasPrefix("-"), !option.isEmpty else {
                throw UsageError(message: "Unexpected argument '\(option)'.")
            }
            paths.append(option)
        }

        if acceptsTarget {
            target = withEnvironmentDefaults(target, environment: environment)
            var targets: [GlanceTarget]
            if let comparison {
                guard webURL == nil, target.mode != .web,
                      ![comparison.before, comparison.after].contains(where: GlanceURLParser.hasWebScheme),
                      !paths.contains(where: GlanceURLParser.hasWebScheme) else {
                    throw UsageError(message: "--compare cannot be combined with a web URL.")
                }
                guard paths.isEmpty else {
                    throw UsageError(message: "--compare supplies both paths and cannot be combined with positional paths.")
                }
                targets = [makeTarget(target, path: comparison.after, before: comparison.before, callouts: callouts)]
            } else {
                targets = paths.map { makeTarget(target, path: $0, callouts: callouts) }
                if let webURL {
                    guard isReview || paths.isEmpty else {
                        throw UsageError(message: "\(command) accepts one target path or --url.")
                    }
                    targets.append(makeWebTarget(target, url: webURL, callouts: callouts))
                }
                if targets.isEmpty { targets = [makeTarget(target, path: nil, callouts: callouts)] }
            }
            for target in targets {
                do { _ = try WebURLAdapter.validatedURL(for: target) }
                catch { throw UsageError(message: error.localizedDescription) }
            }
            if isReview {
                review.targets = targets
                if review.wait, review.timeoutSeconds == nil { review.timeoutSeconds = ReviewTiming.defaultSeconds }
                return .review(review, json: json, launch: launch)
            }
            target = targets[0]
            if command == "url" { return .url(target) }
            return .request(.open, target: target, json: json, launch: launch)
        }
        guard let ipcCommand else { return .help }
        return .request(ipcCommand, target: nil, json: json || ipcCommand == .status, launch: ipcCommand == .inboxNext)
    }

    private static func parseReviewStatus(_ arguments: ArraySlice<String>) throws -> CLIArguments {
        var options = arguments
        var reviewID: UUID?
        var idempotencyKey: String?
        var wait = false
        var timeoutSeconds: Double?
        var json = false
        var launch = true
        let identifierError = UsageError(message: "Provide exactly one review ID or --idempotency-key KEY.")
        while let option = options.popFirst() {
            switch option {
            case "-h", "--help": return .help
            case "--wait": wait = true
            case "--json": json = true
            case "--text": json = false
            case "--no-launch": launch = false
            case "--timeout":
                timeoutSeconds = try parseTimeout(optionValue(option, from: &options))
            case "--idempotency-key":
                guard idempotencyKey == nil else { throw identifierError }
                idempotencyKey = try parseIdempotencyKey(from: &options)
            default:
                guard !option.hasPrefix("-") else { throw UsageError(message: "Unexpected argument '\(option)'.") }
                guard let id = UUID(uuidString: option) else {
                    throw UsageError(message: "Invalid review ID '\(option)'. Expected a UUID.")
                }
                guard reviewID == nil else { throw identifierError }
                reviewID = id
            }
        }
        guard (reviewID == nil) != (idempotencyKey == nil) else { throw identifierError }
        return .reviewStatus(
            reviewID: reviewID, idempotencyKey: idempotencyKey, wait: wait,
            timeoutSeconds: timeoutSeconds, json: json, launch: launch
        )
    }

    private static func parseIdempotencyKey(from options: inout ArraySlice<String>) throws -> String {
        let key = try optionValue("--idempotency-key", from: &options)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw UsageError(message: "Missing value for --idempotency-key.") }
        return key
    }

    private static func parseParentReviewID(_ value: String) throws -> UUID {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw UsageError(message: "Missing value for --parent.") }
        guard let id = UUID(uuidString: trimmed) else {
            throw UsageError(message: "--parent requires a valid review UUID.")
        }
        return id
    }

    private static func parseTimeout(_ value: String) throws -> Double {
        guard let seconds = Double(value), ReviewTiming.isValid(seconds) else {
            throw UsageError(message: "--timeout requires a positive duration in seconds.")
        }
        return seconds
    }

    static func withEnvironmentDefaults(_ input: GlanceTarget, environment: [String: String]) -> GlanceTarget {
        var target = input
        let envBlock = environment["REX_BLOCK"].flatMap { $0.isEmpty ? nil : $0 }
        let targetsCurrentShell = target.blockID == nil || target.blockID == envBlock
        target.blockID = target.blockID ?? envBlock
        let isLocal = [nil, "", "local", "localhost"].contains(target.server?.lowercased())
        if target.pwd == nil, isLocal && targetsCurrentShell {
            target.pwd = environment["PWD"].flatMap { $0.isEmpty ? nil : $0 }
        }
        return target
    }

    static func makeTarget(
        _ base: GlanceTarget, path: String?, before: String? = nil, callouts: [AgentCallout] = []
    ) -> GlanceTarget {
        var target = base
        target.path = path
        if let before {
            target.compareBeforePath = before
            target.mode = .asset
            target.literalPath = true
        } else if !target.literalPath {
            // Explicit coordinates take precedence over suffixes.
            target = GlanceURLParser.parse(GlanceURLParser.encode(target)) ?? target
        }
        target.callouts = callouts.filter { callout in
            guard let scope = callout.path, let path = target.path else { return true }
            return PathExtractor.resolve(scope, pwd: target.pwd) == PathExtractor.resolve(path, pwd: target.pwd)
        }
        return target
    }

    static func makeWebTarget(_ base: GlanceTarget, url: String, callouts: [AgentCallout] = []) -> GlanceTarget {
        var target = base
        target.mode = .web
        target.literalPath = true
        return makeTarget(target, path: url, callouts: callouts)
    }

    static func parseCallout(_ specification: String) throws -> AgentCallout {
        let error = UsageError(message: "--callout requires [PATH:]START[-END]:[warn:|question:]MESSAGE.")
        let parts = specification.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2 else { throw error }
        func lines(_ field: Substring) -> (Int, Int)? {
            let bounds = field.split(separator: "-", omittingEmptySubsequences: false)
            guard (1...2).contains(bounds.count), let start = Int(bounds[0]), start > 0,
                  let end = Int(bounds[bounds.count - 1]), end >= start else { return nil }
            return (start, end)
        }
        let scope: String?
        let range: (Int, Int)
        var message: String
        if let bounds = lines(parts[0]) {
            scope = nil
            range = bounds
            message = parts.dropFirst().joined(separator: ":")
        } else {
            guard parts.count == 3, !parts[0].isEmpty, let bounds = lines(parts[1]) else { throw error }
            scope = String(parts[0])
            range = bounds
            message = String(parts[2])
        }
        let severity: CalloutSeverity
        if message.hasPrefix("warn:") {
            severity = .warning
            message.removeFirst("warn:".count)
        } else if message.hasPrefix("question:") {
            severity = .question
            message.removeFirst("question:".count)
        } else {
            severity = .info
        }
        message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { throw error }
        return AgentCallout(path: scope, startLine: range.0, endLine: range.1, message: message, severity: severity)
    }

    private static func optionValue(_ option: String, from options: inout ArraySlice<String>) throws -> String {
        guard let value = options.popFirst(), !value.isEmpty, !value.hasPrefix("--") else {
            throw UsageError(message: "Missing value for \(option).")
        }
        return value
    }

    private static func position(_ value: String, for option: String) throws -> Int {
        guard let number = Int(value), number > 0 else {
            throw UsageError(message: "\(option) requires a positive integer.")
        }
        return number
    }
}

enum ReviewTiming {
    static let defaultSeconds: Double = 300

    static func isValid(_ seconds: Double) -> Bool {
        // Leave room for the socket response grace period in a nanosecond deadline.
        seconds > 0 && seconds <= Double(Int64.max / 1_000_000_000) - 5
    }
}
