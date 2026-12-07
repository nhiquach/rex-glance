import AppCore
import Foundation
import GlanceCore
import RemoteTransport
#if DEBUG
import AppKit
@testable import HUDUI
#endif

enum InboxLifecycleTests {
    static func register(_ runner: TestRunner) {
        runner.test("inbox lifecycle", "Next wraps, continues after removal, and opens a single pending item") {
            try await nextTraversal()
        }
        #if DEBUG
        runner.test("inbox lifecycle", "Escape, summon, and inbox switches restore the same review session") {
            try await parkAndResume()
        }
        runner.test("inbox lifecycle", "Parking during the initial fetch keeps its waiter and deadline") {
            try await parkWhileLoading()
        }
        runner.test("inbox lifecycle", "Explicit Dismiss and expiry each resolve the waiter once") {
            try await dismissalAndExpiry()
        }
        runner.test("inbox lifecycle", "Review RPC, Rex send, clipboard fallback, and failed crops report delivery") {
            try await deliveryOutcomes()
        }
        runner.test("inbox lifecycle", "Reload ignores superseded fetches and summons measure first selection") {
            try await reloadAndMetrics()
        }
        runner.test("inbox lifecycle", "Jump resolves fileless program origin and preserves a review on failure") {
            try await jumpToOrigin()
        }
        runner.test("inbox lifecycle", "Immediate summon does not drop accepted review decisions or loading Shift-Escape") {
            try await interleavedCompletionAndLoadingDismiss()
        }
        runner.test("inbox lifecycle", "Jump uses request origin across candidates and recovery survives fetch or dual failures") {
            try await originPreservationAndFailureRecovery()
        }
        #endif
    }

    @MainActor
    private static func nextTraversal() async throws {
        let items = ["A", "B", "C"].map {
            InboxItem(kind: .programStatus, blockID: $0, label: $0, status: "waiting")
        }
        var inbox = ReviewInbox()
        for item in items { inbox.enqueue(item) }
        var current: UUID?
        var visited: [String] = []
        for _ in 0..<4 {
            let next = inbox.nextItem(after: current)
            current = next?.id
            if let next { visited.append(next.label) }
        }
        try expectEqual(visited, ["A", "B", "C", "A"])
        current = inbox.nextItem(after: current)?.id
        inbox.remove(id: items[1].id)
        try expectEqual(inbox.nextItem(after: current)?.label, "C")
        try expectEqual(inbox.nextItem(after: items[2].id)?.label, "A")
        inbox.remove(id: items[0].id)
        try expectEqual(inbox.nextItem(after: nil)?.label, "C")

        #if DEBUG
        let environment = Environment()
        defer { environment.coordinator.shutdown() }
        environment.coordinator.updateProgramStatusItems(items)
        for item in items + [items[0]] {
            try expect(environment.coordinator.openNextInboxItem())
            try expectEqual(environment.hud.activeSession?.activeInboxID, item.id)
        }
        environment.coordinator.close()
        environment.coordinator.updateProgramStatusItems([items[2]])
        try expect(environment.coordinator.openNextInboxItem())
        try expectEqual(environment.hud.activeSession?.activeInboxID, items[2].id)
        #endif
    }

