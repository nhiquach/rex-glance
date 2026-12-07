import AppKit
import Foundation
import GlanceCore
import Synchronization

#if DEBUG
@testable import HUDUI
#endif

enum SearchSwitcherTests {
    static func register(_ runner: TestRunner) {
#if DEBUG
        runner.test("search-switcher", "finds UTF-16 matches in File and both sides of Unified and Split Diff") {
            try await searchModes()
        }
        runner.test("search-switcher", "navigating into a collapsed gap expands it and reveals the matching line") {
            try await searchFolds()
        }
        runner.test("search-switcher", "ranks and activates reviews, candidates, and Tree-sitter symbols") {
            try await switcher()
        }
        runner.test("search-switcher", "Escape closes overlays in order, parks the intact draft, and Shift-Escape dismisses") {
            try await escapeLayers()
        }
        runner.test("search-switcher", "reload preserves notes and drafts, restores cursor, and rebinds available anchors") {
            try await reload()
        }
        runner.test("search-switcher", "Jump, reload, and first-selectable telemetry use the active document") {
            try await shortcutsAndTelemetry()
        }
        runner.test("search-switcher", "reload flags active draft when anchored line text is replaced") {
            try await displacedDraftOnReload()
        }
#endif
    }

#if DEBUG
    @MainActor
    private static func searchModes() async throws {
        let session = HUDSession()
        let slash = try key("/", code: 44)
        let commandF = try key("f", code: 3, modifiers: .command)
        let forward = try key("n", code: 45)
        let backward = try key("N", code: 45, modifiers: .shift)
        let enter = try key("\r", code: 36)
        let shiftEnter = try key("\r", code: 36, modifiers: .shift)
        try await present(example(mode: .file), in: session)
        try expect(session.handleKey(slash))
        session.updateSearchQuery("NEEDLE")
        try expectEqual(session.searchMatches.map(\.rowID), [.file(1), .file(2), .file(4)])
        try expectEqual(session.searchMatches.first?.range, NSRange(location: 6, length: 6))
        session.previousSearchMatch()
        try expectEqual(session.navigation?.cursor, .file(4))
        session.nextSearchMatch()
        try expectEqual(session.navigation?.cursor, .file(1))
        session.closeSearch()

        session.showDiff()
        for split in [false, true] {
            session.splitDiff = split
            try expect(session.handleKey(commandF))
            session.updateSearchQuery("needle")
            try expectEqual(session.searchMatches.map(\.side), [nil, .old, .new, nil])
            let old = CodeNavigation.RowID.change(hunk: 0, offset: 0)
            let new = CodeNavigation.RowID.change(hunk: 0, offset: 1)
            try expect(session.handleKey(forward))
            try expectEqual(session.navigation?.cursor, old)
            try expectEqual(session.searchHighlights(for: old, side: .old).first?.active, true)
            try expect(session.searchHighlights(for: old, side: .new).isEmpty)
            session.isSearchFieldFocused = true
            try expect(!session.handleKey(slash))
            try expect(!session.handleKey(forward))
            try expect(session.handleKey(enter))
            try expectEqual(session.navigation?.cursor, new)
            try expectEqual(session.searchHighlights(for: new, side: .new).first?.active, true)
            try expect(session.handleKey(shiftEnter))
            try expectEqual(session.navigation?.cursor, old)
            session.isSearchFieldFocused = false
            try expect(session.handleKey(backward))
            try expectEqual(session.navigation?.cursor, .file(1))
            session.closeSearch()
        }
    }

    @MainActor
    private static func searchFolds() async throws {
        let session = HUDSession()
        try await present(example(mode: .diff), in: session)
        session.splitDiff = true
        try expectEqual(session.navigation?.isExpanded(.fold(3...4)), false)
        session.openSearch()
        session.updateSearchQuery("needle")
        try expectEqual(session.searchMatches.last?.foldedRange, 3...4)
        let before = session.scrollRequest
        session.previousSearchMatch()
        try expectEqual(session.navigation?.isExpanded(.fold(3...4)), true)
        try expectEqual(session.navigation?.cursor, .file(4))
        try expectEqual(session.searchMatches.last?.foldedRange, nil)
        try expectEqual(session.scrollRequest, before + 1)
        session.toggleFold(.fold(3...4))
        try expectEqual(session.searchMatches.last?.foldedRange, 3...4)
        session.updateSearchQuery("hidden")
        try expectEqual(session.navigation?.cursor, .file(4))
    }

