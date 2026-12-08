import Foundation
import GlanceCore

public struct ScreenContext: Sendable, Equatable {
    public var pwd: String?
    public var candidates: [ExtractedCandidate]
}

public enum TransportError: LocalizedError, EmptyPaneError {
    case unsupportedServer(String?)
    case missingPath
    case noBranchChanges(String)
    case notAGitRepository(directory: String, isRemote: Bool)
    case unknownBaseRef(String)
    case invalidPath(String)
    case invalidWebURL(String)
    case forwardFailed(server: String, remotePort: Int, detail: String)
    case invalidRemoteResponse
    case rexNotFound
    case clipboardUnavailable
    case fallbackFailed(ssh: String, rex: String)

    public var isEmptyPane: Bool {
        switch self {
        case .missingPath, .noBranchChanges: return true
        default: return false
        }
    }

    public var errorDescription: String? {
        switch self {
        case let .unsupportedServer(server): return "Unsupported server: \(server ?? "local")"
        case .missingPath: return "No file path found in the target or terminal capture"
        case let .noBranchChanges(base): return "No changes compared to \(base)"
        case let .notAGitRepository(directory, isRemote):
            let hint = isRemote
                ? "Pass --pwd <remote-repo-dir> or run from a Rex pane inside the repository."
                : "Pass --pwd <repo-dir> or run inside a Git repository."
            return "Not inside a Git repository (probed '\(directory)'). \(hint)"
        case let .unknownBaseRef(base): return "Unknown git base ref '\(base)'"
        case let .invalidPath(path): return "Cannot read file: \(path)"
        case let .invalidWebURL(reason): return reason
        case let .forwardFailed(server, remotePort, detail):
            return "Could not forward \(server) port \(remotePort): \(detail)"
        case .invalidRemoteResponse: return "SSH returned an incomplete or invalid file response"
        case .rexNotFound: return "Could not find the rex executable"
        case .clipboardUnavailable: return "Could not write steering notes to the clipboard"
        case let .fallbackFailed(ssh, rex): return "SSH failed: \(ssh). Rex fallback failed: \(rex)"
        }
    }
}

public struct TransportRouter: RemoteSource {
    public let forwardManager: RemoteForwardManager
    private let web: WebURLAdapter
    private let local = LocalAdapter()
    private let ssh = SSHControlMasterAdapter()
    private let rex = RexTransportAdapter()

    public init(forwardManager: RemoteForwardManager = RemoteForwardManager()) {
        self.forwardManager = forwardManager
        self.web = WebURLAdapter()
    }

    public var kind: TransportKind { .local }

    public func canHandle(target: GlanceTarget) -> Bool {
        web.canHandle(target: target) || local.canHandle(target: target) ||
            ssh.canHandle(target: target) || rex.canHandle(target: target)
    }

    public func fetch(target: GlanceTarget) async throws -> LoadedDocument {
        if let before = target.compareBeforePath, GlanceURLParser.hasWebScheme(before) {
            throw TransportError.invalidWebURL("--compare cannot be combined with a web URL.")
        }
        var document = try await fetchPrimary(target: target)
        guard case .image = document.kind, let path = target.compareBeforePath, !path.isEmpty else {
            return document
        }
        let context = document.target
        let beforeTarget = GlanceTarget(
            server: context.server, blockID: context.blockID, sessionID: context.sessionID,
            path: path, pwd: context.pwd, mode: .asset, literalPath: true, maxBinaryBytes: context.maxBinaryBytes
        )
        let before = try await fetchPrimary(target: beforeTarget)
        try Task.checkCancellation()
        if case .image = before.kind, let data = before.binaryData {
            document.beforeDisplayPath = before.displayPath
            document.beforeBinaryData = data
        } else if case .binaryTooLarge = before.kind {
            document.beforeDisplayPath = nil
            document.beforeBinaryData = nil
        } else {
            throw TransportError.invalidPath(path)
        }
        return document
    }

    private func fetchPrimary(target: GlanceTarget) async throws -> LoadedDocument {
        if web.canHandle(target: target) {
            return try await web.fetch(target: target)
        }
        if let base = target.diffBaseRef {
            try BranchDiff.validate(base)
        }
        if local.canHandle(target: target) {
            return try await local.fetch(target: target)
        }
        if ssh.canHandle(target: target) {
            do {
                return try await ssh.fetch(target: target)
            } catch {
                try Task.checkCancellation()
                if let empty = error as? EmptyPaneError, empty.isEmptyPane { throw error }
                // Rex's file transport cannot return a base-relative diff.
                if target.diffBaseRef != nil { throw error }
                guard rex.canHandle(target: target) else { throw error }
                let sshError = error.localizedDescription
                do {
                    return try await rex.fetch(target: target)
                } catch {
                    try Task.checkCancellation()
                    throw TransportError.fallbackFailed(ssh: sshError, rex: error.localizedDescription)
                }
            }
        }
        if target.diffBaseRef == nil, rex.canHandle(target: target) {
            return try await rex.fetch(target: target)
        }
        throw TransportError.unsupportedServer(target.server)
    }