    #if DEBUG
    @MainActor
    private static func parkAndResume() async throws {
        let environment = Environment()
        let coordinator = environment.coordinator
        let hud = environment.hud
        defer { coordinator.shutdown() }
        let web = GlanceTarget(path: "/preview.html")
        let review = ReviewRequest(targets: [.init(path: "/first.swift"), web], timeoutSeconds: 10)
        let pending = Task { await coordinator.handle(.init(command: .review, review: review)) }
        try await waitUntil { hud.activeSession?.navigation != nil }
        let session = try require(hud.activeSession)
        let deadline = try require(session.review?.deadlineAt)
        session.navigation?.move(by: 1)
        session.navigation?.toggleVisualSelection()
        let cursor = session.navigation?.cursor
        session.queue.begin(path: "/first.swift", anchor: .file)
        session.queue.draftText = "  retain this\n"
        let originalDraft = session.queue.draft
        try press(session, "\u{1b}", code: 53)
        try expect(!hud.isVisible)
        try expectEqual(coordinator.inbox.items.first?.hasParkedDraft, true)
        try expect(coordinator.openNextInboxItem())
        try await waitUntil { hud.activeSession === session }
        try expectEqual(session.navigation?.cursor, cursor)
        try expectEqual(session.navigation?.hasExplicitSelection, true)
        try expectEqual(session.queue.draft?.id, originalDraft?.id)
        try expectEqual(session.queue.draftText, "  retain this\n")
        try expectEqual(session.review?.deadlineAt, deadline)

        try press(session, "]", code: 30, modifiers: .command)
        try await waitUntil { hud.activeSession?.document?.resolvedPath == web.path }
        try expectEqual(session.candidateIndex, 1)
        let anchor = SteeringAnchor.imagePin(x: 5, y: 6)
        session.annotateImage(anchor)
        session.queue.draftText = "Attach this snapshot"
        session.webSnapshot = WebSnapshot(
            pngData: Data([1, 2, 3]), url: URL(string: "https://example.test")!, viewport: .desktop, domIndex: nil
        )
        let boundDraft = session.queue.draft?.id
        let gate = ReviewRequest(targets: [.init(path: "/gate.swift")], question: "Second gate", wait: false)
        _ = await coordinator.handle(.init(command: .review, review: gate))
        try expect(hud.activeSession === session)

        coordinator.open(.init(path: "/inspection.swift"))
        try await waitUntil { hud.activeSession?.document?.resolvedPath == "/inspection.swift" }
        hud.activeSession?.onSelectInboxItem?(gate.reviewID)
        try await waitUntil { hud.activeSession?.review?.reviewID == gate.reviewID }
        hud.activeSession?.onSelectInboxItem?(review.reviewID)
        try await waitUntil { hud.activeSession === session }
        try expectEqual(session.document?.resolvedPath, web.path)
        try expectEqual(session.candidateIndex, 1)
        try expectEqual(session.imageSelection, anchor)
        try expectEqual(session.queue.draft?.id, boundDraft)
        try expectEqual(session.queue.draftText, "Attach this snapshot")
        try expectEqual(session.queue.notes.map(\.note), ["retain this"])
        try expectEqual(session.webSnapshot?.pngData, Data([1, 2, 3]))
        try expect(session.isComposing(anchor))
        try expectEqual(session.review?.deadlineAt, deadline)
        coordinator.close()
        let result = await pending.value
        try expectEqual(result.reviewResult?.decision, .dismissed)
    }

    @MainActor
    private static func parkWhileLoading() async throws {
        let source = Source()
        await source.delayNext("/slow.swift")
        let environment = Environment(source: source)
        let coordinator = environment.coordinator
        let hud = environment.hud
        defer { coordinator.shutdown() }
        let review = ReviewRequest(
            targets: [.init(path: "/slow.swift"), .init(path: "/slow-second.swift")], timeoutSeconds: 5
        )
        let pending = Task { await coordinator.handle(.init(command: .review, review: review)) }
        try await waitUntil { hud.isVisible && hud.activeSession?.review == nil }
        try await source.waitForDelayedFetch()
        let deadline = coordinator.inbox.items.first?.deadlineAt
        hud.activeSession?.close?()
        try expect(!hud.isVisible)
        try expectEqual(coordinator.inbox.items.first?.hasParkedDraft, false)
        coordinator.openInboxItem(id: review.reviewID)
        try await waitUntil { hud.activeSession?.review?.reviewID == review.reviewID }
        await source.releaseDelayedFetch()
        try expectEqual(hud.activeSession?.review?.deadlineAt, deadline)
        let session = try require(hud.activeSession)
        await source.delayNext("/slow-second.swift")
        addDraft(to: session, path: "/slow.swift")
        try press(session, "]", code: 30, modifiers: .command)
        try await source.waitForDelayedFetch()
        session.parkReview()
        try expectEqual(coordinator.inbox.items.first?.hasParkedDraft, true)
        coordinator.openInboxItem(id: review.reviewID)
        try await waitUntil { hud.activeSession?.document?.resolvedPath == "/slow-second.swift" }
        await source.releaseDelayedFetch()
        try expect(hud.activeSession === session)
        try expectEqual(session.queue.notes.map(\.note), ["Feedback"])
        try expectEqual(session.review?.deadlineAt, deadline)
        session.approveReview()
        let result = await pending.value
        try expectEqual(result.reviewResult?.decision, .approved)
    }

