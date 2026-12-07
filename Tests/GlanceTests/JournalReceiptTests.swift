import AppCore
import AppKit
import Darwin
import Foundation
import GlanceCore
@testable import HUDUI
import RemoteTransport

enum JournalReceiptTests {
    static func register(_ runner: TestRunner) {
        runner.test("review journal", "atomically reloads entries, drafts, and snapshot artifacts") {
            try transactionalPersistence()
        }
        runner.test("review journal", "serializes concurrent retries and rolls back failed writes") {
            try await concurrentEnqueue()
        }
        runner.test("review journal", "prunes terminal receipts and artifacts while retaining pending reviews") {
            try pruning()
        }
        runner.test("review receipts", "deduplicates payloads and rejects changes to each fingerprint field") {
            try await idempotency()
        }
        runner.test("review receipts", "all waiters and later retries receive the same approved receipt") {
            try await approvalReplay()
        }
        runner.test("review receipts", "restart restores a parked review and reattaches the waiting agent") {
            try await restartParkedReview()
        }
        runner.test("review receipts", "active draft and cursor survive disk-backed shutdown") {
            try await restartActiveDraft()
        }
        runner.test("review receipts", "startup expires overdue reviews and preserves their recoverable drafts") {
            try await startupExpiry()
        }
        runner.test("review receipts", "restored nonwaiting review expires at its original deadline") {
            try await resumedDeadline()
        }
        runner.test("review receipts", "status poll timeout detaches one waiter and preserves the review deadline") {
            try await statusTimeout()
        }
        runner.test("review journal", "fingerprints ignore random callout UUIDs and flock serializes two journal instances") {
            try calloutFingerprintAndMultiInstanceLock()
        }
        runner.test("review journal", "enforces review-scoped artifact boundary, private dir mode, and orphan cleanup") {
            try artifactBoundaryAndOrphanCleanup()
        }
        runner.test("review receipts", "write-ahead approval survives shutdown mid-enrichment and storage errors keep prompt recoverable") {
            try await writeAheadApprovalAndStorageFailure()
        }
        runner.test("review receipts", "redirected web note on another candidate keeps crop and note edits do not duplicate across restart") {
            try await redirectedWebCropAndNoteEditAcrossRestart()
        }
        runner.test("review receipts", "peer socket disconnect cancels waiter without cancelling journaled review") {
            try await peerDisconnectDetachesWaiter()
        }
    }

    private static let page = "https://example.test/review"
    private static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a9S0AAAAASUVORK5CYII=")!
    private static let pin: SteeringAnchor = .imagePin(x: 0, y: 0)