    @MainActor
    private static func switcher() async throws {
        let session = HUDSession()
        let review = InboxItem(kind: .reviewRequest, server: "build-host", label: "Patch",
                               status: "pending", question: "Check boundary", hasParkedDraft: true,
                               isExpired: true)
        session.inboxItems = [review]
        let first = ExtractedCandidate(rawPath: "example.swift", resolvedPath: "/example.swift")
        let second = ExtractedCandidate(rawPath: "https://example.invalid/check", resolvedPath: "https://example.invalid/check")
        var document = example(mode: .diff)
        document.candidates = [first, second]
        try await present(document, in: session)
        let commandK = try key("k", code: 40, modifiers: .command)
        let enter = try key("\r", code: 36)
        let down = try key("\u{f701}", code: 125)
        let up = try key("\u{f700}", code: 126)
        try expect(session.handleKey(commandK))
        try expectEqual(Set(session.quickSwitcherItems.map(\.category)), Set(["Review", "File", "Symbol"]))
        try expectEqual(session.quickSwitcherItems.first?.status, "Expired · Parked")
        session.switcherQuery = "check"
        try expectEqual(session.quickSwitcherItems.first?.id, .inbox(review.id))
        session.switcherQuery = "BLDHST"
        try expectEqual(session.quickSwitcherItems.map(\.id), [.inbox(review.id)])
        var pickedReview: UUID?
        session.onSelectInboxItem = { pickedReview = $0 }
        try expect(session.handleKey(enter))
        try expectEqual(pickedReview, review.id)
        try expect(!session.isSwitcherOpen)

        try expect(session.handleKey(commandK))
        session.switcherQuery = "hdndl"
        try expectEqual(session.quickSwitcherItems.map(\.title), ["hiddenNeedle"])
        let before = session.scrollRequest
        try expect(session.handleKey(enter))
        try expectEqual(session.navigation?.cursor, .file(4))
        try expectEqual(session.navigation?.isExpanded(.fold(3...4)), true)
        try expectEqual(session.scrollRequest, before + 1)

        let selected = Mutex<ExtractedCandidate?>(nil)
        session.onSelect = { candidate in selected.withLock { $0 = candidate } }
        try expect(session.handleKey(commandK))
        session.switcherQuery = "example"
        try expectEqual(session.quickSwitcherItems.prefix(2).map(\.id), [.candidate(0), .candidate(1)])
        try expect(session.handleKey(down))
        try expectEqual(session.switcherSelectionIndex, 1)
        try expect(session.handleKey(up))
        try expectEqual(session.switcherSelectionIndex, 0)
        try expect(session.handleKey(down))
        try expect(session.handleKey(enter))
        try expectEqual(selected.withLock { $0 }, Optional(second))
        try expectEqual(session.candidateIndex, 1)
    }