    @MainActor
    private static func dismissalAndExpiry() async throws {
        let environment = Environment()
        let coordinator = environment.coordinator
        let hud = environment.hud
        defer { coordinator.shutdown() }

        let dismissed = ReviewRequest(targets: [.init(path: "/dismiss.swift")], timeoutSeconds: 2)
        let first = Task { await coordinator.handle(.init(command: .review, review: dismissed)) }
        try await waitUntil { hud.activeSession?.review?.reviewID == dismissed.reviewID }
        let dismissedSession = try require(hud.activeSession)
        dismissedSession.dismissReview()
        dismissedSession.dismissReview()
        let dismissedResponse = await first.value
        try expectEqual(dismissedResponse.reviewResult?.decision, .dismissed)
        try expect(!hud.isVisible)

        let expiring = ReviewRequest(targets: [.init(path: "/expire.swift")], timeoutSeconds: 0.35)
        let second = Task { await coordinator.handle(.init(command: .review, review: expiring)) }
        try await waitUntil { hud.activeSession?.review?.reviewID == expiring.reviewID }
        let session = try require(hud.activeSession)
        session.queue.begin(path: "/expire.swift", anchor: .file)
        session.queue.draftText = "  unsent draft  "
        session.parkReview()
        let response = await second.value
        try expectEqual(response.reviewResult?.decision, .timedOut)
        try expectEqual(coordinator.inbox.items.first?.status, "expired")
        try expectEqual(coordinator.inbox.items.first?.isExpired, true)
        coordinator.openInboxItem(id: expiring.reviewID)
        try await waitUntil { hud.activeSession === session }
        try expect(session.isReviewExpired)
        try expectEqual(session.queue.draftText, "  unsent draft  ")
        session.dismissReview()
        try await waitUntil { coordinator.inbox.items.isEmpty }
        try expectEqual(response.reviewResult?.decision, .timedOut)
    }