    public func resolveScreenContext(target: GlanceTarget) async throws -> ScreenContext {
        try await RexScreen.context(for: target)
    }
}

enum BranchDiff {
    static func validate(_ ref: String) throws {
        let trimmed = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !ref.hasPrefix("-"), !ref.utf8.contains(0), !ref.contains(where: \.isNewline) else {
            throw TransportError.unknownBaseRef(ref)
        }
    }

    static func candidates(_ paths: Data, root: String) -> [ExtractedCandidate] {
        let prefix = root.hasSuffix("/") ? root : root + "/"
        var seen: Set<String> = []
        return paths.split(separator: 0).compactMap { bytes in
            guard let path = String(bytes: bytes, encoding: .utf8), seen.insert(path).inserted else { return nil }
            return ExtractedCandidate(rawPath: path, resolvedPath: prefix + path, sourceHint: "git diff", score: 50)
        }
    }

    static func select(_ candidate: ExtractedCandidate, from candidates: [ExtractedCandidate], target: GlanceTarget) -> FileTarget {
        var target = target
        target.path = candidate.resolvedPath
        target.literalPath = true
        if target.mode == .auto { target.mode = .diff }
        return FileTarget(target: target, displayPath: candidate.rawPath, path: candidate.resolvedPath, candidates: candidates)
    }
}

enum RexScreen {
    static func server(for target: GlanceTarget) -> String? {
        LocalAdapter().canHandle(target: target) ? nil : target.server
    }

    static func context(for target: GlanceTarget) async throws -> ScreenContext {
        guard let block = target.blockID else {
            return ScreenContext(pwd: target.pwd, candidates: [])
        }
        let server = server(for: target)
        let session = target.sessionID ?? block
        async let capture = RexCLI.run(["capture", "-s", session, "-b", block, "--trim", "--unwrap"], server: server)
        async let directory = pwd(for: target)
        let (screen, pwd) = try await (capture, directory)
        try Task.checkCancellation()
        return ScreenContext(pwd: pwd, candidates: PathExtractor.extract(screen.stdoutText, pwd: pwd))
    }

    static func pwd(for target: GlanceTarget) async -> String? {
        if let pwd = target.pwd, !pwd.isEmpty { return pwd }
        guard let block = target.blockID else { return nil }
        let server = server(for: target)
        let session = target.sessionID ?? block
        if let output = try? await call("pwd", block: block, session: session, server: server),
           let pwd = directory(from: output), !pwd.isEmpty {
            return pwd
        }
        guard !Task.isCancelled,
              let output = try? await call("process", block: block, session: session, server: server),
              let object = json(from: output) as? [String: Any] else { return nil }
        let process = (object["result"] as? [String: Any]) ?? object
        let foreground = process["foreground"] as? [String: Any]
        let child = process["child"] as? [String: Any]
        return [foreground?["cwd"], child?["cwd"], process["home"]]
            .compactMap { $0 as? String }.first { !$0.isEmpty }
    }

    static func call(_ method: String, block: String, session: String? = nil, server: String?) async throws -> String {
        try await RexCLI.run(
            ["block", "call", "-s", session ?? block, "-b", block, method, "{}"], server: server
        ).stdoutText
    }

    static func json(from output: String) -> Any? {
        try? JSONSerialization.jsonObject(with: Data(output.utf8), options: [.fragmentsAllowed])
    }

    private static func directory(from output: String) -> String? {
        if let json = json(from: output) {
            if let path = json as? String { return path }
            if let object = json as? [String: Any] {
                let result = (object["result"] as? [String: Any]) ?? object
                return (result["pwd"] ?? result["cwd"] ?? result["path"] ?? result["uri"] ?? object["result"]) as? String
            }
            return nil
        }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("/") || trimmed.hasPrefix("file://") ? trimmed : nil
    }
}

struct FileTarget {
    var target: GlanceTarget
    var displayPath: String
    var path: String
    var candidates: [ExtractedCandidate]

    var binaryLimit: Int {
        max(1, target.maxBinaryBytes ?? GlanceConstants.defaultMaxBinaryBytes)
    }

    static let binaryProbeBytes = 8 * 1024

    static func isImage(path: String) -> Bool {
        if case .image = UnifiedDiffParser.detectContentKind(path: path, sizeBytes: 0, limitBytes: 1) {
            return true
        }
        return false
    }

