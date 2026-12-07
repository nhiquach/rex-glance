import AppKit
import Foundation
import GlanceCore
#if DEBUG
@testable import HUDUI
import Synchronization
import os
#else
import HUDUI
#endif

enum HUDUITests {
    static func register(_ runner: TestRunner) {
        runner.test("hud", "Swift AST applies distinct styles through Unicode and interpolation") {
            let source = """
            // 🐱 comment
            func saveRemoteFile(_ value: Int) -> String {
                return "🦊 \\(value + 123)" // tail
            }
            """
            let lines = SyntaxHighlighter().highlight(code: source + "\n", language: "Swift")
            try expectEqual(lines.count, 5)
            try expectEqual(lines[2].string, source.components(separatedBy: "\n")[2])
            try expectEqual(lines[4].string, "")
            let tokenColors = Set([
                try color("comment", in: lines[0]),
                try color("func", in: lines[1]),
                try color("saveRemoteFile", in: lines[1]),
                try color("Int", in: lines[1]),
                try color("🦊", in: lines[2]),
                try color("123", in: lines[2])
            ])
            try expectEqual(tokenColors.count, 6)
            try expectEqual(try color("tail", in: lines[2]), try color("comment", in: lines[0]))
        }

        runner.test("hud", "Go, Rust, JavaScript, TypeScript and JSX grammars highlight tokens and extract symbols") {
            let fixtures: [(language: String, source: String, keyword: String, name: String)] = [
                ("go", "func save() int {\n    return 42 // note\n}", "func", "save"),
                ("rs", "fn save() -> i32 {\n    return 42; // note\n}", "fn", "save"),
                ("js", "function save() {\n    return 42; // note\n}", "function", "save"),
                ("typescript", "function save(): number {\n    return 42; // note\n}", "function", "save"),
                ("tsx", "function save() {\n    return <div>{42}</div>; // note\n}", "function", "save"),
                ("jsx", "function save() {\n    return <div>{42}</div>; // note\n}", "function", "save")
            ]
            let highlighter = SyntaxHighlighter()
            for fixture in fixtures {
                let lines = highlighter.highlight(code: fixture.source, language: fixture.language)
                let colors = Set([
                    try color(fixture.keyword, in: lines[0]), try color(fixture.name, in: lines[0]),
                    try color("42", in: lines[1]), try color("note", in: lines[1])
                ])
                try expectEqual(colors.count, 4, fixture.language)
                try expectEqual(highlighter.symbolName(atLine: 2, in: fixture.source, language: fixture.language), fixture.name)
                try expectEqual(highlighter.symbolName(atLine: 4, in: fixture.source, language: fixture.language), nil)
            }
        }

        runner.test("hud", "JSON distinguishes property, string, number and literal; Bash distinguishes command and comment") {
            let highlighter = SyntaxHighlighter()
            let json = highlighter.highlight(code: #"{"key": "text", "n": 42, "ok": true}"#, language: "json")[0]
            try expectEqual(Set([try color("key", in: json), try color("text", in: json),
                                 try color("42", in: json), try color("true", in: json)]).count, 4)
            let bash = highlighter.highlight(code: "save() {\n  echo \"$HOME\" # note\n}", language: "bash")
            try expectEqual(Set([try color("echo", in: bash[1]), try color("$", in: bash[1]),
                                 try color("note", in: bash[1])]).count, 3)
            try expectEqual(highlighter.symbolName(atLine: 2, in: "save() {\n  echo ok\n}", language: "bash"), "save")
        }

        runner.test("hud", "Python, YAML, SQL, Markdown and unknown language fallback") {
            let highlighter = SyntaxHighlighter()
            let python = "class Store:\r\n    def save(self):\r\n        return 42 # note\r\n\r\noutside = 7"
            let lines = highlighter.highlight(code: python, language: "python")
            try expectEqual(lines.count, 5)
            try expectEqual(lines[1].string, "    def save(self):")
            try expectEqual(Set([try color("return", in: lines[2]), try color("42", in: lines[2]),
                                 try color("note", in: lines[2])]).count, 3)
            try expectEqual(highlighter.symbolName(atLine: 3, in: python, language: "py"), "save")
            try expectEqual(highlighter.symbolName(atLine: 1, in: python, language: "python"), "Store")
            try expectEqual(highlighter.symbolName(atLine: 5, in: python, language: "python"), nil)
            let yaml = highlighter.highlight(code: #"timeout: "fast" # hint"#, language: "yaml")[0]
            try expectEqual(Set([try color("timeout", in: yaml), try color("fast", in: yaml),
                                 try color("hint", in: yaml)]).count, 3)
            let sql = highlighter.highlight(code: "SELECT 42 -- note", language: "sql")[0]
            try expectEqual(Set([try color("SELECT", in: sql), try color("42", in: sql),
                                 try color("note", in: sql)]).count, 3)
            let markdown = highlighter.highlight(code: "# Title\nUse `inline` here.", language: "markdown")
            let markdownColors = Set([try color("Title", in: markdown[0]), try color("inline", in: markdown[1])])
            try expectEqual(markdownColors.count, 2)
            let unknown = highlighter.highlight(code: "identifier = 42", language: nil)[0]
            let fallbackColors = Set([try color("identifier", in: unknown), try color("42", in: unknown)])
            try expectEqual(fallbackColors.count, 2)
            try expectEqual(highlighter.highlight(code: "", language: "swift").map(\.string), [""])
        }

        runner.test("hud", "warm lexical fallback highlights a small file in under 20 ms") {
            let code = (1...120).map { "value_\($0) = lookup(\($0), \"text\")  # comment" }.joined(separator: "\n")
            let highlighter = SyntaxHighlighter()
            try expectEqual(highlighter.highlight(code: code, language: "python").count, 120)
            let clock = ContinuousClock()
            let samples = (0..<5).map { _ in
                clock.measure { _ = highlighter.highlight(code: code, language: "python") }
            }.sorted()
            try expect(samples[2] < .milliseconds(20), "Median fallback time was \(samples[2])")
        }

        runner.test("hud", "diff groups hunks, folds unchanged runs and jumps in both directions") {
            let lines = (1...12).map { "line \($0)" }
            var navigation = CodeNavigation(fileLines: lines, hunks: diffHunks(), showDiff: true, targetLine: nil)
            try expectEqual(navigation.rows.map(\.id), [
                .fold(1...1), .hunk(0), .change(hunk: 0, offset: 0), .change(hunk: 0, offset: 1),
                .change(hunk: 0, offset: 2), .fold(4...8), .hunk(1), .change(hunk: 1, offset: 0), .fold(10...12)
            ])
            try expectEqual(navigation.cursor, .change(hunk: 0, offset: 0))
            navigation.jumpHunk(forward: true)
            try expectEqual(navigation.cursor, .change(hunk: 1, offset: 0))
            navigation.jumpHunk(forward: true)
            try expectEqual(navigation.cursor, .change(hunk: 1, offset: 0))
            navigation.jumpHunk(forward: false)
            try expectEqual(navigation.cursor, .change(hunk: 0, offset: 0))
            navigation.move(by: -1)
            try expectEqual(navigation.cursor, .fold(1...1))
            navigation.expand(.fold(1...1))
            try expectEqual(navigation.cursor, .file(1))
            navigation.expand(.fold(4...8))
            try expectEqual(navigation.rows.compactMap { row -> Int? in
                if case let .file(number) = row.id { return number }
                return nil
            }, [1, 4, 5, 6, 7, 8])
            navigation.select(.file(5), extending: false)
            navigation.toggleFold(.fold(4...8))
            try expectEqual(navigation.cursor, .fold(4...8))
            try expect(!navigation.isExpanded(.fold(4...8)))
            navigation.toggleFold(.fold(4...8))
            try expectEqual(navigation.cursor, .file(4))
        }

        runner.test("hud", "target reveal, visual selections, reverse drag and file toggle") {
            let lines = (1...12).map { "line \($0)" }
            var navigation = CodeNavigation(fileLines: lines, hunks: diffHunks(), showDiff: true, targetLine: 6)
            try expectEqual(navigation.cursor, .file(6))
            try expect(navigation.isExpanded(.fold(4...8)))
            navigation.toggleVisualSelection()
            navigation.move(by: 1)
            navigation.move(by: 1)
            try expectEqual(navigation.selectedRows.compactMap(\.lineNumber), [6, 7, 8])
            navigation.move(by: -1)
            try expectEqual(navigation.selectedRows.compactMap(\.lineNumber), [6, 7])
            navigation.toggleVisualSelection()
            try expectEqual(navigation.selectedRows.compactMap(\.lineNumber), [7])
            navigation.toggleMode()
            try expect(!navigation.isDiff)
            try expectEqual(navigation.rows.count, 12)
            navigation.select(.file(10), extending: false)
            navigation.select(.file(8), extending: true)
            try expectEqual(navigation.selectedRows.compactMap(\.lineNumber), [8, 9, 10])
            try expectEqual(navigation.selectionEnd, .file(10))
            navigation.clearSelection()
            try expect(!navigation.hasExplicitSelection)
            try expectEqual(navigation.selectedRows.compactMap(\.lineNumber), [8])
        }

        runner.test("hud", "deletion-only diff has correct gaps and dual gutter coordinates") {
            let deletion = DiffLine(kind: .deletion, oldLineNumber: 3, newLineNumber: nil, text: "removed")
            let hunk = DiffHunk(oldStart: 3, oldCount: 1, newStart: 2, newCount: 0, lines: [deletion])
            let navigation = CodeNavigation(fileLines: ["a", "b", "c"], hunks: [hunk], showDiff: true, targetLine: nil)
            try expectEqual(navigation.rows.map(\.id), [.fold(1...2), .hunk(0), .change(hunk: 0, offset: 0), .fold(3...3)])
            try expectEqual(navigation.selectedRows.first?.line, deletion)
        }

        runner.test("hud", "image pins and reverse boxes map through offset and scaling into natural pixels") {
            let coordinates = ImageCoordinates(bounds: CGRect(x: 20, y: 30, width: 200, height: 100),
                                               pixelWidth: 800, pixelHeight: 400)
            try expectEqual(coordinates.pin(at: CGPoint(x: 70, y: 55)), .imagePin(x: 200, y: 100))
            try expectEqual(coordinates.pin(at: CGPoint(x: 220, y: 130)), .imagePin(x: 799, y: 399))
            try expectEqual(coordinates.pin(at: CGPoint(x: 19, y: 30)), nil)
            try expectEqual(coordinates.box(from: CGPoint(x: 120, y: 80), to: CGPoint(x: 70, y: 55)),
                            .imageBox(x: 200, y: 100, width: 200, height: 100))
            try expectEqual(coordinates.box(from: CGPoint(x: 120, y: 80), to: CGPoint(x: 260, y: 200)),
                            .imageBox(x: 400, y: 200, width: 400, height: 200))
            try expectEqual(coordinates.box(from: CGPoint(x: 70, y: 55), to: CGPoint(x: 70, y: 75)),
                            .imagePin(x: 200, y: 100))
            let empty = ImageCoordinates(bounds: .zero, pixelWidth: 1, pixelHeight: 1)
            try expectEqual(empty.pin(at: .zero), nil)
        }

        runner.test("hud", "JSON paths address nested objects, arrays, and escaped keys exactly") {
            let tree = try JSONTreeNode.parse(#"{"server":{"timeoutMs":18},"weird.key":[true,null,{"a\"b":7}],"":[]}"#)
            try expectEqual(tree.path, "$")
            try expectEqual(tree.children?.map(\.path), [#"$[""]"#, "$.server", #"$["weird.key"]"#])
            try expectEqual(tree.children?[0].children?.count, 0)
            try expectEqual(tree.children?[1].children?.first?.path, "$.server.timeoutMs")
            try expectEqual(tree.children?[1].children?.first?.value, "18")
            let array = tree.children?[2].children
            try expectEqual(array?[0].value, "true")
            try expectEqual(array?[1].value, "null")
            try expectEqual(array?[2].children?.first?.path, #"$["weird.key"][2]["a\"b"]"#)
            try expectEqual(try JSONTreeNode.parse("false").value, "false")
            try expectEqual(try? JSONTreeNode.parse("{partial"), nil)
        }

        runner.test("hud", "notes persist across paths, edits keep identity, and flush includes the draft") {
            var queue = SteeringQueue()
            let anchor = SteeringAnchor.lines(start: 4, end: 8, symbol: "save")
            queue.begin(path: "/project/a.swift", anchor: anchor)
            queue.draftText = "  add a retry  "
            try expect(queue.commit())
            guard let first = queue.notes.first else { throw AssertionFailure(message: "Missing first note", file: #filePath, line: #line) }
            queue.begin(path: "/project/b.json", anchor: .jsonPath("$.server"))
            queue.draftText = "configure server"
            try expect(queue.commit())
            let second = queue.notes[1]
            queue.edit(first.id)
            queue.draftText = "cancel this edit"
            queue.cancel()
            try expectEqual(queue.notes[0].note, "add a retry")
            queue.edit(first.id)
            queue.draftText = "limit retries"
            try expect(queue.commit())
            try expectEqual(queue.notes[0].id, first.id)
            try expectEqual(queue.notes[0].anchor, anchor)
            queue.edit(second.id)
            queue.delete(second.id)
            try expectEqual(queue.draft, nil)
            queue.begin(path: "/project/icon.png", anchor: .imagePin(x: 2, y: 3))
            queue.draftText = "move this\npin"
            queue.autoEnter = true
            let sent = queue.flush()
            try expectEqual(sent.map(\.path), ["/project/a.swift", "/project/icon.png"])
            try expectEqual(sent.map(\.note), ["limit retries", "move this\npin"])
            try expect(queue.autoEnter)
            try expectEqual(queue.flush(), [])
            queue.begin(path: "/project/empty", anchor: .file)
            queue.draftText = " \n "
            try expect(!queue.commit())
            try expectEqual(queue.flush(), [])
            try expectEqual(queue.draft, nil)
        }

#if DEBUG
        runner.test("hud", "callouts match working tree lines in Diff and File and supply the default target") {
            let first = AgentCallout(startLine: 5, endLine: 9, message: "Check this range", severity: .warning)
            let overlapping = AgentCallout(startLine: 7, message: "Is this intentional?", severity: .question)
            let replacement = AgentCallout(startLine: 2, message: "Changed line")
            let folded = AgentCallout(startLine: 11, message: "Unchanged line")
            let callouts = [first, overlapping, replacement, folded]
            let session = await HUDSession()

            for (mode, line, expectedCursor) in [
                (TargetMode.diff, nil as Int?, CodeNavigation.RowID.file(5)),
                (.file, nil, .file(5)),
                (.diff, 2, .change(hunk: 0, offset: 1))
            ] {
                let document = LoadedDocument(
                    target: GlanceTarget(line: line, mode: mode), displayPath: "sample.txt", resolvedPath: "/sample.txt",
                    kind: .code(language: nil), textContent: (1...12).map { "line \($0)" }.joined(separator: "\n"),
                    callouts: callouts, diffHunks: diffHunks(), transportUsed: .local
                )
                await session.present(document)
                let deadline = ContinuousClock.now + .seconds(2)
                while await MainActor.run(body: { session.navigation == nil }), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }

                try await MainActor.run {
                    try expectEqual(session.navigation?.isDiff, mode == .diff)
                    try expectEqual(session.navigation?.cursor, expectedCursor)
                    try expectEqual(session.callouts(atLine: 7), [first, overlapping])
                    try expectEqual(session.callouts(atLine: 9), [first])
                    try expectEqual(session.callouts(atLine: 10), [])
                    guard let navigation = session.navigation else { return }
                    let placed = navigation.rows.flatMap { session.callouts(above: $0) }
                    try expectEqual(placed, [replacement, first, overlapping, folded])
                    if mode == .diff {
                        let lines = navigation.rows.filter { $0.lineNumber == 2 }
                        try expectEqual(lines.map { session.callouts(above: $0) }, [[], [replacement]])
                        let gap = navigation.rows.filter { $0.id == .fold(10...12) }
                        try expectEqual(gap.flatMap { session.callouts(above: $0) }, [folded])
                    }
                    session.selectCallout(first)
                    try expectEqual(session.navigation?.selectedRows.compactMap { $0.line?.newLineNumber },
                                    Array(5...9))
                    let compose = try keyEvent("c", code: 8)
                    try expect(session.handleKey(compose))
                    try expectEqual(session.queue.draft?.anchor, .lines(start: 5, end: 9, symbol: nil))
                    session.queue.cancel()
                }
            }
        }

        runner.test("hud", "comparison images default to Swipe, cycle with M, and clamp the divider") {
            try await MainActor.run {
                let session = HUDSession()
                let image = LoadedDocument(target: GlanceTarget(), displayPath: "after.png", resolvedPath: "/after.png",
                                           kind: .image(mimeType: "image/png"), beforeDisplayPath: "before.png",
                                           beforeBinaryData: Data([1]), transportUsed: .local)
                session.present(image)
                try expectEqual(session.swipePosition, 0.5)
                try expectEqual(session.imageCompareMode, .swipe)
                let modeKey = try keyEvent("m", code: 46)
                for mode in [ImageCompareMode.sideBySide, .afterOnly, .swipe] {
                    try expect(session.handleKey(modeKey))
                    try expectEqual(session.imageCompareMode, mode)
                }
                session.swipePosition = -0.25
                try expectEqual(session.swipePosition, 0.05)
                session.swipePosition = 1.25
                try expectEqual(session.swipePosition, 0.95)
                session.swipePosition = 0.35
                try expectEqual(session.swipePosition, 0.35)
                session.swipePosition = .nan
                try expectEqual(session.swipePosition, 0.5)
                session.swipePosition = 0.8
                session.present(reviewDocument(ExtractedCandidate(rawPath: "/single.png", resolvedPath: "/single.png")))
                try expectEqual(session.imageCompareMode, .afterOnly)
                try expectEqual(session.swipePosition, 0.5)
                try expect(!session.handleKey(modeKey))
            }
        }

        runner.test("hud", "comparison pins and boxes use the After image's pixels at shared zoom") {
            let after = CGSize(width: 800, height: 400)
            let before = CGSize(width: 1000, height: 600)
            let pin = SteeringAnchor.imagePin(x: 200, y: 100)
            let box = SteeringAnchor.imageBox(x: 200, y: 100, width: 400, height: 200)
            for mode in ImageCompareMode.allCases {
                let isSideBySide = mode == .sideBySide
                let panel = CGSize(width: isSideBySide ? 250 : 500, height: 300)
                let scale = ImageCoordinates.fittedScale(pixelSize: isSideBySide ? before : after,
                                                         available: panel, zoom: 2)
                let origin = CGPoint(x: isSideBySide ? before.width * scale + 12 : 0, y: 22)
                let coordinates = ImageCoordinates(
                    bounds: CGRect(origin: origin, size: CGSize(width: after.width * scale, height: after.height * scale)),
                    pixelWidth: Int(after.width), pixelHeight: Int(after.height)
                )
                let start = CGPoint(x: origin.x + 200 * scale, y: origin.y + 100 * scale)
                let end = CGPoint(x: origin.x + 600 * scale, y: origin.y + 300 * scale)
                try expectEqual(coordinates.pin(at: start), pin)
                try expectEqual(coordinates.box(from: end, to: start), box)
                try expectEqual(coordinates.viewRect(for: box),
                                CGRect(origin: start, size: CGSize(width: 400 * scale, height: 200 * scale)))
                if isSideBySide { try expectEqual(coordinates.pin(at: CGPoint(x: 5, y: 50)), nil) }
            }
        }

        runner.test("hud", "Command–Shift–A approves a review once and flushes queued notes and draft") {
            try await MainActor.run {
                let controller = HUDWindowController()
                let context = ReviewContext(reviewID: UUID(), question: "Ready to ship?")
                let session = controller.reviewSession(for: context)
                let completed = reviewResults(for: session, context: context)
                try expectEqual(session.review, context)
                session.queue.begin(path: "/first.swift", anchor: .file)
                session.queue.draftText = "Checked the behavior"
                try expect(session.queue.commit())
                session.queue.begin(path: "/second.swift", anchor: .lines(start: 4, end: 7, symbol: "save"))
                session.queue.draftText = "Also checked this"

                let approve = try keyEvent("A", code: 0, modifiers: [.command, .shift])
                try expect(session.handleKey(approve))
                controller.dismiss()
                try expect(session.handleKey(approve))
                let results = completed.withLock { $0 }
                try expectEqual(results.map(\.decision), [.approved])
                try expectEqual(results.first?.notes.map(\.note), ["Checked the behavior", "Also checked this"])
                try expectEqual(session.queue.notes, [])
                try expectEqual(session.queue.draft, nil)
            }
        }

        runner.test("hud", "switching review candidates preserves notes for Command–Return") {
            try await MainActor.run {
                let controller = HUDWindowController()
                let context = ReviewContext(reviewID: UUID(), question: "Check both images")
                let session = controller.reviewSession(for: context)
                let completed = reviewResults(for: session, context: context)
                let selected = Mutex<[ExtractedCandidate]>([])
                session.onSelect = { candidate in selected.withLock { $0.append(candidate) } }
                let candidates = ["/a.png", "/b.png"].map {
                    ExtractedCandidate(rawPath: $0, resolvedPath: $0)
                }
                session.present(reviewDocument(candidates[0], candidates: candidates))
                session.annotateImage(.imagePin(x: 12, y: 20))
                session.queue.draftText = "Align this pin"
                let next = try keyEvent("]", code: 30, modifiers: .command)
                try expect(session.handleKey(next))
                try expectEqual(session.review, context)
                try expectEqual(selected.withLock { $0 }, [candidates[1]])
                try expectEqual(session.queue.notes.map(\.path), ["/a.png"])

                let nextSession = controller.reviewSession(for: context)
                try expect(nextSession === session)
                nextSession.present(reviewDocument(candidates[1]))
                try expectEqual(nextSession.candidates, candidates)
                try expectEqual(nextSession.candidateIndex, 1)
                nextSession.annotateImage(.imageBox(x: 5, y: 8, width: 12, height: 20))
                nextSession.queue.draftText = "Tighten this crop"
                try expectEqual(nextSession.requestChangesTitle, "Request Changes (1) ⌘↩")
                let send = try keyEvent("\r", code: 36, modifiers: .command)
                try expect(nextSession.handleKey(send))
                controller.dismiss()

                let results = completed.withLock { $0 }
                try expectEqual(results.map(\.decision), [.changesRequested])
                try expectEqual(results.first?.notes.map(\.path), candidates.map(\.resolvedPath))
                try expectEqual(results.first?.notes.map(\.note), ["Align this pin", "Tighten this crop"])
                try expectEqual(results.first?.notes.map(\.anchor), [
                    .imagePin(x: 12, y: 20), .imageBox(x: 5, y: 8, width: 12, height: 20)
                ])
            }
        }

        runner.test("hud", "Escape clears the draft and selection before dismissing a review once") {
            try await MainActor.run {
                let controller = HUDWindowController()
                let context = ReviewContext(reviewID: UUID())
                let session = controller.reviewSession(for: context)
                let completed = reviewResults(for: session, context: context)
                session.present(reviewDocument(ExtractedCandidate(rawPath: "/a.png", resolvedPath: "/a.png")))
                session.annotateImage(.imagePin(x: 1, y: 2))
                session.queue.draftText = "Queued feedback"
                try expect(session.queue.commit())
                session.annotateImage(.imagePin(x: 3, y: 4))
                session.queue.draftText = "Discarded draft"

                let escape = try keyEvent("\u{1b}", code: 53)
                try expect(session.handleKey(escape))
                try expectEqual(session.queue.draft, nil)
                try expect(session.imageSelection != nil)
                try expect(session.handleKey(escape))
                try expectEqual(session.imageSelection, nil)
                try expectEqual(completed.withLock { $0.count }, 0)
                try expect(session.handleKey(escape))
                controller.dismiss()
                try expectEqual(completed.withLock { $0 }, [
                    ReviewResult(reviewID: context.reviewID, decision: .dismissed)
                ])
            }
        }

        runner.test("hud", "review shortcuts respect allowed actions and empty feedback requires intent") {
            try await MainActor.run {
                let controller = HUDWindowController()
                let send = try keyEvent("\r", code: 36, modifiers: .command)
                let approve = try keyEvent("a", code: 0, modifiers: [.command, .shift])

                let both = ReviewContext(reviewID: UUID())
                let bothSession = controller.reviewSession(for: both)
                let bothResults = reviewResults(for: bothSession, context: both)
                bothSession.queue.begin(path: "/a.swift", anchor: .file)
                bothSession.queue.draftText = "  \n "
                try expect(bothSession.handleKey(send))
                try expectEqual(bothResults.withLock { $0 }, [])
                bothSession.requestChangesReview()
                try expectEqual(bothResults.withLock { $0.map(\.decision) }, [.changesRequested])

                let requestOnly = ReviewContext(reviewID: UUID(), actions: [.requestChanges])
                let requestSession = controller.reviewSession(for: requestOnly)
                let requestResults = reviewResults(for: requestSession, context: requestOnly)
                try expect(!requestSession.handleKey(approve))
                try expectEqual(requestResults.withLock { $0 }, [])
                try expect(requestSession.handleKey(send))
                try expectEqual(requestResults.withLock { $0 }, [
                    ReviewResult(reviewID: requestOnly.reviewID, decision: .changesRequested)
                ])

                let approveOnly = ReviewContext(reviewID: UUID(), actions: [.approve])
                let approveSession = controller.reviewSession(for: approveOnly)
                let approveResults = reviewResults(for: approveSession, context: approveOnly)
                approveSession.queue.begin(path: "/a.swift", anchor: .file)
                approveSession.queue.draftText = "One note"
                try expect(approveSession.handleKey(send))
                try expectEqual(approveResults.withLock { $0 }, [])
                try expect(approveSession.handleKey(approve))
                try expectEqual(approveResults.withLock { $0.map(\.decision) }, [.approved])
            }
        }

        runner.test("hud", "a new review dismisses the previous one and starts with a fresh queue") {
            try await MainActor.run {
                let controller = HUDWindowController()
                let old = ReviewContext(reviewID: UUID())
                let oldSession = controller.reviewSession(for: old)
                let oldResults = reviewResults(for: oldSession, context: old)
                oldSession.queue.begin(path: "/a.swift", anchor: .file)
                oldSession.queue.draftText = "Old review"
                try expect(oldSession.queue.commit())

                let new = ReviewContext(reviewID: UUID())
                let newSession = controller.reviewSession(for: new)
                let newResults = reviewResults(for: newSession, context: new)
                try expect(oldSession !== newSession)
                try expectEqual(oldResults.withLock { $0 }, [
                    ReviewResult(reviewID: old.reviewID, decision: .dismissed)
                ])
                try expectEqual(newSession.queue.notes, [])
                oldSession.close?()
                try expectEqual(newResults.withLock { $0 }, [])
                controller.dismiss()
                try expectEqual(newResults.withLock { $0.map(\.decision) }, [.dismissed])
            }
        }

        runner.test("hud", "Tab cycles candidate files and Command–Return sends the queued notes and draft") {
            try await MainActor.run {
                struct Recorded {
                    var selected: [String] = []
                    var notes: [SteeringNote] = []
                    var autoEnter = false
                    var dismissed = false
                    var dismissedBeforeSend = false
                }
                let recorded = Mutex(Recorded())
                let candidates = ["/a.png", "/b.png", "/c.png"].map {
                    ExtractedCandidate(rawPath: $0, resolvedPath: $0)
                }
                func document(_ index: Int) -> LoadedDocument {
                    let path = candidates[index].resolvedPath
                    return LoadedDocument(target: GlanceTarget(path: path), displayPath: path, resolvedPath: path,
                                          kind: .image(mimeType: "image/png"), candidates: candidates,
                                          transportUsed: .local)
                }

                let session = HUDSession()
                session.onSelect = { candidate in recorded.withLock { $0.selected.append(candidate.resolvedPath) } }
                session.close = { recorded.withLock { $0.dismissed = true } }
                session.onSubmit = { notes, autoEnter in
                    recorded.withLock {
                        $0.notes = notes
                        $0.autoEnter = autoEnter
                        $0.dismissedBeforeSend = $0.dismissed
                    }
                }

                session.present(document(0))
                session.annotateImage(.imagePin(x: 10, y: 20))
                session.queue.draftText = "first marker"
                let returnKey = try keyEvent("\r", code: 36)
                try expect(session.handleKey(returnKey))
                let tab = try keyEvent("\t", code: 48)
                try expect(session.handleKey(tab))
                let backTab = try keyEvent("\t", code: 48, modifiers: .shift)
                try expect(session.handleKey(backTab))
                try expect(session.handleKey(backTab))
                try expectEqual(recorded.withLock { $0.selected }, ["/b.png", "/a.png", "/c.png"])
                session.present(document(2))
                session.annotateImage(.imageBox(x: 5, y: 7, width: 20, height: 25))
                session.queue.draftText = "last marker"
                session.queue.autoEnter = true
                let send = try keyEvent("\r", code: 36, modifiers: .command)
                try expect(session.handleKey(send))
                let result = recorded.withLock { $0 }
                try expectEqual(result.notes.map(\.path), ["/a.png", "/c.png"])
                try expectEqual(result.notes.map(\.note), ["first marker", "last marker"])
                try expect(result.autoEnter && result.dismissedBeforeSend)
                try expectEqual(session.queue.notes, [])
            }
        }
#endif
    }

#if DEBUG
    @MainActor
    private static func reviewResults(for session: HUDSession, context: ReviewContext) -> OSAllocatedUnfairLock<[ReviewResult]> {
        let results = OSAllocatedUnfairLock(initialState: [ReviewResult]())
        session.onCompleteReview = { decision, notes in
            results.withLock { $0.append(ReviewResult(reviewID: context.reviewID, decision: decision, notes: notes)) }
        }
        return results
    }

    private static func reviewDocument(_ candidate: ExtractedCandidate,
                                       candidates: [ExtractedCandidate] = []) -> LoadedDocument {
        LoadedDocument(target: GlanceTarget(path: candidate.resolvedPath), displayPath: candidate.rawPath,
                       resolvedPath: candidate.resolvedPath, kind: .image(mimeType: "image/png"),
                       candidates: candidates, transportUsed: .local)
    }

    private static func keyEvent(_ characters: String, code: UInt16,
                                 modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                          windowNumber: 0, context: nil, characters: characters,
                                          charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else {
            throw AssertionFailure(message: "Could not create key event", file: #filePath, line: #line)
        }
        return event
    }
#endif

    private static func color(_ token: String, in line: NSAttributedString) throws -> NSColor {
        let range = (line.string as NSString).range(of: token)
        guard range.location != NSNotFound,
              let color = line.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor else {
            throw AssertionFailure(message: "Missing color for \(token) in \(line.string)", file: #filePath, line: #line)
        }
        return color
    }

    private static func diffHunks() -> [DiffHunk] {
        [
            DiffHunk(oldStart: 2, oldCount: 2, newStart: 2, newCount: 2, lines: [
                DiffLine(kind: .deletion, oldLineNumber: 2, newLineNumber: nil, text: "old"),
                DiffLine(kind: .addition, oldLineNumber: nil, newLineNumber: 2, text: "line 2"),
                DiffLine(kind: .context, oldLineNumber: 3, newLineNumber: 3, text: "line 3")
            ]),
            DiffHunk(oldStart: 9, oldCount: 0, newStart: 9, newCount: 1, lines: [
                DiffLine(kind: .addition, oldLineNumber: nil, newLineNumber: 9, text: "line 9")
            ])
        ]
    }
}