    @MainActor
    private static func deliveryOutcomes() async throws {
        let environment = Environment(enrich: { notes, _, target in
            guard target.path == "/crop.png" else { return notes }
            return notes.map { original in
                var note = original
                note.cropStatus = .uploadFailed
                note.cropError = "Upload unavailable"
                return note
            }
        })
        let coordinator = environment.coordinator
        let hud = environment.hud
        defer { coordinator.shutdown() }
        let rpc = ReviewRequest(targets: [.init(path: "/rpc.swift")], timeoutSeconds: 3)
        let pending = Task { await coordinator.handle(.init(command: .review, review: rpc)) }
        try await waitUntil { hud.activeSession?.review?.reviewID == rpc.reviewID }
        hud.activeSession?.approveReview()
        let rpcResult = await pending.value
        try expectEqual(rpcResult.reviewResult?.deliveryOutcome, .rpcReturned(reviewID: rpc.reviewID, decision: .approved))

        let target = GlanceTarget(server: "devbox", blockID: "pane", sessionID: "review", path: "/send.swift")
        let sent = ReviewRequest(targets: [target], wait: false)
        _ = await coordinator.handle(.init(command: .review, review: sent))
        try await waitUntil { hud.activeSession?.review?.reviewID == sent.reviewID }
        addDraft(to: hud.activeSession, path: "/send.swift")
        hud.activeSession?.requestChangesReview()
        let rex: DeliveryOutcome = .rexBlockSent(server: "devbox", sessionID: "review", blockID: "pane", bytesSent: 42)
        try await waitUntil { coordinator.lastDeliveryOutcome == rex }
        try expect(!coordinator.inbox.items.contains { $0.id == sent.reviewID })

        await environment.injector.setResult(.init(
            channel: .clipboard, payload: "recoverable feedback", bytesSent: 0, fallbackReason: "Pane closed"
        ))
        let clipboard = ReviewRequest(targets: [target], wait: false)
        _ = await coordinator.handle(.init(command: .review, review: clipboard))
        try await waitUntil { hud.activeSession?.review?.reviewID == clipboard.reviewID }
        addDraft(to: hud.activeSession, path: "/send.swift")
        hud.activeSession?.requestChangesReview()
        let fallback: DeliveryOutcome = .clipboardFallback(reason: "Pane closed", payload: "recoverable feedback")
        try await waitUntil { hud.activeSession?.deliveryNotice == fallback }
        try expectEqual(coordinator.inbox.items.first?.lastDelivery, fallback)
        try expectEqual(coordinator.inbox.items.first?.id, clipboard.reviewID)
        let status = await coordinator.handle(.init(command: .status))
        try expectEqual(status.lastDelivery, fallback)
        coordinator.close()

        coordinator.open(.init(path: "/direct.swift"))
        try await waitUntil { hud.activeSession?.document?.resolvedPath == "/direct.swift" }
        addDraft(to: hud.activeSession, path: "/direct.swift")
        hud.activeSession?.submit()
        try await waitUntil { hud.activeSession?.deliveryNotice == fallback }
        try expectEqual(coordinator.inbox.items.first?.target?.path, "/direct.swift")
        coordinator.close()

        let crop = ReviewRequest(targets: [.init(server: "devbox", path: "/crop.png")], timeoutSeconds: 3)
        let cropPending = Task { await coordinator.handle(.init(command: .review, review: crop)) }
        try await waitUntil { hud.activeSession?.review?.reviewID == crop.reviewID }
        addDraft(to: hud.activeSession, path: "/crop.png", anchor: .imagePin(x: 1, y: 2))
        hud.activeSession?.requestChangesReview()
        let cropResult = await cropPending.value
        let failed: DeliveryOutcome = .cropUploadFailed(server: "devbox", failedCount: 1, detail: "Upload unavailable")
        try expectEqual(cropResult.reviewResult?.failedCropCount, 1)
        try expectEqual(cropResult.reviewResult?.deliveryOutcome, failed)
        try expectEqual(coordinator.lastDeliveryOutcome, failed)
    }

