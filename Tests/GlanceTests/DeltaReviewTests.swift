import AppCore
import AppKit
import Foundation
import GlanceCore
@testable import HUDUI
@testable import RemoteTransport

enum DeltaReviewTests {
    static func register(_ runner: TestRunner) {
        runner.test("delta review", "groups edits into unified hunks with correct line numbers") {
            try diffHunks()
        }
        runner.test("delta review", "trims large equal edges and bounds divergent edits") {
            try largeDiffs()
        }
        runner.test("delta review", "resolves prior anchors without guessing duplicate matches") {
            try priorAnchors()
        }
        runner.test("delta review", "fingerprints the parent and retains private evidence until pruning") {
            try journalEvidence()
        }
        runner.test("delta review", "records viewed branch evidence apart from the full scope") {
            try await manifest()
        }
        runner.test("delta review", "reopens parent evidence and classifies unopened siblings") {
            try await followUpAcrossRestart()
        }
        runner.test("delta review", "blocks code drift until reload and then records the refreshed digest") {
            try await reloadAfterDrift()
        }
        runner.test("delta review", "detects added, deleted, and fully cleared branch scope") {
            try await branchDrift()
        }
        runner.test("delta review", "preserves notes when transport fails and approves on retry") {
            try await unreachableRetry()
        }
        runner.test("delta review", "binds image bytes and a parked web frame to visual approval") {
            try await visualManifest()
        }
        runner.test("delta review", "blocks unopened code drift and tracked deletions in explicit and mixed reviews") {
            try await unopenedCodeDriftAndDeletion()
        }
        runner.test("delta review", "stability pass catches mutation of an earlier file while a sibling validation is suspended") {
            try await validationStabilityPass()
        }
        runner.test("delta review", "persists pending code baselines across restart and keeps fresh image frame digests") {
            try await restartBaselineAndVisualIntegrity()
        }
        runner.test("delta review", "rebuilds branch scope on reload, captures old-side anchors, and ignores pending parents") {
            try await reloadScopeAndOldSideAnchors()
        }
        runner.test("delta review", "approves a real symlinked /tmp git branch review cleanly and classifies Pass 2 edits") {
            try await realTmpGitBranchDeltaAndApprove()
        }
    }

    private static func diffHunks() throws {
        try expectEqual(DeltaDiffEngine.diff(oldText: "same", newText: "same"), [])
        try expectEqual(DeltaDiffEngine.diff(oldText: "same\n", newText: "same"), [])
        try expectEqual(DeltaDiffEngine.lines(in: ""), [])
        try expectEqual(DeltaDiffEngine.lines(in: "a\n\n"), ["a", ""])
        let addition = DiffLine(kind: .addition, oldLineNumber: nil, newLineNumber: 1, text: "one")
        let deletion = DiffLine(kind: .deletion, oldLineNumber: 1, newLineNumber: nil, text: "one")
        try expectEqual(DeltaDiffEngine.diff(oldText: "", newText: "one\n"), [
            .init(oldStart: 0, oldCount: 0, newStart: 1, newCount: 1, lines: [addition])
        ])
        try expectEqual(DeltaDiffEngine.diff(oldText: "one", newText: ""), [
            .init(oldStart: 1, oldCount: 1, newStart: 0, newCount: 0, lines: [deletion])
        ])
        try expectEqual(DeltaDiffEngine.diff(oldText: "a\nb", newText: "a\nx\nb", contextLines: -1), [
            .init(oldStart: 1, oldCount: 0, newStart: 2, newCount: 1,
                  lines: [.init(kind: .addition, oldLineNumber: nil, newLineNumber: 2, text: "x")])
        ])
        let old = "a\nb\nc\nd\ne\nf\ng"
        let new = "a\nB\nc\nd\ne\ng"
        let hunks = DeltaDiffEngine.diff(oldText: old, newText: new, contextLines: 1)
        try expectEqual(hunks, [
            .init(oldStart: 1, oldCount: 3, newStart: 1, newCount: 3, lines: [
                .init(kind: .context, oldLineNumber: 1, newLineNumber: 1, text: "a"),
                .init(kind: .deletion, oldLineNumber: 2, newLineNumber: nil, text: "b"),
                .init(kind: .addition, oldLineNumber: nil, newLineNumber: 2, text: "B"),
                .init(kind: .context, oldLineNumber: 3, newLineNumber: 3, text: "c")
            ]),
            .init(oldStart: 5, oldCount: 3, newStart: 5, newCount: 2, lines: [
                .init(kind: .context, oldLineNumber: 5, newLineNumber: 5, text: "e"),
                .init(kind: .deletion, oldLineNumber: 6, newLineNumber: nil, text: "f"),
                .init(kind: .context, oldLineNumber: 7, newLineNumber: 6, text: "g")
            ])
        ])
        try expectEqual(DeltaDiffEngine.diff(oldText: old, newText: new, contextLines: 2).count, 1)
        try expectEqual(DeltaDiffEngine.diff(oldText: old, newText: new, contextLines: Int.max).count, 1)
        let sha256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        try expectEqual(DeltaDiffEngine.contentDigest(for: "abc"), sha256)
        try expectEqual(DeltaDiffEngine.frameDigest(for: Data("abc".utf8)), sha256)
        try expectEqual(DeltaDiffEngine.diffDigest(for: []), nil)
        try expectEqual(DeltaDiffEngine.diffDigest(for: hunks)?.count, 64)
        try expectEqual(DeltaDiffEngine.diffDigest(for: hunks), DeltaDiffEngine.diffDigest(for:
            DeltaDiffEngine.diff(oldText: old + "\n", newText: new + "\n", contextLines: 1)))
    }

