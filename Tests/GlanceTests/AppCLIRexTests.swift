import AppCore
import Foundation
import GlanceCore
import RemoteTransport

enum AppCLIRexTests {
    static func register(_ runner: TestRunner) {
        runner.test("app", "CLI accepts base refs for open, review and url") {
            try expectEqual(
                try CLIArguments.parse(["open", "--base", "main"], environment: ["PWD": "/repo"]),
                .request(.open, target: .init(pwd: "/repo", diffBaseRef: "main"), json: false, launch: true)
            )
            try expectEqual(
                try CLIArguments.parse(["url", "--base", "origin/main"], environment: [:]),
                .url(.init(diffBaseRef: "origin/main"))
            )
            for paths in [[], ["a.swift:7", "b.swift"]] {
                let parsed = try CLIArguments.parse(["review", "--base", "HEAD~2", "--wait", "--json"] + paths, environment: [:])
                guard case let .review(review, json, _) = parsed else {
                    throw AssertionFailure(message: "Expected a review", file: #filePath, line: #line)
                }
                try expect(json && review.wait)
                try expectEqual(review.targets.map(\.path), paths.isEmpty ? [nil] : ["a.swift", "b.swift"])
                try expectEqual(review.targets.map(\.diffBaseRef), paths.isEmpty ? ["HEAD~2"] : ["HEAD~2", "HEAD~2"])
            }
            for command in ["open", "review", "url"] {
                for suffix in [[], [""], ["   "], ["--help"]] {
                    do {
                        _ = try CLIArguments.parse([command, "--base"] + suffix, environment: [:])
                        throw AssertionFailure(message: "Accepted a missing base", file: #filePath, line: #line)
                    } catch let error as CLIArguments.UsageError {
                        try expectEqual(error.message, "Missing value for --base.")
                    }
                }
            }
        }

        runner.test("app", "Waiting branch review keeps the base and candidates while switching files") {
            try await branchReviewFlow()
        }

        runner.test("app", "CLI open parses location and environment") {
            let arguments = ["open", "src/file.swift:42:8", "--mode", "diff", "--clipboard", "--json"]
            let actual = try CLIArguments.parse(arguments, environment: ["REX_BLOCK": "pane", "PWD": "/workspace"])
            let target = GlanceTarget(
                blockID: "pane", path: "src/file.swift", line: 42, column: 8,
                pwd: "/workspace", mode: .diff, fallbackClipboard: true
            )
            try expectEqual(actual, .request(.open, target: target, json: true, launch: true))

            let remote = try CLIArguments.parse(
                ["open", "--server", "rex-sandbox", "--block", "remote-pane"],
                environment: ["REX_BLOCK": "local-pane", "PWD": "/Users/local/projects"]
            )
            try expectEqual(
                remote,
                .request(.open, target: GlanceTarget(server: "rex-sandbox", blockID: "remote-pane", pwd: nil), json: false, launch: true)
            )

            let remoteURL = try CLIArguments.parse(
                ["url", "README.md", "--server", "rex-sandbox", "--block", "remote-pane"],
                environment: ["REX_BLOCK": "local-pane", "PWD": "/Users/local/projects"]
            )
            try expectEqual(
                remoteURL,
                .url(GlanceTarget(server: "rex-sandbox", blockID: "remote-pane", path: "README.md", pwd: nil))
            )
        }

        runner.test("app", "CLI url options override defaults and round-trip reserved characters") {
            let arguments = [
                "url", "--server", "ssh://dev@server", "--block", "pane+7", "--session", "id&value",
                "--pwd", "/src A", "--line", "9", "--col", "3", "--mode", "asset", "--", "-icon #+.png:7:2",
            ]
            let actual = try CLIArguments.parse(arguments, environment: ["REX_BLOCK": "default", "PWD": "/default"])
            let target = GlanceTarget(
                server: "ssh://dev@server", blockID: "pane+7", sessionID: "id&value",
                path: "-icon #+.png", line: 9, column: 3, pwd: "/src A", mode: .asset
            )
            try expectEqual(actual, .url(target))
            try expectEqual(GlanceURLParser.parse(GlanceURLParser.encode(target)), target)
        }

        runner.test("app", "CLI accepts control commands and rejects malformed flags") {
            try expectEqual(try CLIArguments.parse(["--help"]), .help)
            try expectEqual(try CLIArguments.parse(["ping"]), .request(.ping, target: nil, json: false, launch: false))
            try expectEqual(try CLIArguments.parse(["status"]), .request(.status, target: nil, json: true, launch: false))
            try expectEqual(try CLIArguments.parse(["close"]), .request(.close, target: nil, json: false, launch: false))
            try expectEqual(
                try CLIArguments.parse(["open", "--no-launch"], environment: [:]),
                .request(.open, target: .init(), json: false, launch: false)
            )
            for args in [
                ["open", "--line", "0"], ["url", "--mode", "zip"], ["open", "--block"], ["ping", "file"],
                ["review", "--actions", "approve,unknown"], ["review", "--timeout", "inf"], ["review", "--timeout", "0"],
            ] {
                do {
                    _ = try CLIArguments.parse(args)
                    throw AssertionFailure(message: "Accepted malformed arguments \(args)", file: #filePath, line: #line)
                } catch is CLIArguments.UsageError {}
            }
        }

        runner.test("app", "CLI preserves literal filenames in open, url and review") {
            let literal = GlanceTarget(path: "literal:12", literalPath: true)
            try expectEqual(
                try CLIArguments.parse(["open", "--literal-path", "literal:12"], environment: [:]),
                .request(.open, target: literal, json: false, launch: true)
            )
            try expectEqual(
                try CLIArguments.parse(["url", "literal:12", "--literal-path"], environment: [:]),
                .url(literal)
            )
            try expectEqual(GlanceURLParser.parse(GlanceURLParser.encode(literal)), literal)
            let parsed = try CLIArguments.parse(
                ["review", "literal:12", "x:10:5", "--literal-path", "--line", "7", "--col", "2"], environment: [:]
            )
            guard case let .review(review, _, _) = parsed else {
                throw AssertionFailure(message: "Expected review", file: #filePath, line: #line)
            }
            try expectEqual(review.targets, [
                GlanceTarget(path: "literal:12", line: 7, column: 2, literalPath: true),
                GlanceTarget(path: "x:10:5", line: 7, column: 2, literalPath: true),
            ])
        }

        runner.test("app", "CLI review parses multiple paths, actions, timeout and wait") {
            let parsed = try CLIArguments.parse(
                ["review", "a.swift:42:8", "--question", "Does this look right?", "b.swift:7",
                 "--actions", "request-changes,approve", "--wait", "--timeout", "1.25",
                 "--json", "--no-launch", "--server", "remote", "--block", "pane", "--session", "session",
                 "--pwd", "/repo", "--mode", "diff"],
                environment: ["REX_BLOCK": "default", "PWD": "/default"]
            )
            guard case let .review(review, json, launch) = parsed else {
                throw AssertionFailure(message: "Expected review", file: #filePath, line: #line)
            }
            try expect(json && !launch && review.wait)
            try expectEqual(review.question, "Does this look right?")
            try expectEqual(review.actions, [.requestChanges, .approve])
            try expectEqual(review.timeoutSeconds, 1.25)
            try expectEqual(review.targets, [
                GlanceTarget(server: "remote", blockID: "pane", sessionID: "session", path: "a.swift", line: 42, column: 8, pwd: "/repo", mode: .diff),
                GlanceTarget(server: "remote", blockID: "pane", sessionID: "session", path: "b.swift", line: 7, pwd: "/repo", mode: .diff),
            ])
            let environment = ["REX_BLOCK": "pane", "PWD": "/repo"]
            let defaults = try CLIArguments.parse(["review"], environment: environment)
            let waiting = try CLIArguments.parse(["review", "--wait"], environment: environment)
            guard case let .review(defaultReview, _, _) = defaults, case let .review(waitingReview, _, _) = waiting else {
                throw AssertionFailure(message: "Expected pane review", file: #filePath, line: #line)
            }
            try expect(!defaultReview.wait)
            try expectEqual(defaultReview.timeoutSeconds, nil)
            try expectEqual(defaultReview.targets, [GlanceTarget(blockID: "pane", pwd: "/repo")])
            try expectEqual(defaultReview.actions, [.approve, .requestChanges])
            try expectEqual(waitingReview.timeoutSeconds, 300)
        }

        runner.test("app", "AX conversion handles windows above and below the primary display") {
            let top = CGFloat(1080)
            try expectEqual(
                WindowPositioner.appKitFrame(fromTopLeft: CGRect(x: 30, y: 100, width: 700, height: 400), primaryScreenTop: top),
                CGRect(x: 30, y: 580, width: 700, height: 400)
            )
            try expectEqual(
                WindowPositioner.appKitFrame(fromTopLeft: CGRect(x: -400, y: -800, width: 320, height: 480), primaryScreenTop: top),
                CGRect(x: -400, y: 1400, width: 320, height: 480)
            )
            try expectEqual(
                WindowPositioner.appKitFrame(fromTopLeft: CGRect(x: 0, y: 1400, width: 320, height: 480), primaryScreenTop: top),
                CGRect(x: 0, y: -800, width: 320, height: 480)
            )
        }

        runner.test("app", "coordinator loads immediately, switches files and submits notes") {
            try await coordinatorFlow()
        }

        runner.test("app", "coordinator bounds recents and persists preferences") {
            try await historyAndPreferences()
        }

        runner.test("app", "coordinator shows calm empty state instead of error when pane has no files") {
            try await emptyPaneShowsCalmState()
        }

        runner.test("app", "socket dispatches open, ping, status and close on the coordinator") {
            try await socketFlow()
        }

        runner.test("app", "waiting review switches targets and returns formatted notes without injection") {
            try await waitingReviewFlow()
        }

        runner.test("app", "reviews queue and auto-advance, and close and dismissal complete waiters") {
            try await reviewDismissals()
        }

        runner.test("app", "CLI scopes callouts and opens comparisons") {
            try cliAnnotations()
        }

        runner.test("app", "CLI parses inbox and agent discovery commands") {
            try expectEqual(try CLIArguments.parse(["inbox"]), .request(.inbox, target: nil, json: false, launch: false))
            try expectEqual(try CLIArguments.parse(["inbox", "next", "--json"]), .request(.inboxNext, target: nil, json: true, launch: true))
            try expectEqual(try CLIArguments.parse(["skill", "show"]), .skill(.show))
            try expectEqual(try CLIArguments.parse(["skill", "setup"]), .skill(.setup))
            try expectEqual(try CLIArguments.parse(["skill", "remove"]), .skill(.remove))
            try expectEqual(try CLIArguments.parse(["mcp"]), .mcp)
        }

        runner.test("app", "inbox deduplicates requests and reconciles live status") {
            try inboxSync()
        }

        runner.test("app", "inbox next shows the empty state and steering advances live program items") {
            try await programInboxFlow()
        }

        runner.test("app", "crop enrichment precedes review formatting and steering injection") {
            try await cropEnrichment()
        }

        runner.test("app", "MCP round-trips discovery, tools and protocol errors") {
            try mcpRoundTrip()
        }

        runner.test("app", "dismissing the loading HUD completes its pending review") {
            try await loadingReviewDismissal()
        }

        runner.test("app", "review timeout dismisses the HUD and returns a terminal result") {
            try await reviewTimeout()
        }

        runner.test("app", "nonwaiting review acknowledges immediately and injects requested changes") {
            try await nonwaitingReviewFlow()
        }
    }

    private static func cliAnnotations() throws {
        let parsed = try CLIArguments.parse([
            "review", "a.swift:4", "b.swift",
            "--callout", "/repo/a.swift:4-6:warn:Check this: edge case",
            "--callout", "b.swift:3:question:Expected?",
            "--callout", "5:Read this",
        ], environment: ["PWD": "/repo"])
        guard case let .review(review, _, _) = parsed else {
            throw AssertionFailure(message: "Expected review", file: #filePath, line: #line)
        }
        try expectEqual(review.targets[0].callouts.map(\.message), ["Check this: edge case", "Read this"])
        try expectEqual(review.targets[0].callouts.map(\.severity), [.warning, .info])
        try expectEqual(review.targets[0].callouts.first?.endLine, 6)
        try expectEqual(review.targets[1].callouts.map(\.severity), [.question, .info])

        for command in ["open", "review"] {
            let comparison = try CLIArguments.parse([
                command, "--callout", "after.png:2:Check", "--compare", "before.png", "after.png", "--mode", "diff",
            ], environment: [:])
            let target: GlanceTarget?
            switch comparison {
            case let .request(.open, openTarget, _, _): target = openTarget
            case let .review(request, _, _): target = request.targets.first
            default: target = nil
            }
            try expectEqual(target?.path, "after.png")
            try expectEqual(target?.compareBeforePath, "before.png")
            try expectEqual(target?.mode, .asset)
            try expectEqual(target?.callouts.first?.startLine, 2)
        }
        for args in [["open", "--callout", "9-1:Invalid"], ["review", "--compare", "before.png"]] {
            do {
                _ = try CLIArguments.parse(args)
                throw AssertionFailure(message: "Accepted malformed arguments \(args)", file: #filePath, line: #line)
            } catch is CLIArguments.UsageError {}
        }
    }

    private static func inboxSync() throws {
        var inbox = ReviewInbox()
        let review = ReviewRequest(targets: [.init(path: "a.swift")])
        let first = InboxItem(kind: .reviewRequest, label: "Agent 1", status: "waiting", reviewRequest: review)
        inbox.enqueue(first)
        inbox.enqueue(InboxItem(kind: .reviewRequest, label: "Duplicate", status: "waiting", reviewRequest: review))
        let program = InboxItem(kind: .programStatus, blockID: "pane", label: "Agent 2", status: "blocked")
        inbox.updateProgramStatusItems([program, program])
        try expectEqual(inbox.items, [first, program])
        let updated = InboxItem(kind: .programStatus, blockID: "pane", label: "Agent 2", status: "needs_input")
        inbox.updateProgramStatusItems([updated])
        try expectEqual(inbox.items.last?.id, program.id)
        try expectEqual(inbox.items.last?.status, "needs_input")
        try expectEqual(inbox.dequeueNext(), first)
        inbox.remove(id: program.id)
        inbox.updateProgramStatusItems([updated])
        try expectEqual(inbox.count, 0)
        inbox.updateProgramStatusItems([])
        inbox.updateProgramStatusItems([updated])
        try expectEqual(inbox.items, [updated])
    }

    @MainActor
    private static func coordinatorFlow() async throws {
        let environment = TestEnvironment()
        let frame = CGRect(x: 100, y: 120, width: 800, height: 500)
        let coordinator = environment.coordinator(anchor: frame)
        coordinator.autoEnter = true
        let target = GlanceTarget(server: "remote", blockID: "pane", sessionID: "session", mode: .diff)

        let response = await coordinator.handle(IPCRequest(command: .open, target: target))
        try expect(response.ok && response.latencyMs != nil)
        try expectEqual(environment.hud.events, ["loading"])
        try expectEqual(environment.hud.frame, frame)
        try expectEqual(coordinator.warmSummonCount, 1)

        try await waitUntil { environment.hud.documents.count == 1 }
        try expectEqual(coordinator.recentTargets.first?.path, "/src/first.swift")
        try expectEqual(environment.hud.documents.first?.target.line, 5)
        environment.hud.select?(TestSource.second)
        try await waitUntil { environment.hud.documents.count == 2 }

        let requests = await environment.source.requests
        let next = GlanceTarget(server: "remote", blockID: "pane", sessionID: "session", path: "/src/next.swift", line: 23, column: 4, mode: .diff)
        var fetchedFirst = target
        fetchedFirst.maxBinaryBytes = GlanceConstants.defaultMaxBinaryBytes
        fetchedFirst.diffContextLines = HUDAppearanceSettings.defaultDiffContextLines
        var fetchedNext = next
        fetchedNext.maxBinaryBytes = GlanceConstants.defaultMaxBinaryBytes
        fetchedNext.diffContextLines = HUDAppearanceSettings.defaultDiffContextLines
        try expectEqual(requests, [fetchedFirst, fetchedNext])
        try expectEqual(environment.hud.documents.last?.candidates, [TestSource.first, TestSource.second])
        try expectEqual(coordinator.recentTargets.compactMap(\.path), ["/src/next.swift", "/src/first.swift"])
        try expectEqual(environment.hud.frame, frame)

        let note = SteeringNote(path: "/src/next.swift", anchor: .lines(start: 23, end: 23, symbol: nil), note: "Use the shared parser.")
        environment.hud.submitFromPanel([note], autoEnter: false)
        try await waitUntil { environment.injector.submission != nil }
        try expectEqual(environment.hud.events.last, "dismiss")
        try expectEqual(environment.injector.submission?.notes, [note])
        try expectEqual(environment.injector.submission?.target, next)
        try expectEqual(environment.injector.submission?.autoEnter, true)
        try expectEqual(environment.injector.submission?.hudWasVisible, false)
    }

    @MainActor
    private static func historyAndPreferences() async throws {
        let environment = TestEnvironment()
        let coordinator = environment.coordinator()
        try expectEqual(coordinator.maxBinaryAssetMB, 15)
        try expectEqual(coordinator.autoEnter, false)
        coordinator.maxBinaryAssetMB = 30
        coordinator.autoEnter = true
        for index in 0..<12 {
            coordinator.open(GlanceTarget(path: "/src/\(index).swift"))
            try await waitUntil { environment.hud.documents.count == index + 1 }
        }
        try expectEqual(coordinator.recentTargets.compactMap(\.path), (2...11).reversed().map { "/src/\($0).swift" })
        let requests = await environment.source.requests
        try expectEqual(requests.compactMap(\.maxBinaryBytes), Array(repeating: 30 * 1024 * 1024, count: 12))

        coordinator.open(coordinator.recentTargets[1])
        try await waitUntil { environment.hud.documents.count == 13 }
        try expectEqual(coordinator.recentTargets.first?.path, "/src/10.swift")
        try expectEqual(coordinator.recentTargets.count, 10)
        let restored = environment.coordinator()
        try expectEqual(restored.recentTargets, coordinator.recentTargets)
        try expectEqual(restored.maxBinaryAssetMB, 30)
        try expectEqual(restored.autoEnter, true)
        restored.open(GlanceTarget(path: "/src/file.swift", maxBinaryBytes: 1_024))
        try await waitUntil { environment.hud.documents.count == 14 }
        let explicitLimit = await environment.source.requests.last?.maxBinaryBytes
        try expectEqual(explicitLimit, 1_024)
    }

    @MainActor
    private static func socketFlow() async throws {
        let environment = TestEnvironment()
        let coordinator = environment.coordinator()
        let path = "/tmp/glance-app-\(UUID().uuidString)/hud.sock"
        let server = UnixSocketServer(path: path) { await coordinator.handle($0) }
        try server.start()
        defer {
            server.stop()
            try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent)
        }

        @Sendable func send(_ request: IPCRequest) async throws -> IPCResponse {
            try await Task.detached { try UnixSocketClient.send(request, to: path) }.value
        }

        let ping = try await send(.init(command: .ping))
        try expect(ping.ok && ping.latencyMs != nil)
        let missing = try await send(.init(command: .open))
        try expect(!missing.ok)
        let opened = try await send(.init(command: .open, target: .init(path: "/src/file.swift")))
        try expect(opened.ok)
        try await waitUntil { environment.hud.documents.count == 1 }
        let status = try await send(.init(command: .status))
        try expectEqual(status.recentTargets, ["/src/file.swift"])
        let closed = try await send(.init(command: .close))
        try expect(closed.ok)
        try expect(!environment.hud.isVisible)

        let review = ReviewRequest(targets: [.init(path: "/src/file.swift")], timeoutSeconds: 2)
        let responseTask = Task { try await send(.init(command: .review, review: review)) }
        defer { coordinator.close() }
        try await waitUntil { environment.hud.reviewContext?.reviewID == review.reviewID }
        let whileWaiting = try await send(.init(command: .ping))
        try expect(whileWaiting.ok)
        environment.hud.decide(.approved)
        let completed = try await responseTask.value
        try expectEqual(completed.reviewResult?.reviewID, review.reviewID)
        try expectEqual(completed.reviewResult?.decision, .approved)
        try expectEqual(completed.reviewResult?.notes, [])
        try expectEqual(completed.reviewResult?.reviewedManifest?.viewedArtifacts.map(\.path), ["/src/file.swift"])
    }

    @MainActor
    private static func waitingReviewFlow() async throws {
        let environment = TestEnvironment()
        let coordinator = environment.coordinator()
        defer { coordinator.close() }
        let first = GlanceTarget(path: "/src/first.swift", line: 8)
        let second = GlanceTarget(server: "remote", blockID: "pane", path: "/src/next:12", literalPath: true, maxBinaryBytes: 32)
        let review = ReviewRequest(targets: [first, second], question: "Is the parser safe?", actions: [.requestChanges])
        let responseTask = Task { await coordinator.handle(.init(command: .review, review: review)) }
        try await waitUntil { environment.hud.reviewContext?.reviewID == review.reviewID }
        try expectEqual(environment.hud.events, ["loading", "review"])
        let context = ReviewContext(reviewID: review.reviewID, question: review.question, actions: review.actions)
        try expectEqual(environment.hud.reviewContext, context)
        let candidates = environment.hud.documents[0].candidates
        try expectEqual(candidates.map(\.rawPath), ["/src/first.swift", "/src/next:12"])
        environment.hud.select?(candidates[1])
        try await waitUntil { environment.hud.documents.count == 2 }
        let received = await environment.source.requests.last
        var expectedSecond = second
        expectedSecond.diffContextLines = HUDAppearanceSettings.defaultDiffContextLines
        try expectEqual(received, expectedSecond)
        try expectEqual(environment.hud.reviewContext, context)

        let note = SteeringNote(path: "/src/next:12", anchor: .file, note: "Use the shared parser.")
        environment.hud.decide(.changesRequested, notes: [note])
        let response = await responseTask.value
        try expect(response.ok)
        try expectEqual(response.reviewResult?.reviewID, review.reviewID)
        try expectEqual(response.reviewResult?.decision, .changesRequested)
        try expectEqual(response.reviewResult?.notes, [note])
        try expectEqual(response.reviewResult?.formattedNotes, "Steering notes:\n- /src/next:12: Use the shared parser.")
        try expectEqual(response.reviewResult?.reviewedManifest?.viewedArtifacts.map(\.path), ["/src/first.swift", "/src/next:12"])
        try expect(environment.injector.submission == nil)
        try expect(!environment.hud.isVisible)
    }

    @MainActor
    private static func branchReviewFlow() async throws {
        let environment = TestEnvironment()
        let coordinator = environment.coordinator()
        defer { coordinator.close() }
        let review = ReviewRequest(targets: [.init(diffBaseRef: "main")], question: "Ready to merge?")
        let pending = Task { await coordinator.handle(.init(command: .review, review: review)) }
        try await waitUntil { environment.hud.reviewContext?.reviewID == review.reviewID }
        let candidates = try require(environment.hud.documents.first?.candidates)
        try expectEqual(candidates, [TestSource.first, TestSource.second])
        for candidate in [TestSource.second, TestSource.first] {
            let previousCount = environment.hud.documents.count
            environment.hud.select?(candidate)
            try await waitUntil { environment.hud.documents.count == previousCount + 1 }
            let request = await environment.source.requests.last
            try expectEqual(request?.diffBaseRef, "main")
            try expectEqual(request?.path, candidate.resolvedPath)
            try expectEqual(request?.mode, .diff)
            try expectEqual(environment.hud.documents.last?.candidates, candidates)
            try expectEqual(environment.hud.reviewContext?.question, "Ready to merge?")
        }
        environment.hud.decide(.approved)
        let branchResult = await pending.value.reviewResult
        try expectEqual(branchResult?.reviewID, review.reviewID)
        try expectEqual(branchResult?.decision, .approved)
        try expectEqual(branchResult?.reviewedManifest?.scopePaths, ["/src/first.swift", "/src/next.swift"])
    }

    @MainActor
    private static func reviewDismissals() async throws {
        let environment = TestEnvironment()
        let coordinator = environment.coordinator()
        defer { coordinator.close() }
        let first = ReviewRequest(targets: [.init(path: "/first")])
        let second = ReviewRequest(targets: [.init(path: "/second")])
        let firstTask = Task { await coordinator.handle(.init(command: .review, review: first)) }
        try await waitUntil { environment.hud.reviewContext?.reviewID == first.reviewID }
        let secondTask = Task { await coordinator.handle(.init(command: .review, review: second)) }
        try await waitUntil { coordinator.inbox.count == 2 }
        let listed = await coordinator.handle(.init(command: .inbox))
        try expectEqual(listed.inboxItems?.map(\.id), [first.reviewID, second.reviewID])
        try expectEqual(environment.hud.reviewContext?.reviewID, first.reviewID)
        environment.hud.decide(.approved)
        try await waitUntil { environment.hud.reviewContext?.reviewID == second.reviewID }
        let approved = await firstTask.value
        try expectEqual(approved.reviewResult?.reviewID, first.reviewID)
        try expectEqual(approved.reviewResult?.decision, .approved)
        try expectEqual(approved.reviewResult?.reviewedManifest?.viewedArtifacts.map(\.path), ["/first"])
        _ = await coordinator.handle(.init(command: .close))
        let closed = await secondTask.value
        try expectEqual(closed.reviewResult, ReviewResult(reviewID: second.reviewID, decision: .dismissed))
        try expect(!environment.hud.isVisible)

        let third = ReviewRequest(targets: [.init(path: "/third")])
        let thirdTask = Task { await coordinator.handle(.init(command: .review, review: third)) }
        try await waitUntil { environment.hud.reviewContext?.reviewID == third.reviewID }
        environment.hud.dismiss()
        let dismissedByHUD = await thirdTask.value
        try expectEqual(dismissedByHUD.reviewResult, ReviewResult(reviewID: third.reviewID, decision: .dismissed))
    }

    @MainActor
    private static func loadingReviewDismissal() async throws {
        struct SlowSource: RemoteSource {
            var kind: TransportKind { .local }
            func canHandle(target: GlanceTarget) -> Bool { true }
            func fetch(target: GlanceTarget) async throws -> LoadedDocument {
                try await Task.sleep(for: .seconds(2))
                throw CancellationError()
            }
        }
        let hud = TestHUD()
        let environment = TestEnvironment()
        let coordinator = AppCoordinator(
            source: SlowSource(), hud: hud, injector: environment.injector,
            defaults: environment.defaults, anchor: { nil }
        )
        defer { coordinator.close() }
        let review = ReviewRequest(targets: [.init(path: "/first")], timeoutSeconds: 1)
        let pending = Task { await coordinator.handle(.init(command: .review, review: review)) }
        try await waitUntil { hud.isVisible }
        hud.dismiss()
        let response = await pending.value
        try expectEqual(response.reviewResult, ReviewResult(reviewID: review.reviewID, decision: .dismissed))
        try expectEqual(hud.events, ["loading", "dismiss"])
    }

    @MainActor
    private static func reviewTimeout() async throws {
        let environment = TestEnvironment()
        let coordinator = environment.coordinator()
        let review = ReviewRequest(targets: [.init(path: "/src/file.swift")], timeoutSeconds: 0.05)
        let response = await coordinator.handle(.init(command: .review, review: review))
        try expect(response.ok)
        try expectEqual(response.reviewResult, ReviewResult(reviewID: review.reviewID, decision: .timedOut))
        try expect(!environment.hud.isVisible)
    }

    @MainActor
    private static func nonwaitingReviewFlow() async throws {
        let environment = TestEnvironment()
        let coordinator = environment.coordinator()
        defer { coordinator.close() }
        let target = GlanceTarget(blockID: "pane", path: "/src/file.swift")
        let review = ReviewRequest(targets: [target], wait: false)
        let response = await coordinator.handle(.init(command: .review, review: review))
        try expect(response.ok && response.reviewResult == nil)
        try expectEqual(environment.hud.events, ["loading"])
        try await waitUntil { environment.hud.reviewContext?.reviewID == review.reviewID }
        let notes = [SteeringNote(path: "/src/file.swift", anchor: .file, note: "Use the shared parser.")]
        environment.hud.decide(.changesRequested, notes: notes)
        try await waitUntil { environment.injector.submission != nil }
        try expectEqual(environment.injector.submission?.target, target)
        try expectEqual(environment.injector.submission?.notes, notes)
        try expect(!environment.hud.isVisible)
    }

    @MainActor
    private static func programInboxFlow() async throws {
        let environment = TestEnvironment()
        let coordinator = environment.coordinator()
        let empty = await coordinator.handle(.init(command: .inboxNext))
        try expect(empty.ok)
        try expectEqual(environment.hud.events, ["empty"])

        let first = InboxItem(kind: .programStatus, blockID: "first", label: "Agent 1", status: "blocked")
        let second = InboxItem(kind: .programStatus, blockID: "second", label: "Agent 2", status: "needs_input")
        coordinator.updateProgramStatusItems([first, second])
        let next = await coordinator.handle(.init(command: .inboxNext))
        try expect(next.ok)
        try await waitUntil { environment.hud.documents.count == 1 }
        let notes = [SteeringNote(path: "/src/first.swift", anchor: .file, note: "Continue.")]
        environment.hud.submitFromPanel(notes, autoEnter: false)
        try await waitUntil { environment.hud.documents.count == 2 }
        try expectEqual(environment.injector.submission?.target.blockID, "first")
        try expectEqual(environment.hud.documents.last?.target.blockID, "second")
        try expectEqual(coordinator.inbox.items, [second])
        coordinator.close()
    }

    @MainActor
    private static func cropEnrichment() async throws {
        let environment = TestEnvironment()
        let path = "/src/asset.png"
        let crop = "/tmp/glance-crop.png"
        let coordinator = AppCoordinator(
            source: environment.source, hud: environment.hud, injector: environment.injector,
            defaults: environment.defaults, anchor: { nil },
            enrichNotes: { notes, document, target in
                guard document.resolvedPath == path, target.path == path else { return notes }
                return notes.map {
                    var note = $0
                    note.cropPath = crop
                    return note
                }
            }
        )
        defer { coordinator.shutdown() }
        let review = ReviewRequest(targets: [.init(path: path)])
        let pending = Task { await coordinator.handle(.init(command: .review, review: review)) }
        try await waitUntil { environment.hud.reviewContext?.reviewID == review.reviewID }
        let note = SteeringNote(path: path, anchor: .imagePin(x: 4, y: 8), note: "Adjust this.")
        environment.hud.decide(.changesRequested, notes: [note])
        let result = await pending.value.reviewResult
        try expectEqual(result?.notes.first?.cropPath, crop)
        try expect(result?.formattedNotes.contains("[crop: \(crop)]") == true)

        coordinator.open(.init(path: path))
        try await waitUntil { environment.hud.documents.count == 2 }
        environment.hud.submitFromPanel([note], autoEnter: false)
        try await waitUntil { environment.injector.submission != nil }
        try expectEqual(environment.injector.submission?.notes.first?.cropPath, crop)
    }

    private static func mcpRoundTrip() throws {
        let item = InboxItem(kind: .programStatus, label: "Waiting agent", status: "blocked")
        let server = GlanceMCPServer { request in
            switch request.command {
            case .review:
                let review = try require(request.review)
                try expectEqual(review.question, "Ready?")
                try expectEqual(review.actions, [.requestChanges])
                try expectEqual(review.wait, true)
                try expectEqual(review.timeoutSeconds, 2.5)
                try expectEqual(review.targets.first?.compareBeforePath, "before.png")
                try expectEqual(review.targets.first?.callouts.first?.severity, .warning)
                try expectEqual(review.targets.first?.sessionID, "session")
                try expectEqual(review.targets.first?.diffBaseRef, "main")
                return IPCResponse(ok: true, reviewResult: ReviewResult(reviewID: review.reviewID, decision: .approved))
            case .open:
                try expectEqual(request.target?.path, "file.swift")
                try expectEqual(request.target?.line, 12)
                try expectEqual(request.target?.mode, .diff)
                try expectEqual(request.target?.blockID, "block")
                try expectEqual(request.target?.diffBaseRef, "main")
                return IPCResponse(ok: true, message: "HUD summoned")
            case .inbox:
                return IPCResponse(ok: true, inboxItems: [item])
            default:
                return IPCResponse(ok: false, message: "Unexpected request")
            }
        }
        func rpc(_ message: String) throws -> [String: Any] {
            let line = try require(server.response(to: message))
            let response = try require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            try expectEqual(response["jsonrpc"] as? String, "2.0")
            return response
        }
        func result(_ message: String) throws -> [String: Any] {
            try require(rpc(message)["result"] as? [String: Any])
        }
        func content(_ message: String) throws -> String {
            let reply = try result(message)
            try expectEqual(reply["isError"] as? Bool, false)
            return try require((reply["content"] as? [[String: String]])?.first?["text"])
        }
        let initialized = try rpc(#"{"jsonrpc":"2.0","id":"init","method":"initialize","params":{"protocolVersion":"2024-11-05"}}"#)
        try expectEqual(initialized["id"] as? String, "init")
        let hello = try require(initialized["result"] as? [String: Any])
        try expectEqual(hello["protocolVersion"] as? String, "2024-11-05")
        try expectEqual((hello["serverInfo"] as? [String: String])?["name"], "rex-glance")
        try expect((hello["capabilities"] as? [String: Any])?["tools"] is [String: Any])
        try expect(server.response(to: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == nil)
        let ping = try result(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
        try expect(ping.isEmpty)
        let tools = try result(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        let definitions = try require(tools["tools"] as? [[String: Any]])
        try expectEqual(definitions.compactMap { $0["name"] as? String }, [
            "glance_request_review", "glance_show_preview", "glance_inbox_list", "glance_review_status",
        ])
        for definition in definitions where ["glance_request_review", "glance_show_preview"].contains(definition["name"] as? String ?? "") {
            let schema = try require(definition["inputSchema"] as? [String: Any])
            let properties = try require(schema["properties"] as? [String: [String: Any]])
            try expectEqual(properties["base"]?["type"] as? String, "string")
            try expectEqual(properties["base"]?["minLength"] as? Int, 1)
            try expectEqual(properties["pwd"]?["minLength"] as? Int, 1)
        }
        let reviewSchema = try require(definitions[0]["inputSchema"] as? [String: Any])
        let reviewProps = try require(reviewSchema["properties"] as? [String: [String: Any]])
        let pathsItems = try require(reviewProps["paths"]?["items"] as? [String: Any])
        try expectEqual(pathsItems["minLength"] as? Int, 1)
        let review = try content(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"glance_request_review","arguments":{"paths":["after.png"],"question":"Ready?","actions":["request-changes"],"callouts":["4:warn:Check"],"compare_before":"before.png","session":"session","timeout_seconds":2.5,"base":"main"}}}"#)
        try expectEqual(try JSONDecoder().decode(ReviewResult.self, from: Data(review.utf8)).decision, .approved)
        let preview = try content(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"glance_show_preview","arguments":{"path":"file.swift","line":12,"mode":"diff","block":"block","base":"main"}}}"#)
        try expectEqual(preview, "HUD summoned")
        let inbox = try content(#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"glance_inbox_list"}}"#)
        try expectEqual(try JSONDecoder().decode([InboxItem].self, from: Data(inbox.utf8)), [item])
        let unknown = try rpc(#"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"unknown"}}"#)
        try expectEqual((unknown["error"] as? [String: Any])?["code"] as? Int, -32602)
        let invalid = try rpc("{")
        try expectEqual((invalid["error"] as? [String: Any])?["code"] as? Int, -32700)

        let branch = GlanceMCPServer { request in
            try expectEqual(request.command, .review)
            let targets = try require(request.review?.targets)
            try expectEqual(targets.count, 1)
            try expectEqual(targets.first?.path, nil)
            try expectEqual(targets.first?.diffBaseRef, "main")
            try expectEqual(targets.first?.pwd, "/repo/feature")
            return IPCResponse(ok: true)
        }
        let branchResponse = try require(branch.response(to: #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"glance_request_review","arguments":{"base":"main","pwd":"/repo/feature","wait":false}}}"#))
        let branchObject = try require(JSONSerialization.jsonObject(with: Data(branchResponse.utf8)) as? [String: Any])
        try expectEqual((branchObject["result"] as? [String: Any])?["isError"] as? Bool, false)

        let emptyPathsWithBase = try rpc(#"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"glance_request_review","arguments":{"base":"main","paths":[]}}}"#)
        try expectEqual((emptyPathsWithBase["error"] as? [String: Any])?["code"] as? Int, -32602)
        try expect(((emptyPathsWithBase["error"] as? [String: Any])?["message"] as? String)?.contains("omit paths") == true)

        let blankBase = try rpc(#"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"glance_request_review","arguments":{"base":"   "}}}"#)
        try expectEqual((blankBase["error"] as? [String: Any])?["code"] as? Int, -32602)

        let nulPwd = try rpc(#"{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"glance_show_preview","arguments":{"path":"file.swift","pwd":"/repo\u0000bad"}}}"#)
        try expectEqual((nulPwd["error"] as? [String: Any])?["code"] as? Int, -32602)
    }

    private static func require<T>(_ value: T?, line: UInt = #line) throws -> T {
        guard let value else {
            throw AssertionFailure(message: "Expected a value", file: #filePath, line: line)
        }
        return value
    }

    @MainActor
    private static func emptyPaneShowsCalmState() async throws {
        struct EmptySource: RemoteSource {
            struct EmptyErr: EmptyPaneError { var isEmptyPane: Bool { true } }
            let kind: TransportKind = .local
            func canHandle(target: GlanceTarget) -> Bool { true }
            func fetch(target: GlanceTarget) async throws -> LoadedDocument {
                if let base = target.diffBaseRef { throw TransportError.noBranchChanges(base) }
                throw EmptyErr()
            }
        }
        let hud = TestHUD()
        let defaults = UserDefaults(suiteName: "RexGlanceTests.\(UUID())")!
        let coordinator = AppCoordinator(
            source: EmptySource(),
            hud: hud,
            injector: TestInjector(hud: hud),
            defaults: defaults,
            anchor: { nil }
        )
        coordinator.open(GlanceTarget(blockID: "empty-pane"))
        try await waitUntil { hud.events.contains("empty") || hud.events.contains("error") }
        try expectEqual(hud.events, ["loading", "empty"])
        let review = ReviewRequest(targets: [.init(diffBaseRef: "main")])
        let response = await coordinator.handle(.init(command: .review, review: review))
        try expectEqual(response.reviewResult?.decision, .dismissed)
        try expectEqual(hud.emptyTitle, "No changes compared to main")
        try expectEqual(hud.events.last, "empty")
        coordinator.close()

        // A clean branch review must advance to a waiting review queued behind it instead of stalling the inbox.
        final class SequencedBranchSource: RemoteSource, @unchecked Sendable {
            let kind: TransportKind = .local
            private let lock = NSLock()
            private var releaseFirst: CheckedContinuation<Void, Never>?
            private var firstStarted = false
            private var fetchedSecond = false

            func canHandle(target: GlanceTarget) -> Bool { true }
            func isFirstStarted() -> Bool { lock.withLock { firstStarted } }
            func didFetchSecond() -> Bool { lock.withLock { fetchedSecond } }
            func resumeFirst() {
                let cont: CheckedContinuation<Void, Never>? = lock.withLock {
                    let c = releaseFirst
                    releaseFirst = nil
                    return c
                }
                cont?.resume()
            }

            func fetch(target: GlanceTarget) async throws -> LoadedDocument {
                if target.diffBaseRef == "clean-main" {
                    await withCheckedContinuation { cont in
                        lock.withLock {
                            firstStarted = true
                            releaseFirst = cont
                        }
                    }
                    throw TransportError.noBranchChanges("clean-main")
                }
                lock.withLock { fetchedSecond = true }
                return LoadedDocument(
                    target: target, displayPath: "second.swift", resolvedPath: "/repo/second.swift",
                    kind: .code(language: "swift"), textContent: "let ok = true\n", transportUsed: .local
                )
            }
        }
        let queuedHUD = TestHUD()
        let sequencedSource = SequencedBranchSource()
        let queuedCoordinator = AppCoordinator(
            source: sequencedSource,
            hud: queuedHUD,
            injector: TestInjector(hud: queuedHUD),
            defaults: UserDefaults(suiteName: "RexGlanceTests.\(UUID())")!,
            anchor: { nil }
        )
        let firstReview = ReviewRequest(targets: [.init(diffBaseRef: "clean-main")], wait: true)
        let secondReview = ReviewRequest(targets: [.init(path: "/repo/second.swift")], question: "Second review", wait: true)
        let firstTask = Task { await queuedCoordinator.handle(.init(command: .review, review: firstReview)) }
        try await waitUntil { sequencedSource.isFirstStarted() }
        let secondTask = Task { await queuedCoordinator.handle(.init(command: .review, review: secondReview)) }
        try await waitUntil { queuedCoordinator.inbox.count == 2 }
        sequencedSource.resumeFirst()
        let firstResult = await firstTask.value
        try expectEqual(firstResult.reviewResult?.decision, .dismissed)
        try await waitUntil { sequencedSource.didFetchSecond() && queuedHUD.documents.last?.displayPath == "second.swift" }
        queuedHUD.decide(.approved)
        let secondResult = await secondTask.value
        try expectEqual(secondResult.reviewResult?.decision, .approved)
        queuedCoordinator.close()
    }

    @MainActor
    private static func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(1)
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        try expect(condition(), "Timed out waiting for the coordinator")
    }
}

@MainActor
private final class TestEnvironment {
    let source = TestSource()
    let hud: TestHUD
    let injector: TestInjector
    let domain = "RexGlanceTests.\(UUID())"
    let defaults: UserDefaults

    init() {
        let hud = TestHUD()
        self.hud = hud
        injector = TestInjector(hud: hud)
        defaults = UserDefaults(suiteName: domain)!
    }

    deinit {
        UserDefaults.standard.removePersistentDomain(forName: domain)
    }

    func coordinator(anchor: CGRect? = nil) -> AppCoordinator {
        AppCoordinator(
            source: source,
            hud: hud, injector: injector, defaults: defaults, anchor: { anchor }
        )
    }
}

private actor TestSource: RemoteSource {
    let kind: TransportKind = .local
    static let first = ExtractedCandidate(rawPath: "first.swift", resolvedPath: "/src/first.swift", line: 5)
    static let second = ExtractedCandidate(rawPath: "next.swift", resolvedPath: "/src/next.swift", line: 23, column: 4)
    private(set) var requests: [GlanceTarget] = []

    nonisolated func canHandle(target: GlanceTarget) -> Bool { true }

    func fetch(target: GlanceTarget) async throws -> LoadedDocument {
        requests.append(target)
        var resolved = target
        resolved.path = target.path ?? Self.first.resolvedPath
        resolved.line = target.line ?? (target.path == nil ? Self.first.line : nil)
        if target.path == nil, target.diffBaseRef != nil, target.mode == .auto { resolved.mode = .diff }
        let candidates = target.path == nil ? [Self.first, Self.second] : []
        let path = resolved.path!
        return LoadedDocument(
            target: resolved, displayPath: path, resolvedPath: path,
            kind: .code(language: "swift"), textContent: "let a = 1",
            candidates: candidates, transportUsed: .local
        )
    }
}

@MainActor
private final class TestHUD: HUDPresenting {
    private(set) var events: [String] = []
    private(set) var documents: [LoadedDocument] = []
    private(set) var frame: CGRect?
    private(set) var emptyTitle: String?
    private(set) var isVisible = false
    private(set) var select: (@Sendable (ExtractedCandidate) -> Void)?
    private(set) var reviewContext: ReviewContext?
    private var completeReview: (@Sendable (ReviewDecision, [SteeringNote]) -> Void)?
    private var submit: (@Sendable ([SteeringNote], Bool) -> Void)?
    private var onDismiss: (@Sendable () -> Void)?

    func showLoading(message: String, anchorFrame: CGRect?) {
        frame = anchorFrame
        isVisible = true
        events.append("loading")
    }

    func showEmpty(title: String, detail: String, anchorFrame: CGRect?) {
        frame = anchorFrame
        emptyTitle = title
        isVisible = true
        events.append("empty")
    }

    func showError(_ message: String, anchorFrame: CGRect?) {
        events.append("error")
    }

    func present(
        document: LoadedDocument,
        anchorFrame: CGRect?,
        onSelectCandidate: @escaping @Sendable (ExtractedCandidate) -> Void,
        onSubmitNotes: @escaping @Sendable ([SteeringNote], Bool) -> Void,
        onDismiss: @escaping @Sendable () -> Void
    ) {
        frame = anchorFrame
        documents.append(document)
        select = onSelectCandidate
        submit = onSubmitNotes
        self.onDismiss = onDismiss
        isVisible = true
        events.append("present")
    }

    func submitFromPanel(_ notes: [SteeringNote], autoEnter: Bool) {
        let callback = submit
        dismiss()
        callback?(notes, autoEnter)
    }

    func presentReview(
        document: LoadedDocument,
        review: ReviewContext,
        anchorFrame: CGRect?,
        onSelectCandidate: @escaping @Sendable (ExtractedCandidate) -> Void,
        onCompleteReview: @escaping @Sendable (ReviewDecision, [SteeringNote]) -> Void
    ) {
        frame = anchorFrame
        documents.append(document)
        select = onSelectCandidate
        reviewContext = review
        completeReview = onCompleteReview
        isVisible = true
        events.append("review")
    }

    func decide(_ decision: ReviewDecision, notes: [SteeringNote] = []) {
        let callback = completeReview
        completeReview = nil
        dismiss()
        callback?(decision, notes)
    }

    func dismiss() {
        guard isVisible else { return }
        isVisible = false
        let callback = onDismiss
        onDismiss = nil
        submit = nil
        select = nil
        reviewContext = nil
        let reviewCallback = completeReview
        completeReview = nil
        events.append("dismiss")
        callback?()
        reviewCallback?(.dismissed, [])
    }
}

@MainActor
private final class TestInjector: SteeringInjectorProtocol {
    struct Submission {
        let notes: [SteeringNote]
        let target: GlanceTarget
        let autoEnter: Bool
        let hudWasVisible: Bool
    }

    let hud: TestHUD
    private(set) var submission: Submission?

    init(hud: TestHUD) { self.hud = hud }

    func inject(notes: [SteeringNote], target: GlanceTarget, autoEnter: Bool) async throws -> InjectionResult {
        submission = Submission(notes: notes, target: target, autoEnter: autoEnter, hudWasVisible: hud.isVisible)
        return .init(channel: .rexSend, payload: "", bytesSent: 0)
    }
}