    @MainActor
    private static func reloadAndMetrics() async throws {
        let source = Source(incrementVersionPerFetch: true)
        let environment = Environment(source: source)
        let coordinator = environment.coordinator
        let hud = environment.hud
        defer { coordinator.shutdown() }
        let review = ReviewRequest(targets: [.init(path: "/one.swift"), .init(path: "/two.swift")], wait: false)
        await source.delayNext("/one.swift")
        _ = await coordinator.handle(.init(command: .review, review: review))
        let warm = try require(coordinator.lastSummonMetrics)
        try expectEqual(warm.shortcutToFirstSelectableMs, nil)
        try await source.waitForDelayedFetch()
        await source.releaseDelayedFetch()
        try await waitUntil { coordinator.lastSummonMetrics?.shortcutToFirstSelectableMs != nil }
        let complete = try require(coordinator.lastSummonMetrics)
        try expectEqual(complete.shortcutToPanelMs, warm.shortcutToPanelMs)
        let selectableMs = try require(complete.shortcutToFirstSelectableMs)
        try expect(selectableMs >= complete.shortcutToPanelMs)
        try expectEqual(complete.firstSelectableKind, "line_file_only")
        try expectEqual(complete.transport, .rexTransport)
        try expectEqual(complete.missingDiffLabel, "Diff unavailable (file only)")

        await source.delayNext("/one.swift")
        let session = try require(hud.activeSession)
        try press(session, "r", code: 15, modifiers: .command)
        try await source.waitForDelayedFetch()
        try press(session, "]", code: 30, modifiers: .command)
        try await waitUntil { hud.activeSession?.document?.resolvedPath == "/two.swift" }
        await source.releaseDelayedFetch()
        try await waitUntilAsync { await source.finishedDelayedFetches == 2 }
        let response = await coordinator.handle(.init(command: .status))
        try expectEqual(response.summonMetrics, complete)
        try expectEqual(hud.activeSession?.document?.resolvedPath, "/two.swift")

        try await waitUntil { session.canReloadDocument }
        let before = try require(hud.activeSession?.document?.textContent)
        await source.delayNext("/two.swift")
        try press(session, "r", code: 15, modifiers: .command)
        try await source.waitForDelayedFetch()
        try press(session, "r", code: 15, modifiers: .command)
        try await waitUntil { hud.activeSession?.document?.textContent != before }
        let reloadedText = hud.activeSession?.document?.textContent
        await source.releaseDelayedFetch()
        try await waitUntilAsync { await source.finishedDelayedFetches == 3 }
        try expectEqual(hud.activeSession?.document?.textContent, reloadedText)
    }

    @MainActor
    private static func jumpToOrigin() async throws {
        let environment = Environment()
        let coordinator = environment.coordinator
        let hud = environment.hud
        defer { coordinator.shutdown() }
        let program = InboxItem(
            kind: .programStatus, server: "devbox", sessionID: "session", blockID: "osc-pane",
            label: "Waiting for approval", status: "waiting"
        )
        coordinator.updateProgramStatusItems([program])
        coordinator.openInboxItem(id: program.id)
        try await waitUntil { hud.activeSession?.document != nil }
        let programSession = try require(hud.activeSession)
        try press(programSession, "j", code: 38, modifiers: .command)
        try await waitUntil { !hud.isVisible }
        let first = await environment.jumper.calls.first
        try expectEqual(first, ["devbox", "session", "osc-pane"])

        await environment.jumper.setResult(.failed(destination: "devbox · session · review-pane", reason: "Pane closed"))
        let review = ReviewRequest(
            targets: [.init(server: "devbox", blockID: "review-pane", sessionID: "session", path: "/jump.swift")],
            wait: false
        )
        _ = await coordinator.handle(.init(command: .review, review: review))
        try await waitUntil { hud.activeSession?.review?.reviewID == review.reviewID }
        let session = try require(hud.activeSession)
        addDraft(to: session, path: "/jump.swift")
        try press(session, "j", code: 38, modifiers: .command)
        try await waitUntilAsync { await environment.jumper.calls.count == 2 }
        try await waitUntil { hud.statusNotice?.contains("devbox · session · review-pane") == true }
        try expect(hud.activeSession === session && hud.isVisible)
        try expectEqual(session.queue.draftText, "Feedback")

        await environment.jumper.setResult(.focused(destination: "devbox · session · osc-pane"))
        session.onJumpToOrigin?(program.id)
        try await waitUntil { !hud.isVisible }
        try expect(hud.hasParkedState(for: review.reviewID))
        coordinator.openInboxItem(id: review.reviewID)
        try await waitUntil { hud.activeSession === session }
        try expectEqual(session.queue.draftText, "Feedback")
    }

    @MainActor
    private static func addDraft(to session: HUDSession?, path: String, anchor: SteeringAnchor = .file) {
        session?.queue.begin(path: path, anchor: anchor)
        session?.queue.draftText = "Feedback"
    }

