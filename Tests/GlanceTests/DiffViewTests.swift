import AppKit
import Foundation
import GlanceCore
#if DEBUG
@testable import HUDUI
#endif

enum DiffViewTests {
    static func register(_ runner: TestRunner) {
        runner.test("diff-view", "highlights whole identifiers and exact number or punctuation edits") {
            try expectDiff("let foo = 1", "let bar = 1", removed: [NSRange(location: 4, length: 3)],
                           added: [NSRange(location: 4, length: 3)])
            try expectDiff("count + 1", "count + 2", removed: [NSRange(location: 8, length: 1)],
                           added: [NSRange(location: 8, length: 1)])
            try expectDiff("count + 1", "count - 2", removed: [NSRange(location: 6, length: 1), NSRange(location: 8, length: 1)],
                           added: [NSRange(location: 6, length: 1), NSRange(location: 8, length: 1)])
        }

        runner.test("diff-view", "merges neighboring changes and handles insertion or deletion only") {
            let base = "call(value)"
            let longer = "call(value, extra)"
            let insertion = NSRange(location: 10, length: 7)
            try expectDiff(base, longer, removed: [], added: [insertion])
            try expectDiff(longer, base, removed: [insertion], added: [])
            try expectDiff("let name = value", "let name  = value", removed: [NSRange(location: 8, length: 1)],
                           added: [NSRange(location: 8, length: 2)])
        }

        runner.test("diff-view", "returns UTF-16 ranges for complete grapheme clusters") {
            let old = "let 🧪 = 👩🏽‍💻 + cafe\u{301}"
            let new = "let 🧪 = 🚀 + cafe\u{301}"
            let ranges = InlineDiff.diff(old: old, new: new)
            try expectEqual(ranges.removed, [NSRange(location: 9, length: 7)])
            try expectEqual(ranges.added, [NSRange(location: 9, length: 2)])
            try expectEqual(ranges.removed.map { (old as NSString).substring(with: $0) }, ["👩🏽‍💻"])
            try expectEqual(ranges.added.map { (new as NSString).substring(with: $0) }, ["🚀"])
            try expectDiff("keep e\u{301}!", "keep é?", removed: [NSRange(location: 7, length: 1)],
                           added: [NSRange(location: 6, length: 1)])
        }

        runner.test("diff-view", "leaves identical, unrelated, and empty lines untinted") {
            try expectDiff("let value = 1", "let value = 1", removed: [], added: [])
            try expectDiff("alpha beta gamma", "delta eta theta", removed: [], added: [])
            try expectDiff("anchor a b c d e", "anchor v w x y z", removed: [], added: [])
            try expectDiff("", "new", removed: [], added: [])
            try expectDiff("old", "", removed: [], added: [])
        }

        runner.test("diff-view", "bounds quadratic work and retains the shared edges") {
            let repeated = String(repeating: " x", count: 160)
            let old = "keep old" + repeated + " end"
            let new = "keep new" + repeated + " next end"
            try expectDiff(old, new, removed: [NSRange(location: 5, length: old.utf16.count - 9)],
                           added: [NSRange(location: 5, length: new.utf16.count - 9)])
        }

        runner.test("diff-view", "diffs minified lines over 10,000 characters in under 50 milliseconds") {
            let prefix = String(repeating: "x=1;", count: 3_000)
            let old = prefix + "count=1;"
            let new = prefix + "count=2;"
            let start = ContinuousClock.now
            let highlights = InlineDiff.diff(old: old, new: new)
            let elapsed = start.duration(to: .now)
            let expected = NSRange(location: prefix.utf16.count + 6, length: 1)
            try expectEqual(highlights.removed, [expected])
            try expectEqual(highlights.added, [expected])
            try expect(elapsed < .milliseconds(50), "Long-line diff took \(elapsed)")
        }

        runner.test("diff-view", "aligns replacements, unmatched changes, and context at original offsets") {
            let hunk = mixedHunk()
            let lines = hunk.lines
            let first = InlineDiff.diff(old: "let foo = 1", new: "let bar = 1")
            let second = InlineDiff.diff(old: "count + 1", new: "count + 2")
            let third = InlineDiff.diff(old: "count + 3", new: "count + 4")
            try expectEqual(InlineDiff.align(hunk), [
                .context(offset: 0, line: lines[0]),
                .pair(oldOffset: 1, old: lines[1], newOffset: 2, new: lines[2], inline: first),
                .context(offset: 3, line: lines[3]),
                .pair(oldOffset: 4, old: lines[4], newOffset: 6, new: lines[6], inline: second),
                .pair(oldOffset: 5, old: lines[5], newOffset: 7, new: lines[7], inline: third),
                .pair(oldOffset: nil, old: nil, newOffset: 8, new: lines[8], inline: nil),
                .context(offset: 9, line: lines[9]),
                .pair(oldOffset: 10, old: lines[10], newOffset: nil, new: nil, inline: nil),
                .context(offset: 11, line: lines[11]),
                .pair(oldOffset: nil, old: nil, newOffset: 12, new: lines[12], inline: nil),
                .pair(oldOffset: 13, old: lines[13], newOffset: nil, new: nil, inline: nil)
            ])
            try expectEqual(first.removed, [NSRange(location: 4, length: 3)])
            try expectEqual(second.added, [NSRange(location: 8, length: 1)])
            try expectEqual(third.removed, [NSRange(location: 8, length: 1)])
        }

        runner.test("diff-view", "maps unified highlights by hunk index and line offset") {
            let hunk = mixedHunk()
            let more = UnifiedDiffParser.parse("""
                @@ -20,1 +20,1 @@
                -call(value)
                +call(value, extra)
                @@ -30,1 +30,0 @@
                -removed
                """)
            let name = NSRange(location: 4, length: 3)
            let number = NSRange(location: 8, length: 1)
            try expectEqual(InlineDiff.unifiedHighlights(for: [hunk] + more), [
                0: [1: [name], 2: [name], 4: [number], 5: [number], 6: [number], 7: [number]],
                1: [1: [NSRange(location: 10, length: 7)]]
            ])
        }

        #if DEBUG
        runner.test("diff-view", "S toggles split in diff mode and leaves file mode and drafts alone") {
            try await MainActor.run {
                let session = HUDSession()
                let hunk = mixedHunk()
                let fileLines = hunk.lines.filter { $0.kind != .deletion }.map(\.text)
                let doc = LoadedDocument(target: GlanceTarget(), displayPath: "sample.swift",
                                         resolvedPath: "/sample.swift", kind: .code(language: "swift"),
                                         textContent: fileLines.joined(separator: "\n"), diffHunks: [hunk],
                                         transportUsed: .local)
                session.phase = .document(doc)
                session.navigation = CodeNavigation(fileLines: fileLines, hunks: [hunk], showDiff: true, targetLine: nil)
                guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                 windowNumber: 0, context: nil, characters: "s",
                                                 charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1) else {
                    throw AssertionFailure(message: "Could not create S key event", file: #filePath, line: #line)
                }

                try expect(session.canSplitDiff)
                try expect(!session.usesSplitDiff)
                try expect(session.handleKey(key))
                try expect(session.splitDiff && session.usesSplitDiff)
                try expect(session.handleKey(key))
                try expect(!session.splitDiff && !session.usesSplitDiff)

                session.showFile()
                try expect(!session.canSplitDiff)
                try expect(!session.handleKey(key))
                try expect(!session.splitDiff)
                session.navigation = CodeNavigation(fileLines: fileLines, hunks: [], showDiff: false, targetLine: nil)
                try expect(!session.canSplitDiff)
                try expect(!session.handleKey(key))
                try expect(!session.splitDiff)

                session.navigation = CodeNavigation(fileLines: fileLines, hunks: [hunk], showDiff: true, targetLine: nil)
                session.composeSelection()
                try expect(session.queue.draft != nil)
                try expect(session.canSplitDiff)
                try expect(!session.handleKey(key))
                try expect(!session.splitDiff)
            }
        }

        runner.test("diff-view", "split diff switches drafts cleanly between Old and New and preserves side") {
            try await MainActor.run {
                let hunk = UnifiedDiffParser.parse("""
                    @@ -1,1 +1,1 @@
                    -old line one
                    +new line one
                    """)[0]
                let doc = LoadedDocument(target: GlanceTarget(), displayPath: "case.txt",
                                         resolvedPath: "case.txt", kind: .code(language: nil),
                                         textContent: "new line one", diffHunks: [hunk],
                                         transportUsed: .local)
                let session = HUDSession()
                session.present(doc)
                session.navigation = CodeNavigation(fileLines: ["new line one"], hunks: [hunk], showDiff: true, targetLine: nil)
                let oldRow = CodeNavigation.RowID.change(hunk: 0, offset: 0)
                let newRow = CodeNavigation.RowID.change(hunk: 0, offset: 1)

                // Draft on Old, then double-click New without committing first.
                session.navigation?.select(oldRow, extending: false)
                session.composeSelection()
                try expectEqual(session.composerRow, oldRow)
                try expectEqual(session.queue.draft?.anchor, .lines(start: 1, end: 1, symbol: nil, side: .old))
                session.queue.draftText = "Keep old behavior"

                session.navigation?.select(newRow, extending: false)
                session.composeSelection()
                try expectEqual(session.queue.notes.count, 1)
                try expectEqual(session.queue.notes[0].anchor, .lines(start: 1, end: 1, symbol: nil, side: .old))
                try expectEqual(session.composerRow, newRow)
                try expectEqual(session.queue.draft?.anchor, .lines(start: 1, end: 1, symbol: nil, side: nil))
                session.queue.draftText = "Adjust new line"

                // Reverse transition: draft on New, then switch back to Old.
                session.navigation?.select(oldRow, extending: false)
                session.composeSelection()
                try expectEqual(session.queue.notes.count, 2)
                try expectEqual(session.composerRow, oldRow)

                let formatted = SteeringFormatter.format(session.queue.notes)
                try expect(formatted.contains("- case.txt:1 (old): Keep old behavior"), "Missing (old) qualifier: \(formatted)")
                try expect(formatted.contains("- case.txt:1: Adjust new line"), "Unexpected side qualifier on new line: \(formatted)")

                // Legacy 3-field SteeringAnchor.lines JSON still decodes cleanly.
                let legacyJSON = Data(#"{"lines":{"start":5,"end":7,"symbol":"foo"}}"#.utf8)
                let decodedLegacy = try JSONDecoder().decode(SteeringAnchor.self, from: legacyJSON)
                try expectEqual(decodedLegacy, .lines(start: 5, end: 7, symbol: "foo", side: nil))
                let oldAnchor = SteeringAnchor.lines(start: 5, end: 5, symbol: "foo", side: .old)
                let roundTripped = try JSONDecoder().decode(SteeringAnchor.self, from: JSONEncoder().encode(oldAnchor))
                try expectEqual(roundTripped, oldAnchor)
            }
        }

        runner.test("diff-view", "split diff measures horizontal width beyond pane width for long lines") {
            try await MainActor.run {
                let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
                let shortWidth = SplitDiffView.requiredPaneWidth(lines: ["let a = 1"], gutterWidth: 48, font: font, paneWidth: 320)
                try expectEqual(shortWidth, 320)
                let longLine = "let longValue = \"" + String(repeating: "x", count: 160) + "\""
                let longWidth = SplitDiffView.requiredPaneWidth(lines: [longLine], gutterWidth: 48, font: font, paneWidth: 320)
                try expect(longWidth > 900, "Expected horizontal scroll width > 900 for long split line, got \(longWidth)")
            }
        }
        #endif
    }

    private static func expectDiff(_ old: String, _ new: String, removed: [NSRange], added: [NSRange],
                                   file: StaticString = #filePath, line: UInt = #line) throws {
        let ranges = InlineDiff.diff(old: old, new: new)
        try expectEqual(ranges.removed, removed, file: file, line: line)
        try expectEqual(ranges.added, added, file: file, line: line)
    }

    private static func mixedHunk() -> DiffHunk {
        UnifiedDiffParser.parse("""
            @@ -1,9 +1,9 @@ example
             context before
            -let foo = 1
            +let bar = 1
             context between
            -count + 1
            -count + 3
            +count + 2
            +count + 4
            +extra
             another context
            -deleted
             last context
            +added
            -trailing deletion
            """)[0]
    }
}
