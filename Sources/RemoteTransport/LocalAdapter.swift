import Foundation
import GlanceCore

public struct LocalAdapter: RemoteSource {
    public let kind: TransportKind = .local

    public init() {}

    public func canHandle(target: GlanceTarget) -> Bool {
        [nil, "", "local", "localhost"].contains(target.server?.lowercased())
    }

    public func fetch(target: GlanceTarget) async throws -> LoadedDocument {
        guard canHandle(target: target) else { throw TransportError.unsupportedServer(target.server) }
        let started = DispatchTime.now()
        if let base = target.diffBaseRef {
            return try await fetchBranch(target, base: base, started: started)
        }
        let selected = try await resolveLocal(target)
        let limit = selected.binaryLimit
        let absolute = URL(fileURLWithPath: (selected.path as NSString).expandingTildeInPath).standardizedFileURL
        let files = FileManager.default

        if !files.fileExists(atPath: absolute.path) {
            // Allow diff-only inspection for tracked files deleted from the working tree.
            let existingDir = nearestExistingDirectory(for: absolute)
            if let existingDir,
               let root = try await git(["rev-parse", "--show-toplevel"], directory: existingDir)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
               !root.isEmpty {
                let rootURL = URL(fileURLWithPath: root).standardizedFileURL
                let relPath = relativePath(of: absolute.path, from: rootURL.path)
                let diff = try await gitDiff(for: relPath, in: rootURL, contextLines: target.diffContextLines)
                if let diff, !diff.isEmpty {
                    return selected.document(
                        resolvedPath: absolute.path, repoRoot: rootURL.path, diff: diff,
                        size: 0, data: nil, maxBinaryBytes: limit, transport: kind, started: started
                    )
                }
            }
            throw TransportError.invalidPath(absolute.path)
        }

        let file = try FileTarget.readFile(absolute, kindPath: absolute.path, maxBinaryBytes: limit)
        let directory = absolute.deletingLastPathComponent()
        let root = try await git(["rev-parse", "--show-toplevel"], directory: directory)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let diff: String?
        if let root, !root.isEmpty, file.data != nil {
            diff = try await gitDiff(
                for: "./" + absolute.lastPathComponent, in: directory, contextLines: target.diffContextLines
            )
        } else {
            diff = nil
        }

        return selected.document(
            resolvedPath: absolute.path, repoRoot: root, diff: diff,
            size: file.size, data: file.data, maxBinaryBytes: limit, transport: kind, started: started
        )
    }