    @MainActor
    private static func escapeLayers() async throws {
        let session = HUDSession()
        try await present(example(mode: .file), in: session)
        let context = ReviewContext(reviewID: UUID())
        session.review = context
        session.begin(.file)
        session.queue.draftText = "  draft\n\t"
        let draft = session.queue.draft
        var parked: [UUID] = []
        session.onParkReview = { parked.append($0) }
        let decisions = Mutex<[ReviewDecision]>([])
        session.onCompleteReview = { decision, _ in decisions.withLock { $0.append(decision) } }
        session.showsInboxPopover = true
        let slash = try key("/", code: 44)
        let commandK = try key("k", code: 40, modifiers: .command)
        try expect(session.handleKey(slash))
        try expect(session.handleKey(commandK))
        let escape = try key("\u{1b}", code: 53)
        let shiftEscape = try key("\u{1b}", code: 53, modifiers: .shift)
        try expect(session.handleKey(shiftEscape))
        try expect(!session.isSwitcherOpen && session.isSearching && session.showsInboxPopover)
        try expect(session.handleKey(escape))
        try expect(!session.isSearching && session.showsInboxPopover)
        try expect(session.handleKey(escape))
        try expect(!session.showsInboxPopover)
        try expectEqual(parked, [])
        try expect(session.handleKey(escape))
        try expectEqual(parked, [context.reviewID])
        try expectEqual(session.queue.draft, draft)
        try expectEqual(session.queue.draftText, "  draft\n\t")
        try expectEqual(decisions.withLock { $0 }, [])
        try expect(session.handleKey(shiftEscape))
        try expectEqual(decisions.withLock { $0 }, [.dismissed])
        try expectEqual(session.queue.draft, nil)
    }

    @MainActor
    private static func reload() async throws {
        let session = HUDSession()
        let original = example(mode: .diff)
        try await present(original, in: session)
        session.wrapLines = true
        session.splitDiff = true
        let addition = CodeNavigation.RowID.change(hunk: 0, offset: 1)
        let deletion = CodeNavigation.RowID.change(hunk: 0, offset: 0)
        session.begin(.lines(start: 4, end: 4, symbol: nil), row: .file(4))
        session.queue.draftText = "Displaced"
        try expect(session.queue.commit())
        session.begin(.lines(start: 2, end: 2, symbol: nil, side: .old), row: deletion)
        session.queue.draftText = "Removed line"
        try expect(session.queue.commit())
        session.begin(.lines(start: 1, end: 1, symbol: nil), row: .file(1))
        session.queue.draftText = "Content replaced at the same line"
        try expect(session.queue.commit())
        session.begin(.lines(start: 2, end: 2, symbol: nil), row: addition)
        session.queue.draftText = "Still in bounds"
        try expect(session.queue.commit())
        let notes = session.queue.notes
        session.navigation?.select(addition, extending: false)
        session.begin(.lines(start: 2, end: 2, symbol: nil), row: addition)
        session.queue.draftText = "  Draft survives verbatim\n"
        let draft = session.queue.draft
        var shortened = original
        shortened.textContent = "// short\nlet newNeedle = 1"
        shortened.diffHunks = []
        let before = session.scrollRequest
        session.applyReloadedDocument(shortened)
        try await waitForPreparation(in: session, after: before)
        try expectEqual(session.queue.notes, notes)
        try expectEqual(session.queue.draft, draft)
        try expectEqual(session.displacedNoteIDs, Set(notes.prefix(3).map(\.id)))
        try expectEqual(session.displacedNotes.map(\.id), notes.prefix(3).map(\.id))
        try expectEqual(session.noteRows[notes[3].id], .file(2))
        try expectEqual(session.composerRow, .file(2))
        try expectEqual(session.navigation?.cursor, .file(2))
        try expect(session.wrapLines && session.splitDiff)

        let beforeRestoring = session.scrollRequest
        session.applyReloadedDocument(original)
        try await waitForPreparation(in: session, after: beforeRestoring)
        try expectEqual(session.displacedNoteIDs, [])
        try expectEqual(session.queue.draft, draft)
    }

