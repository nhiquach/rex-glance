import Foundation
import GlanceCore

#if DEBUG
@testable import HUDUI
import os
#endif

enum DeltaHUDTests {
    static func register(_ runner: TestRunner) {
        #if DEBUG
        runner.test("delta HUD", "Scope toggles preserve cursor and search and survive candidate changes and reload") {
            try await scopeToggle()
        }
        runner.test("delta HUD", "Unchanged files open in file view and new reviews honor their preferred scope") {
            try await unchangedAndNewReview()
        }
        runner.test("delta HUD", "Candidate tags and delta hunks update on a presented document") {
            try await liveFollowUp()
        }
        runner.test("delta HUD", "Prior notes match resolved lines and ambiguous choices expand folds") {
            try await priorAnchors()
        }
        runner.test("delta HUD", "Clean approval validates once and submits queued notes and the draft") {
            try await cleanApproval()
        }
        runner.test("delta HUD", "Drift keeps the review open with notes and draft intact until reload") {
            try await driftedApproval()
        }
        runner.test("delta HUD", "Unreachable validation preserves the review and supports retry") {
            try await retryApproval()
        }
        runner.test("delta HUD", "Lifecycle transitions cancel outstanding approval validation") {
            try await cancelledApproval()
        }
        runner.test("delta HUD", "Window controller forwards validation and follow-up updates to the right review") {
            try await windowController()
        }
        runner.test("delta HUD", "File prior notes surface, stale ambiguous picks invalidate, and Approve gates on load") {
            try await filePriorNotesAndLoadingGate()
        }
        #endif
    }

    #if DEBUG
    private static let path = "/project/main.swift"
    private static let delta = replacement(at: 4, previous: "let parentVersion = 4")
    private static let full = [
        replacement(at: 2, previous: "let original = 2"),
        replacement(at: 4, previous: "let original = 4")
    ]

    @MainActor
    private static func scopeToggle() async throws {
        let document = fixture()
        let session = HUDSession()
        session.review = ReviewContext(reviewID: UUID(), followUp: followUp())
        session.present(document)
        try await waitUntil { session.navigation != nil }
        try expect(session.showDeltaOnly)
        try expect(session.navigation?.isDiff == true)
        try expectEqual(session.navigation?.hunks, [delta])
        try expectEqual(session.deletedCode[.change(hunk: 0, offset: 0)]?.string, "let parentVersion = 4")

        session.openSearch()
        session.updateSearchQuery("value4")
        try expectEqual(session.searchMatches.first?.rowID, .change(hunk: 0, offset: 1))
        session.jumpToPriorNote(resolution(.exact, original: 20...20, resolved: 20...20))
        try expectEqual(cursorLine(in: session), 20)

        session.toggleDeltaScope()
        try expect(!session.showDeltaOnly)
        try expectEqual(session.navigation?.hunks, full)
        try expectEqual(session.deletedCode[.change(hunk: 0, offset: 0)]?.string, "let original = 2")
        try expectEqual(cursorLine(in: session), 20)
        try expectEqual(session.searchMatches.first?.rowID, .change(hunk: 1, offset: 1))
        session.toggleDeltaScope()
        try expectEqual(session.navigation?.hunks, [delta])
        try expectEqual(cursorLine(in: session), 20)
        try expectEqual(session.searchMatches.first?.rowID, .change(hunk: 0, offset: 1))

        session.toggleDeltaScope()
        let second = fixture(path: "/project/another.swift")
        session.load("Loading another candidate")
        session.present(second)
        try await waitUntil { session.navigation != nil }
        try expectEqual(session.navigation?.hunks, full)
        var reloaded = second
        reloaded.diffHunks = [full[1]]
        session.applyReloadedDocument(reloaded)
        try await waitUntil { session.navigation?.hunks == reloaded.diffHunks }
        try expect(!session.showDeltaOnly)
    }

    @MainActor
    private static func unchangedAndNewReview() async throws {
        let session = HUDSession()
        var document = fixture()
        document.kind = .markdown
        session.review = ReviewContext(reviewID: UUID(), followUp: FollowUpReviewContext(parentReviewID: UUID()))
        session.present(document)
        try await waitUntil { session.navigation != nil }
        try expectEqual(session.activeDeltaHunks, [])
        try expectEqual(session.navigation?.hunks, [])
        try expect(session.navigation?.isDiff == false)
        try expect(!session.showsPreview)
        session.toggleDeltaScope()
        try expectEqual(session.navigation?.hunks, full)
        session.toggleDeltaScope()
        try expect(session.navigation?.isDiff == false)

        var followUp = followUp()
        followUp.defaultToDelta = false
        session.review = ReviewContext(reviewID: UUID(), followUp: followUp)
        session.present(document)
        try await waitUntil { session.navigation != nil }
        try expect(!session.showDeltaOnly)
        try expectEqual(session.navigation?.hunks, full)
    }