    private static func largeDiffs() throws {
        let original = (0..<16_000).map(String.init)
        var modified = original
        modified[500] = "first edit"
        modified[15_500] = "second edit"
        let sparse = DeltaDiffEngine.diff(
            oldText: original.joined(separator: "\n"), newText: modified.joined(separator: "\n")
        )
        try expectEqual(sparse.map(\.oldStart), [498, 15_498])
        let divergent = DeltaDiffEngine.diff(
            oldText: String(repeating: "old\n", count: 600),
            newText: String(repeating: "new\n", count: 620)
        )
        let replacement = try require(divergent.first)
        try expectEqual(divergent.count, 1)
        try expectEqual(replacement.oldCount, 600)
        try expectEqual(replacement.newCount, 620)
        try expectEqual(replacement.lines.prefix(600).map(\.kind), Array(repeating: .deletion, count: 600))
        try expectEqual(replacement.lines.suffix(620).map(\.kind), Array(repeating: .addition, count: 620))
    }

    private static func priorAnchors() throws {
        let path = "/work/a.swift"
        let exact = note(path, 1)
        let dupAtOriginal = note(path, 2)
        let up = note(path, 5, 6)
        let down = note(path, 1)
        let ambiguous = note(path, 3)
        let deleted = note(path, 4)
        let noEvidence = note(path, 7)
        let outOfBounds = note(path, 8)
        let crlfMatch = note(path, 5)
        let visual = SteeringNote(path: path, anchor: .imagePin(x: 1, y: 2), note: "Image")
        let result = DeltaDiffEngine.resolvePriorNotes(
            [exact, dupAtOriginal, up, down, ambiguous, deleted, noEvidence, outOfBounds, crlfMatch, visual],
            anchorLinesByNoteID: [
                exact.id: ["unique"], dupAtOriginal.id: ["repeat"], up.id: ["move", "together"], down.id: ["lower"],
                ambiguous.id: ["repeat"], deleted.id: ["gone"], crlfMatch.id: ["lower\r"]
            ],
            currentLines: ["unique", "repeat", "move", "together", "lower", "repeat", "end"]
        )
        try expectEqual(
            result.map(\.kind),
            [.exact, .ambiguous, .moved, .moved, .ambiguous, .deleted, .ambiguous, .deleted, .exact, .exact]
        )
        try expectEqual(result.map(\.resolvedStartLine), [1, nil, 3, 5, nil, nil, nil, nil, 5, nil])
        try expectEqual(result.map(\.resolvedEndLine), [1, nil, 4, 5, nil, nil, nil, nil, 5, nil])
        try expectEqual(result.map(\.candidateStartLines), [[1], [2, 6], [3], [5], [2, 6], [], [7], [], [5], []])
        try expectEqual(result[2].originalAnchorLines, ["move", "together"])
    }

    private static func journalEvidence() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = "/work/a.swift"
        let request = ReviewRequest(targets: [.init(path: path)], idempotencyKey: "follow-up", parentReviewID: UUID())
        let journal = ReviewJournal(directory: directory)
        guard case .created = journal.enqueue(request, deadlineAt: nil) else { throw failure("enqueue") }
        var retry = request
        retry.reviewID = UUID()
        guard case .existing = journal.enqueue(retry, deadlineAt: nil) else { throw failure("retry") }
        retry.parentReviewID = UUID()
        try expectEqual(journal.enqueue(retry, deadlineAt: nil), .conflict(existingReviewID: request.reviewID, key: "follow-up"))
        let evidence = ReviewParentEvidence(textByPath: [path: "a\nb"], anchorLinesByNoteID: [UUID(): ["b"]], scopePaths: [path])
        let root = directory.appendingPathComponent("artifacts")
        let folder = root.appendingPathComponent(request.reviewID.uuidString)
        let snapshots = folder.appendingPathComponent("snapshots")
        let file = snapshots.appendingPathComponent("parent-evidence.json")
        try expect(journal.saveParentEvidence(evidence, for: request.reviewID))
        let fm = FileManager.default
        for privateDirectory in [root, folder, snapshots] {
            let permissions = try fm.attributesOfItem(atPath: privateDirectory.path)[.posixPermissions] as? Int
            try expectEqual(permissions, 0o700)
        }
        let permissions = try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        try expectEqual(permissions, 0o600)
        try expectEqual(ReviewJournal(directory: directory).loadParentEvidence(for: request.reviewID), evidence)
        try expect(journal.saveParkedDraft(.init(draftText: "parked"), snapshots: [path: Data([1])], for: request.reviewID))
        let png = try require(journal.entry(for: request.reviewID)?.parkedDraft?.snapshotArtifactPaths[path])
        _ = try require(journal.recordCompletion(.init(reviewID: request.reviewID, decision: .approved), for: request.reviewID))
        try expect(!fm.fileExists(atPath: png))
        let unreferenced = folder.appendingPathComponent("orphan.png")
        try Data([1]).write(to: unreferenced)
        let staleTemp = snapshots.appendingPathComponent("parent-evidence.json.tmp.orphan")
        try Data([1]).write(to: staleTemp)
        let restarted = ReviewJournal(directory: directory)
        try expectEqual(restarted.loadParentEvidence(for: request.reviewID), evidence)
        try expect(!fm.fileExists(atPath: unreferenced.path))
        try expect(!fm.fileExists(atPath: staleTemp.path))
        let backup = directory.appendingPathComponent("outside.json")
        try fm.moveItem(at: file, to: backup)
        try fm.createSymbolicLink(at: file, withDestinationURL: backup)
        try expectEqual(restarted.loadParentEvidence(for: request.reviewID), nil)
        try expect(restarted.saveParentEvidence(evidence, for: request.reviewID))
        try expectEqual(restarted.loadParentEvidence(for: request.reviewID), evidence)
        restarted.pruneOldCompleted(keepingMostRecent: 0)
        try expect(!fm.fileExists(atPath: folder.path))
        try expectEqual(restarted.loadParentEvidence(for: request.reviewID), nil)