    @MainActor
    private static func shortcutsAndTelemetry() async throws {
        let session = HUDSession()
        var kinds: [String] = []
        var labels: [String?] = []
        session.onFirstSelectableReady = { kind, label in
            kinds.append(kind)
            labels.append(label)
        }
        var document = example(mode: .file)
        document.diffHunks = []
        document.transportUsed = .rexTransport
        document.target.blockID = "origin"
        try await present(document, in: session)
        try expectEqual(kinds, ["line_file_only"])
        try expectEqual(labels, ["Diff unavailable (file only)"])
        var jumped = false
        var jumpedID: UUID?
        var reloads = 0
        session.onJumpToOrigin = { jumped = true; jumpedID = $0 }
        session.onReloadDocument = { reloads += 1 }
        let jump = try key("j", code: 38, modifiers: .command)
        let reload = try key("r", code: 15, modifiers: .command)
        try expect(session.handleKey(jump))
        try expect(jumped)
        try expectEqual(jumpedID, nil)
        session.activeInboxID = UUID()
        try expect(session.handleKey(jump))
        try expectEqual(jumpedID, session.activeInboxID)
        try expect(session.handleKey(reload))
        try expectEqual(reloads, 1)
        try await present(example(mode: .diff), in: session)
        document.kind = .image(mimeType: "image/png")
        session.present(document)
        document.kind = .webURL(URL(string: "https://example.invalid")!)
        session.present(document)
        try expectEqual(kinds, ["line_file_only", "hunk", "image", "web"])
        try expectEqual(labels, ["Diff unavailable (file only)", nil, nil, nil])
        try expect(!session.handleKey(reload))
        try expectEqual(reloads, 1)
    }

    @MainActor
    private static func displacedDraftOnReload() async throws {
        let session = HUDSession()
        let initial = LoadedDocument(
            target: GlanceTarget(mode: .file), displayPath: "draft.swift", resolvedPath: "/draft.swift",
            kind: .code(language: "swift"), textContent: "let alpha = 1\nlet originalTarget = 2\nlet omega = 3",
            transportUsed: .local
        )
        try await present(initial, in: session)
        session.navigation?.select(.file(2), extending: false)
        session.composeSelection()
        session.queue.draftText = "Rename originalTarget"
        let draftID = try {
            guard let id = session.queue.draft?.id else {
                throw AssertionFailure(message: "Expected active draft", file: #filePath, line: #line)
            }
            return id
        }()
        try expectEqual(session.composerRow, .file(2))

        // Replace line 2 with completely unrelated text at the same line number and reload.
        var replaced = initial
        replaced.textContent = "let alpha = 1\nlet completelyDifferent = 999\nlet omega = 3"
        let before = session.scrollRequest
        session.applyReloadedDocument(replaced)
        try await waitForPreparation(in: session, after: before)

        try expectEqual(session.queue.draft?.id, draftID)
        try expectEqual(session.queue.draftText, "Rename originalTarget")
        try expectEqual(session.composerRow, nil)
        try expect(session.displacedNoteIDs.contains(draftID), "Expected active draft ID in displacedNoteIDs")
    }

    private static func example(mode: TargetMode) -> LoadedDocument {
        LoadedDocument(target: GlanceTarget(mode: mode), displayPath: "example.swift", resolvedPath: "/example.swift",
                       kind: .code(language: "swift"),
                       textContent: "// 🐈 needle\nlet newNeedle = 1\n\nfunc hiddenNeedle() {}",
                       diffHunks: [DiffHunk(oldStart: 2, oldCount: 1, newStart: 2, newCount: 1, lines: [
                           DiffLine(kind: .deletion, oldLineNumber: 2, newLineNumber: nil, text: "let oldNeedle = 0"),
                           DiffLine(kind: .addition, oldLineNumber: nil, newLineNumber: 2, text: "let newNeedle = 1")
                       ])], transportUsed: .local)
    }

    @MainActor
    private static func present(_ document: LoadedDocument, in session: HUDSession) async throws {
        let before = session.scrollRequest
        session.present(document)
        try await waitForPreparation(in: session, after: before)
    }

    @MainActor
    private static func waitForPreparation(in session: HUDSession, after scrollRequest: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while session.scrollRequest == scrollRequest, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try expect(session.scrollRequest > scrollRequest, "Code preview preparation timed out")
    }

    private static func key(_ characters: String, code: UInt16,
                            modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                         windowNumber: 0, context: nil, characters: characters,
                                         charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else {
            throw AssertionFailure(message: "Could not create key event", file: #filePath, line: #line)
        }
        return event
    }
#endif
}