    @MainActor
    private static func liveFollowUp() async throws {
        let candidates = [path, "/project/side.swift", "/project/new.swift", "/project/same.swift"].map {
            ExtractedCandidate(rawPath: $0, resolvedPath: $0)
        }
        let tags: [DeltaCandidateTag] = [.requestedFix, .incidentalEdit, .newFile, .unchangedSinceParent]
        var context = followUp()
        context.candidateTags = Dictionary(uniqueKeysWithValues: zip(candidates.map(\.resolvedPath), tags))
        let session = HUDSession()
        session.review = ReviewContext(reviewID: UUID(), followUp: context)
        session.present(fixture(candidates: candidates))
        try await waitUntil { session.navigation != nil }
        try expectEqual(candidates.map(session.candidateDeltaTag(for:)), tags.map(Optional.some))
        session.jumpToPriorNote(resolution(.moved, original: 14...14, resolved: 20...20))

        context.candidateTags[candidates[1].resolvedPath] = .requestedFix
        context.deltaHunksByPath[path] = [full[0]]
        session.updateFollowUp(context)
        try expectEqual(session.candidateDeltaTag(for: candidates[1]), .requestedFix)
        try expectEqual(session.navigation?.hunks, [full[0]])
        try expectEqual(cursorLine(in: session), 20)

        session.toggleDeltaScope()
        context.deltaHunksByPath[path] = []
        session.updateFollowUp(context)
        try expectEqual(session.navigation?.hunks, full)
        session.toggleDeltaScope()
        try expect(session.navigation?.isDiff == false)
        try expectEqual(cursorLine(in: session), 20)
        session.updateFollowUp(nil)
        try expect(!session.isFollowUpReview)
        try expectEqual(session.candidateDeltaTag(for: candidates[1]), nil)
        try expectEqual(session.navigation?.hunks, full)
    }

    @MainActor
    private static func priorAnchors() async throws {
        let exact = resolution(.exact, original: 4...4, resolved: 4...4)
        let moved = resolution(.moved, original: 14...15, resolved: 12...13)
        let deleted = resolution(.deleted, original: 10...10)
        let ambiguous = resolution(.ambiguous, original: 7...8, candidates: [16, 22])
        var context = followUp()
        context.priorNotesByPath[path] = [exact, moved, deleted, ambiguous]
        let session = HUDSession()
        session.review = ReviewContext(reviewID: UUID(), followUp: context)
        session.present(fixture())
        try await waitUntil { session.navigation != nil }

        try expectEqual(session.priorNotes(atNewLine: 4), [exact])
        try expectEqual(session.priorNotes(atNewLine: 12), [moved])
        try expectEqual(session.priorNotes(atNewLine: 13), [])
        try expectEqual(session.priorNotes(atNewLine: 14), [])
        try expectEqual(session.unresolvedPriorNotes, [deleted, ambiguous])
        try expectEqual(session.priorNotes(atNewLine: 22), [])
        try expect(session.navigation?.rows.contains { $0.line?.newLineNumber == 22 } == false)

        session.selectAmbiguousPriorAnchor(noteID: ambiguous.id, startLine: 21)
        try expectEqual(session.unresolvedPriorNotes, [deleted, ambiguous])
        let request = session.scrollRequest
        session.selectAmbiguousPriorAnchor(noteID: ambiguous.id, startLine: 22)
        try expectEqual(session.unresolvedPriorNotes, [deleted])
        let selected = session.priorNotes(atNewLine: 22)
        try expectEqual(selected.map(\.id), [ambiguous.id])
        try expectEqual(selected.first?.resolvedEndLine, 23)
        try expectEqual(cursorLine(in: session), 22)
        try expectEqual(session.scrollRequest, request + 1)
        try expect(!session.showsPreview)

        session.jumpToPriorNote(moved)
        try expectEqual(cursorLine(in: session), 12)
        session.review = ReviewContext(reviewID: UUID(), followUp: context)
        try expectEqual(session.resolvedAmbiguousAnchors, [:])
        try expectEqual(session.unresolvedPriorNotes, [deleted, ambiguous])
    }