    @MainActor
    private static func press(
        _ session: HUDSession, _ text: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []
    ) throws {
        let event = try require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
            context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code
        ))
        try expect(session.handleKey(event), "Expected shortcut \(text) to be handled")
    }

    @MainActor
    private static func waitUntil(_ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(3)) }
        try expect(condition(), "Timed out waiting for review lifecycle state")
    }

    @MainActor
    private static func waitUntilAsync(_ condition: () async -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < end {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(3))
        }
        throw AssertionFailure(message: "Timed out waiting for async operation", file: #filePath, line: #line)
    }

    private static func require<T>(_ value: T?, line: UInt = #line) throws -> T {
        guard let value else {
            throw AssertionFailure(message: "Expected a value", file: #filePath, line: line)
        }
        return value
    }

    @MainActor
    private final class Environment {
        let hud: HUDWindowController
        let coordinator: AppCoordinator
        let jumper = Jumper()
        let injector = Injector()

        init(
            source: Source = Source(),
            enrich: @escaping @Sendable ([SteeringNote], LoadedDocument, GlanceTarget) async -> [SteeringNote] = { notes, _, _ in notes }
        ) {
            _ = NSApplication.shared
            hud = HUDWindowController()
            coordinator = AppCoordinator(
                source: source, hud: hud, injector: injector, originJumper: jumper,
                defaults: UserDefaults(suiteName: "InboxLifecycleTests.\(UUID())")!, anchor: { nil }, enrichNotes: enrich
            )
        }
    }

    private actor Source: RemoteSource {
        nonisolated let kind: TransportKind = .rexTransport
        private var delayedPath: String?
        private var delayedFetch: CheckedContinuation<Void, Never>?
        private var failingPaths: Set<String> = []
        private(set) var finishedDelayedFetches = 0
        private var fetchCount = 0
        private let incrementVersionPerFetch: Bool

        init(incrementVersionPerFetch: Bool = false) {
            self.incrementVersionPerFetch = incrementVersionPerFetch
        }

        nonisolated func canHandle(target: GlanceTarget) -> Bool { true }
        func delayNext(_ path: String) { delayedPath = path }
        func failPath(_ path: String) { failingPaths.insert(path) }
        func releaseDelayedFetch() {
            delayedFetch?.resume()
            delayedFetch = nil
        }

        func waitForDelayedFetch() async throws {
            let end = ContinuousClock.now + .seconds(2)
            while delayedFetch == nil, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(3)) }
            try expect(delayedFetch != nil, "Expected a delayed fetch")
        }

        func fetch(target: GlanceTarget) async throws -> LoadedDocument {
            let path = target.path ?? "/program.swift"
            if failingPaths.contains(path) {
                throw NSError(domain: "InboxLifecycleTests", code: 404,
                              userInfo: [NSLocalizedDescriptionKey: "Missing \(path)"])
            }
            fetchCount += 1
            let version = incrementVersionPerFetch ? fetchCount : 1
            if delayedPath == path {
                delayedPath = nil
                await withCheckedContinuation { delayedFetch = $0 }
                finishedDelayedFetches += 1
            }
            let kind: ContentKind = switch path {
            case "/preview.html": .webURL(URL(string: "https://example.test")!)
            case "/crop.png": .image(mimeType: "image/png")
            default: .code(language: "swift")
            }
            return LoadedDocument(
                target: target, displayPath: path, resolvedPath: path, kind: kind,
                textContent: "let version = \(version)\nlet second = 2\nlet third = 3\n", transportUsed: self.kind
            )
        }
    }

    private actor Injector: SteeringInjectorProtocol {
        private var result = InjectionResult(channel: .rexSend, payload: "", bytesSent: 42)
        private var failure: Error?
        func setResult(_ result: InjectionResult) {
            self.result = result
            self.failure = nil
        }
        func setFailure(_ error: Error) { self.failure = error }
        func inject(notes: [SteeringNote], target: GlanceTarget, autoEnter: Bool) async throws -> InjectionResult {
            if let failure { throw failure }
            return result
        }
    }

    @MainActor
    private static func interleavedCompletionAndLoadingDismiss() async throws {
        // P0-1: Request Changes followed immediately by a new summon must NOT drop decision/notes.
        let env = Environment()
        let coordinator = env.coordinator
        let hud = env.hud
        defer { coordinator.shutdown() }

        let review = ReviewRequest(targets: [.init(path: "/interleave.swift")], timeoutSeconds: 0.4)
        let pending = Task { await coordinator.handle(.init(command: .review, review: review)) }
        try await waitUntil { hud.activeSession?.review?.reviewID == review.reviewID }
        let session = try require(hud.activeSession)
        session.queue.begin(path: "/interleave.swift", anchor: .file)
        session.queue.draftText = "Preserve this decision"
        session.requestChangesReview()
        // Immediately summon another file before any async task yields.
        coordinator.open(.init(path: "/other.swift"))
        let response = await pending.value
        try expectEqual(response.reviewResult?.decision, .changesRequested)
        try expectEqual(response.reviewResult?.notes.map(\.note), ["Preserve this decision"])

        // P1-1: Shift-Escape while initial review is loading immediately resolves `.dismissed`.
        let source = Source()
        await source.delayNext("/loading-dismiss.swift")
        let env2 = Environment(source: source)
        defer { env2.coordinator.shutdown() }
        let loadingReview = ReviewRequest(targets: [.init(path: "/loading-dismiss.swift")], timeoutSeconds: 0.4)
        let pending2 = Task { await env2.coordinator.handle(.init(command: .review, review: loadingReview)) }
        try await waitUntil { env2.hud.isVisible && env2.hud.activeSession?.review == nil }
        try await source.waitForDelayedFetch()
        env2.hud.onDismissLoadingReview?(loadingReview.reviewID)
        env2.coordinator.open(.init(path: "/after-dismiss.swift"))
        await source.releaseDelayedFetch()
        let response2 = await pending2.value
        try expectEqual(response2.reviewResult?.decision, .dismissed)
    }

    @MainActor
    private static func originPreservationAndFailureRecovery() async throws {
        // P1-2: Multi-candidate review jump uses request origin, not candidate 2's artifact origin.
        let env = Environment()
        let coordinator = env.coordinator
        let hud = env.hud
        defer { coordinator.shutdown() }

        let review = ReviewRequest(
            targets: [
                .init(server: "agent", blockID: "origin", sessionID: "s1", path: "/first.swift"),
                .init(server: "artifact", blockID: "other", sessionID: "s2", path: "/second.swift")
            ],
            wait: false
        )
        _ = await coordinator.handle(.init(command: .review, review: review))
        try await waitUntil { hud.activeSession?.review?.reviewID == review.reviewID }
        hud.activeSession?.selectCandidate(1)
        try await waitUntil { hud.activeSession?.document?.resolvedPath == "/second.swift" }
        hud.onJumpToOrigin?(review.reviewID)
        let deadline = ContinuousClock.now + .seconds(2)
        while await env.jumper.calls.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let calls = await env.jumper.calls
        try expectEqual(calls.last, ["agent", "s1", "origin"])

        // P2-3: Delivery summary includes session ID.
        let sentSummary = DeliveryOutcome.rexBlockSent(server: "devbox", sessionID: "s1", blockID: "b1", bytesSent: 10).summary
        try expect(sentSummary.contains("s1") && sentSummary.contains("b1"), "Summary missing session: \(sentSummary)")

        // P1-3a: Clipboard fallback survives when reopening the preview fails.
        let source = Source()
        let env3 = Environment(source: source)
        await env3.injector.setResult(.init(channel: .clipboard, payload: "Steering notes:\n- /vanish.swift: Recover me",
                                            bytesSent: 42, fallbackReason: "rex send failed"))
        defer { env3.coordinator.shutdown() }
        let nonWait = ReviewRequest(targets: [.init(path: "/vanish.swift")], wait: false)
        _ = await env3.coordinator.handle(.init(command: .review, review: nonWait))
        try await waitUntil { env3.hud.activeSession?.review?.reviewID == nonWait.reviewID }
        await source.failPath("/vanish.swift")
        let s3 = try require(env3.hud.activeSession)
        s3.queue.begin(path: "/vanish.swift", anchor: .file)
        s3.queue.draftText = "Recover me"
        s3.requestChangesReview()
        try await waitUntil { env3.hud.activeSession?.deliveryNotice != nil }
        try expectEqual(env3.coordinator.inbox.items.count, 1)
        if case let .clipboardFallback(_, payload)? = env3.hud.activeSession?.deliveryNotice {
            try expect(payload.contains("Recover me"))
        } else {
            throw AssertionFailure(message: "Expected clipboard recovery notice to survive fetch failure", file: #filePath, line: #line)
        }

        // P1-3b: Dual Rex+clipboard failure still retains recoverable inbox item & delivery notice.
        let env4 = Environment()
        await env4.injector.setFailure(TransportError.clipboardUnavailable)
        defer { env4.coordinator.shutdown() }
        env4.coordinator.open(.init(path: "/dual-fail.swift"))
        try await waitUntil { env4.hud.activeSession?.document?.resolvedPath == "/dual-fail.swift" }
        let s4 = try require(env4.hud.activeSession)
        s4.queue.begin(path: "/dual-fail.swift", anchor: .file)
        s4.queue.draftText = "Keep on dual fail"
        s4.submit()
        try await waitUntil { env4.coordinator.inbox.items.first?.lastDelivery?.isRecoverableFailure == true }
        if case let .clipboardFallback(_, payload)? = env4.coordinator.lastDeliveryOutcome {
            try expect(payload.contains("Keep on dual fail"))
        } else {
            throw AssertionFailure(message: "Expected recoverable fallback after dual failure", file: #filePath, line: #line)
        }

        // P1-4: Non-waiting review with failed remote crop upload reports cropUploadFailed instead of clean Rex send.
        let env5 = Environment { notes, _, _ in
            notes.map { note in
                var failed = note
                failed.cropPath = nil
                failed.cropStatus = .uploadFailed
                failed.cropError = "scp failed"
                return failed
            }
        }
        await env5.injector.setResult(.init(channel: .rexSend, payload: "ok", bytesSent: 12, targetServer: "devbox",
                                            targetSessionID: "s1", targetBlockID: "b1"))
        defer { env5.coordinator.shutdown() }
        let cropReview = ReviewRequest(targets: [.init(server: "devbox", blockID: "b1", sessionID: "s1", path: "/crop.png")], wait: false)
        _ = await env5.coordinator.handle(.init(command: .review, review: cropReview))
        try await waitUntil { env5.hud.activeSession?.review?.reviewID == cropReview.reviewID }
        let s5 = try require(env5.hud.activeSession)
        s5.queue.begin(path: "/crop.png", anchor: .imagePin(x: 10, y: 10))
        s5.queue.draftText = "Fix spacing"
        s5.requestChangesReview()
        try await waitUntil {
            if case .cropUploadFailed? = env5.coordinator.lastDeliveryOutcome { return true }
            return false
        }
        try expectEqual(env5.coordinator.inbox.items.first?.lastDelivery, env5.coordinator.lastDeliveryOutcome)
    }

    private actor Jumper: RexOriginJumperProtocol {
        private var result = PaneJumpResult.focused(destination: "devbox · session · osc-pane")
        private(set) var calls: [[String?]] = []
        func setResult(_ result: PaneJumpResult) { self.result = result }
        func jump(server: String?, sessionID: String?, blockID: String) async -> PaneJumpResult {
            calls.append([server, sessionID, blockID])
            return result
        }
    }
    #endif
}
