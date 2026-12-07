import Darwin
import Foundation
import GlanceCore

public struct SSHControlMasterAdapter: RemoteSource {
    public let kind: TransportKind = .sshControlMaster
    private let executable: String

    public init() {
        self.init(executable: "/usr/bin/ssh")
    }

    public static func isManagedControlSocketName(_ name: String) -> Bool {
        guard name.hasPrefix("ssh-") else { return false }
        let digest = name.dropFirst(4)
        return digest.count == 40 && digest.allSatisfy {
            ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f")
        }
    }

    public static func controlSocketNames(in directory: URL = GlanceConstants.cacheDirectory) -> [String] {
        controlSockets(in: directory).map(\.lastPathComponent).sorted()
    }

    public static func loadControlSocketNames(in directory: URL = GlanceConstants.cacheDirectory) async -> [String] {
        await Task.detached(priority: .utility) {
            controlSocketNames(in: directory)
        }.value
    }

    public static func resetControlSockets(in directory: URL = GlanceConstants.cacheDirectory) async throws {
        let sockets = await Task.detached(priority: .utility) {
            controlSockets(in: directory)
        }.value
        for socket in sockets {
            guard let original = socketInfo(at: socket) else { continue }
            // The master is selected by its socket path. The placeholder host has no network role.
            let result = try? await ProcessRunner.run(
                "/usr/bin/ssh",
                arguments: ["-F", "/dev/null", "-S", socket.path, "-O", "exit", "--", "localhost"],
                timeout: 2
            )
            try Task.checkCancellation()
            guard let result else { continue }
            if result.exitCode == 0 { continue }

            // Only unlink when OpenSSH itself reports ECONNREFUSED (genuinely stale socket).
            // Never unlink live listening sockets or unclassified errors.
            guard result.stderrText.localizedCaseInsensitiveContains("connection refused") else { continue }
            guard let current = socketInfo(at: socket),
                  original.st_dev == current.st_dev, original.st_ino == current.st_ino else { continue }
            guard unlink(socket.path) == 0 || errno == ENOENT else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    private static func controlSockets(in directory: URL) -> [URL] {
        let entries = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return entries.filter { isManagedControlSocketName($0.lastPathComponent) && socketInfo(at: $0) != nil }
    }

    private static func socketInfo(at url: URL) -> stat? {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFSOCK else { return nil }
        return info
    }

    package init(executable: String) {
        self.executable = executable
    }

    public func canHandle(target: GlanceTarget) -> Bool {
        !LocalAdapter().canHandle(target: target) && target.server.flatMap(Self.destination) != nil
    }

    public func fetch(target: GlanceTarget) async throws -> LoadedDocument {
        guard canHandle(target: target), let destination = target.server.flatMap(Self.destination) else {
            throw TransportError.unsupportedServer(target.server)
        }
        let started = DispatchTime.now()
        try FileManager.default.createDirectory(at: GlanceConstants.cacheDirectory, withIntermediateDirectories: true)

        if let base = target.diffBaseRef {
            try BranchDiff.validate(base)
        }
        if target.diffBaseRef != nil, target.path?.isEmpty != false {
            var target = target
            target.pwd = await RexScreen.pwd(for: target)
            let selected = FileTarget(target: target, displayPath: "", path: "", candidates: [])
            return try await fetchResolved(selected, destination: destination, started: started)
        }

        if let path = target.path, !path.isEmpty {
            let selected = try await FileTarget.resolve(target)
            return try await fetchResolved(selected, destination: destination, started: started)
        }

        let context = try await RexScreen.context(for: target)
        let validCandidates = try await resolveRemoteCandidates(
            context.candidates,
            pwd: context.pwd,
            destination: destination
        )
        guard let first = validCandidates.first else { throw TransportError.missingPath }

        let capped = Array(validCandidates.prefix(12))
        var nextTarget = target
        nextTarget.pwd = context.pwd
        nextTarget.path = first.rawPath
        nextTarget.line = target.line ?? first.line
        nextTarget.column = target.column ?? first.column
        let selected = FileTarget(
            target: nextTarget,
            displayPath: first.rawPath,
            path: first.resolvedPath,
            candidates: capped
        )
        return try await fetchResolved(selected, destination: destination, started: started)
    }

    private func resolveRemoteCandidates(
        _ candidates: [ExtractedCandidate],
        pwd: String?,
        destination: (host: String, port: Int?)
    ) async throws -> [ExtractedCandidate] {
        let probed = Array(candidates.prefix(30))
        let marker = "GLANCE-PROBE-\(UUID().uuidString)"
        let probeScript = Self.candidateProbeScript(candidates: probed, pwd: pwd, marker: marker)
        let result = try await runSSH(script: probeScript, destination: destination)
        return Self.parseCandidateProbeOutput(result.stdout, probed: probed, marker: marker)
    }

    static func parseCandidateProbeOutput(
        _ output: Data,
        probed: [ExtractedCandidate],
        marker: String
    ) -> [ExtractedCandidate] {
        let delimiter = Data(marker.utf8)
        let sections: [Data]
        if let firstBoundary = output.range(of: delimiter) {
            let head = Data(output[..<firstBoundary.lowerBound])
            let tail = output[firstBoundary.upperBound...]
            if let secondBoundary = tail.range(of: delimiter) {
                let rootData = Data(tail[..<secondBoundary.lowerBound])
                let statusData = Data(tail[secondBoundary.upperBound...])
                sections = [head, rootData, statusData]
            } else {
                sections = [head]
            }
        } else {
            sections = [output]
        }

        // Parse NUL-delimited EXIST records: "EXIST\0<index>\0<canonicalPath>\0"
        var existingByIndex: [Int: String] = [:]
        let tokens = sections[0].split(separator: 0, omittingEmptySubsequences: false)
        var i = 0
        while i + 2 < tokens.count {
            let tag = String(decoding: tokens[i], as: UTF8.self)
            if tag == "EXIST",
               let idx = Int(String(decoding: tokens[i + 1], as: UTF8.self)) {
                let path = String(decoding: tokens[i + 2], as: UTF8.self)
                if !path.isEmpty { existingByIndex[idx] = path }
                i += 3
            } else {
                i += 1
            }
        }

        var lineHintsByBasename: [String: (line: Int, column: Int?)] = [:]
        var existing: [ExtractedCandidate] = []
        var seen: Set<String> = []
        for (index, candidate) in probed.enumerated() {
            if let canonical = existingByIndex[index] {
                if seen.insert(canonical).inserted {
                    var normalized = candidate
                    normalized.resolvedPath = canonical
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

        if !existing.isEmpty { return existing }

        guard sections.count == 3 else { return [] }
        let root = String(decoding: sections[1], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !root.isEmpty else { return [] }
        let rootPrefix = root.hasSuffix("/") ? root : root + "/"
        var gitCandidates: [ExtractedCandidate] = []
        var seenGit: Set<String> = []
        for rel in FileTarget.parseGitPorcelainZ(sections[2]) {
            let canonical = rootPrefix + rel
            if seenGit.insert(canonical).inserted {
                gitCandidates.append(ExtractedCandidate(
                    rawPath: rel, resolvedPath: canonical, sourceHint: "git status", score: 50
                ))
            }
        }
        return gitCandidates
    }

    static let connectionOptions = [
        "-o", "ControlMaster=auto",
        "-o", "ControlPersist=10m",
        "-o", "ControlPath=\(GlanceConstants.sshControlPathTemplate)",
        "-o", "BatchMode=yes",
        "-o", "ConnectTimeout=5"
    ]

    private func runSSH(script: String, destination: (host: String, port: Int?)) async throws -> ProcessResult {
        var arguments = Self.connectionOptions + ["-T"]
        if let port = destination.port { arguments += ["-p", String(port)] }
        arguments += ["--", destination.host, script]
        return try await ProcessRunner.checked(executable, arguments: arguments)
    }

    private func fetchResolved(
        _ selected: FileTarget,
        destination: (host: String, port: Int?),
        started: DispatchTime
    ) async throws -> LoadedDocument {
        let limit = selected.binaryLimit
        let marker = "GLANCE-\(UUID().uuidString)-FRAME"
        let script = try Self.script(
            path: selected.path, marker: marker, maxBytes: limit,
            baseRef: selected.target.diffBaseRef, pwd: selected.target.pwd,
            diffContextLines: selected.target.diffContextLines
        )
        let result = try await runSSH(script: script, destination: destination)
        var selected = selected
        var output = result.stdout
        var changedPaths: Data?
        if let base = selected.target.diffBaseRef {
            let delimiter = Data(marker.utf8)
            let notRepoPrefix = Data("\(marker)not-a-git-repo\(marker)".utf8)
            if output.starts(with: notRepoPrefix), output.count >= notRepoPrefix.count + delimiter.count,
               output.suffix(delimiter.count) == delimiter {
                let dirData = output.subdata(in: notRepoPrefix.count..<(output.count - delimiter.count))
                let directory = String(decoding: dirData, as: UTF8.self)
                throw TransportError.notAGitRepository(directory: directory, isRemote: true)
            }
            if output == Data("\(marker)unknown-base\(marker)".utf8) { throw TransportError.unknownBaseRef(base) }
            if output == Data("\(marker)no-changes\(marker)".utf8) { throw TransportError.noBranchChanges(base) }
            if selected.path.isEmpty {
                guard output.starts(with: delimiter),
                      let end = output.range(of: delimiter, in: delimiter.count..<output.count) else {
                    throw TransportError.invalidRemoteResponse
                }
                changedPaths = output.subdata(in: delimiter.count..<end.lowerBound)
                output = output.subdata(in: end.upperBound..<output.count)
            }
        }
        let frame = try Self.decode(output, marker: marker, maxBytes: limit)
        if let changedPaths {
            guard let root = frame.root else { throw TransportError.invalidRemoteResponse }
            let candidates = BranchDiff.candidates(changedPaths, root: root)
            guard let first = candidates.first, first.resolvedPath == frame.path else {
                throw TransportError.invalidRemoteResponse
            }
            selected = BranchDiff.select(first, from: candidates, target: selected.target)
        }
        return selected.document(
            resolvedPath: frame.path, repoRoot: frame.root, diff: frame.diff,
            size: frame.size, data: frame.data, maxBinaryBytes: limit, transport: kind, started: started
        )
    }

    public static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func destination(_ server: String) -> (host: String, port: Int?)? {
        if server.hasPrefix("ssh://") {
            guard let url = URLComponents(string: server), let host = url.host, !host.isEmpty,
                  url.password == nil, url.query == nil, url.fragment == nil,
                  url.path.isEmpty || url.path == "/" else { return nil }
            return (url.user.map { "\($0)@\(host)" } ?? host, url.port)
        }
        guard !server.isEmpty, !server.hasPrefix("-"), !server.contains("/"),
              !server.contains(where: { $0.isWhitespace || $0.isNewline }),
              !server.utf8.contains(0) else { return nil }
        return (server, nil)
    }

    private static func remotePathExpression(_ path: String) -> String {
        if path.hasPrefix("/") {
            return shellQuote(path)
        }
        let relative = path.hasPrefix("~/") ? String(path.dropFirst(2)) : path
        return "\"$HOME\"/" + shellQuote(relative)
    }

    public static func candidateProbeScript(
        candidates: [ExtractedCandidate],
        pwd: String?,
        marker: String = "GLANCE-PROBE-SECTION"
    ) -> String {
        var lines: [String] = [
            "found=0",
            "check_file() {",
            "  idx=$1; p=$2",
            "  dir=${p%/*}; [ -n \"$dir\" ] || dir=/",
            "  name=${p##*/}",
            "  if [ -d \"$dir\" ]; then",
            "    real_dir=$(cd -P \"$dir\" 2>/dev/null && pwd -P) || return",
            "    full=\"${real_dir%/}/$name\"",
            "    if [ -f \"$full\" ] && [ -r \"$full\" ]; then",
            "      printf 'EXIST\\0%s\\0%s\\0' \"$idx\" \"$full\"",
            "      found=1",
            "    fi",
            "  fi",
            "}"
        ]
        for (index, candidate) in candidates.enumerated() {
            lines.append("check_file \(index) \(remotePathExpression(candidate.resolvedPath))")
        }
        if let pwd, !pwd.isEmpty {
            let resolvedPwd = PathExtractor.resolve(pwd)
            lines.append("if [ \"$found\" -eq 0 ]; then")
            lines.append("  wd=\(remotePathExpression(resolvedPwd))")
            lines.append("  root=$(git -C \"$wd\" rev-parse --show-toplevel 2>/dev/null) || root=")
            lines.append("  if [ -n \"$root\" ]; then")
            lines.append("    printf '%s%s%s' \(shellQuote(marker)) \"$root\" \(shellQuote(marker))")
            lines.append("    git -C \"$root\" status --porcelain=v1 -z --untracked-files=all 2>/dev/null")
            lines.append("  fi")
            lines.append("fi")
        }
        return lines.joined(separator: "\n")
    }

    package static func script(
        path: String, marker: String, maxBytes: Int, baseRef: String? = nil, pwd: String? = nil,
        diffContextLines: Int? = nil
    ) throws -> String {
        let unified = diffContextLines.map { "--unified=\(HUDAppearanceSettings.clampDiffContextLines($0))" }
        let regularContext = unified ?? "-U\(HUDAppearanceSettings.defaultDiffContextLines)"
        let branchContext = unified ?? "--unified=3"
        let probeBinary = """
        bad_bytes=$(head -c \(FileTarget.binaryProbeBytes) "$file" | LC_ALL=C tr -cd '\\000\\376\\377' | wc -c)
        if [ "$bad_bytes" -gt 0 ]; then oversized=1; fi
        """
        let checkOversized: String
        if path.isEmpty {
            checkOversized = """
            case "$(printf '%s' "${name##*.}" | LC_ALL=C tr '[:upper:]' '[:lower:]')" in
                png|jpg|jpeg|webp|svg|gif|bmp|tiff|ico|heic|avif) oversized=1 ;;
                *) \(probeBinary) ;;
            esac
            """
        } else {
            checkOversized = FileTarget.isImage(path: path) ? "oversized=1" : probeBinary
        }
        let resolveDeletedPath = baseRef == nil ? "" : """
        if [ -n "$root" ]; then
            prefix_raw=$(git -C "$probe" rev-parse --show-prefix && printf X) || exit 1
            prefix=${prefix_raw%"${nl}X"}
            canonical="${root%/}/$prefix${path#"${probe%/}"/}"
        fi
        """
        let resolvePath = """
        path=\(remotePathExpression(path))
        directory=${path%/*}
        [ -n "$directory" ] || directory=/
        name=${path##*/}
        if [ -d "$directory" ]; then
            cd -P "$directory" || exit 1
            file=./$name
            canonical="${PWD%/}/$name"
            probe_dir=$PWD
            root_raw=$(git rev-parse --show-toplevel 2>/dev/null && printf X) || root_raw=
            root=${root_raw%"${nl}X"}
        else
            file=$path
            canonical=$path
            probe=$directory
            while [ -n "$probe" ] && [ "$probe" != "/" ] && [ ! -d "$probe" ]; do
                probe=${probe%/*}
            done
            probe=${probe:-/}
            probe_dir=$probe
            root_raw=$(git -C "$probe" rev-parse --show-toplevel 2>/dev/null && printf X) || root_raw=
            root=${root_raw%"${nl}X"}
            \(resolveDeletedPath)
        fi
        """
        let verifyBase: String
        let discovery: String
        let branchDiff: String
        if let baseRef {
            try BranchDiff.validate(baseRef)
            verifyBase = """
            base=\(shellQuote(baseRef))
            if [ -z "$root" ]; then
                printf '%snot-a-git-repo%s%s%s' "$separator" "$separator" "$probe_dir" "$separator"
                exit 0
            fi
            if ! base=$(git -C "$root" rev-parse --verify --quiet "$base^{commit}"); then
                printf '%sunknown-base%s' "$separator" "$separator"
                exit 0
            fi
            """
            let directory = pwd.map { remotePathExpression(PathExtractor.resolve($0)) } ?? "\"$PWD\""
            discovery = """
            probe_dir=\(directory)
            root_raw=$(git -C "$probe_dir" rev-parse --show-toplevel 2>/dev/null && printf X) || root_raw=
            root=${root_raw%"${nl}X"}
            \(verifyBase)
            set -o pipefail
            {
                git -C "$root" diff --no-renames --name-only -z "$base" -- &&
                    git -C "$root" ls-files --others --exclude-standard -z
            } | {
                if ! IFS= read -r -d '' rel; then
                    printf '%sno-changes%s' "$separator" "$separator"
                    exit 0
                fi
                printf '%s%s\\0' "$separator" "$rel"
                cat
                printf '%s' "$separator"
                canonical="${root%/}/$rel"
                path=$canonical
                file=$canonical
                name=${rel##*/}
            """
            branchDiff = """
            rel=${canonical#"$root"/}
            diff_out=$(git -C "$root" --no-pager --literal-pathspecs diff --no-ext-diff --no-textconv --no-color \(branchContext) "$base" -- "$rel") || exit 1
            if [ -z "$diff_out" ] && [ -f "$file" ] &&
                [ -n "$(git -C "$root" --literal-pathspecs ls-files --others --exclude-standard -- "$rel")" ]; then
                diff_out=$(git -C "$root" --no-pager diff --no-ext-diff --no-textconv --no-color \(branchContext) --no-index -- /dev/null "./$rel") || [ "$?" -eq 1 ] || exit 1
            fi
            """
        } else {
            verifyBase = ""
            discovery = ""
            branchDiff = ""
        }
        let discoversPaths = baseRef != nil && path.isEmpty
        let script = """
        separator=\(shellQuote(marker))
        nl='
        '
        \(discoversPaths ? discovery : resolvePath + "\n" + verifyBase)
        if [ -f "$file" ] && [ -r "$file" ]; then
            size=$(wc -c < "$file") || exit 1
            oversized=0
            if [ "$size" -gt \(maxBytes) ]; then
                \(checkOversized)
            fi
            printf '%s%s%s%s%s%s' "$separator" "$canonical" "$separator" "$root" "$separator" "$size"
            printf '%s%s%s' "$separator" "$oversized" "$separator"
            \(baseRef != nil ? branchDiff + "\nprintf '%s' \"$diff_out\"" : """
            if [ "$oversized" -eq 0 ] && [ -n "$root" ]; then
                diff_out=$(git --no-pager --literal-pathspecs diff --no-ext-diff --no-textconv --no-color \(regularContext) HEAD -- "$file" 2>/dev/null)
                if [ -z "$diff_out" ]; then
                    diff_out=$(git --no-pager --literal-pathspecs diff --no-ext-diff --no-textconv --no-color \(regularContext) --cached -- "$file" 2>/dev/null)
                fi
                if [ -z "$diff_out" ]; then
                    diff_out=$(git --no-pager --literal-pathspecs diff --no-ext-diff --no-textconv --no-color \(regularContext) -- "$file" 2>/dev/null)
                fi
                printf '%s' "$diff_out"
            fi
            """)
            printf '%s' "$separator"
            if [ "$oversized" -eq 0 ]; then cat "$file"; fi
        elif [ -n "$root" ]; then
            \(baseRef != nil ? branchDiff : """
            rel=$canonical
            case "$canonical" in "$root"/*) rel=${canonical#"$root"/} ;; esac
            diff_out=$(git -C "$root" --no-pager --literal-pathspecs diff --no-ext-diff --no-textconv --no-color \(regularContext) HEAD -- "$rel" 2>/dev/null)
            """)
            [ -n "$diff_out" ] || { printf 'Cannot read %s\\n' "$path" >&2; exit 1; }
            printf '%s%s%s%s%s0%s\(baseRef == nil ? "0" : "deleted")%s%s%s' "$separator" "$canonical" "$separator" "$root" "$separator" "$separator" "$separator" "$diff_out" "$separator"
        else
            printf 'Cannot read %s\\n' "$path" >&2
            exit 1
        fi
        """
        // Bash's NUL-delimited read keeps every valid filename intact while selecting the first path.
        return discoversPaths ? "bash -c " + shellQuote(script + "\n}") : script
    }

    private struct Frame {
        var path: String
        var root: String?
        var size: Int
        var diff: String
        var data: Data?
    }

    private static func decode(_ output: Data, marker: String, maxBytes: Int) throws -> Frame {
        let delimiter = Data(marker.utf8)
        guard output.starts(with: delimiter) else { throw TransportError.invalidRemoteResponse }
        var remaining = output.dropFirst(delimiter.count)

        func field() throws -> String {
            guard let boundary = remaining.range(of: delimiter) else {
                throw TransportError.invalidRemoteResponse
            }
            let value = String(decoding: remaining[..<boundary.lowerBound], as: UTF8.self)
            remaining = remaining[boundary.upperBound...]
            return value
        }

        let path = try field()
        let root = try field()
        guard let size = Int(try field().trimmingCharacters(in: .whitespacesAndNewlines)), size >= 0 else {
            throw TransportError.invalidRemoteResponse
        }
        let transfer = try field()
        guard transfer == "0" || (transfer == "1" && size > maxBytes) || (transfer == "deleted" && size == 0) else {
            throw TransportError.invalidRemoteResponse
        }
        let diff = try field()
        let hasData = transfer == "0"
        guard remaining.count == (hasData ? size : 0) else { throw TransportError.invalidRemoteResponse }
        return Frame(path: path, root: root.isEmpty ? nil : root, size: size, diff: diff, data: hasData ? Data(remaining) : nil)
    }
}