    @MainActor
    private static func cleanApproval() async throws {
        let session = HUDSession()
        let reviewID = UUID()
        session.review = ReviewContext(reviewID: reviewID)
        let completions = try prepareApproval(in: session)
        let gate = ValidationGate()
        session.onValidateApprove = gate.validate
        session.approveReview()
        session.approveReview()
        try expect(session.isValidatingApproval)
        try await waitUntil { gate.pending != nil }
        defer { gate.release(.clean) }
        session.approveReview()
        try expectEqual(gate.calls, [reviewID])
        try expectEqual(completions.withLock { $0.count }, 0)
        gate.release(.clean)
        try await waitUntil { !session.isValidatingApproval }
        let results = completions.withLock { $0 }
        try expectEqual(results.map(\.decision), [.approved])
        try expectEqual(results.first?.notes.map(\.note), ["Queued note", "Open draft"])
        try expectEqual(session.queue.notes, [])
        try expectEqual(session.queue.draft, nil)
        try expect(session.onCompleteReview == nil)
    }

    @MainActor
    private static func driftedApproval() async throws {
        let session = HUDSession()
        session.review = ReviewContext(reviewID: UUID())
        let completions = try prepareApproval(in: session)
        var closes = 0
        session.close = { closes += 1 }
        session.onValidateApprove = { _ in
            .drifted(changedPaths: [path], addedPaths: ["/project/new.swift"], deletedPaths: ["/project/old.swift"])
        }

        session.approveReview()
        try await waitUntil { !session.isValidatingApproval }
        let notice = session.approvalBlockNotice
        try expectEqual(notice, .drifted(changedPaths: [path], addedPaths: ["/project/new.swift"],
                                       deletedPaths: ["/project/old.swift"]))
        try expectEqual(notice?.title, "File changed — Reload (⌘R)")
        try expectEqual(notice?.detail, "Changed (1) · main.swift\nAdded (1) · new.swift\nDeleted (1) · old.swift")
        try expectEqual(completions.withLock { $0.count }, 0)
        try expectEqual(closes, 0)
        try expect(session.onCompleteReview != nil)
        try expectEqual(session.queue.notes.map(\.note), ["Queued note"])
        try expectEqual(session.queue.draftText, "Open draft")
        session.applyReloadedDocument(fixture())
        try expectEqual(session.approvalBlockNotice, nil)
        try expectEqual(session.queue.draftText, "Open draft")
    }

    @MainActor
    private static func retryApproval() async throws {
        let session = HUDSession()
        session.review = ReviewContext(reviewID: UUID())
        let completions = try prepareApproval(in: session)
        session.onValidateApprove = { _ in .unreachable(detail: "Connection closed") }
        session.approveReview()
        try await waitUntil { !session.isValidatingApproval }
        try expectEqual(session.approvalBlockNotice, .unreachable(detail: "Connection closed"))
        try expectEqual(session.approvalBlockNotice?.title, "Host unreachable — Retry Approve")
        try expectEqual(session.approvalBlockNotice?.detail, "Connection closed")
        try expectEqual(completions.withLock { $0.count }, 0)
        try expectEqual(session.queue.notes.map(\.note), ["Queued note"])
        try expectEqual(session.queue.draftText, "Open draft")

        session.onValidateApprove = { _ in .clean }
        session.approveReview()
        try expectEqual(session.approvalBlockNotice, nil)
        try await waitUntil { !session.isValidatingApproval }
        try expectEqual(completions.withLock { $0.map(\.decision) }, [.approved])
    }

    @MainActor
    private static func cancelledApproval() async throws {
        let transitions: [(HUDSession) -> Void] = [
            { $0.parkReview() },
            { $0.dismissReview() },
            { $0.applyReloadedDocument(fixture()) },
            { $0.present(fixture()) },
            { $0.load("Loading another candidate") },
            { $0.review = ReviewContext(reviewID: UUID()) }
        ]
        for (index, transition) in transitions.enumerated() {
            let session = HUDSession()
            session.review = ReviewContext(reviewID: UUID())
            let completions = try prepareApproval(in: session)
            let gate = ValidationGate()
            session.onValidateApprove = gate.validate
            session.approveReview()
            try await waitUntil { gate.pending != nil }
            defer { gate.release(.clean) }

            transition(session)
            try expect(!session.isValidatingApproval, "Transition \(index) left validation pending")
            gate.release(.clean)
            try await waitUntil { gate.finished }
            try expect(gate.wasCancelled, "Transition \(index) did not cancel validation")
            let expected: [ReviewDecision] = index == 1 ? [.dismissed] : []
            try expectEqual(completions.withLock { $0.map(\.decision) }, expected)
            try expectEqual(session.approvalBlockNotice, nil)
        }
    }