    static func resolve(_ input: GlanceTarget) async throws -> FileTarget {
        var target = input
        let candidates: [ExtractedCandidate]
        let displayPath: String
        if let path = target.path, !path.isEmpty {
            displayPath = path
            candidates = []
            if !path.hasPrefix("/"), !path.hasPrefix("~/"), !path.hasPrefix("file://") {
                target.pwd = await RexScreen.pwd(for: target)
            }
        } else {
            let context = try await RexScreen.context(for: target)
            guard let candidate = context.candidates.first else { throw TransportError.missingPath }
            displayPath = candidate.rawPath
            candidates = context.candidates
            target.pwd = context.pwd
            target.path = candidate.rawPath
            target.line = target.line ?? candidate.line
            target.column = target.column ?? candidate.column
        }
        try Task.checkCancellation()
        guard !displayPath.utf8.contains(0), target.pwd?.utf8.contains(0) != true else {
            throw TransportError.invalidPath(displayPath)
        }
        return FileTarget(
            target: target, displayPath: displayPath,
            path: PathExtractor.resolve(displayPath, pwd: target.pwd),
            candidates: candidates
        )
    }

    func document(
        resolvedPath: String? = nil, repoRoot: String? = nil, diff: String? = nil,
        size: Int, data: Data?, maxBinaryBytes: Int, transport: TransportKind, started: DispatchTime
    ) -> LoadedDocument {
        let path = resolvedPath ?? self.path
        let limit = max(1, maxBinaryBytes)
        var kind = UnifiedDiffParser.detectContentKind(path: path, sizeBytes: 0, limitBytes: limit)
        var text: String?
        var binary: Data?
        if data == nil && size > limit {
            kind = .binaryTooLarge(sizeBytes: size, limitBytes: limit)
        } else if let data {
            switch kind {
            case .image:
                if size > limit {
                    kind = .binaryTooLarge(sizeBytes: size, limitBytes: limit)
                } else {
                    binary = data
                }
            default:
                if !data.contains(0), let decoded = String(data: data, encoding: .utf8) {
                    text = decoded
                } else if size > limit {
                    kind = .binaryTooLarge(sizeBytes: size, limitBytes: limit)
                } else {
                    kind = .binaryUnsupported(sizeBytes: size)
                    binary = data
                }
            }
        }
        let diff = diff.flatMap { $0.isEmpty ? nil : $0 }
        let normalizedResolved = PathExtractor.resolve(path, pwd: target.pwd)
        let matchingPaths: Set<String> = [
            displayPath,
            PathExtractor.resolve(displayPath, pwd: target.pwd),
            path,
            normalizedResolved,
            (normalizedResolved as NSString).lastPathComponent
        ]
        let callouts = target.callouts.filter { callout in
            guard let scope = callout.path, !scope.isEmpty else { return true }
            let normalizedScope = PathExtractor.resolve(scope, pwd: target.pwd)
            return matchingPaths.contains(scope) || matchingPaths.contains(normalizedScope)
        }
        return LoadedDocument(
            target: target, displayPath: displayPath, resolvedPath: path, repoRoot: repoRoot,
            kind: kind, textContent: text, binaryData: binary, callouts: callouts, diffRaw: diff,
            diffHunks: diff.map(UnifiedDiffParser.parse) ?? [], candidates: candidates,
            transportUsed: transport,
            fetchDurationMs: Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
        )
    }

    static func readFile(_ url: URL, kindPath: String, maxBinaryBytes: Int) throws -> (size: Int, data: Data?) {
        let values = try url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize else {
            throw TransportError.invalidPath(url.path)
        }
        let limit = max(1, maxBinaryBytes)
        let image = isImage(path: kindPath)
        if image && size > limit { return (size, nil) }

        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        if image && limit < Int.max {
            let data = try file.read(upToCount: limit + 1) ?? Data()
            return (data.count, data.count <= limit ? data : nil)
        }

        if size > limit {
            let prefix = try file.read(upToCount: binaryProbeBytes) ?? Data()
            if prefix.contains(0) || Self.hasInvalidUTF8Prefix(prefix) { return (size, nil) }
            try file.seek(toOffset: 0)
        }
        let data = try file.readToEnd() ?? Data()
        return (data.count, data)
    }

    private static func hasInvalidUTF8Prefix(_ data: Data) -> Bool {
        // Trim up to 3 trailing bytes in case the fixed-size probe sliced a multi-byte UTF-8 sequence.
        let end = data.count
        for trim in 0...min(3, end) {
            if String(data: data.prefix(end - trim), encoding: .utf8) != nil {
                return false
            }
        }
        return true
    }

    static func parseGitPorcelainZ(_ data: Data) -> [String] {
        let records = data.split(separator: 0, omittingEmptySubsequences: false)
        var paths: [String] = []
        var index = 0
        while index < records.count {
            let record = records[index]
            index += 1
            guard record.count > 3, let text = String(data: Data(record), encoding: .utf8) else { continue }
            let x = text[text.startIndex]
            let y = text[text.index(after: text.startIndex)]
            let rel = String(text.dropFirst(3))
            // Rename ('R') and copy ('C') records are followed by a second NUL-terminated source path.
            if x == "R" || x == "C" || y == "R" || y == "C" {
                index += 1
            }
            // Skip deleted worktree entries from existing-file discovery.
            if x == "D" || y == "D" { continue }
            if !rel.isEmpty { paths.append(rel) }
        }
        return paths
    }
}