    private static func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("GlanceJournal-\(UUID())", isDirectory: true)
    }

    private static func transactionalPersistence() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = ReviewJournal(directory: directory)
        try expect(journal.allEntries().isEmpty)
        let request = ReviewRequest(targets: [.init(path: page)], idempotencyKey: "  local-key\n")
        let expires = Date().addingTimeInterval(30)
        guard case .created = journal.enqueue(request, deadlineAt: expires) else {
            throw AssertionFailure(message: "Expected journal entry", file: #filePath, line: #line)
        }
        let note = SteeringNote(path: page, anchor: pin, note: "First note")
        var draft = ParkedDraftSnapshot(
            notes: [note], draftPath: page, draftAnchor: .file, draftText: "  still typing\n", activeCandidateIndex: 2,
            cursorLine: 7
        )
        try expect(journal.saveParkedDraft(draft, snapshots: [page: png], for: request.reviewID))
        let restored = ReviewJournal(directory: directory)
        let entry = try require(restored.entry(forIdempotencyKey: "\tlocal-key "))
        try expectEqual(entry, try require(journal.entry(for: request.reviewID)))
        try expectEqual(entry.deadlineAt, expires)
        let path = try require(entry.parkedDraft?.snapshotArtifactPaths[page])
        draft.snapshotArtifactPaths[page] = path
        try expectEqual(entry.parkedDraft, draft)
        try expectEqual(restored.loadSnapshotData(at: path), png)
        try expectEqual(URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent, request.reviewID.uuidString)
        let contents = try FileManager.default.subpathsOfDirectory(atPath: directory.path)
        try expect(contents.contains("review-journal.json"))
        try expect(!contents.contains { $0.contains(".tmp.") })
        let mode = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int
        try expectEqual(mode, 0o700)
    }

    private static func concurrentEnqueue() async throws {
        let journal = ReviewJournal.inMemory()
        let outcomes = await withTaskGroup(of: ReviewJournalEnqueueOutcome.self, returning: [ReviewJournalEnqueueOutcome].self) { group in
            for _ in 0..<24 {
                group.addTask {
                    journal.enqueue(.init(targets: [.init(path: "/review.swift")], idempotencyKey: "shared"), deadlineAt: Date())
                }
            }
            var outcomes: [ReviewJournalEnqueueOutcome] = []
            for await outcome in group { outcomes.append(outcome) }
            return outcomes
        }
        let entries = journal.allEntries()
        try expectEqual(entries.count, 1)
        let entry = try require(entries.first)
        try expectEqual(outcomes.filter { $0 == .created(entry) }.count, 1)
        try expectEqual(outcomes.filter { $0 == .existing(entry) }.count, 23)

        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let disk = ReviewJournal(directory: directory)
        try FileManager.default.removeItem(at: directory)
        try Data("regular file".utf8).write(to: directory)
        try expectEqual(disk.enqueue(entry.request, deadlineAt: nil), .storageFailure)
        try expect(disk.allEntries().isEmpty)
        try expect(disk.entry(forIdempotencyKey: "shared") == nil)
    }

    private static func pruning() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = ReviewJournal(directory: directory)
        let old = ReviewRequest(targets: [.init(path: page)], idempotencyKey: "old")
        let recent = ReviewRequest(targets: old.targets)
        let pending = ReviewRequest(targets: old.targets)
        for request in [old, recent, pending] { _ = journal.enqueue(request, deadlineAt: nil) }
        try expect(journal.saveParkedDraft(.init(draftText: "Keep until pruned"), snapshots: [page: png], for: old.reviewID))
        let expired = try require(journal.recordCompletion(.init(reviewID: old.reviewID, decision: .timedOut), for: old.reviewID))
        let artifact = try require(expired.parkedDraft?.snapshotArtifactPaths[page])
        _ = journal.recordCompletion(.init(reviewID: recent.reviewID, decision: .approved), for: recent.reviewID)
        journal.pruneOldCompleted(keepingMostRecent: 1)
        try expectEqual(Set(journal.allEntries().map(\.reviewID)), [recent.reviewID, pending.reviewID])
        try expect(journal.entry(forIdempotencyKey: "old") == nil)
        try expect(!FileManager.default.fileExists(atPath: URL(fileURLWithPath: artifact).deletingLastPathComponent().path))
        try expectEqual(ReviewJournal(directory: directory).allEntries(), journal.allEntries())
    }

    @MainActor
    private static func idempotency() async throws {
        let env = Environment()
        defer { env.coordinator.shutdown() }
        let review = ReviewRequest(
            targets: [.init(path: "/review.swift")], question: "Ready?", wait: false, timeoutSeconds: 30,
            idempotencyKey: "  once  "
        )
        let first = await env.submit(review)
        let deadline = try require(first.reviewReceipt?.deadlineAt)
        let duplicate = ReviewRequest(
            targets: review.targets, question: review.question, wait: true, timeoutSeconds: 30, idempotencyKey: "once"
        )
        try expectEqual(ReviewJournal.fingerprint(for: duplicate), ReviewJournal.fingerprint(for: review))
        try expectEqual(ReviewJournal.fingerprint(for: duplicate).count, 64)
        var nonWaitingDuplicate = duplicate
        nonWaitingDuplicate.wait = false
        let retry = await env.submit(nonWaitingDuplicate)
        try expectEqual(retry.reviewID, review.reviewID)
        try expectEqual(retry.reviewReceipt?.deadlineAt, deadline)
        try expectEqual(retry.message, "Review already pending")
        try expectEqual(env.coordinator.inbox.items.map(\.id), [review.reviewID])

        let changes: [(inout ReviewRequest) -> Void] = [
            { $0.question = "Different question" }, { $0.targets = [.init(path: "/other.swift")] },
            { $0.actions = [.approve] }, { $0.timeoutSeconds = 31 },
        ]
        for change in changes {
            var changed = nonWaitingDuplicate
            change(&changed)
            let conflict = await env.submit(changed)
            try expect(!conflict.ok)
            try expectEqual(conflict.conflict, true)
            try expectEqual(conflict.reviewID, review.reviewID)
        }
        var sameID = review
        sameID.idempotencyKey = nil
        try expectEqual(await env.submit(sameID).reviewReceipt, first.reviewReceipt)
        sameID.question = "UUID conflict"
        try expectEqual(await env.submit(sameID).conflict, true)
        sameID.idempotencyKey = " \n\t"
        try expectEqual(await env.submit(sameID).ok, false)
        try expectEqual(await env.status(id: review.reviewID).reviewReceipt, first.reviewReceipt)
        try expectEqual(env.coordinator.inbox.items.count, 1)
    }

    @MainActor
    private static func approvalReplay() async throws {
        let env = Environment(enrich: { notes, _, _ in
            notes.map { original in
                var note = original
                note.cropStatus = .uploadFailed
                note.cropError = "Upload unavailable"
                return note
            }
        })
        defer { env.coordinator.shutdown() }
        let review = ReviewRequest(targets: [.init(path: page, mode: .web)], timeoutSeconds: 10, idempotencyKey: "approval")
        let original = Task { await env.submit(review) }
        let session = try await env.session(for: review.reviewID)
        var duplicate = review
        duplicate.reviewID = UUID()
        let retry = Task { await env.submit(duplicate) }
        let statusWaiter = Task { await env.status(id: review.reviewID, wait: true) }
        try await Task.sleep(for: .milliseconds(20))
        try expectEqual(env.coordinator.inbox.items.map(\.id), [review.reviewID])
        session.queue.begin(path: page, anchor: pin)
        session.queue.draftText = "Approve with note"
        session.approveReview()
        let terminal = await original.value
        try expectEqual(await retry.value, terminal)
        try expectEqual(await statusWaiter.value, terminal)
        try expectEqual(terminal.reviewID, review.reviewID)
        try expectEqual(terminal.reviewResult?.decision, .approved)
        try expectEqual(terminal.reviewResult?.failedCropCount, 1)
        let note = try require(terminal.reviewResult?.notes.first)
        try expectEqual(terminal.reviewReceipt?.attachmentStatus, [
            CropAttachmentSummary(noteID: note.id, status: .uploadFailed, error: "Upload unavailable"),
        ])
        try expectEqual(await env.submit(duplicate), terminal)
        try expectEqual(await env.status(id: review.reviewID), terminal)
        try expectEqual(await env.status(key: "approval"), terminal)
        try expectEqual(env.coordinator.inbox.items.count, 0)
        try expectEqual(env.coordinator.warmSummonCount, 1)
    }

    @MainActor
    private static func restartParkedReview() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let review = ReviewRequest(
            targets: [.init(path: "/first.swift"), .init(path: page, mode: .web)],
            timeoutSeconds: 30, idempotencyKey: "restart"
        )
        let first = Environment(journal: ReviewJournal(directory: directory))
        defer { first.coordinator.shutdown() }
        let original = Task { await first.submit(review) }
        let session = try await first.session(for: review.reviewID)
        session.selectCandidate(1)
        try await waitUntil { first.hud.activeSession?.document?.resolvedPath == page }
        let text = "  unfinished\nweb draft  "
        session.begin(.file)
        session.queue.draftText = "Queued before restart"
        try expect(session.queue.commit())
        let note = try require(session.queue.notes.first)
        session.webSnapshot = WebSnapshot(pngData: png, url: URL(string: page)!, viewport: .auto, domIndex: nil)
        session.recordSnapshot(png)
        session.begin(pin)
        session.queue.draftText = text
        let escape = try require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
        try expect(session.handleKey(escape))
        try expect(!first.hud.isVisible)
        let deadline = try require(first.coordinator.inbox.items.first?.deadlineAt)
        first.coordinator.shutdown()
        try expectEqual(await original.value.reviewReceipt?.state, .pending)

        let second = Environment(journal: ReviewJournal(directory: directory), enrich: { notes, document, _ in
            if document.binaryData == png { return notes }
            return []
        })
        defer { second.coordinator.shutdown() }
        try expect(!second.hud.isVisible)
        try expectEqual(second.coordinator.inbox.items.map(\.id), [review.reviewID])
        try expectEqual(second.coordinator.inbox.items.first?.deadlineAt, deadline)
        try expectEqual(second.coordinator.inbox.items.first?.hasParkedDraft, true)
        second.coordinator.openInboxItem(id: review.reviewID)
        let restored = try await second.session(for: review.reviewID)
        try expectEqual(restored.candidateIndex, 1)
        try expectEqual(restored.queue.notes, [note])
        try expectEqual(restored.queue.draftText, text)
        try expectEqual(restored.queue.draft?.anchor, pin)
        try expectEqual(restored.webSnapshot?.pngData, png)

        var duplicate = review
        duplicate.reviewID = UUID()
        let retry = Task { await second.submit(duplicate) }
        try await Task.sleep(for: .milliseconds(20))
        try expectEqual(second.coordinator.inbox.items.map(\.id), [review.reviewID])
        restored.approveReview()
        let terminal = await retry.value
        try expectEqual(terminal.reviewID, review.reviewID)
        try expectEqual(terminal.reviewReceipt?.deadlineAt, deadline)
        try expectEqual(terminal.reviewResult?.decision, .approved)
        try expectEqual(terminal.reviewResult?.notes.first, note)
        try expectEqual(terminal.reviewResult?.notes.count, 2)
        second.coordinator.shutdown()

        let third = Environment(journal: ReviewJournal(directory: directory))
        defer { third.coordinator.shutdown() }
        try expectEqual(await third.submit(duplicate), terminal)
        try expectEqual(await third.status(key: "restart"), terminal)
        try expect(third.coordinator.inbox.items.isEmpty && !third.hud.isVisible)
    }

    @MainActor
    private static func restartActiveDraft() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let review = ReviewRequest(targets: [.init(path: "/review.swift", mode: .file)], wait: false)
        let first = Environment(journal: ReviewJournal(directory: directory))
        defer { first.coordinator.shutdown() }
        _ = await first.submit(review)
        let session = try await first.session(for: review.reviewID)
        try await waitUntil { session.navigation != nil }
        session.navigation?.select(.file(3), extending: false)
        session.begin(.lines(start: 2, end: 2, symbol: nil), row: .file(2))
        session.queue.draftText = "  active draft  "
        first.coordinator.shutdown()

        let second = Environment(journal: ReviewJournal(directory: directory))
        defer { second.coordinator.shutdown() }
        second.coordinator.openInboxItem(id: review.reviewID)
        let restored = try await second.session(for: review.reviewID)
        try await waitUntil { restored.navigation != nil }
        try expectEqual(restored.queue.draftText, "  active draft  ")
        try expectEqual(restored.navigation?.cursor, .file(3))
        try expectEqual(restored.composerRow, .file(2))
    }

    @MainActor
    private static func startupExpiry() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = ReviewJournal(directory: directory)
        let review = ReviewRequest(targets: [.init(path: "/late.swift")])
        let empty = ReviewRequest(targets: review.targets)
        let deadline = Date().addingTimeInterval(-10)
        _ = journal.enqueue(review, deadlineAt: deadline)
        _ = journal.enqueue(empty, deadlineAt: deadline)
        try expect(journal.saveParkedDraft(
            .init(draftPath: "/late.swift", draftAnchor: .file, draftText: "Recover me"), snapshots: [:], for: review.reviewID
        ))

        let env = Environment(journal: ReviewJournal(directory: directory))
        defer { env.coordinator.shutdown() }
        try expect(!env.hud.isVisible)
        try expectEqual(env.coordinator.inbox.items.map(\.id), [review.reviewID])
        let item = try require(env.coordinator.inbox.items.first)
        try expect(item.isExpired && item.hasParkedDraft)
        try expectEqual(item.status, "expired")
        let receipt = await env.status(id: review.reviewID, wait: true)
        try expectEqual(receipt.reviewReceipt?.state, .expired)
        try expectEqual(receipt.reviewReceipt?.deadlineAt, deadline)
        try expectEqual(receipt.reviewResult?.decision, .timedOut)
        try expectEqual(await env.status(id: empty.reviewID).reviewReceipt?.state, .expired)
        env.coordinator.openInboxItem(id: review.reviewID)
        let restored = try await env.session(for: review.reviewID)
        try expect(restored.isReviewExpired)
        try expectEqual(restored.queue.draftText, "Recover me")
        restored.dismissReview()
        try await waitUntil { env.coordinator.inbox.items.isEmpty }
        try expectEqual(await env.status(id: review.reviewID).reviewReceipt?.hasParkedDraft, false)
    }

    @MainActor
    private static func resumedDeadline() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = ReviewJournal(directory: directory)
        let review = ReviewRequest(targets: [.init(path: "/timed.swift")], wait: false, timeoutSeconds: 30)
        let deadline = Date().addingTimeInterval(0.25)
        _ = journal.enqueue(review, deadlineAt: deadline)
        let env = Environment(journal: ReviewJournal(directory: directory))
        defer { env.coordinator.shutdown() }
        try expectEqual(await env.status(id: review.reviewID).reviewReceipt?.deadlineAt, deadline)
        let expired = await env.status(id: review.reviewID, wait: true, timeout: 2)
        try expectEqual(expired.reviewReceipt?.state, .expired)
        try expectEqual(expired.reviewReceipt?.deadlineAt, deadline)
        try expectEqual(expired.reviewResult?.decision, .timedOut)
        try expect(env.coordinator.inbox.items.isEmpty && !env.hud.isVisible)
    }

    @MainActor
    private static func statusTimeout() async throws {
        let env = Environment()
        defer { env.coordinator.shutdown() }
        let review = ReviewRequest(targets: [.init(path: "/poll.swift")], timeoutSeconds: 10)
        let original = Task { await env.submit(review) }
        let session = try await env.session(for: review.reviewID)
        let before = await env.status(id: review.reviewID)
        let polled = await env.status(id: review.reviewID, wait: true, timeout: 0.02)
        try expectEqual(polled, before)
        try expectEqual(polled.reviewReceipt?.state, .pending)
        try expectEqual(await env.status(id: UUID()), IPCResponse(ok: false, message: "Review not found."))
        session.approveReview()
        try expectEqual(await original.value.reviewResult?.decision, .approved)
    }

    private static func require<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) throws -> T {
        guard let value else { throw AssertionFailure(message: "Expected a value", file: file, line: line) }
        return value
    }

    @MainActor
    private static func waitUntil(_ predicate: () -> Bool, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try expect(predicate(), "Timed out waiting for HUD state", line: line)
    }

    @MainActor
    private struct Environment {
        let hud: HUDWindowController
        let coordinator: AppCoordinator

        init(
            journal: ReviewJournal = .inMemory(),
            enrich: @escaping @Sendable ([SteeringNote], LoadedDocument, GlanceTarget) async -> [SteeringNote] = { notes, _, _ in notes }
        ) {
            _ = NSApplication.shared
            hud = HUDWindowController()
            coordinator = AppCoordinator(
                source: Source(), hud: hud, injector: UnusedInjector(),
                defaults: UserDefaults(suiteName: "JournalReceiptTests.\(UUID())")!,
                journal: journal, anchor: { nil }, enrichNotes: enrich
            )
        }

        func submit(_ review: ReviewRequest) async -> IPCResponse {
            await coordinator.handle(.init(command: .review, review: review))
        }

        func status(id: UUID? = nil, key: String? = nil, wait: Bool? = nil, timeout: Double? = nil) async -> IPCResponse {
            await coordinator.handle(.init(command: .reviewStatus, reviewID: id, idempotencyKey: key, wait: wait, timeoutSeconds: timeout))
        }

        func session(for id: UUID) async throws -> HUDSession {
            try await waitUntil { hud.activeSession?.review?.reviewID == id }
            return try require(hud.activeSession)
        }
    }

    private struct Source: RemoteSource {
        let kind: TransportKind = .local
        func canHandle(target: GlanceTarget) -> Bool { true }
        func fetch(target: GlanceTarget) async throws -> LoadedDocument {
            let path = target.path ?? "/review.swift"
            let content: ContentKind = target.mode == .web ? .webURL(URL(string: path)!) : .code(language: "swift")
            return LoadedDocument(
                target: target, displayPath: path, resolvedPath: path, kind: content,
                textContent: "let x = 1\nlet y = 2\nlet z = 3\n", transportUsed: kind
            )
        }
    }

    private struct UnusedInjector: SteeringInjectorProtocol {
        func inject(notes: [SteeringNote], target: GlanceTarget, autoEnter: Bool) async throws -> InjectionResult {
            throw AssertionFailure(message: "Unexpected Rex delivery", file: #filePath, line: #line)
        }
    }

    private static func calloutFingerprintAndMultiInstanceLock() throws {
        // P0-1: Freshly generated AgentCallout UUIDs on identical retries must match (no conflict!).
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = ReviewJournal(directory: directory)
        let callout1 = AgentCallout(path: "/a.swift", startLine: 10, endLine: 15, message: "Check bounds", severity: .warning)
        let callout2 = AgentCallout(path: "/a.swift", startLine: 10, endLine: 15, message: "Check bounds", severity: .warning)
        try expect(callout1.id != callout2.id)
        let req1 = ReviewRequest(targets: [.init(path: "/a.swift", callouts: [callout1])], wait: false, idempotencyKey: "k-callout")
        let req2 = ReviewRequest(targets: [.init(path: "/a.swift", callouts: [callout2])], wait: false, idempotencyKey: "k-callout")
        guard case let .created(created) = journal.enqueue(req1, deadlineAt: nil) else {
            throw AssertionFailure(message: "Expected .created for first callout enqueue", file: #filePath, line: #line)
        }
        guard case let .existing(existing) = journal.enqueue(req2, deadlineAt: nil) else {
            throw AssertionFailure(message: "Expected .existing for identical callout retry", file: #filePath, line: #line)
        }
        try expectEqual(existing.reviewID, created.reviewID)

        // Changing callout content MUST still conflict.
        let changed = AgentCallout(path: "/a.swift", startLine: 10, endLine: 16, message: "Check bounds", severity: .warning)
        let req3 = ReviewRequest(targets: [.init(path: "/a.swift", callouts: [changed])], wait: false, idempotencyKey: "k-callout")
        guard case .conflict = journal.enqueue(req3, deadlineAt: nil) else {
            throw AssertionFailure(message: "Expected .conflict when callout range changes", file: #filePath, line: #line)
        }

        // P1-6: Two simultaneous ReviewJournal instances on the same directory must NOT overwrite each other.
        let dir2 = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir2) }
        let j1 = ReviewJournal(directory: dir2)
        let j2 = ReviewJournal(directory: dir2)
        let r1 = ReviewRequest(targets: [.init(path: "/one.swift")], wait: false, idempotencyKey: "one")
        let r2 = ReviewRequest(targets: [.init(path: "/two.swift")], wait: false, idempotencyKey: "two")
        guard case .created = j1.enqueue(r1, deadlineAt: nil),
              case .created = j2.enqueue(r2, deadlineAt: nil) else {
            throw AssertionFailure(message: "Expected both enqueues to succeed", file: #filePath, line: #line)
        }
        let fresh = ReviewJournal(directory: dir2)
        try expect(fresh.entry(forIdempotencyKey: "one") != nil, "Entry 'one' was overwritten by second journal instance")
        try expect(fresh.entry(forIdempotencyKey: "two") != nil, "Entry 'two' missing from fresh journal")
    }

    private static func artifactBoundaryAndOrphanCleanup() throws {
        // P1-8 & P2-10: Pre-existing 0755 dir tightened to 0700, symlink/cross-review blocked, orphans swept on init.
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let j = ReviewJournal(directory: directory)
        let rA = ReviewRequest(targets: [.init(path: "/a.png")], wait: false)
        let rB = ReviewRequest(targets: [.init(path: "/b.png")], wait: false)
        _ = j.enqueue(rA, deadlineAt: nil)
        _ = j.enqueue(rB, deadlineAt: nil)
        try expect(j.saveParkedDraft(.init(draftText: "a"), snapshots: ["/a.png": png], for: rA.reviewID))

        // Directory tightened to 0700.
        let attrs = try FileManager.default.attributesOfItem(atPath: directory.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
        try expectEqual(perms & 0o777, 0o700)

        let savedPath = try require(j.entry(for: rA.reviewID)?.parkedDraft?.snapshotArtifactPaths["/a.png"])
        try expectEqual(j.loadSnapshotData(at: savedPath, for: rA.reviewID), png)
        // Cross-review read must be rejected.
        try expectEqual(j.loadSnapshotData(at: savedPath, for: rB.reviewID), nil)
        // Symlink inside artifact folder pointing outside must be rejected.
        let outside = directory.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: outside)
        let symlink = URL(fileURLWithPath: savedPath).deletingLastPathComponent().appendingPathComponent("evil.png")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: outside)
        try expectEqual(j.loadSnapshotData(at: symlink.path, for: rA.reviewID), nil)

        // Orphan temp file and orphan artifact folder swept on fresh init.
        let orphanTmp = directory.appendingPathComponent("review-journal.json.tmp.\(UUID().uuidString)")
        try Data("partial".utf8).write(to: orphanTmp)
        let orphanFolder = directory.appendingPathComponent("artifacts").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: orphanFolder, withIntermediateDirectories: true)
        _ = ReviewJournal(directory: directory)
        try expect(!FileManager.default.fileExists(atPath: orphanTmp.path), "Expected orphan tmp file to be swept")
        try expect(!FileManager.default.fileExists(atPath: orphanFolder.path), "Expected orphan artifact folder to be swept")
    }

    @MainActor
    private static func writeAheadApprovalAndStorageFailure() async throws {
        // P0-2: Graceful shutdown while crop enrichment is suspended still persists `.approved` on disk!
        let dir1 = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir1) }
        let gate = EnrichmentGate()
        let env1 = Environment(journal: ReviewJournal(directory: dir1)) { notes, _, _ in
            await gate.wait()
            return notes
        }
        let review = ReviewRequest(targets: [.init(path: "/gate.swift")], timeoutSeconds: 30, idempotencyKey: "k-gate")
        let pending = Task { await env1.submit(review) }
        let s1 = try await env1.session(for: review.reviewID)
        s1.begin(.file)
        s1.queue.draftText = "Approved with note"
        s1.approveReview()
        try await gate.waitUntilEntered()
        env1.coordinator.shutdown()
        await gate.release()
        _ = await pending.value

        let env2 = Environment(journal: ReviewJournal(directory: dir1))
        defer { env2.coordinator.shutdown() }
        let recovered = await env2.status(key: "k-gate")
        try expectEqual(recovered.reviewReceipt?.state, .completed)
        try expectEqual(recovered.reviewResult?.decision, .approved)
        try expect(env2.coordinator.inbox.items.isEmpty, "Already-approved review must not reopen as pending")

        // P1-3: Unwritable journal directory on Approve keeps review pending & in inbox so retry succeeds once writable!
        let dir2 = temporaryDirectory()
        let backup = temporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: dir2)
            try? FileManager.default.removeItem(at: backup)
        }
        let env3 = Environment(journal: ReviewJournal(directory: dir2))
        defer { env3.coordinator.shutdown() }
        let r3 = ReviewRequest(targets: [.init(path: "/unwritable.swift")], timeoutSeconds: 30, idempotencyKey: "k-unwritable")
        let wait3 = Task { await env3.submit(r3) }
        let s3 = try await env3.session(for: r3.reviewID)
        // Temporarily replace directory with a regular file to force write failure.
        try FileManager.default.moveItem(at: dir2, to: backup)
        try Data("blocker".utf8).write(to: dir2)
        s3.approveReview()
        // Wait briefly and verify inbox still retains the review!
        try await Task.sleep(for: .milliseconds(30))
        try expectEqual(env3.coordinator.inbox.items.map(\.id), [r3.reviewID])
        // Restore writable directory and re-open to approve cleanly.
        try FileManager.default.removeItem(at: dir2)
        try FileManager.default.moveItem(at: backup, to: dir2)
        env3.coordinator.openInboxItem(id: r3.reviewID)
        let s3Retry = try await env3.session(for: r3.reviewID)
        s3Retry.approveReview()
        let final3 = await wait3.value
        try expectEqual(final3.reviewResult?.decision, .approved)
    }

    @MainActor
    private static func redirectedWebCropAndNoteEditAcrossRestart() async throws {
        // P1-4 & P1-5: Visual note on redirected web URL + switching to code candidate + editing queued note across restart.
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let review = ReviewRequest(
            targets: [
                .init(path: "/code.swift", mode: .file),
                .init(path: page, mode: .web)
            ],
            timeoutSeconds: 30,
            idempotencyKey: "k-redirect-edit"
        )
        let env1 = Environment(journal: ReviewJournal(directory: directory))
        let wait1 = Task { await env1.submit(review) }
        let s1 = try await env1.session(for: review.reviewID)
        // Queue a note on code, then open it for editing -> change draft to "edited".
        s1.begin(.file)
        s1.queue.draftText = "original"
        s1.queue.commit()
        let origNote = try require(s1.queue.notes.first)

        // Switch to web candidate, capture snapshot under redirected URL, queue visual pin note.
        s1.selectCandidate(1)
        try await waitUntil { s1.document?.resolvedPath == page }
        let redirected = URL(string: "https://example.test/redirected")!
        s1.webSnapshot = WebSnapshot(pngData: png, url: redirected, viewport: .auto, domIndex: nil)
        s1.recordSnapshot(png)
        s1.annotateImage(pin)
        s1.queue.draftText = "Check button"
        s1.queue.commit()

        // Switch back to code candidate and start editing `origNote` -> change to "edited", then shutdown!
        s1.selectCandidate(0)
        try await waitUntil { s1.document?.resolvedPath == "/code.swift" }
        s1.edit(origNote)
        s1.queue.draftText = "edited"
        env1.coordinator.shutdown()
        _ = await wait1.value

        // Restart coordinator #2 and track what image bytes enrichNotes receives for the visual note!
        let sawWebPNG = EnrichmentProbe()
        let env2 = Environment(journal: ReviewJournal(directory: directory)) { notes, document, _ in
            if notes.contains(where: { $0.anchor == pin }), document.binaryData == png {
                await sawWebPNG.markSeen()
            }
            return notes
        }
        defer { env2.coordinator.shutdown() }
        env2.coordinator.openInboxItem(id: review.reviewID)
        let s2 = try await env2.session(for: review.reviewID)
        try expectEqual(s2.candidateIndex, 0)
        try expectEqual(s2.queue.draftText, "edited")
        s2.approveReview()
        let receipt = await env2.status(key: "k-redirect-edit", wait: true)
        let noteTexts = receipt.reviewResult?.notes.map(\.note) ?? []
        try expectEqual(noteTexts.count, 2)
        try expect(noteTexts.contains("edited") && !noteTexts.contains("original"),
                   "Edited note duplicated after restart: \(noteTexts)")
        try expect(noteTexts.contains("Check button"), "Missing visual note: \(noteTexts)")
        let didSeeWebPNG = await sawWebPNG.seen
        try expect(didSeeWebPNG, "Redirected web note lost its snapshot PNG bytes across restart")
    }

    private static func peerDisconnectDetachesWaiter() async throws {
        // P1-7: Client disconnect cancels server handler & closes fd without cancelling the pending review.
        let socketDir = "/tmp/glance-s8-disc-\(UUID())"
        let socketPath = socketDir + "/hud.sock"
        let cancelled = EnrichmentProbe()
        let started = EnrichmentGate()
        let server = UnixSocketServer(path: socketPath) { _ in
            await started.markEntered()
            return await withTaskCancellationHandler {
                do { try await Task.sleep(for: .seconds(10)) } catch {}
                return IPCResponse(ok: true, message: "done")
            } onCancel: {
                Task { await cancelled.markSeen() }
            }
        }
        defer {
            server.stop()
            try? FileManager.default.removeItem(atPath: socketDir)
        }
        try server.start()

        // Connect raw AF_UNIX client, send request, wait until handler starts, then close client fd!
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try expect(fd >= 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = socketPath.utf8CString
        withUnsafeMutableBytes(of: &addr.sun_path) { dest in
            bytes.withUnsafeBytes { dest.copyBytes(from: $0) }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.offset(of: \.sun_path)! + bytes.count)
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, len) }
        }
        try expectEqual(connected, 0)
        var payload = try JSONEncoder().encode(IPCRequest(command: .ping))
        payload.append(10)
        _ = payload.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        try await started.waitUntilEntered()
        Darwin.close(fd)

        let deadline = ContinuousClock.now + .seconds(2)
        while await !cancelled.seen, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let wasCancelled = await cancelled.seen
        try expect(wasCancelled, "Peer disconnect did not cancel waiting socket handler")
    }

    private actor EnrichmentGate {
        private var entered = false
        private var enteredWaiter: CheckedContinuation<Void, Never>?
        private var releaseWaiter: CheckedContinuation<Void, Never>?
        private var released = false

        func markEntered() {
            entered = true
            enteredWaiter?.resume()
            enteredWaiter = nil
        }

        func wait() async {
            markEntered()
            if released { return }
            await withCheckedContinuation { releaseWaiter = $0 }
        }

        func waitUntilEntered() async throws {
            if entered { return }
            await withCheckedContinuation { enteredWaiter = $0 }
        }

        func release() {
            released = true
            releaseWaiter?.resume()
            releaseWaiter = nil
        }
    }

    private actor EnrichmentProbe {
        private(set) var seen = false
        func markSeen() { seen = true }
    }
}
