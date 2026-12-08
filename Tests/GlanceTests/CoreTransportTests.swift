import CoreGraphics
import Foundation
import GlanceCore
import ImageIO
import os
import RemoteTransport
import UniformTypeIdentifiers

enum CoreTransportTests {
    private struct FixtureError: LocalizedError {
        let errorDescription: String?

        init(_ message: String) { errorDescription = message }
    }

    static func register(_ runner: TestRunner) {
        runner.test("core", "Glance URL preserves branch base refs") {
            for ref in ["origin/main", "HEAD~2", "feature/foo+bar&baz"] {
                let target = GlanceTarget(diffBaseRef: ref)
                let url = GlanceURLParser.encode(target)
                try expectEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems, [
                    URLQueryItem(name: "base", value: ref),
                ])
                try expectEqual(GlanceURLParser.parse(url), target)
            }
            for invalid in ["glance://open?base=", "glance://open?base=%20", "glance://open?base"] {
                try expectEqual(GlanceURLParser.parse(URL(string: invalid)!), nil)
            }
        }

        runner.test("core", "Branch review handles submodules, trailing-newline repo roots, empty base refs and non-git directories") {
            try await branchReviewEdgeCases()
        }

        runner.test("core", "Branch review discovers and diffs committed, staged, unstaged and untracked files locally and over SSH") {
            try await branchReviewTransport()
        }