    private func fetchBranch(_ input: GlanceTarget, base: String, started: DispatchTime) async throws -> LoadedDocument {
        try BranchDiff.validate(base)
        var target = input
        let explicit: FileTarget?
        let directory: URL?
        if let path = target.path, !path.isEmpty {
            let selected = try await FileTarget.resolve(target)
            explicit = selected
            let url = URL(fileURLWithPath: (selected.path as NSString).expandingTildeInPath).standardizedFileURL
            directory = nearestExistingDirectory(for: url)
        } else {
            target.pwd = await RexScreen.pwd(for: target)
            let pwd = PathExtractor.resolve(target.pwd ?? FileManager.default.currentDirectoryPath)
            directory = URL(fileURLWithPath: (pwd as NSString).expandingTildeInPath)
            explicit = nil
        }
        let probedDir = directory?.path ?? (target.pwd ?? FileManager.default.currentDirectoryPath)
        guard let directory, let rootLine = try await git(["rev-parse", "--show-toplevel"], directory: directory),
              rootLine.hasSuffix("\n"), rootLine.count > 1 else {
            throw TransportError.notAGitRepository(directory: probedDir, isRemote: false)
        }
        let root = String(rootLine.dropLast())
        let repo = URL(fileURLWithPath: root)
        guard let commit = try await git(["rev-parse", "--verify", "--quiet", base + "^{commit}"], directory: repo)?
            .trimmingCharacters(in: .newlines), !commit.isEmpty else {
            throw TransportError.unknownBaseRef(base)
        }

        let selected: FileTarget
        let url: URL
        let rel: String
        if let explicit {
            selected = explicit
            let explicitURL = URL(fileURLWithPath: (selected.path as NSString).expandingTildeInPath).standardizedFileURL
            let prefix = try await checkedGit(["rev-parse", "--show-prefix"], in: directory).stdoutText
            rel = String(prefix.dropLast()) + relativePath(of: explicitURL.path, from: directory.path)
            url = URL(fileURLWithPath: root).appendingPathComponent(rel)
        } else {
            let candidates = try await changedFiles(in: repo, commit: commit)
            guard let first = candidates.first else { throw TransportError.noBranchChanges(base) }
            selected = BranchDiff.select(first, from: candidates, target: target)
            url = URL(fileURLWithPath: first.resolvedPath)
            rel = first.rawPath
        }

        let limit = selected.binaryLimit
        let isRegularFile = (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        let diff = try await branchDiff(
            for: rel, commit: commit, in: repo, isRegularFile: isRegularFile, contextLines: target.diffContextLines
        )
        let file: (size: Int, data: Data?)
        if isRegularFile {
            file = try FileTarget.readFile(url, kindPath: url.path, maxBinaryBytes: limit)
        } else {
            // Deleted files and changed submodules (gitlinks) render as diff-only documents.
            guard !diff.isEmpty else { throw TransportError.invalidPath(url.path) }
            file = (size: 0, data: nil)
        }
        return selected.document(
            resolvedPath: url.path, repoRoot: root, diff: diff, size: file.size, data: file.data,
            maxBinaryBytes: limit, transport: kind, started: started
        )
    }

    private func changedFiles(in repo: URL, commit: String) async throws -> [ExtractedCandidate] {
        let changed = try await checkedGit(["diff", "--no-renames", "--name-only", "-z", commit, "--"], in: repo)
        let untracked = try await checkedGit(["ls-files", "--others", "--exclude-standard", "-z"], in: repo)
        return BranchDiff.candidates(changed.stdout + untracked.stdout, root: repo.path)
    }

    private func branchDiff(
        for path: String, commit: String, in repo: URL, isRegularFile: Bool, contextLines: Int?
    ) async throws -> String {
        let context = HUDAppearanceSettings.clampDiffContextLines(contextLines ?? 3)
        let args = ["diff", "--no-ext-diff", "--no-textconv", "--no-color", "--unified=\(context)"]
        let diff = try await checkedGit(args + [commit, "--", path], in: repo).stdoutText
        guard diff.isEmpty, isRegularFile,
              try await !checkedGit(["ls-files", "--others", "--exclude-standard", "-z", "--", path], in: repo).stdout.isEmpty else {
            return diff
        }
        // Git's no-index diff exits with status 1 when it finds changes.
        let result = try await ProcessRunner.run(
            "/usr/bin/git", arguments: ["--no-pager"] + args + ["--no-index", "--", "/dev/null", "./" + path],
            workingDirectory: repo
        )
        guard result.exitCode <= 1 else {
            throw ProcessRunnerError.failed(executable: "/usr/bin/git", exitCode: result.exitCode, stderr: result.stderrText)
        }
        return result.stdoutText
    }

    private func gitDiff(for pathSpec: String, in directory: URL, contextLines: Int?) async throws -> String? {
        let context = HUDAppearanceSettings.clampDiffContextLines(
            contextLines ?? HUDAppearanceSettings.defaultDiffContextLines
        )
        let contextOption = contextLines == nil ? "-U\(context)" : "--unified=\(context)"
        let baseArgs = ["diff", "--no-ext-diff", "--no-textconv", "--no-color", contextOption]
        // Compare working tree against HEAD (covers both staged and unstaged edits + deletions).
        if let combined = try await git(baseArgs + ["HEAD", "--", pathSpec], directory: directory), !combined.isEmpty {
            return combined
        }
        // Fallback for unborn HEAD (initial commit) or staged-only diffs.
        if let cached = try await git(baseArgs + ["--cached", "--", pathSpec], directory: directory), !cached.isEmpty {
            return cached
        }
        return try await git(baseArgs + ["--", pathSpec], directory: directory)
    }

    private func nearestExistingDirectory(for url: URL) -> URL? {
        let files = FileManager.default
        var current = url.deletingLastPathComponent()
        while !current.path.isEmpty {
            var isDir: ObjCBool = false
            if files.fileExists(atPath: current.path, isDirectory: &isDir), isDir.boolValue {
                return current
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return nil
    }

    private func relativePath(of path: String, from root: String) -> String {
        let prefix = root.hasSuffix("/") ? root : root + "/"
        if path.hasPrefix(prefix) {
            return String(path.dropFirst(prefix.count))
        }
        return path
    }

    private func resolveLocal(_ input: GlanceTarget) async throws -> FileTarget {
        if let path = input.path, !path.isEmpty {
            return try await FileTarget.resolve(input)
        }
        var target = input
        let context = try await RexScreen.context(for: target)
        target.pwd = context.pwd

        var valid = Self.filterExistingCandidates(context.candidates)
        if valid.isEmpty, let pwd = context.pwd, !pwd.isEmpty {
            let pwdURL = URL(fileURLWithPath: (PathExtractor.resolve(pwd) as NSString).expandingTildeInPath)
            valid = await gitChangedCandidates(in: pwdURL)
        }
        guard let candidate = valid.first else { throw TransportError.missingPath }

        let capped = Array(valid.prefix(12))
        target.path = candidate.rawPath
        target.line = target.line ?? candidate.line
        target.column = target.column ?? candidate.column
        return FileTarget(
            target: target,
            displayPath: candidate.rawPath,
            path: candidate.resolvedPath,
            candidates: capped
        )
    }

    static func filterExistingCandidates(_ candidates: [ExtractedCandidate]) -> [ExtractedCandidate] {
        var lineHintsByBasename: [String: (line: Int, column: Int?)] = [:]
        var existing: [ExtractedCandidate] = []
        var seen: Set<String> = []

        for candidate in candidates {
            let expanded = (candidate.resolvedPath as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded).standardizedFileURL
            let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey])
            if values?.isRegularFile == true {
                if seen.insert(url.path).inserted {
                    var normalized = candidate
                    normalized.resolvedPath = url.path
                    existing.append(normalized)
                }
            } else if let line = candidate.line {
                let base = (candidate.rawPath as NSString).lastPathComponent
                if !base.isEmpty, lineHintsByBasename[base] == nil {
                    lineHintsByBasename[base] = (line, candidate.column)
                }
            }
        }

        for index in existing.indices where existing[index].line == nil {
            let base = (existing[index].resolvedPath as NSString).lastPathComponent
            if let hint = lineHintsByBasename[base] {
                existing[index].line = hint.line
                existing[index].column = hint.column
            }
        }
        return existing
    }

    private func gitChangedCandidates(in directory: URL) async -> [ExtractedCandidate] {
        guard let root = try? await git(["rev-parse", "--show-toplevel"], directory: directory)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !root.isEmpty,
              let result = try? await ProcessRunner.checked(
                "/usr/bin/git",
                arguments: ["--no-pager", "--literal-pathspecs", "status", "--porcelain=v1", "-z", "--untracked-files=all"],
                workingDirectory: URL(fileURLWithPath: root)
              ) else {
            return []
        }
        let rootURL = URL(fileURLWithPath: root)
        var results: [ExtractedCandidate] = []
        for rel in FileTarget.parseGitPorcelainZ(result.stdout) {
            let url = rootURL.appendingPathComponent(rel).standardizedFileURL
            let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey])
            if values?.isRegularFile == true {
                results.append(ExtractedCandidate(
                    rawPath: rel, resolvedPath: url.path, sourceHint: "git status", score: 50
                ))
            }
        }
        return results
    }

    private func git(_ arguments: [String], directory: URL) async throws -> String? {
        let result = try? await checkedGit(arguments, in: directory)
        try Task.checkCancellation()
        return result?.stdoutText
    }

    private func checkedGit(_ arguments: [String], in directory: URL) async throws -> ProcessResult {
        try await ProcessRunner.checked(
            "/usr/bin/git", arguments: ["--no-pager", "--literal-pathspecs"] + arguments,
            workingDirectory: directory
        )
    }
}
