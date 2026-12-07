import Foundation
import GlanceCore

public struct RexTransportAdapter: RemoteSource {
    public let kind: TransportKind = .rexTransport

    public init() {}

    public func canHandle(target: GlanceTarget) -> Bool {
        !LocalAdapter().canHandle(target: target) && target.server?.isEmpty == false
    }

    public func fetch(target: GlanceTarget) async throws -> LoadedDocument {
        guard canHandle(target: target), let server = target.server else {
            throw TransportError.unsupportedServer(target.server)
        }
        let started = DispatchTime.now()
        if let path = target.path, !path.isEmpty {
            let selected = try await FileTarget.resolve(target)
            let (directory, name) = Self.directoryAndName(selected.path)
            let metadata = await listDirectory(directory, target: selected.target, server: server)?[name]
            return try await fetchResolved(selected, metadata: metadata, server: server, started: started)
        }

        let context = try await RexScreen.context(for: target)
        let filtered = await filterCandidatesViaListDir(context.candidates, target: target, server: server)
        guard !filtered.isEmpty else { throw TransportError.missingPath }
        let limit = min(filtered.count, 8)
        var lastError: Error = TransportError.missingPath
        for index in 0..<limit {
            let (candidate, metadata) = filtered[index]
            var nextTarget = target
            nextTarget.pwd = context.pwd
            nextTarget.path = candidate.rawPath
            nextTarget.line = target.line ?? candidate.line
            nextTarget.column = target.column ?? candidate.column
            let remainingCandidates = filtered.dropFirst(index).prefix(12).map { $0.0 }
            let selected = FileTarget(
                target: nextTarget,
                displayPath: candidate.rawPath,
                path: candidate.resolvedPath,
                candidates: remainingCandidates
            )
            do {
                return try await fetchResolved(selected, metadata: metadata, server: server, started: started)
            } catch {
                try Task.checkCancellation()
                lastError = error
            }
        }
        throw lastError
    }

    private struct FileMetadata {
        var size: Int?
        var isBinary: Bool
    }

    private static func directoryAndName(_ path: String) -> (directory: String, name: String) {
        let path = path as NSString
        let directory = path.deletingLastPathComponent
        return (directory.isEmpty ? "." : directory, path.lastPathComponent)
    }

    private func listDirectory(_ directory: String, target: GlanceTarget, server: String) async -> [String: FileMetadata]? {
        guard let block = target.blockID,
              let payload = try? JSONSerialization.data(withJSONObject: ["path": directory, "files": true]),
              let output = try? await RexCLI.run(
                ["block", "call", "-s", target.sessionID ?? block, "-b", block, "list_dir",
                 String(decoding: payload, as: UTF8.self)],
                server: server
              ).stdoutText,
              let response = RexScreen.json(from: output) as? [String: Any] else { return nil }
        let result = (response["result"] as? [String: Any]) ?? response
        let status = result["status"] as? String
        if status == "missing" || status == "not_dir" { return [:] }
        guard status == "ok", let entries = result["entries"] as? [[String: Any]] else { return nil }
        var files: [String: FileMetadata] = [:]
        for entry in entries {
            guard entry["file"] as? Bool == true, let name = entry["name"] as? String else { continue }
            let size = (entry["sizeBytes"] ?? entry["size_bytes"] ?? entry["size"]) as? Int
            let isBinary = (entry["isBinary"] ?? entry["is_binary"] ?? entry["binary"]) as? Bool ?? false
            files[name] = FileMetadata(size: size, isBinary: isBinary)
        }
        return files
    }

    private func filterCandidatesViaListDir(
        _ candidates: [ExtractedCandidate],
        target: GlanceTarget,
        server: String
    ) async -> [(ExtractedCandidate, FileMetadata?)] {
        guard !candidates.isEmpty, target.blockID != nil else { return candidates.map { ($0, nil) } }
        var filesByDir: [String: [String: FileMetadata]?] = [:]
        var valid: [(ExtractedCandidate, FileMetadata?)] = []
        for candidate in candidates.prefix(25) {
            let (dir, name) = Self.directoryAndName(candidate.resolvedPath)
            let entries: [String: FileMetadata]?
            if let cached = filesByDir[dir] {
                entries = cached
            } else {
                entries = await listDirectory(dir, target: target, server: server)
                filesByDir[dir] = .some(entries)
            }
            let metadata = entries?[name]
            if entries == nil || metadata != nil {
                valid.append((candidate, metadata))
            }
        }
        return valid
    }

    private func probeSizeViaDownloadBegin(_ path: String, target: GlanceTarget, server: String) async -> Int? {
        guard let block = target.blockID else { return nil }
        let args: [String: Any] = [
            "ref": "download:\(UUID().uuidString.lowercased())",
            "path": path
        ]
        guard let payload = try? JSONSerialization.data(withJSONObject: args),
              let output = try? await RexCLI.run(
                ["block", "call", "-s", target.sessionID ?? block, "-b", block, "download_begin",
                 String(decoding: payload, as: UTF8.self)],
                server: server
              ).stdoutText,
              let response = RexScreen.json(from: output) as? [String: Any] else { return nil }
        let result = (response["result"] as? [String: Any]) ?? response
        return result["size"] as? Int
    }

    private func fetchResolved(
        _ selected: FileTarget, metadata: FileMetadata?, server: String, started: DispatchTime
    ) async throws -> LoadedDocument {
        try Task.checkCancellation()
        let limit = selected.binaryLimit
        var knownSize = metadata?.size
        if knownSize == nil, FileTarget.isImage(path: selected.path) {
            knownSize = await probeSizeViaDownloadBegin(selected.path, target: selected.target, server: server)
        }
        if let size = knownSize, size > limit,
           metadata?.isBinary == true || FileTarget.isImage(path: selected.path) {
            return selected.document(
                size: size, data: nil, maxBinaryBytes: limit, transport: kind, started: started
            )
        }
        let files = FileManager.default
        let scratch = files.temporaryDirectory.appendingPathComponent("glance-rex-\(UUID())", isDirectory: true)
        try files.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: scratch) }

        let local = scratch.appendingPathComponent("file")
        var cpArgs = ["cp"]
        if let session = selected.target.sessionID ?? selected.target.blockID {
            cpArgs += ["-s", session]
        }
        cpArgs += [":\(selected.path)", local.path]
        _ = try await RexCLI.run(cpArgs, server: server)
        try Task.checkCancellation()
        let file = try FileTarget.readFile(local, kindPath: selected.path, maxBinaryBytes: limit)
        return selected.document(
            size: file.size, data: file.data, maxBinaryBytes: limit, transport: kind, started: started
        )
    }
}