        runner.test("core", "SSH branch script quotes refs, verifies them and uses the verified commit for the diff") {
            let ref = "feature/quote'$(false)"
            let script = try SSHControlMasterAdapter.script(path: "/repo/file.swift", marker: "FRAME", maxBytes: 1024, baseRef: ref)
            try expect(script.contains("base=" + SSHControlMasterAdapter.shellQuote(ref)))
            try expect(script.contains(#"rev-parse --verify --quiet "$base^{commit}""#))
            try expect(script.contains(#"diff --no-ext-diff --no-textconv --no-color --unified=3 "$base" -- "$rel""#))
            for unsafe in ["--output=unexpected", "-q", "main\nnext", "main\0next"] {
                do {
                    _ = try SSHControlMasterAdapter.script(path: "/repo/file.swift", marker: "FRAME", maxBytes: 1024, baseRef: unsafe)
                    throw FixtureError("Built an SSH script for an unsafe base")
                } catch TransportError.unknownBaseRef(let actual) {
                    try expectEqual(actual, unsafe)
                }
            }
        }

        runner.test("core", "Glance URL parsing and round-trip") {
            let url = URL(string: "glance://open?server=ssh%3A%2F%2Fdev%40host&block=b1&session=s1&path=src%2Ffoo.swift%3A42%3A8&pwd=%2Fwork&mode=diff&clipboard=true")!
            let expected = GlanceTarget(
                server: "ssh://dev@host", blockID: "b1", sessionID: "s1",
                path: "src/foo.swift", line: 42, column: 8, pwd: "/work", mode: .diff,
                fallbackClipboard: true
            )
            try expectEqual(GlanceURLParser.parse(url), expected)
            let explicit = URL(string: "glance://open?path=foo.swift:20:9&line=42&col=3")!
            try expectEqual(GlanceURLParser.parse(explicit), GlanceTarget(path: "foo.swift", line: 42, column: 3))
            try expectEqual(GlanceURLParser.parse(URL(string: "glance://open?line=42")!)?.line, 42)
            let encoded = GlanceTarget(path: "ui/a+b & résumé #1.png", pwd: "/my work", mode: .asset)
            try expectEqual(GlanceURLParser.parse(GlanceURLParser.encode(encoded)), encoded)
            try expectEqual(GlanceURLParser.parse(GlanceURLParser.encode(GlanceTarget())), GlanceTarget())
            try expectEqual(GlanceURLParser.parse(URL(string: "https://open?path=foo")!), nil)
            try expectEqual(GlanceURLParser.parse(URL(string: "glance://close")!), nil)
        }

        runner.test("core", "literal URL paths preserve suffixes and explicit positions") {
            let bare = GlanceTarget(path: "literal:12", literalPath: true)
            let encoded = GlanceURLParser.encode(bare)
            try expect(URLComponents(url: encoded, resolvingAgainstBaseURL: false)?.queryItems?
                .contains(URLQueryItem(name: "literal", value: "1")) == true)
            try expectEqual(GlanceURLParser.parse(encoded), bare)

            let positioned = GlanceTarget(path: "literal:12", line: 5, column: 3, literalPath: true)
            try expectEqual(GlanceURLParser.parse(GlanceURLParser.encode(positioned)), positioned)
            let explicit = URL(string: "glance://open?path=literal%3A12&literal=true&line=5&col=3")!
            try expectEqual(GlanceURLParser.parse(explicit), positioned)
            let legacy = URL(string: "glance://open?path=literal%3A12&literal=0")!
            try expectEqual(GlanceURLParser.parse(legacy), GlanceTarget(path: "literal", line: 12))
        }

        runner.test("core", "Glance URL round-trips literal before image paths") {
            let url = URL(string: "glance://open?path=after.png&before=old%2Fui%2Ba%20%26%20%23.png%3A12")!
            let target = GlanceTarget(path: "after.png", compareBeforePath: "old/ui+a & #.png:12")
            try expectEqual(GlanceURLParser.parse(url), target)
            let encoded = GlanceURLParser.encode(target)
            try expect(encoded.absoluteString.contains("before="))
            try expect(encoded.absoluteString.contains("%2B"))
            try expectEqual(GlanceURLParser.parse(encoded), target)
        }

        runner.test("core", "TransportRouter compares PNGs and filters callouts for the selected file") {
            let files = FileManager.default
            let directory = files.temporaryDirectory.appendingPathComponent("glance-compare-\(UUID())")
            let afterDirectory = directory.appendingPathComponent("ui")
            try files.createDirectory(at: afterDirectory, withIntermediateDirectories: true)
            defer { try? files.removeItem(at: directory) }
            let before = directory.appendingPathComponent("before.png")
            let after = afterDirectory.appendingPathComponent("after.png")
            let beforeData = try png(width: 31, height: 39)
            let afterData = try png(width: 30, height: 40)
            try beforeData.write(to: before)
            try afterData.write(to: after)
            let callouts = [
                AgentCallout(startLine: 1, message: "General"),
                AgentCallout(path: "ui/after.png", startLine: 2, message: "Display path"),
                AgentCallout(path: after.path, startLine: 3, message: "Resolved path"),
                AgentCallout(path: "after.png", startLine: 4, message: "Basename"),
                AgentCallout(path: "before.png", startLine: 5, message: "Different file")
            ]
            var target = GlanceTarget(
                server: "local", path: "ui/after.png", pwd: directory.path,
                maxBinaryBytes: max(beforeData.count, afterData.count), callouts: callouts,
                compareBeforePath: "before.png"
            )
            let router = TransportRouter()
            let document = try await router.fetch(target: target)
            try expectEqual(document.binaryData, afterData)
            try expectEqual(document.beforeBinaryData, beforeData)
            try expectEqual(document.beforeDisplayPath, "before.png")
            try expectEqual(document.callouts, Array(callouts.dropLast()))

            try Data(repeating: 0, count: max(beforeData.count, afterData.count) + 1).write(to: before)
            let oversized = try await router.fetch(target: target)
            try expectEqual(oversized.binaryData, afterData)
            try expectEqual(oversized.beforeBinaryData, nil)
            target.compareBeforePath = "missing.png"
            var threwMissing = false
            do {
                _ = try await router.fetch(target: target)
            } catch {
                threwMissing = true
            }
            try expect(threwMissing, "Missing compareBeforePath should report an error")
        }

        runner.test("core", "ImageCropRenderer writes pin and box PNGs and formats their paths") {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("glance-crops-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let data = try png(width: 360, height: 320)
            let cases: [(SteeringAnchor, Int, Int)] = [
                (.imagePin(x: 160, y: 150), 240, 240),
                (.imagePin(x: 20, y: 15), 140, 135),
                (.imageBox(x: 60, y: 80, width: 30, height: 50), 126, 146),
                (.imageBox(x: 10, y: 20, width: 30, height: 50), 88, 118)
            ]
            let signature = Data([137, 80, 78, 71, 13, 10, 26, 10])
            for (anchor, width, height) in cases {
                guard let crop = ImageCropRenderer.renderCrop(imageData: data, anchor: anchor, outputDirectory: directory)
                else { throw FixtureError("Failed to render \(anchor)") }
                let bytes = try Data(contentsOf: crop)
                try expectEqual(Data(bytes.prefix(8)), signature)
                let source = CGImageSourceCreateWithData(bytes as CFData, nil)
                let image = source.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
                try expectEqual(image?.width, width)
                try expectEqual(image?.height, height)
                let note = SteeringNote(path: "after.png", anchor: anchor, note: "Compare\nthis", cropPath: crop.path)
                try expect(SteeringFormatter.format([note]).hasSuffix("Compare this [crop: \(crop.path)]"))
            }
            try expectEqual(ImageCropRenderer.renderCrop(imageData: data, anchor: .file, outputDirectory: directory), nil)
            let empty = SteeringNote(path: "after.png", anchor: .file, note: "Check this", cropPath: "")
            try expectEqual(SteeringFormatter.format([empty]), "Steering notes:\n- after.png: Check this")
        }

        runner.test("core", "RexInboxWatcher parses live OSC 7501 events and clearing events") {
            func event(_ state: String) -> String {
                """
                {"type":"session_event","payload":{"session_id":"session:s1","event":{"type":"block_event","payload":{"block_id":"block:b1","creator_name":"com.superlogical.terminal","name":"program_status_changed","payload":{"id":"","record":{"state":"\(state)","app":"codex","title":"Review changes","msg":"Which option?","updated_at":"2026-12-06T21:09:47.069748-08:00"},"reason":"report"}}}}}
                """
            }
            for state in ["blocked", "needs_input", "waiting", "attention", "paused"] {
                let update = RexInboxWatcher.parseStatusEvent(jsonLine: event(state), server: "remote")
                try expectEqual(update?.status, state)
                try expectEqual(update?.isActive, true)
                try expectEqual(update?.server, "remote")
                try expectEqual(update?.sessionID, "session:s1")
                try expectEqual(update?.blockID, "block:b1")
                try expectEqual(update?.label, "Review changes")
                try expectEqual(update?.question, "Which option?")
                try expect(update?.createdAt != nil)
            }
            for state in ["working", "running", "idle", "done", "clear"] {
                let update = RexInboxWatcher.parseStatusEvent(jsonLine: event(state), server: nil)
                try expectEqual(update?.status, state)
                try expectEqual(update?.isActive, false)
            }
            let closed = #"{"type":"session_event","payload":{"session_id":"session:s1","event":{"type":"block_closed","payload":{"block_id":"block:b1"}}}}"#
            let removed = #"{"type":"block_event","payload":{"block_id":"block:b1","name":"program_status_removed","payload":{"ids":[""],"reason":"child_exited"}}}"#
            for line in [closed, removed] {
                let update = RexInboxWatcher.parseStatusEvent(jsonLine: line, server: nil)
                try expectEqual(update?.isActive, false)
                try expectEqual(update?.blockID, "block:b1")
            }
            let status = #"{"type":"program_status","block_id":"block:b2","payload":{"status":"needs_input"}}"#
            try expectEqual(RexInboxWatcher.parseStatusEvent(jsonLine: status, server: nil)?.isActive, true)
            try expectEqual(RexInboxWatcher.parseStatusEvent(jsonLine: event("unknown"), server: nil), nil)
            try expectEqual(RexInboxWatcher.parseStatusEvent(jsonLine: #"{"type":"block_event","payload":{"block_id":"block:b1","name":"bell"}}"#, server: nil), nil)
            try expectEqual(RexInboxWatcher.parseStatusEvent(jsonLine: "broken", server: nil), nil)
        }

        runner.test("core", "terminal paths, line numbers, recency and deduplication") {
            let capture = """
            src/foo.swift:42:8: error: failure
              File "/other/file.py", line 19, in handler
                at foo (src/bar.ts:12:3)
             --> src/main.rs:88:5
            src/sync.go:42:
            src/grep.go:27:matching line
             M docs/readme.md
            R  ui/old.png -> ui/new.png
             assets/data.json | 4 +---
             "assets/my diagram.svg" | Bin 0 -> 100 bytes
            diff --git a/Sources/App.swift b/Sources/App.swift
            Read `Sources/View with space.swift` and `../pictures/photo.jpeg`.
            "Sources/A longer name.swift:40:8" has a diagnostic.
            Open assets/icon.webp or assets/thumb.jpg
            ./src/../src/foo.swift
            src/recent.swift:7:3: warning: a later diagnostic
            """
            let candidates = PathExtractor.extract(capture, pwd: "file://host/work/My%20Repo")
            let paths = Dictionary(uniqueKeysWithValues: candidates.map { ($0.resolvedPath, $0) })
            let root = "/work/My Repo/"
            try expectEqual(candidates.first?.resolvedPath, root + "src/recent.swift")
            try expectEqual(paths[root + "src/foo.swift"]?.line, 42)
            try expectEqual(paths[root + "src/foo.swift"]?.column, 8)
            try expectEqual(paths["/other/file.py"]?.line, 19)
            try expectEqual(paths[root + "src/bar.ts"]?.column, 3)
            try expectEqual(paths[root + "src/main.rs"]?.line, 88)
            try expectEqual(paths[root + "src/sync.go"]?.line, 42)
            try expectEqual(paths[root + "src/grep.go"]?.line, 27)
            try expectEqual(paths[root + "Sources/A longer name.swift"]?.column, 8)
            try expectEqual(paths[root + "space.swift"], nil)
            try expectEqual(paths[root + "name.swift"], nil)
            for path in [
                "docs/readme.md", "ui/new.png", "assets/data.json", "assets/my diagram.svg",
                "Sources/App.swift", "Sources/View with space.swift", "assets/icon.webp", "assets/thumb.jpg"
            ] {
                try expect(paths[root + path] != nil, "Missing \(path) in \(paths.keys.sorted())")
            }
            try expect(paths["/work/pictures/photo.jpeg"] != nil)
            try expectEqual(PathExtractor.resolve("../src/./foo.swift", pwd: "~/repo/sub"), "~/repo/src/foo.swift")
            try expectEqual(PathExtractor.resolve("../../src/foo.swift"), "../../src/foo.swift")
        }

        runner.test("core", "unified diff line numbering, metadata and content kinds") {
            let diff = """
            diff --git a/src/main.go b/src/main.go
            --- a/src/main.go
            +++ b/src/main.go
            @@ -41,3 +42,4 @@ func saveRemoteFile() {
             before
            -previous
            +replacement
            +extra
             after
            \\ No newline at end of file
            @@ -120 +123 @@
            -old tail
            +new tail
            diff --git a/new.txt b/new.txt
            --- /dev/null
            +++ b/new.txt
            @@ -0,0 +1 @@
            ++leading plus
            @@ -9 +9,0 @@
            --leading minus
            """
            let hunks = UnifiedDiffParser.parse(diff)
            try expectEqual(hunks.count, 4)
            let head = hunks[0]
            try expectEqual([head.oldStart, head.oldCount, head.newStart, head.newCount], [41, 3, 42, 4])
            try expectEqual(head.headerContext, "func saveRemoteFile() {")
            try expectEqual(head.lines, [
                DiffLine(kind: .context, oldLineNumber: 41, newLineNumber: 42, text: "before"),
                DiffLine(kind: .deletion, oldLineNumber: 42, newLineNumber: nil, text: "previous"),
                DiffLine(kind: .addition, oldLineNumber: nil, newLineNumber: 43, text: "replacement"),
                DiffLine(kind: .addition, oldLineNumber: nil, newLineNumber: 44, text: "extra"),
                DiffLine(kind: .context, oldLineNumber: 43, newLineNumber: 45, text: "after")
            ])
            try expectEqual(hunks[1].oldCount, 1)
            try expectEqual(hunks[1].newCount, 1)
            try expectEqual(hunks[1].headerContext, nil)
            try expectEqual(hunks[2].oldCount, 0)
            try expectEqual(hunks[2].lines, [DiffLine(kind: .addition, oldLineNumber: nil, newLineNumber: 1, text: "+leading plus")])
            try expectEqual(hunks[3].newCount, 0)
            try expectEqual(hunks[3].lines, [DiffLine(kind: .deletion, oldLineNumber: 9, newLineNumber: nil, text: "-leading minus")])
            let crlf = UnifiedDiffParser.parse("@@ -1 +1 @@\n-old\r\n+new\r\n")
            try expectEqual(crlf.first?.lines.map(\.text), ["old\r", "new\r"])
            try expectEqual(UnifiedDiffParser.detectContentKind(path: "foo.rs", sizeBytes: 10, limitBytes: 20), .code(language: "rust"))
            try expectEqual(UnifiedDiffParser.detectContentKind(path: "data.JSON", sizeBytes: 10, limitBytes: 20), .json)
            try expectEqual(UnifiedDiffParser.detectContentKind(path: "readme.md", sizeBytes: 10, limitBytes: 20), .markdown)
            try expectEqual(UnifiedDiffParser.detectContentKind(path: "image.svg", sizeBytes: 20, limitBytes: 20), .image(mimeType: "image/svg+xml"))
            try expectEqual(UnifiedDiffParser.detectContentKind(path: "image.JPG", sizeBytes: 21, limitBytes: 20), .binaryTooLarge(sizeBytes: 21, limitBytes: 20))
        }

        runner.test("core", "steering formatting covers every anchor") {
            let notes = [
                SteeringNote(path: "src/sync.go", anchor: .lines(start: 42, end: 49, symbol: "saveRemoteFile"), note: "Use atomic temp-file + rename\n  instead of direct truncate."),
                SteeringNote(path: "src/sync.go", anchor: .lines(start: 9, end: 9, symbol: nil), note: "Tighten this check."),
                SteeringNote(path: "ui/modal.png", anchor: .imagePin(x: 100, y: 200), note: "Move this."),
                SteeringNote(path: "ui/modal.png", anchor: .imageBox(x: 412, y: 188, width: 120, height: 44), note: "Add 8px trailing padding."),
                SteeringNote(path: "a.json", anchor: .jsonPath("theme.font"), note: "Rename this key."),
                SteeringNote(path: "a.json", anchor: .jsonPath("$.items[2]"), note: "Update the value."),
                SteeringNote(path: "README.md", anchor: .file, note: "Refresh the examples.")
            ]
            try expectEqual(SteeringFormatter.format(notes), """
            Steering notes:
            - src/sync.go:42-49 (saveRemoteFile): Use atomic temp-file + rename instead of direct truncate.
            - src/sync.go:9: Tighten this check.
            - ui/modal.png @(x:100, y:200): Move this.
            - ui/modal.png @(x:412, y:188, 120x44): Add 8px trailing padding.
            - a.json @($.theme.font): Rename this key.
            - a.json @($.items[2]): Update the value.
            - README.md: Refresh the examples.
            """)
        }

        runner.test("core", "Unix socket round trips, latency, deadline and cleanup") {
            let directory = "/tmp/glance-\(UUID())"
            let path = directory + "/ipc/hud.sock"
            let server = UnixSocketServer(path: path) { request in
                if request.command == .status { try? await Task.sleep(for: .milliseconds(150)) }
                return IPCResponse(ok: true, message: request.command.rawValue, recentTargets: request.target?.path.map { [$0] })
            }
            defer {
                server.stop()
                try? FileManager.default.removeItem(atPath: directory)
            }

            try server.start()
            _ = try UnixSocketClient.send(IPCRequest(command: .ping), to: path)
            let start = ContinuousClock.now
            for _ in 0..<8 {
                let response = try UnixSocketClient.send(IPCRequest(command: .open, target: GlanceTarget(path: "a\nb.swift")), to: path)
                try expectEqual(response, IPCResponse(ok: true, message: "open", recentTargets: ["a\nb.swift"]))
            }
            try expect(start.duration(to: .now) < .milliseconds(240), "Mean IPC round trip exceeded 30 ms")
            do {
                _ = try UnixSocketClient.send(IPCRequest(command: .status), to: path, timeout: 0.02)
                try expect(false, "Expected a response deadline error")
            } catch UnixSocketError.timedOut {}

            let second = UnixSocketServer(path: path) { _ in IPCResponse(ok: false) }
            do {
                try second.start()
                try expect(false, "A live socket must keep its path")
            } catch UnixSocketError.systemCall(_, _) {}
            server.stop()
            try expect(!FileManager.default.fileExists(atPath: path))
            try server.start()
            try expectEqual(try UnixSocketClient.send(IPCRequest(command: .ping), to: path).message, "ping")
        }

        runner.test("core", "Unix socket handles bursty concurrent fast responses without dropping replies or crashing") {
            let directory = "/tmp/glance-burst-\(UUID())"
            let path = directory + "/hud.sock"
            let server = UnixSocketServer(path: path) { _ in
                IPCResponse(ok: true, message: "pong")
            }
            defer {
                server.stop()
                try? FileManager.default.removeItem(atPath: directory)
            }
            try server.start()

            for batch in 0..<10 {
                let responses = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[IPCResponse], Error>) in
                    DispatchQueue.global(qos: .userInitiated).async {
                        let results = OSAllocatedUnfairLock<[Result<IPCResponse, Error>]>(initialState: [])
                        DispatchQueue.concurrentPerform(iterations: 12) { _ in
                            let outcome = Result {
                                try UnixSocketClient.send(IPCRequest(command: .ping), to: path, timeout: 3)
                            }
                            results.withLock { $0.append(outcome) }
                        }
                        do {
                            let values = try results.withLock { $0 }.map { try $0.get() }
                            continuation.resume(returning: values)
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                }
                try expectEqual(responses.count, 12)
                for response in responses {
                    try expect(response.ok, "Batch \(batch) response failed: \(response)")
                    try expectEqual(response.message, "pong")
                }
            }
        }

        runner.test("core", "POSIX shell escaping and subprocess I/O") {
            let path = "dir with spaces/quote's $file;\n$(printf injected) `printf injected`.swift"
            let quoted = SSHControlMasterAdapter.shellQuote(path)
            let result = try await ProcessRunner.run("/bin/sh", arguments: ["-c", "printf '%s' \(quoted)"])
            try expectEqual(result.exitCode, 0)
            try expectEqual(result.stdoutText, path)

            let input = Data((0..<(256 * 1024)).map { UInt8(truncatingIfNeeded: $0) })
            let echo = try await ProcessRunner.run("/bin/sh", arguments: ["-c", "printf warning >&2; cat; exit 7"], stdin: input)
            try expectEqual(echo.stdout, input)
            try expectEqual(echo.stderrText, "warning")
            try expectEqual(echo.exitCode, 7)
            let early = try await ProcessRunner.run("/bin/sh", arguments: ["-c", "exit 0"], stdin: input)
            try expectEqual(early.exitCode, 0)
        }

        runner.test("core", "subprocess timeout and cancellation") {
            let started = ContinuousClock.now
            do {
                _ = try await ProcessRunner.run("/bin/sleep", arguments: ["3"], timeout: 0.05)
                try expect(false, "Expected subprocess timeout")
            } catch ProcessRunnerError.timedOut {}
            try expect(started.duration(to: .now) < .seconds(2))

            let cancelled = Task { try await ProcessRunner.run("/bin/sleep", arguments: ["3"]) }
            try await Task.sleep(for: .milliseconds(30))
            cancelled.cancel()
            do {
                _ = try await cancelled.value
                try expect(false, "Expected subprocess cancellation")
            } catch is CancellationError {}
        }

        runner.test("core", "SSH batch options, framing and pre-transfer binary limits") {
            let files = FileManager.default
            let temporary = files.temporaryDirectory.appendingPathComponent("glance-ssh-\(UUID())")
            try files.createDirectory(at: temporary, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: temporary) }
            let ssh = temporary.appendingPathComponent("ssh-fixture")
            let fixture = """
            #!/bin/sh
            [ "$1" = -o ] && [ "$2" = ControlMaster=auto ] || exit 11
            [ "$3" = -o ] && [ "$4" = ControlPersist=10m ] || exit 12
            [ "$5" = -o ] && [ "$6" = \(SSHControlMasterAdapter.shellQuote("ControlPath=" + GlanceConstants.sshControlPathTemplate)) ] || exit 13
            [ "$7" = -o ] && [ "$8" = BatchMode=yes ] || exit 14
            shift 8
            [ "$1" = -o ] && [ "$2" = ConnectTimeout=5 ] && [ "$3" = -T ] || exit 15
            [ "$4" = -p ] && [ "$5" = 2222 ] && [ "$6" = -- ] && [ "$7" = tester@example.test ] || exit 16
            /bin/sh -c "$8" > "$0.stdout" || exit $?
            exec /bin/cat "$0.stdout"
            """
            try Data(fixture.utf8).write(to: ssh)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ssh.path)
            let image = temporary.appendingPathComponent("quote's $(printf wrong).png")
            let bytes = Data([0, 10, 13, 0xff])
            try bytes.write(to: image)
            let adapter = SSHControlMasterAdapter(executable: ssh.path)
            let target = GlanceTarget(server: "ssh://tester@example.test:2222", path: image.path)
            let fetched = try await adapter.fetch(target: target)
            try expectEqual(fetched.binaryData, bytes)
            try expectEqual(fetched.kind, .image(mimeType: "image/png"))
            try expectEqual(fetched.transportUsed, .sshControlMaster)
            try expectEqual(fetched.resolvedPath.components(separatedBy: "/").last, image.lastPathComponent)

            let size = GlanceConstants.defaultMaxBinaryBytes + 1
            let handle = try FileHandle(forWritingTo: image)
            try handle.truncate(atOffset: UInt64(size))
            try handle.close()
            let oversized = try await adapter.fetch(target: target)
            try expectEqual(oversized.kind, .binaryTooLarge(sizeBytes: size, limitBytes: size - 1))
            try expectEqual(oversized.binaryData, nil)

            let limit = 1024
            let payload = Data(repeating: 0, count: 32 * 1024)
            let output = URL(fileURLWithPath: ssh.path + ".stdout")
            for filename in ["asset.png", "same-bytes.json"] {
                let file = temporary.appendingPathComponent(filename)
                try payload.write(to: file)
                var limited = target
                limited.path = file.path
                limited.maxBinaryBytes = limit
                let document = try await adapter.fetch(target: limited)
                try expectEqual(document.transportUsed, .sshControlMaster)
                try expectEqual(document.kind, .binaryTooLarge(sizeBytes: payload.count, limitBytes: limit))
                try expectEqual(document.binaryData, nil)
                try expectEqual(document.textContent, nil)
                let response = try output.resourceValues(forKeys: [.fileSizeKey])
                try expect((response.fileSize ?? Int.max) < limit, "SSH streamed the oversized \(filename)")
            }

            let json = temporary.appendingPathComponent("text.json")
            let text = "{\"content\":\"" + String(repeating: "a", count: 2048) + "\"}"
            try Data(text.utf8).write(to: json)
            var textTarget = target
            textTarget.path = json.path
            textTarget.maxBinaryBytes = limit
            let textDocument = try await adapter.fetch(target: textTarget)
            try expectEqual(textDocument.kind, .json)
            try expectEqual(textDocument.textContent, text)
        }

        runner.test("core", "LocalAdapter loads a real git worktree and respects binary limit") {
            let files = FileManager.default
            let temporary = files.temporaryDirectory.appendingPathComponent("glance-core-\(UUID())")
            defer { try? files.removeItem(at: temporary) }
            let source = temporary.appendingPathComponent("src/sync [main].go")
            try files.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await git(["init", "-q"], in: temporary)
            try Data("package main\n// before\n".utf8).write(to: source)
            try await git(["add", "--", "src/sync [main].go"], in: temporary)
            try await git(["-c", "user.name=Glance", "-c", "user.email=glance@example.test",
                           "-c", "commit.gpgSign=false", "commit", "-qm", "base"], in: temporary)
            try Data("package main\n// after\n".utf8).write(to: source)

            let router = TransportRouter()
            let target = GlanceTarget(server: "localhost", path: "src/./sync [main].go", line: 2, pwd: temporary.absoluteString)
            let document = try await router.fetch(target: target)
            try expectEqual(document.transportUsed, .local)
            try expectEqual(document.kind, .code(language: "go"))
            try expectEqual(document.textContent, "package main\n// after\n")
            try expectEqual(document.target.line, 2)
            try expectEqual(document.resolvedPath, source.path)
            let cwd = try await ProcessRunner.run("/bin/pwd", arguments: ["-P"], workingDirectory: temporary)
            try expectEqual(document.repoRoot, cwd.stdoutText.trimmingCharacters(in: .newlines))
            try expectEqual(document.diffHunks.first?.lines.last, DiffLine(kind: .addition, oldLineNumber: nil, newLineNumber: 2, text: "// after"))

            let image = temporary.appendingPathComponent("asset.png")
            let bytes = Data([0, 0xFF, 13, 10])
            try bytes.write(to: image)
            let asset = try await router.fetch(target: GlanceTarget(path: image.path))
            try expectEqual(asset.kind, .image(mimeType: "image/png"))
            try expectEqual(asset.binaryData, bytes)
            try expectEqual(asset.textContent, nil)
            let size = GlanceConstants.defaultMaxBinaryBytes + 1
            let file = try FileHandle(forWritingTo: image)
            try file.truncate(atOffset: UInt64(size))
            try file.close()
            let large = try await router.fetch(target: GlanceTarget(path: image.path))
            try expectEqual(large.kind, .binaryTooLarge(sizeBytes: size, limitBytes: size - 1))
            try expectEqual(large.binaryData, nil)
        }

        runner.test("core", "LocalAdapter applies custom binary limits before loading") {
            let files = FileManager.default
            let temporary = files.temporaryDirectory.appendingPathComponent("glance-limit-\(UUID())")
            try files.createDirectory(at: temporary, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: temporary) }
            let payload = Data(repeating: 0, count: 32 * 1024)
            let adapter = LocalAdapter()
            for filename in ["asset.png", "same-bytes.json", "unknown"] {
                let file = temporary.appendingPathComponent(filename)
                try payload.write(to: file)
                let document = try await adapter.fetch(target: GlanceTarget(path: file.path, maxBinaryBytes: 1024))
                try expectEqual(document.kind, .binaryTooLarge(sizeBytes: payload.count, limitBytes: 1024))
                try expectEqual(document.binaryData, nil)
                try expectEqual(document.textContent, nil)
            }

            let text = String(repeating: "a", count: 2048)
            let textFile = temporary.appendingPathComponent("plain-text")
            try Data(text.utf8).write(to: textFile)
            let plain = try await adapter.fetch(target: GlanceTarget(path: textFile.path, maxBinaryBytes: 1024))
            try expectEqual(plain.kind, .code(language: nil))
            try expectEqual(plain.textContent, text)

            let binary = temporary.appendingPathComponent("small.json")
            try Data([0, 0]).write(to: binary)
            let clamped = try await adapter.fetch(target: GlanceTarget(path: binary.path, maxBinaryBytes: 0))
            try expectEqual(clamped.kind, .binaryTooLarge(sizeBytes: 2, limitBytes: 1))
            let exact = try await adapter.fetch(target: GlanceTarget(path: binary.path, maxBinaryBytes: 2))
            try expectEqual(exact.kind, .binaryUnsupported(sizeBytes: 2))
            try expectEqual(exact.binaryData, Data([0, 0]))
        }

        runner.test("core", "SteeringInjector detects Rex 1.0.1 bracketed_paste mode entries") {
            let enabled = #"{"screen":"alternate","modes":[{"name":"wraparound","number":7,"set":true},{"name":"bracketed_paste","number":2004,"set":true}]}"#
            let disabled = #"{"screen":"normal","modes":[{"name":"bracketed_paste","number":2004,"set":false}]}"#
            try expect(SteeringInjector.bracketedPasteEnabled(enabled))
            try expect(!SteeringInjector.bracketedPasteEnabled(disabled))
        }

        runner.test("core", "PathExtractor ignores version numbers, sockets, and reverse-DNS tokens") {
            let text = """
            rex 1.0.1 listening on ~/Library/Caches/RexGlance/hud.sock
            Built dist/Rex Glance.app (com.local.rex-glance)
            Edited rex-glance/Sources/GlanceCore/Contracts.swift
            """
            let extracted = PathExtractor.extract(text, pwd: "/Users/dev/projects")
            let paths = extracted.map(\.rawPath)
            try expect(!paths.contains("1.0.1"))
            try expect(!paths.contains("~/Library/Caches/RexGlance/hud.sock"))
            try expect(!paths.contains("com.local.rex-glance"))
            try expect(paths.contains("rex-glance/Sources/GlanceCore/Contracts.swift"))
        }

        runner.test("core", "SSH candidate probe filters non-existent files and falls back to git status") {
            let files = FileManager.default
            let temporary = files.temporaryDirectory.appendingPathComponent("glance-probe-\(UUID())")
            defer { try? files.removeItem(at: temporary) }
            let realFile = temporary.appendingPathComponent("src/app.ts")
            let arrowFile = temporary.appendingPathComponent("literal -> arrow.txt")
            let nestedFile = temporary.appendingPathComponent("untracked-dir/new.txt")
            try files.createDirectory(at: realFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.createDirectory(at: nestedFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await git(["init", "-q"], in: temporary)
            try Data("export const x = 1;\n".utf8).write(to: realFile)
            try await git(["add", "src/app.ts"], in: temporary)
            try await git(["-c", "user.name=Glance", "-c", "user.email=glance@example.test",
                           "-c", "commit.gpgSign=false", "commit", "-qm", "init"], in: temporary)
            try Data("export const x = 2;\n".utf8).write(to: realFile)
            try Data("arrow\n".utf8).write(to: arrowFile)
            try Data("nested\n".utf8).write(to: nestedFile)

            let missing = ExtractedCandidate(rawPath: "manifest.json", resolvedPath: temporary.appendingPathComponent("manifest.json").path)
            let existing = ExtractedCandidate(rawPath: "src/app.ts", resolvedPath: realFile.path)
            let marker = "GLANCE-TEST-MARKER"
            let filterScript = SSHControlMasterAdapter.candidateProbeScript(candidates: [missing, existing], pwd: temporary.path, marker: marker)
            let filtered = try await ProcessRunner.run("/bin/sh", arguments: ["-c", filterScript])
            try expectEqual(filtered.exitCode, 0, filtered.stderrText)
            try expect(!filtered.stdoutText.contains("manifest.json"))
            try expect(filtered.stdout.contains(Data("EXIST\0".utf8)))

            let emptyScript = SSHControlMasterAdapter.candidateProbeScript(candidates: [], pwd: temporary.path, marker: marker)
            let fallback = try await ProcessRunner.run("/bin/sh", arguments: ["-c", emptyScript])
            try expectEqual(fallback.exitCode, 0, fallback.stderrText)
            try expect(fallback.stdoutText.contains("src/app.ts"))
            try expect(fallback.stdoutText.contains("literal -> arrow.txt"))
            try expect(fallback.stdoutText.contains("untracked-dir/new.txt"))
        }

        runner.test("core", "LocalAdapter shows staged edits, tracked deletions, and binaryUnsupported") {
            let files = FileManager.default
            let temporary = files.temporaryDirectory.appendingPathComponent("glance-p1-\(UUID())")
            defer { try? files.removeItem(at: temporary) }
            try files.createDirectory(at: temporary, withIntermediateDirectories: true)
            try await git(["init", "-q"], in: temporary)

            let tracked = temporary.appendingPathComponent("deleted.txt")
            try Data("line one\nline two\n".utf8).write(to: tracked)
            try await git(["add", "deleted.txt"], in: temporary)
            try await git(["-c", "user.name=Glance", "-c", "user.email=glance@example.test",
                           "-c", "commit.gpgSign=false", "commit", "-qm", "init"], in: temporary)

            // Staged new file
            let staged = temporary.appendingPathComponent("staged.swift")
            try Data("let staged = true\n".utf8).write(to: staged)
            try await git(["add", "staged.swift"], in: temporary)
            let router = TransportRouter()
            let stagedDoc = try await router.fetch(target: GlanceTarget(path: staged.path, mode: .diff))
            try expect(!stagedDoc.diffHunks.isEmpty)

            // Tracked deletion
            try files.removeItem(at: tracked)
            let deletedDoc = try await router.fetch(target: GlanceTarget(path: tracked.path, mode: .diff))
            try expect(!deletedDoc.diffHunks.isEmpty)

            // Small unsupported binary
            let bin = temporary.appendingPathComponent("small.bin")
            try Data([0x00, 0x01, 0x02]).write(to: bin)
            let binDoc = try await router.fetch(target: GlanceTarget(path: bin.path))
            try expectEqual(binDoc.kind, .binaryUnsupported(sizeBytes: 3))
        }

        runner.test("core", "PathExtractor supports outside-quote coordinates and bare dotfiles") {
            let text = """
            Check "space only.txt":14:2 and .env for secrets
            """
            let extracted = PathExtractor.extract(text, pwd: "/repo")
            let spaced = extracted.first { $0.rawPath == "space only.txt" }
            try expectEqual(spaced?.line, 14)
            try expectEqual(spaced?.column, 2)
            try expect(extracted.contains { $0.rawPath == ".env" })
        }

        runner.test("core", "RexInboxWatcher preserves blocked child records on root updates and clears on error") {
            let childBlocked = RexInboxWatcher.parseStatusEvent(
                jsonLine: #"{"type":"program_status_changed","block_id":"block:1","session_id":"session:1","record":{"id":"worker","state":"blocked","msg":"Need approval"}}"#,
                server: nil
            )
            let rootWorking = RexInboxWatcher.parseStatusEvent(
                jsonLine: #"{"type":"program_status_changed","block_id":"block:1","session_id":"session:1","record":{"state":"working"}}"#,
                server: nil
            )
            let childError = RexInboxWatcher.parseStatusEvent(
                jsonLine: #"{"type":"program_status_changed","block_id":"block:1","session_id":"session:1","record":{"id":"worker","state":"error"}}"#,
                server: nil
            )
            try expect(childBlocked != nil && rootWorking != nil && childError != nil)
            let afterRootWorking = RexInboxWatcher.reduceStatusUpdates([childBlocked!, rootWorking!])
            try expectEqual(afterRootWorking.count, 1)
            try expectEqual(afterRootWorking.first?.question, "Need approval")

            let afterChildError = RexInboxWatcher.reduceStatusUpdates([childBlocked!, rootWorking!, childError!])
            try expectEqual(afterChildError.count, 0)
        }

        runner.test("core", "TransportRouter matches relative callout paths and errors on missing compareBeforePath") {
            let files = FileManager.default
            let temporary = files.temporaryDirectory.appendingPathComponent("glance-s3qa-\(UUID())")
            try files.createDirectory(at: temporary, withIntermediateDirectories: true)
            defer { try? files.removeItem(at: temporary) }

            let alpha = temporary.appendingPathComponent("alpha.swift")
            try Data("let a = 1\n".utf8).write(to: alpha)
            let afterPNG = temporary.appendingPathComponent("after.png")
            try png(width: 20, height: 20).write(to: afterPNG)

            let router = TransportRouter()
            let callout = AgentCallout(path: "./alpha.swift", startLine: 1, message: "Check alpha", severity: .warning)
            let doc = try await router.fetch(target: GlanceTarget(path: alpha.path, pwd: temporary.path, callouts: [callout]))
            try expectEqual(doc.callouts.count, 1)
            try expectEqual(doc.callouts.first?.message, "Check alpha")

            var threwOnMissingBefore = false
            do {
                _ = try await router.fetch(target: GlanceTarget(
                    path: afterPNG.path, pwd: temporary.path, mode: .asset, compareBeforePath: "absent.png"
                ))
            } catch {
                threwOnMissingBefore = true
            }
            try expect(threwOnMissingBefore, "Missing compareBeforePath must fail instead of falling back silently")
        }
    }

    private static func branchReviewTransport() async throws {
        let files = FileManager.default
        let temporary = files.temporaryDirectory.appendingPathComponent("glance-branch-\(UUID())")
        let repo = temporary.appendingPathComponent("repo")
        let nested = repo.appendingPathComponent("nested")
        try files.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: temporary) }
        let ssh = temporary.appendingPathComponent("ssh-fixture")
        let fixture = """
        #!/bin/sh
        printf 'ssh\\n' >> "$0.calls"
        for script do :; done
        exec /bin/sh -c "$script"
        """
        try Data(fixture.utf8).write(to: ssh)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ssh.path)
        let remote = SSHControlMasterAdapter(executable: ssh.path)
        let local = TransportRouter()
        let tracked = repo.appendingPathComponent("a.txt")
        let added = repo.appendingPathComponent("added.txt")
        let deleted = nested.appendingPathComponent("deleted.txt")
        let untracked = repo.appendingPathComponent("-untracked\nname:12.txt")
        let commit = ["-c", "user.name=Glance", "-c", "user.email=glance@example.test", "-c", "commit.gpgSign=false", "commit", "-qm"]
        try await git(["init", "-qb", "main"], in: repo)
        try Data("base line\n".utf8).write(to: tracked)
        try Data("deleted on the branch\n".utf8).write(to: deleted)
        try await git(["add", "."], in: repo)
        try await git(commit + ["Base"], in: repo)
        for source: any RemoteSource in [local, remote] {
            let server = source.kind == .local ? nil : "example.test"
            do {
                _ = try await source.fetch(target: GlanceTarget(server: server, pwd: repo.path, diffBaseRef: "main"))
                throw FixtureError("A clean branch returned a file")
            } catch TransportError.noBranchChanges(let base) {
                try expectEqual(base, "main")
            }
        }
        let escapedBase = "feature/quote'$(false)"
        try await git(["branch", escapedBase], in: repo)
        try await git(["checkout", "-qb", "branch-review"], in: repo)
        try Data("committed edit\n".utf8).write(to: tracked)
        try await git(["rm", "-q", "--", "nested/deleted.txt"], in: repo)
        try await git(["add", "a.txt"], in: repo)
        try await git(commit + ["Edit and delete"], in: repo)
        try Data("committed addition\n".utf8).write(to: added)
        try await git(["add", "added.txt"], in: repo)
        try await git(commit + ["Add file"], in: repo)
        try Data("committed edit\nstaged edit\n".utf8).write(to: tracked)
        try await git(["add", "a.txt"], in: repo)
        try Data("committed edit\nstaged edit\nunstaged edit\n".utf8).write(to: tracked)
        try Data("untracked addition\n".utf8).write(to: untracked)
        let extraPaths = (10...20).map { "untracked-\($0).txt" }
        for path in extraPaths {
            try Data("another untracked addition\n".utf8).write(to: repo.appendingPathComponent(path))
        }
        let gitRoot = try await ProcessRunner.run("/usr/bin/git", arguments: ["rev-parse", "--show-toplevel"], workingDirectory: repo)
        try expectEqual(gitRoot.exitCode, 0)
        let root = URL(fileURLWithPath: String(gitRoot.stdoutText.dropLast()))

        let sshCalls = URL(fileURLWithPath: ssh.path + ".calls")
        for source: any RemoteSource in [local, remote] {
            let server = source.kind == .local ? nil : "example.test"
            var target = GlanceTarget(server: server, pwd: repo.path, diffBaseRef: "main")
            let first = try await source.fetch(target: target)
            if server != nil {
                try expectEqual(try String(contentsOf: sshCalls, encoding: .utf8), "ssh\nssh\n")
            }
            try expectEqual(first.target.mode, .diff)
            try expectEqual(first.target.diffBaseRef, "main")
            let paths = ["a.txt", "added.txt", "nested/deleted.txt", untracked.lastPathComponent] + extraPaths
            try expectEqual(first.candidates.map(\.rawPath), paths)
            try expectEqual(first.candidates.map(\.resolvedPath), paths.map { root.appendingPathComponent($0).path })
            try expectEqual(first.resolvedPath, root.appendingPathComponent("a.txt").path)
            for line in ["-base line", "+committed edit", "+staged edit", "+unstaged edit"] {
                try expect(first.diffRaw?.contains(line) == true, "Missing \(line) from the branch diff")
            }
            for (path, line) in [(added.path, "+committed addition"), (deleted.path, "-deleted on the branch"),
                                 (untracked.path, "+untracked addition")] {
                target.path = path
                let document = try await source.fetch(target: target)
                try expect(document.diffRaw?.contains(line) == true, "Missing \(line) from the branch diff")
                if path == deleted.path { try expectEqual(document.textContent, nil) }
            }
            target.path = tracked.path
            target.diffBaseRef = escapedBase
            let escaped = try await source.fetch(target: target)
            try expect(escaped.diffRaw?.contains("-base line") == true)

            for ref in ["missing-ref", "--output=unexpected", "", "   "] {
                target.diffBaseRef = ref
                do {
                    _ = try await source.fetch(target: target)
                    throw FixtureError("Accepted an invalid git base")
                } catch TransportError.unknownBaseRef(let actual) {
                    try expectEqual(actual, ref)
                    try expectEqual(TransportError.unknownBaseRef(actual).localizedDescription, "Unknown git base ref '\(ref)'")
                }
            }
        }
    }

    private static func branchReviewEdgeCases() async throws {
        let files = FileManager.default
        let temporary = files.temporaryDirectory.appendingPathComponent("glance-branch-edge-\(UUID())")
        let notRepo = temporary.appendingPathComponent("not-a-repo")
        let subSource = temporary.appendingPathComponent("sub-source")
        let parentRepo = temporary.appendingPathComponent("parent-repo")
        let lfRepo = temporary.appendingPathComponent("repo-newline\n")
        for dir in [notRepo, subSource, parentRepo, lfRepo] {
            try files.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? files.removeItem(at: temporary) }

        let ssh = temporary.appendingPathComponent("ssh-fixture")
        let fixture = """
        #!/bin/sh
        for script do :; done
        exec /bin/sh -c "$script"
        """
        try Data(fixture.utf8).write(to: ssh)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ssh.path)
        let remote = SSHControlMasterAdapter(executable: ssh.path)
        let local = TransportRouter()
        let commit = ["-c", "user.name=Glance", "-c", "user.email=glance@example.test", "-c", "commit.gpgSign=false", "commit", "-qm"]

        // 1. Non-git directory produces a distinct repository discovery error (not unknownBaseRef).
        let outsideFile = notRepo.appendingPathComponent("plain.txt")
        try Data("hello\n".utf8).write(to: outsideFile)
        for source: any RemoteSource in [local, remote] {
            let server = source.kind == .local ? nil : "example.test"
            for target in [
                GlanceTarget(server: server, pwd: notRepo.path, diffBaseRef: "HEAD"),
                GlanceTarget(server: server, path: outsideFile.path, diffBaseRef: "HEAD"),
            ] {
                do {
                    _ = try await source.fetch(target: target)
                    throw FixtureError("Accepted a non-git directory for branch review")
                } catch TransportError.notAGitRepository(let directory, let isRemote) {
                    try expectEqual(isRemote, server != nil)
                    try expect(!directory.isEmpty)
                    let desc = TransportError.notAGitRepository(directory: directory, isRemote: isRemote).localizedDescription
                    try expect(desc.contains("Not inside a Git repository"))
                    try expect(desc.contains("--pwd"))
                }
            }
        }

        // 2. Changed submodule (gitlink) + changed regular file renders diff-only for gitlink and exposes both candidates.
        try await git(["init", "-qb", "main"], in: subSource)
        try Data("v1\n".utf8).write(to: subSource.appendingPathComponent("sub.txt"))
        try await git(["add", "."], in: subSource)
        try await git(commit + ["Sub v1"], in: subSource)

        try await git(["init", "-qb", "main"], in: parentRepo)
        try Data("base\n".utf8).write(to: parentRepo.appendingPathComponent("zzz-file.txt"))
        try await git(["-c", "protocol.file.allow=always", "submodule", "-q", "add", subSource.path, "aaa-module"], in: parentRepo)
        try await git(["add", "."], in: parentRepo)
        try await git(commit + ["Parent base"], in: parentRepo)

        // Advance submodule commit and modify regular file.
        let subWorktree = parentRepo.appendingPathComponent("aaa-module")
        try Data("v2\n".utf8).write(to: subWorktree.appendingPathComponent("sub.txt"))
        try await git(["add", "."], in: subWorktree)
        try await git(commit + ["Sub v2"], in: subWorktree)
        try Data("edited\n".utf8).write(to: parentRepo.appendingPathComponent("zzz-file.txt"))

        for source: any RemoteSource in [local, remote] {
            let server = source.kind == .local ? nil : "example.test"
            let first = try await source.fetch(target: GlanceTarget(server: server, pwd: parentRepo.path, diffBaseRef: "HEAD"))
            try expectEqual(first.displayPath, "aaa-module")
            try expectEqual(first.textContent, nil)
            try expect(first.diffRaw?.contains("Subproject commit") == true, "Missing submodule diff hunk")
            try expectEqual(first.candidates.map(\.rawPath), ["aaa-module", "zzz-file.txt"])

            // Explicit fetch of both the gitlink and the regular file succeeds.
            let switchedFile = try await source.fetch(target: GlanceTarget(
                server: server, path: first.candidates[1].resolvedPath, pwd: parentRepo.path, diffBaseRef: "HEAD"
            ))
            try expect(switchedFile.diffRaw?.contains("+edited") == true)
            let switchedSub = try await source.fetch(target: GlanceTarget(
                server: server, path: first.candidates[0].resolvedPath, pwd: parentRepo.path, diffBaseRef: "HEAD"
            ))
            try expect(switchedSub.diffRaw?.contains("Subproject commit") == true)
            try expectEqual(switchedSub.textContent, nil)
        }

        // 3. Repository directory whose basename ends with LF works for pathless and explicit lookup locally and over SSH.
        try await git(["init", "-qb", "main"], in: lfRepo)
        let lfFile = lfRepo.appendingPathComponent("note.txt")
        try Data("before\n".utf8).write(to: lfFile)
        try await git(["add", "."], in: lfRepo)
        try await git(commit + ["LF repo base"], in: lfRepo)
        try Data("after\n".utf8).write(to: lfFile)

        for source: any RemoteSource in [local, remote] {
            let server = source.kind == .local ? nil : "example.test"
            let discovered = try await source.fetch(target: GlanceTarget(server: server, pwd: lfRepo.path, diffBaseRef: "HEAD"))
            try expectEqual(discovered.displayPath, "note.txt")
            try expect(discovered.diffRaw?.contains("+after") == true)
            let explicit = try await source.fetch(target: GlanceTarget(server: server, path: lfFile.path, diffBaseRef: "HEAD"))
            try expect(explicit.diffRaw?.contains("+after") == true)
        }
    }

    private static func png(width: Int, height: Int) throws -> Data {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw FixtureError("Failed to create PNG fixture context") }
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.7, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw FixtureError("Failed to create PNG fixture destination") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw FixtureError("Failed to write PNG fixture") }
        return data as Data
    }

    private static func git(_ arguments: [String], in directory: URL) async throws {
        let result = try await ProcessRunner.run("/usr/bin/git", arguments: arguments, workingDirectory: directory)
        try expectEqual(result.exitCode, 0, result.stderrText)
    }
}