    @MainActor
    private static func windowController() async throws {
        let controller = HUDWindowController()
        let hud: any HUDPresenting = controller
        let review = ReviewContext(reviewID: UUID(), followUp: followUp())
        let document = fixture()
        var observedIDs: [UUID] = []
        hud.onValidateApprove = { id in
            observedIDs.append(id)
            return .unreachable(detail: "Retry")
        }
        hud.presentReview(document: document, review: review, anchorFrame: nil,
                          onSelectCandidate: { _ in }, onCompleteReview: { _, _ in })
        defer { controller.clearParkedState(for: review.reviewID) }
        guard let session = controller.activeSession else {
            throw AssertionFailure(message: "Expected an active review", file: #filePath, line: #line)
        }
        try await waitUntil { session.navigation != nil }
        session.approveReview()
        try await waitUntil { !session.isValidatingApproval }
        try expectEqual(observedIDs, [review.reviewID])
        try expectEqual(session.approvalBlockNotice, .unreachable(detail: "Retry"))
        try expect(controller.activeSession === session)

        var updated = followUp()
        updated.deltaHunksByPath[path] = [full[0]]
        hud.updateFollowUpContext(updated, for: UUID())
        try expectEqual(session.navigation?.hunks, [delta])
        hud.updateFollowUpContext(updated, for: review.reviewID)
        try expectEqual(session.navigation?.hunks, [full[0]])

        let gate = ValidationGate()
        hud.onValidateApprove = gate.validate
        session.approveReview()
        try await waitUntil { gate.pending != nil }
        defer { gate.release(.clean) }
        try expect(controller.parkActiveReview())
        try expect(!session.isValidatingApproval)
        gate.release(.clean)
        try await waitUntil { gate.finished }
        try expect(gate.wasCancelled)
        try expect(session.onCompleteReview != nil)
        try expect(controller.hasParkedState(for: review.reviewID))
        updated.deltaHunksByPath[path] = []
        hud.updateFollowUpContext(updated, for: review.reviewID)
        try expectEqual(session.navigation?.hunks, [])

        var resumedReview = review
        resumedReview.followUp = updated
        hud.presentReview(document: document, review: resumedReview, anchorFrame: nil,
                          onSelectCandidate: { _ in }, onCompleteReview: { _, _ in })
        try expect(controller.activeSession === session)
        let completions = try prepareApproval(in: session)
        hud.onValidateApprove = nil
        session.approveReview()
        try expectEqual(completions.withLock { $0.map(\.decision) }, [.approved])
        try expect(controller.activeSession == nil)
    }

    @MainActor
    private static func filePriorNotesAndLoadingGate() async throws {
        let session = HUDSession()
        let fileNote = SteeringNote(path: path, anchor: .file, note: "Add module doc")
        let fileRes = PriorNoteResolution(note: fileNote, kind: .exact)
        let ambiguous = resolution(.ambiguous, original: 2...2, candidates: [4, 14])
        var follow = followUp()
        follow.priorNotesByPath[path] = [fileRes, ambiguous]
        session.review = ReviewContext(reviewID: UUID(), followUp: follow)
        let secondPath = "/project/second.swift"
        let doc = fixture(candidates: [
            ExtractedCandidate(rawPath: path, resolvedPath: path, sourceHint: "test"),
            ExtractedCandidate(rawPath: secondPath, resolvedPath: secondPath, sourceHint: "test")
        ])
        session.present(doc)
        try await waitUntil { session.navigation != nil }
        try expectEqual(session.fileLevelPriorNotes.map(\.id), [fileRes.id])

        // Pick line 14, then update followUp so candidateStartLines shifts to [6, 18] -> stale pick must invalidate!
        session.selectAmbiguousPriorAnchor(noteID: ambiguous.id, startLine: 14)
        try expectEqual(session.unresolvedPriorNotes.count, 0)
        var shifted = ambiguous
        shifted.candidateStartLines = [6, 18]
        follow.priorNotesByPath[path] = [fileRes, shifted]
        session.updateFollowUp(follow)
        try expectEqual(session.unresolvedPriorNotes.map(\.id), [ambiguous.id])
        try expect(session.priorNotes(atNewLine: 14).isEmpty)

        // Multi-file drift: reloading secondPath must preserve drifted notice for path
        session.approvalBlockNotice = .drifted(changedPaths: [path, secondPath], addedPaths: [], deletedPaths: [])
        session.applyReloadedDocument(fixture(path: secondPath, candidates: doc.candidates))
        try expectEqual(session.approvalBlockNotice, .drifted(changedPaths: [path], addedPaths: [], deletedPaths: []))

        // Approve must be blocked while replacement candidate is loading or in error state
        let completions = try prepareApproval(in: session)
        session.onSelect = { _ in }
        session.selectCandidate(0)
        try expect(!session.canApproveReview)
        session.approveReview()
        try expectEqual(completions.withLock { $0.count }, 0)
        session.fail("Load failed")
        try expect(!session.canApproveReview)
        session.approveReview()
        try expectEqual(completions.withLock { $0.count }, 0)
    }

    private struct Completion: Sendable {
        var decision: ReviewDecision
        var notes: [SteeringNote]
    }

    @MainActor
    private final class ValidationGate {
        private(set) var calls: [UUID] = []
        private(set) var pending: CheckedContinuation<ApprovalValidationResult, Never>?
        private(set) var finished = false
        private(set) var wasCancelled = false

        func validate(_ id: UUID) async -> ApprovalValidationResult {
            calls.append(id)
            let result = await withCheckedContinuation { pending = $0 }
            wasCancelled = Task.isCancelled
            finished = true
            return result
        }

        func release(_ result: ApprovalValidationResult) {
            pending?.resume(returning: result)
            pending = nil
        }
    }

    @MainActor
    private static func prepareApproval(in session: HUDSession) throws -> OSAllocatedUnfairLock<[Completion]> {
        let completions = OSAllocatedUnfairLock(initialState: [Completion]())
        session.onCompleteReview = { decision, notes in
            completions.withLock { $0.append(Completion(decision: decision, notes: notes)) }
        }
        session.queue.begin(path: path, anchor: .file)
        session.queue.draftText = "Queued note"
        try expect(session.queue.commit())
        session.queue.begin(path: path, anchor: .file)
        session.queue.draftText = "Open draft"
        return completions
    }

    @MainActor
    private static func cursorLine(in session: HUDSession) -> Int? {
        session.navigation?.rows.first { $0.id == session.navigation?.cursor }?.line?.newLineNumber
    }

    @MainActor
    private static func waitUntil(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(3))
        }
        try expect(ready(), "Timed out waiting for the HUD state")
    }

    private static func followUp() -> FollowUpReviewContext {
        FollowUpReviewContext(parentReviewID: UUID(), deltaHunksByPath: [path: [delta]])
    }

    private static func fixture(path: String = Self.path, candidates: [ExtractedCandidate] = []) -> LoadedDocument {
        LoadedDocument(target: GlanceTarget(path: path), displayPath: path, resolvedPath: path,
                       kind: .code(language: "swift"),
                       textContent: (1...24).map { "let value\($0) = \($0)" }.joined(separator: "\n"),
                       diffHunks: full, candidates: candidates, transportUsed: .local)
    }

    private static func replacement(at line: Int, previous: String) -> DiffHunk {
        DiffHunk(oldStart: line, oldCount: 1, newStart: line, newCount: 1, lines: [
            DiffLine(kind: .deletion, oldLineNumber: line, newLineNumber: nil, text: previous),
            DiffLine(kind: .addition, oldLineNumber: nil, newLineNumber: line, text: "let value\(line) = \(line)")
        ])
    }

    private static func resolution(
        _ kind: PriorAnchorMatchKind,
        original: ClosedRange<Int>,
        resolved: ClosedRange<Int>? = nil,
        candidates: [Int] = []
    ) -> PriorNoteResolution {
        let note = SteeringNote(path: path, anchor: .lines(start: original.lowerBound, end: original.upperBound, symbol: nil),
                                note: "\(kind.rawValue) prior comment")
        return PriorNoteResolution(note: note, originalAnchorLines: ["Original anchor"], kind: kind,
                                   resolvedStartLine: resolved?.lowerBound, resolvedEndLine: resolved?.upperBound,
                                   candidateStartLines: candidates)
    }
    #endif
}