        let expired = ReviewRequest(targets: [.init(path: path)])
        guard case .created = restarted.enqueue(expired, deadlineAt: nil) else { throw failure("enqueue") }
        try expect(restarted.saveParentEvidence(evidence, for: expired.reviewID))
        try expect(restarted.saveParkedDraft(.init(draftText: "expired"), snapshots: [path: Data([2])], for: expired.reviewID))
        let expiredPNG = try require(restarted.entry(for: expired.reviewID)?.parkedDraft?.snapshotArtifactPaths[path])
        _ = try require(restarted.recordCompletion(.init(reviewID: expired.reviewID, decision: .timedOut), for: expired.reviewID))
        restarted.discardExpiredDraft(for: expired.reviewID)
        try expect(!fm.fileExists(atPath: expiredPNG))
        try expectEqual(restarted.loadParentEvidence(for: expired.reviewID), evidence)

        let memory = ReviewJournal.inMemory()
        guard case .created = memory.enqueue(request, deadlineAt: nil) else { throw failure("enqueue") }
        try expect(memory.saveParentEvidence(evidence, for: request.reviewID))
        _ = try require(memory.recordCompletion(.init(reviewID: request.reviewID, decision: .approved), for: request.reviewID))
        try expectEqual(memory.loadParentEvidence(for: request.reviewID), evidence)
        memory.pruneOldCompleted(keepingMostRecent: 0)
        try expectEqual(memory.loadParentEvidence(for: request.reviewID), nil)
    }

    @MainActor
    private static func manifest() async throws {
        let paths = ["/work/a.swift", "/work/b.swift", "/work/c.swift"]
        let environment = Environment()
        defer { environment.coordinator.shutdown() }
        let source = environment.source
        let hunks = DeltaDiffEngine.diff(oldText: "old", newText: "new\n")
        await source.setCode(paths[0], "new\n", hunks: hunks)
        await source.setBranch(paths)
        let review = ReviewRequest(targets: [
            .init(server: "review.example.test", pwd: "/work", mode: .diff, diffBaseRef: "main")
        ], wait: false)
        let session = try await environment.open(review)
        session.approveReview()
        let result = try await environment.result(for: review.reviewID)
        let manifest = try require(result.reviewedManifest)
        try expectEqual(result.decision, .approved)
        try expectEqual(manifest.parentReviewID, nil)
        try expectEqual(manifest.scopePaths, paths)
        try expectEqual(manifest.viewedArtifacts, [.init(
            host: "review.example.test", worktree: "/work", base: "main", path: paths[0], diffSide: "diff",
            contentDigest: DeltaDiffEngine.contentDigest(for: "new\n"), diffDigest: DeltaDiffEngine.diffDigest(for: hunks)
        )])
        let fetches = await source.fetchCount
        try expect(fetches >= 2, "Validation checks branch scope and baselines")
    }

    @MainActor
    private static func followUpAcrossRestart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let requested = "/work/requested.swift"
        let incidental = "/work/incidental.swift"
        let unchanged = "/work/unchanged.swift"
        let added = "/work/new.swift"
        let source = Source()
        await source.setCode(requested, "lead\nmove\nremove\nrepeat\nend")
        await source.setCode(incidental, "before")
        await source.setCode(unchanged, "same")
        let parent = ReviewRequest(targets: [requested, incidental, unchanged].map { .init(path: $0) }, timeoutSeconds: 5)
        let first = Environment(source: source, journal: ReviewJournal(directory: directory))
        let pending = Task { await first.coordinator.handle(.init(command: .review, review: parent)) }
        let firstSession = try await first.session(for: parent.reviewID)
        firstSession.selectCandidate(1)
        try await waitUntil { first.hud.activeSession?.document?.resolvedPath == incidental }
        firstSession.selectCandidate(2)
        try await waitUntil { first.hud.activeSession?.document?.resolvedPath == unchanged }
        firstSession.selectCandidate(0)
        try await waitUntil { first.hud.activeSession?.document?.resolvedPath == requested }
        let notes = [note("requested.swift", 2), note(requested, 3), note("/work/./requested.swift", 4)]
        firstSession.queue.restore(.init(notes: notes))
        firstSession.requestChangesReview()
        let writeAhead = try require(first.journal.entry(for: parent.reviewID)?.result)
        try expectEqual(writeAhead.reviewedManifest?.viewedArtifacts.count, 3)
        try expectEqual(first.journal.loadParentEvidence(for: parent.reviewID)?.anchorLinesByNoteID,
                        [notes[0].id: ["move"], notes[1].id: ["remove"], notes[2].id: ["repeat"]])
        try expectEqual(await pending.value.reviewResult?.decision, .changesRequested)
        first.coordinator.shutdown()

        await source.setCode(requested, "repeat\nlead\nmove\nfixed\nrepeat\nend")
        await source.setCode(incidental, "after")
        await source.setCode(added, "addition")
        // Branch candidates are discovered independently from the parent's explicit target list.
        await source.setBranch([requested, incidental, unchanged, added])
        let second = Environment(source: source, journal: ReviewJournal(directory: directory))
        defer { second.coordinator.shutdown() }
        let child = ReviewRequest(targets: [.init(pwd: "/work", diffBaseRef: "main")], wait: false, parentReviewID: parent.reviewID)
        let childSession = try await second.open(child)
        try await waitUntil { childSession.review?.followUp?.candidateTags.count == 4 }
        let context = try require(childSession.review?.followUp)
        try expectEqual(childSession.review?.parentReviewID, parent.reviewID)
        try expectEqual(context.parentReviewID, parent.reviewID)
        try expectEqual(childSession.document?.resolvedPath, requested)
        try expectEqual(context.candidateTags, [
            requested: .requestedFix, incidental: .incidentalEdit, unchanged: .unchangedSinceParent, added: .newFile
        ])
        try expectEqual(context.deltaHunksByPath[requested], DeltaDiffEngine.diff(
            oldText: "lead\nmove\nremove\nrepeat\nend", newText: "repeat\nlead\nmove\nfixed\nrepeat\nend",
            contextLines: second.coordinator.appearance.diffContextLines
        ))
        try expectEqual(context.deltaHunksByPath[incidental]?.first?.lines.map(\.text), ["before", "after"])
        try expectEqual(context.deltaHunksByPath[added]?.first?.oldCount, 0)
        try expectEqual(context.deltaHunksByPath[unchanged], [])
        try expectEqual(context.priorNotesByPath[requested]?.map(\.kind), [.moved, .deleted, .ambiguous])
        try expectEqual(context.priorNotesByPath[requested]?.map(\.candidateStartLines), [[3], [], [1, 5]])

        await source.setCode(requested, "lead\nmove\nremove\nrepeat\nend")
        second.hud.onReloadDocument?()
        try await waitUntil { childSession.review?.followUp?.deltaHunksByPath[requested] == [] }
        try expectEqual(childSession.review?.followUp?.priorNotesByPath[requested]?.map(\.kind), [.exact, .exact, .exact])
        childSession.approveReview()
        let completed = try await second.result(for: child.reviewID)
        try expectEqual(completed.reviewedManifest?.parentReviewID, parent.reviewID)
        try expectEqual(completed.reviewedManifest?.viewedArtifacts.map(\.path), [requested])
    }

    @MainActor
    private static func reloadAfterDrift() async throws {
        let environment = Environment()
        defer { environment.coordinator.shutdown() }
        let path = "/work/reload.swift"
        let siblings = ["/work/sibling.swift", "/work/other.swift"]
        await environment.source.setCode(path, "same text")
        let review = ReviewRequest(targets: ([path] + siblings).map { .init(path: $0, mode: .file) }, wait: false)
        let session = try await environment.open(review)
        let hunks = DeltaDiffEngine.diff(oldText: "previous", newText: "same text")
        await environment.source.setCode(path, "same text", hunks: hunks)
        session.approveReview()
        try await waitUntil { session.approvalBlockNotice == .drifted(changedPaths: [path], addedPaths: [], deletedPaths: []) }
        try expectEqual(environment.journal.entry(for: review.reviewID)?.state, .pending)
        await environment.source.setCode(path, "same text")
        try expectEqual(await environment.hud.onValidateApprove?(review.reviewID), .clean)
        await environment.source.setCode(path, "modified")
        session.approveReview()
        try await waitUntil { session.approvalBlockNotice == .drifted(changedPaths: [path], addedPaths: [], deletedPaths: []) }
        await environment.source.setCode(path, "modified", hunks: hunks)
        environment.hud.onReloadDocument?()
        try await waitUntil { session.document?.textContent == "modified" }
        try expectEqual(session.approvalBlockNotice, nil)
        session.approveReview()
        let result = try await environment.result(for: review.reviewID)
        let manifest = try require(result.reviewedManifest)
        try expectEqual(result.decision, .approved)
        try expectEqual(manifest.scopePaths, [path] + siblings)
        try expectEqual(manifest.viewedArtifacts, [.init(
            host: "local", path: path, diffSide: "file", contentDigest: DeltaDiffEngine.contentDigest(for: "modified"),
            diffDigest: DeltaDiffEngine.diffDigest(for: hunks)
        )])
    }

    @MainActor
    private static func branchDrift() async throws {
        let environment = Environment()
        defer { environment.coordinator.shutdown() }
        let kept = "/work/a.swift"
        let removed = "/work/b.swift"
        let added = "/work/untracked.swift"
        await environment.source.setCode(kept, "a")
        await environment.source.setCode(removed, "b")
        await environment.source.setCode(added, "untracked")
        await environment.source.setBranch([kept, removed])
        let review = ReviewRequest(targets: [.init(pwd: "/work", diffBaseRef: "main")], wait: false)
        let session = try await environment.open(review)
        await environment.source.setBranch([kept, added])
        session.approveReview()
        try await waitUntil {
            session.approvalBlockNotice == .drifted(changedPaths: [], addedPaths: [added], deletedPaths: [removed])
        }
        environment.hud.onReloadDocument?()
        try await waitUntil { session.candidates.map(\.resolvedPath) == [kept, added] }
        await environment.source.setBranch([])
        session.approveReview()
        try await waitUntil {
            session.approvalBlockNotice == .drifted(changedPaths: [], addedPaths: [], deletedPaths: [kept, added])
        }
    }

    @MainActor
    private static func unreachableRetry() async throws {
        let environment = Environment()
        defer { environment.coordinator.shutdown() }
        let path = "/work/remote.swift"
        await environment.source.setCode(path, "line")
        let review = ReviewRequest(targets: [.init(server: "review.example.test", path: path)], wait: false)
        let session = try await environment.open(review)
        let original = note(path, 1)
        session.queue.restore(.init(notes: [original]))
        session.queue.begin(path: path, anchor: .file)
        session.queue.draftText = "Draft survives"
        await environment.source.setUnreachable(true)
        session.approveReview()
        try await waitUntil { session.approvalBlockNotice == .unreachable(detail: "Connection timed out") }
        try expectEqual(session.queue.notes, [original])
        try expectEqual(session.queue.draftText, "Draft survives")
        try expectEqual(environment.journal.entry(for: review.reviewID)?.state, .pending)
        await environment.source.setUnreachable(false)
        await environment.source.remove(path)
        session.approveReview()
        try await waitUntil {
            session.approvalBlockNotice == .drifted(changedPaths: [], addedPaths: [], deletedPaths: [path])
        }
        await environment.source.setCode(path, "line")
        session.approveReview()
        let result = try await environment.result(for: review.reviewID)
        try expectEqual(result.decision, .approved)
        try expectEqual(result.notes.map(\.note), [original.note, "Draft survives"])
    }

    @MainActor
    private static func visualManifest() async throws {
        let environment = Environment()
        defer { environment.coordinator.shutdown() }
        let page = "https://example.test/review"
        let image = "/work/capture.png"
        let imageBytes = Data([1, 2, 3])
        let frameBytes = Data([3, 2, 1])
        await environment.source.setImage(image, imageBytes)
        let review = ReviewRequest(targets: [.init(path: page, mode: .web), .init(path: image, mode: .asset)], wait: false)
        let session = try await environment.open(review)
        session.recordSnapshot(frameBytes)
        session.selectCandidate(1)
        try await waitUntil { session.document?.resolvedPath == image }
        session.parkReview()
        environment.coordinator.openInboxItem(id: review.reviewID)
        _ = try await environment.session(for: review.reviewID)
        await environment.source.setUnreachable(true)
        session.approveReview()
        let result = try await environment.result(for: review.reviewID)
        try expectEqual(result.decision, .approved)
        try expectEqual(result.reviewedManifest?.scopePaths, [page, image])
        try expectEqual(result.reviewedManifest?.viewedArtifacts, [
            .init(host: "local", path: page, frameDigest: DeltaDiffEngine.frameDigest(for: frameBytes)),
            .init(host: "local", path: image, frameDigest: DeltaDiffEngine.frameDigest(for: imageBytes))
        ])
        try expectEqual(await environment.source.fetchCount, 2)
    }

    @MainActor
    private static func unopenedCodeDriftAndDeletion() async throws {
        let source = Source()
        await source.setCode("/work/a.swift", "let a = 1\n")
        await source.setCode("/work/b.swift", "let b = 1\n")
        await source.setImage("/work/img.png", Data([1, 2, 3]))
        let env = Environment(source: source)
        defer { env.coordinator.shutdown() }

        // Explicit multi-file review: leave A open, modify unopened B -> must drift!
        let explicit = ReviewRequest(targets: [.init(path: "/work/a.swift"), .init(path: "/work/b.swift")], wait: false)
        let session = try await env.open(explicit)
        await source.setCode("/work/b.swift", "let b = 2\n")
        session.approveReview()
        try await waitUntil { session.approvalBlockNotice != nil }
        try expectEqual(
            session.approvalBlockNotice,
            .drifted(changedPaths: ["/work/b.swift"], addedPaths: [], deletedPaths: [])
        )

        // Tracked deletion diff (empty textContent + deletion-only hunk) must report deletedPaths, not changedPaths!
        let deletionHunk = DiffHunk(
            oldStart: 1, oldCount: 1, newStart: 0, newCount: 0,
            lines: [DiffLine(kind: .deletion, oldLineNumber: 1, newLineNumber: nil, text: "let b = 1")]
        )
        await source.setCode("/work/b.swift", "", hunks: [deletionHunk])
        session.approveReview()
        try await waitUntil {
            if case let .drifted(_, _, deleted) = session.approvalBlockNotice { return deleted == ["/work/b.swift"] }
            return false
        }
        session.dismissReview()
        _ = try await env.result(for: explicit.reviewID)

        // Mixed image + code review starting on image: modifying unopened code must drift!
        await source.setCode("/work/b.swift", "let b = 1\n")
        let mixed = ReviewRequest(targets: [.init(path: "/work/img.png"), .init(path: "/work/b.swift")], wait: false)
        let mixedSession = try await env.open(mixed)
        await source.setCode("/work/b.swift", "let b = 99\n")
        mixedSession.approveReview()
        try await waitUntil { mixedSession.approvalBlockNotice != nil }
        try expectEqual(
            mixedSession.approvalBlockNotice,
            .drifted(changedPaths: ["/work/b.swift"], addedPaths: [], deletedPaths: [])
        )
    }

    @MainActor
    private static func validationStabilityPass() async throws {
        let source = Source()
        await source.setCode("/work/a.swift", "let a = 1\n")
        await source.setCode("/work/b.swift", "let b = 1\n")
        let env = Environment(source: source)
        defer { env.coordinator.shutdown() }

        let review = ReviewRequest(targets: [.init(path: "/work/a.swift"), .init(path: "/work/b.swift")], wait: false)
        let session = try await env.open(review)
        // Gate B during validation; mutate A while B is suspended; release B -> stability pass must catch A!
        await source.gateNextFetch(for: "/work/b.swift")
        session.approveReview()
        try await source.waitForGatedFetch()
        await source.setCode("/work/a.swift", "let a = 2\n")
        await source.releaseGatedFetch()
        try await waitUntil { !session.isValidatingApproval }
        try expectEqual(
            session.approvalBlockNotice,
            .drifted(changedPaths: ["/work/a.swift"], addedPaths: [], deletedPaths: [])
        )
        try expectEqual(env.journal.entry(for: review.reviewID)?.state, .pending)
    }

    @MainActor
    private static func restartBaselineAndVisualIntegrity() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = Source()
        await source.setCode("/work/a.swift", "let a = 1\n")
        await source.setCode("/work/b.swift", "let b = 1\n")
        let oldPNG = Data([10, 20, 30])
        let newPNG = Data([40, 50, 60])
        await source.setImage("/work/pic.png", oldPNG)

        let firstEnv = Environment(source: source, journal: ReviewJournal(directory: directory))
        let codeReview = ReviewRequest(targets: [.init(path: "/work/a.swift"), .init(path: "/work/b.swift")], wait: false)
        let codeSession = try await firstEnv.open(codeReview)
        codeSession.selectCandidate(1)
        try await waitUntil { firstEnv.hud.activeSession?.document?.resolvedPath == "/work/b.swift" }
        codeSession.parkReview()

        let imgReview = ReviewRequest(targets: [.init(path: "/work/pic.png")], wait: false)
        let imgSession = try await firstEnv.open(imgReview)
        imgSession.queue.begin(path: "/work/pic.png", anchor: .file)
        imgSession.queue.draftText = "Check contrast"
        imgSession.parkReview()
        firstEnv.coordinator.shutdown()

        // Mutate files while coordinator is down
        await source.setCode("/work/b.swift", "let b = 2\n")
        await source.setImage("/work/pic.png", newPNG)

        let restarted = Environment(source: source, journal: ReviewJournal(directory: directory))
        defer { restarted.coordinator.shutdown() }
        restarted.coordinator.openInboxItem(id: codeReview.reviewID)
        let resumedCode = try await restarted.session(for: codeReview.reviewID)
        // Approve must catch offline edit to B instead of silently adopting the new bytes
        resumedCode.approveReview()
        try await waitUntil { resumedCode.approvalBlockNotice != nil }
        try expectEqual(
            resumedCode.approvalBlockNotice,
            .drifted(changedPaths: ["/work/b.swift"], addedPaths: [], deletedPaths: [])
        )
        // Explicit reload acknowledges B and manifest retains BOTH previously viewed A and B!
        resumedCode.onReloadDocument?()
        try await waitUntil { resumedCode.approvalBlockNotice == nil }
        resumedCode.approveReview()
        let codeResult = try await restarted.result(for: codeReview.reviewID)
        try expectEqual(codeResult.decision, .approved)
        try expectEqual(
            Set(codeResult.reviewedManifest?.viewedArtifacts.map(\.path) ?? []),
            Set(["/work/a.swift", "/work/b.swift"])
        )

        // Resumed image review must record frameDigest of the fresh displayed PNG bytes, not stale parked bytes!
        restarted.coordinator.openInboxItem(id: imgReview.reviewID)
        let resumedImg = try await restarted.session(for: imgReview.reviewID)
        resumedImg.approveReview()
        let imgResult = try await restarted.result(for: imgReview.reviewID)
        try expectEqual(
            imgResult.reviewedManifest?.viewedArtifacts.first?.frameDigest,
            DeltaDiffEngine.frameDigest(for: newPNG)
        )
    }

    @MainActor
    private static func reloadScopeAndOldSideAnchors() async throws {
        let source = Source()
        let oldHunk = DiffHunk(
            oldStart: 1, oldCount: 2, newStart: 1, newCount: 1,
            lines: [
                DiffLine(kind: .deletion, oldLineNumber: 1, newLineNumber: nil, text: "oldLine1"),
                DiffLine(kind: .deletion, oldLineNumber: 2, newLineNumber: nil, text: "oldLine2"),
                DiffLine(kind: .addition, oldLineNumber: nil, newLineNumber: 1, text: "newLine1")
            ]
        )
        await source.setCode("/work/a.swift", "newLine1\n", hunks: [oldHunk])
        await source.setCode("/work/c.swift", "let c = 1\n")
        await source.setCode("/work/d.swift", "let d = 1\n")
        await source.setBranch(["/work/a.swift", "/work/c.swift"])

        let env = Environment(source: source)
        defer { env.coordinator.shutdown() }

        // Branch reload drops removed C and records only A + D in scopePaths
        let branchReview = ReviewRequest(targets: [.init(diffBaseRef: "main")], timeoutSeconds: 5)
        let branchPending = Task { await env.coordinator.handle(.init(command: .review, review: branchReview)) }
        let session = try await env.session(for: branchReview.reviewID)
        await source.setBranch(["/work/a.swift", "/work/d.swift"])
        session.onReloadDocument?()
        try await waitUntil { session.document?.candidates.map(\.resolvedPath) == ["/work/a.swift", "/work/d.swift"] }
        // Add an old-side note on line 2 and request changes to verify old-side anchor extraction
        session.queue.begin(path: "/work/a.swift", anchor: .lines(start: 2, end: 2, symbol: nil, side: .old))
        session.queue.draftText = "Restore oldLine2"
        session.requestChangesReview()
        let result = try require(await branchPending.value.reviewResult)
        try expectEqual(result.reviewedManifest?.scopePaths, ["/work/a.swift", "/work/d.swift"])
        let noteID = try require(result.notes.first?.id)
        let evidence = try require(env.journal.loadParentEvidence(for: branchReview.reviewID))
        try expectEqual(evidence.anchorLinesByNoteID[noteID], ["oldLine2"])

        // Pending review must NOT be accepted as a parent for follow-up delta reviews
        let pendingParent = ReviewRequest(targets: [.init(path: "/work/a.swift")], wait: false)
        let pendingSession = try await env.open(pendingParent)
        pendingSession.parkReview()
        let child = ReviewRequest(targets: [.init(path: "/work/a.swift")], wait: false, parentReviewID: pendingParent.reviewID)
        let childSession = try await env.open(child)
        try expect(childSession.review?.followUp == nil)
        // Also verify SSH unreadable error ("Cannot read ...") returns unreachable, not deleted
        await source.setCustomError(ProcessRunnerError.failed(executable: "ssh", exitCode: 1, stderr: "Cannot read /work/a.swift"))
        childSession.approveReview()
        try await waitUntil { childSession.approvalBlockNotice != nil }
        if case .unreachable = childSession.approvalBlockNotice {
            // Expected
        } else {
            throw failure("Expected unreachable for SSH read failure, got \(String(describing: childSession.approvalBlockNotice))")
        }
    }

    @MainActor
    private static func realTmpGitBranchDeltaAndApprove() async throws {
        // Use /tmp explicitly (symlink to /private/tmp on macOS) with real LocalAdapter + git!
        let repoPath = "/tmp/rex-glance-delta-\(UUID().uuidString)"
        let repoURL = URL(fileURLWithPath: repoPath)
        let fm = FileManager.default
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        func git(_ args: [String]) async throws {
            _ = try await ProcessRunner.checked("/usr/bin/git", arguments: args, workingDirectory: repoURL)
        }
        try await git(["init", "-q"])
        try await git(["config", "user.name", "Test"])
        try await git(["config", "user.email", "test@example.test"])
        try "let a = 1\nlet bug = true\n".write(to: repoURL.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        try "let b = 1\n".write(to: repoURL.appendingPathComponent("b.swift"), atomically: true, encoding: .utf8)
        try "let c = 1\n".write(to: repoURL.appendingPathComponent("c.swift"), atomically: true, encoding: .utf8)
        try await git(["add", "."])
        try await git(["commit", "-q", "-m", "initial"])

        // Pass 1 working-tree changes
        try "let a = 1\nlet bug = false\n".write(to: repoURL.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        try "let b = 2\n".write(to: repoURL.appendingPathComponent("b.swift"), atomically: true, encoding: .utf8)
        try "let c = 2\n".write(to: repoURL.appendingPathComponent("c.swift"), atomically: true, encoding: .utf8)

        _ = NSApplication.shared
        let hud = HUDWindowController()
        let journal = ReviewJournal.inMemory()
        let coordinator = AppCoordinator(
            source: LocalAdapter(), hud: hud, injector: UnusedInjector(),
            defaults: UserDefaults(suiteName: "DeltaReviewTests.\(UUID())")!, journal: journal, anchor: { nil }
        )
        defer { coordinator.shutdown() }

        let pass1 = ReviewRequest(targets: [.init(pwd: repoPath, diffBaseRef: "HEAD")], timeoutSeconds: 5)
        let pass1Pending = Task { await coordinator.handle(.init(command: .review, review: pass1)) }
        try await waitUntil { hud.activeSession?.review?.reviewID == pass1.reviewID && hud.activeSession?.document != nil }
        let s1 = try require(hud.activeSession)
        let aPath = try require(s1.document?.resolvedPath)
        s1.queue.begin(path: aPath, anchor: .lines(start: 2, end: 2, symbol: nil))
        s1.queue.draftText = "Fix bug line"
        s1.requestChangesReview()
        let r1 = try require(await pass1Pending.value.reviewResult)
        let scope1 = try require(r1.reviewedManifest?.scopePaths)
        // Must have exact 3 unique standardized paths (no /tmp vs /private/tmp duplicates!)
        try expectEqual(scope1.count, 3)
        try expectEqual(Set(scope1).count, 3)

        // Pass 2: fix a.swift, incidental edit in unopened b.swift, new untracked d.swift, leave c.swift unchanged
        try "let a = 1\n// fixed\nlet bug = false\n".write(to: repoURL.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        try "let b = 99\n".write(to: repoURL.appendingPathComponent("b.swift"), atomically: true, encoding: .utf8)
        try "let d = 1\n".write(to: repoURL.appendingPathComponent("d.swift"), atomically: true, encoding: .utf8)

        let pass2 = ReviewRequest(
            targets: [.init(pwd: repoPath, diffBaseRef: "HEAD")], timeoutSeconds: 5, parentReviewID: pass1.reviewID
        )
        let pass2Pending = Task { await coordinator.handle(.init(command: .review, review: pass2)) }
        try await waitUntil { hud.activeSession?.review?.reviewID == pass2.reviewID && hud.activeSession?.document != nil }
        let s2 = try require(hud.activeSession)
        let canonicalRoot = (aPath as NSString).deletingLastPathComponent
        let bPath = "\(canonicalRoot)/b.swift"
        let cPath = "\(canonicalRoot)/c.swift"
        let dPath = "\(canonicalRoot)/d.swift"
        try await waitUntil {
            let tags = s2.review?.followUp?.candidateTags ?? [:]
            return tags[aPath] == .requestedFix && tags[bPath] == .incidentalEdit &&
                tags[cPath] == .unchangedSinceParent && tags[dPath] == .newFile
        }
        // Approving an unchanged real /tmp git branch review MUST succeed on first try (no false drift loop!)
        s2.approveReview()
        let r2 = try require(await pass2Pending.value.reviewResult)
        try expectEqual(r2.decision, .approved)
        try expectEqual(r2.reviewedManifest?.parentReviewID, pass1.reviewID)
        try expectEqual(r2.reviewedManifest?.scopePaths.count, 4)
    }

    private static func note(_ path: String, _ start: Int, _ end: Int? = nil) -> SteeringNote {
        SteeringNote(path: path, anchor: .lines(start: start, end: end ?? start, symbol: nil), note: "Review line \(start)")
    }

    private static func failure(_ message: String, file: StaticString = #filePath, line: UInt = #line) -> AssertionFailure {
        AssertionFailure(message: message, file: file, line: line)
    }

    private static func require<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) throws -> T {
        guard let value else { throw failure("Expected a value", file: file, line: line) }
        return value
    }

    @MainActor
    private static func waitUntil(_ predicate: () -> Bool, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try expect(predicate(), "Timed out waiting for review state", line: line)
    }

    @MainActor
    private struct Environment {
        let source: Source
        let journal: ReviewJournal
        let hud: HUDWindowController
        let coordinator: AppCoordinator

        init(source: Source = Source(), journal: ReviewJournal = .inMemory()) {
            _ = NSApplication.shared
            self.source = source
            self.journal = journal
            hud = HUDWindowController()
            coordinator = AppCoordinator(
                source: source, hud: hud, injector: UnusedInjector(),
                defaults: UserDefaults(suiteName: "DeltaReviewTests.\(UUID())")!, journal: journal, anchor: { nil }
            )
        }

        func open(_ review: ReviewRequest) async throws -> HUDSession {
            let response = await coordinator.handle(.init(command: .review, review: review))
            try expect(response.ok, response.message ?? "Could not open review")
            return try await session(for: review.reviewID)
        }

        func session(for id: UUID) async throws -> HUDSession {
            try await waitUntil { hud.activeSession?.review?.reviewID == id && hud.activeSession?.document != nil }
            return try require(hud.activeSession)
        }

        func result(for id: UUID) async throws -> ReviewResult {
            try await waitUntil { journal.entry(for: id)?.result != nil }
            let response = await coordinator.handle(.init(command: .reviewStatus, reviewID: id, wait: true))
            return try require(response.reviewResult)
        }
    }

    private actor Source: RemoteSource {
        nonisolated let kind: TransportKind = .local
        private var files: [String: LoadedDocument] = [:]
        private var branch: [String] = []
        private var unreachable = false
        private var customError: Error?
        private var gatedPath: String?
        private var gateWaiter: CheckedContinuation<Void, Never>?
        private var gateArrived = false
        private(set) var fetchCount = 0

        nonisolated func canHandle(target: GlanceTarget) -> Bool { true }

        func setCode(_ path: String, _ text: String, hunks: [DiffHunk] = []) {
            files[path] = LoadedDocument(
                target: .init(path: path), displayPath: path, resolvedPath: path, kind: .code(language: "swift"),
                textContent: text, diffHunks: hunks, transportUsed: kind
            )
        }

        func setImage(_ path: String, _ data: Data) {
            files[path] = LoadedDocument(
                target: .init(path: path), displayPath: path, resolvedPath: path, kind: .image(mimeType: "image/png"),
                binaryData: data, transportUsed: kind
            )
        }

        func setBranch(_ paths: [String]) { branch = paths }
        func setUnreachable(_ value: Bool) { unreachable = value }
        func setCustomError(_ error: Error?) { customError = error }
        func remove(_ path: String) { files.removeValue(forKey: path) }

        func gateNextFetch(for path: String) {
            gatedPath = path
            gateArrived = false
        }

        func waitForGatedFetch() async throws {
            let end = ContinuousClock.now + .seconds(2)
            while !gateArrived, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(3)) }
            try expect(gateArrived, "Expected gated fetch to start")
        }

        func releaseGatedFetch() {
            gateWaiter?.resume()
            gateWaiter = nil
        }

        func fetch(target: GlanceTarget) async throws -> LoadedDocument {
            fetchCount += 1
            if let customError { throw customError }
            if unreachable {
                throw NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut,
                              userInfo: [NSLocalizedDescriptionKey: "Connection timed out"])
            }
            let path: String
            if let explicit = target.path {
                path = explicit
            } else if let first = branch.first {
                path = first
            } else {
                throw TransportError.noBranchChanges(target.diffBaseRef ?? "main")
            }
            if gatedPath == path {
                gatedPath = nil
                gateArrived = true
                await withCheckedContinuation { gateWaiter = $0 }
            }
            if target.mode == .web, let url = URL(string: path) {
                return LoadedDocument(
                    target: target, displayPath: path, resolvedPath: path, kind: .webURL(url), transportUsed: kind
                )
            }
            guard var document = files[path] else { throw CocoaError(.fileReadNoSuchFile) }
            document.target = target
            if target.path == nil {
                document.candidates = branch.map { .init(rawPath: $0, resolvedPath: $0, sourceHint: "test branch") }
            }
            return document
        }
    }

    private struct UnusedInjector: SteeringInjectorProtocol {
        func inject(notes: [SteeringNote], target: GlanceTarget, autoEnter: Bool) async throws -> InjectionResult {
            throw failure("Unexpected steering injection")
        }
    }
}
