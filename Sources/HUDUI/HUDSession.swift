import AppKit
import GlanceCore
import Observation

public enum ImageCompareMode: String, CaseIterable, Sendable {
    case swipe
    case sideBySide
    case afterOnly
}

struct PreparedPreview: Sendable {
    let syntax: SyntaxHighlighter.Analysis
    let deletedLines: [CodeNavigation.RowID: SyntaxHighlighter.Analysis]
    let json: JSONTreeNode?
    let markdown: AttributedString?

    init(_ document: LoadedDocument) {
        let highlighter = SyntaxHighlighter()
        let language = document.language
        let source = document.textContent ?? ""
        syntax = highlighter.analyze(source, language: language)
        var deletedLines: [CodeNavigation.RowID: SyntaxHighlighter.Analysis] = [:]
        for (index, hunk) in document.diffHunks.enumerated() {
            let original = hunk.lines.enumerated().filter { $0.element.kind != .addition }
            guard original.contains(where: { $0.element.kind == .deletion }) else { continue }
            let analysis = highlighter.analyze(original.map(\.element.displayText).joined(separator: "\n"), language: language)
            let source = analysis.code as NSString
            var tokenIndex = 0
            for (lineIndex, change) in original.enumerated() {
                guard lineIndex < analysis.lines.count else { break }
                let range = analysis.lines[lineIndex]
                while tokenIndex < analysis.tokens.count && NSMaxRange(analysis.tokens[tokenIndex].range) <= range.location {
                    tokenIndex += 1
                }
                guard change.element.kind == .deletion else { continue }
                let tokens = analysis.tokens[tokenIndex...].prefix { $0.range.location < NSMaxRange(range) }.compactMap { token in
                    let intersection = NSIntersectionRange(range, token.range)
                    guard intersection.length > 0 else { return nil as SyntaxHighlighter.Token? }
                    return SyntaxHighlighter.Token(range: NSRange(location: intersection.location - range.location,
                                                                length: intersection.length), style: token.style)
                }
                deletedLines[.change(hunk: index, offset: change.offset)] = .init(
                    code: source.substring(with: range), lines: [NSRange(location: 0, length: range.length)],
                    tokens: tokens, symbols: [])
            }
        }
        self.deletedLines = deletedLines
        json = document.kind == .json ? try? JSONTreeNode.parse(source) : nil
        markdown = document.kind == .markdown ? try? AttributedString(markdown: source) : nil
    }
}

private extension LoadedDocument {
    var language: String? {
        switch kind {
        case let .code(language): language ?? URL(fileURLWithPath: resolvedPath).pathExtension
        case .json: "json"
        case .markdown: "markdown"
        default: nil
        }
    }
}

@MainActor
@Observable
final class HUDSession {
    enum Phase {
        case loading(String)
        case empty(title: String, detail: String)
        case error(String)
        case document(LoadedDocument)
    }

    var phase: Phase = .loading("Loading preview…")
    var candidates: [ExtractedCandidate] = []
    var candidateIndex = 0
    var queue = SteeringQueue()
    var review: ReviewContext?
    var navigation: CodeNavigation?
    var code: [NSAttributedString] = []
    var deletedCode: [CodeNavigation.RowID: NSAttributedString] = [:]
    var preview: PreparedPreview?
    var showsPreview = false
    var wrapLines = false
    var splitDiff = false
    var isExpanded = false
    var scrollRequest = 0
    var zoom: CGFloat = 1
    var imageCompareMode: ImageCompareMode = .afterOnly
    private var storedSwipePosition: CGFloat = 0.5
    var swipePosition: CGFloat {
        get { storedSwipePosition }
        set { storedSwipePosition = newValue.isNaN ? 0.5 : min(max(newValue, 0.05), 0.95) }
    }
    var imageSelection: SteeringAnchor?
    var jsonSelection: String?
    var inboxItems: [InboxItem] = []
    var activeInboxID: UUID?
    var showsInboxPopover = false
    var deliveryNotice: DeliveryOutcome?
    var isReviewExpired = false
    var displacedNoteIDs: Set<UUID> = []
    var onParkReview: (@MainActor (UUID) -> Void)?
    var onSelectInboxItem: (@MainActor (UUID) -> Void)?
    var onJumpToOrigin: (@MainActor (UUID?) -> Void)?
    var onReloadDocument: (@MainActor () -> Void)?
    var onCopyRecoverablePayload: (@MainActor (String) -> Void)?
    var onFirstSelectableReady: (@MainActor (String, String?) -> Void)?

    func markReviewExpired() {
        isReviewExpired = true
    }

    func parkReview() {
        guard let review else {
            close?()
            return
        }
        onParkReview?(review.reviewID)
    }

    func applyReloadedDocument(_ document: LoadedDocument) {
        present(document)
    }
    var imageMarkers: [SteeringAnchor] = []
    var composerRow: CodeNavigation.RowID?
    var noteRows: [UUID: CodeNavigation.RowID] = [:]

    var document: LoadedDocument? {
        if case let .document(document) = phase { return document }
        return nil
    }

    var canPreview: Bool { document?.kind == .json && preview?.json != nil || document?.kind == .markdown }
    var usesCode: Bool { navigation != nil && !showsPreview }
    var canSplitDiff: Bool { usesCode && navigation?.isDiff == true && navigation?.hunks.isEmpty == false }
    var usesSplitDiff: Bool { canSplitDiff && splitDiff }
    var hasNotesToSubmit: Bool {
        !queue.notes.isEmpty || !queue.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var requestChangesTitle: String {
        queue.notes.isEmpty ? "Request Changes (⌘↩)" : "Request Changes (\(queue.notes.count)) ⌘↩"
    }

    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored var onSelect: (@Sendable (ExtractedCandidate) -> Void)?
    @ObservationIgnored var onSubmit: (@Sendable ([SteeringNote], Bool) -> Void)?
    @ObservationIgnored var onDismiss: (@Sendable () -> Void)?
    @ObservationIgnored var onCompleteReview: (@Sendable (ReviewDecision, [SteeringNote]) -> Void)?
    @ObservationIgnored var onCaptureSnapshot: (@MainActor (String, Data) -> Void)?
    @ObservationIgnored var onBindNote: (@MainActor (UUID, String) -> Void)?
    @ObservationIgnored var onOpenSettings: (@MainActor () -> Void)?
    @ObservationIgnored var onToggleExpand: (() -> Void)?
    @ObservationIgnored var resolveWebElement: ((SteeringAnchor) -> DOMElementInfo?)?
    @ObservationIgnored var close: (() -> Void)?
    @ObservationIgnored weak var webBrowser: WebBrowser?
    private var webSnapshots: [String: WebSnapshot] = [:]
    private var noteCandidateKeys: [UUID: String] = [:]

    var activeCandidateKey: String? {
        guard let path = document?.resolvedPath else { return nil }
        if candidates.count > 1, candidates.indices.contains(candidateIndex) {
            return "candidate:\(candidateIndex):\(path)"
        }
        return path
    }

    var activeViewID: String {
        activeCandidateKey ?? document?.resolvedPath ?? "empty"
    }

    func recordSnapshot(_ pngData: Data) {
        guard let key = activeCandidateKey else { return }
        onCaptureSnapshot?(key, pngData)
    }

    var webSnapshot: WebSnapshot? {
        get { activeCandidateKey.flatMap { webSnapshots[$0] } }
        set {
            if let key = activeCandidateKey { webSnapshots[key] = newValue }
        }
    }

    var hasWebAnnotations: Bool {
        !webAnnotationIDs.isEmpty || isCurrentDraftImageAnchor
    }

    func clearWebAnnotations() {
        for id in webAnnotationIDs {
            queue.delete(id)
            noteCandidateKeys.removeValue(forKey: id)
        }
        if isCurrentDraftImageAnchor {
            if let id = queue.draft?.id { noteCandidateKeys.removeValue(forKey: id) }
            queue.cancel()
        }
        imageMarkers = []
        imageSelection = nil
    }

    private var webAnnotationIDs: [UUID] {
        queue.notes.filter { isCurrentImageAnchor(noteID: $0.id, path: $0.path, anchor: $0.anchor) }.map(\.id)
    }

    private var isCurrentDraftImageAnchor: Bool {
        guard let draft = queue.draft else { return false }
        return isCurrentImageAnchor(noteID: draft.id, path: draft.path, anchor: draft.anchor)
    }

    private func isCurrentImageAnchor(noteID: UUID, path: String?, anchor: SteeringAnchor?) -> Bool {
        guard isNoteInCurrentCandidate(noteID: noteID, path: path) else { return false }
        switch anchor {
        case .imagePin, .imageBox: return true
        default: return false
        }
    }

    private func isNoteInCurrentCandidate(noteID: UUID, path: String?) -> Bool {
        guard let key = activeCandidateKey else { return false }
        if let bound = noteCandidateKeys[noteID] { return bound == key }
        return path != nil && path == document?.resolvedPath
    }

    func candidateLabel(_ candidate: ExtractedCandidate) -> String {
        for path in [candidate.resolvedPath, candidate.rawPath] where GlanceURLParser.hasWebScheme(path) {
            if let url = URL(string: path), let host = url.host(percentEncoded: false) {
                let authority = url.port.map { "\(host):\($0)" } ?? host
                return authority + url.path
            }
        }
        return URL(fileURLWithPath: candidate.resolvedPath).lastPathComponent
    }

    func finishWebAnnotation() {
        if isCurrentDraftImageAnchor { finishDraft() }
        imageSelection = nil
    }

    func load(_ message: String) {
        preparation?.cancel()
        phase = .loading(message)
    }

    func empty(title: String, detail: String) {
        preparation?.cancel()
        candidates = []
        candidateIndex = 0
        phase = .empty(title: title, detail: detail)
    }

    func fail(_ message: String) {
        preparation?.cancel()
        phase = .error(message)
    }

    func present(_ document: LoadedDocument) {
        preparation?.cancel()
        phase = .document(document)
        if !document.candidates.isEmpty || candidates.isEmpty { candidates = document.candidates }
        let matchesCurrent = candidates.indices.contains(candidateIndex) &&
            candidates[candidateIndex].resolvedPath == document.resolvedPath &&
            candidates[candidateIndex].line == document.target.line &&
            candidates[candidateIndex].column == document.target.column &&
            (document.target.server == nil || candidates[candidateIndex].sourceHint == document.target.server)
        if !matchesCurrent,
           let index = candidates.firstIndex(where: {
               $0.resolvedPath == document.resolvedPath && $0.line == document.target.line && $0.column == document.target.column &&
               (document.target.server == nil || $0.sourceHint == document.target.server)
           }) ?? candidates.firstIndex(where: {
               $0.resolvedPath == document.resolvedPath && $0.line == document.target.line && $0.column == document.target.column
           }) ?? candidates.firstIndex(where: { $0.resolvedPath == document.resolvedPath }) {
            candidateIndex = index
        }
        preview = nil
        navigation = nil
        code = []
        deletedCode = [:]
        zoom = 1
        imageCompareMode = document.beforeBinaryData == nil ? .afterOnly : .swipe
        swipePosition = 0.5
        imageSelection = nil
        jsonSelection = nil
        imageMarkers = []
        composerRow = nil

        switch document.kind {
        case .code, .json, .markdown:
            let showDiff = document.target.mode != .file && !document.diffHunks.isEmpty
            let targetLine = document.target.line ?? document.callouts.first?.startLine
            showsPreview = !showDiff && document.target.mode != .file && document.callouts.isEmpty &&
                (document.kind == .json || document.kind == .markdown)
            preparation = Task { [weak self] in
                let preview = await Task.detached(priority: .userInitiated) { PreparedPreview(document) }.value
                guard !Task.isCancelled, let self else { return }
                self.preview = preview
                if document.kind == .json && preview.json == nil { self.showsPreview = false }
                self.code = preview.syntax.attributedLines()
                self.deletedCode = preview.deletedLines.compactMapValues { $0.attributedLines().first }
                let source = preview.syntax.code as NSString
                self.navigation = CodeNavigation(fileLines: preview.syntax.lines.map { source.substring(with: $0) },
                                                 hunks: document.diffHunks, showDiff: showDiff,
                                                 targetLine: targetLine)
                self.scrollRequest += 1
            }
        case .image, .webURL, .binaryTooLarge, .binaryUnsupported:
            showsPreview = false
        }
    }

    func callouts(atLine line: Int) -> [AgentCallout] {
        document?.callouts.filter { $0.startLine <= line && line <= $0.endLine } ?? []
    }

    func callouts(above row: CodeNavigation.Row) -> [AgentCallout] {
        if let line = row.line?.newLineNumber {
            return callouts(atLine: line).filter { $0.startLine == line }
        }
        if case let .fold(range) = row.id, navigation?.isExpanded(row.id) == false {
            return document?.callouts.filter { range.contains($0.startLine) } ?? []
        }
        return []
    }

    func selectCallout(_ callout: AgentCallout) {
        guard callout.startLine <= callout.endLine else { return }
        finishDraft()
        navigation?.selectFileLines(callout.startLine...callout.endLine)
    }

    func cycleCandidate(backward: Bool) {
        guard candidates.count > 1 else { return }
        selectCandidate((candidateIndex + candidates.count + (backward ? -1 : 1)) % candidates.count)
    }

    func selectCandidate(_ index: Int) {
        guard candidates.indices.contains(index), index != candidateIndex, let onSelect else { return }
        finishDraft()
        candidateIndex = index
        load("Loading \(candidateLabel(candidates[index]))…")
        onSelect(candidates[index])
    }

    func toggleMode() {
        guard navigation != nil else { return }
        finishDraft()
        if showsPreview {
            showsPreview = false
            if navigation?.isDiff == false { navigation?.toggleMode() }
        } else {
            navigation?.toggleMode()
        }
        scrollRequest += 1
    }

    func showFile() {
        guard navigation != nil else { return }
        if showsPreview || navigation?.isDiff == true { finishDraft() }
        showsPreview = false
        if navigation?.isDiff == true { navigation?.toggleMode() }
        scrollRequest += 1
    }

    func showDiff() {
        guard navigation?.hunks.isEmpty == false else { return }
        if showsPreview || navigation?.isDiff == false { finishDraft() }
        showsPreview = false
        if navigation?.isDiff == false { navigation?.toggleMode() }
        scrollRequest += 1
    }

    func togglePreview() {
        guard canPreview else { return }
        finishDraft()
        showsPreview.toggle()
        scrollRequest += 1
    }

    func composeSelection() {
        if case let .fold(range) = navigation?.cursor, usesCode {
            toggleFold(.fold(range))
            return
        }
        if usesCode, let navigation, let row = navigation.selectionEnd {
            let selected = navigation.selectedRows.compactMap(\.line)
            let isOldOnly = !selected.isEmpty && selected.allSatisfy { $0.kind == .deletion }
            let new = selected.compactMap(\.newLineNumber)
            let lines = isOldOnly ? selected.compactMap(\.oldLineNumber) : (new.isEmpty ? selected.compactMap(\.oldLineNumber) : new)
            if let first = lines.min(), let last = lines.max() {
                let firstSymbol = (isOldOnly || new.isEmpty) ? nil : preview?.syntax.symbol(at: first)
                let symbol = firstSymbol == preview?.syntax.symbol(at: last) ? firstSymbol : nil
                begin(.lines(start: first, end: last, symbol: symbol, side: isOldOnly ? .old : nil), row: row)
                return
            }
        }
        begin(imageSelection ?? jsonSelection.map(SteeringAnchor.jsonPath) ?? .file)
    }

    func begin(_ anchor: SteeringAnchor, row: CodeNavigation.RowID? = nil) {
        guard let document, let key = activeCandidateKey else { return }
        let notePath: String
        let element: DOMElementInfo?
        if case .webURL = document.kind,
           case .imagePin = anchor {
            notePath = webSnapshot?.url.absoluteString ?? document.resolvedPath
            element = resolveWebElement?(anchor)
        } else if case .webURL = document.kind,
                  case .imageBox = anchor {
            notePath = webSnapshot?.url.absoluteString ?? document.resolvedPath
            element = resolveWebElement?(anchor)
        } else {
            notePath = document.resolvedPath
            element = nil
        }
        if let draft = queue.draft {
            let sameCandidate = isNoteInCurrentCandidate(noteID: draft.id, path: draft.path)
            guard !sameCandidate || draft.anchor != anchor || draft.path != notePath || composerRow != row else { return }
            queue.commit()
        }
        queue.begin(path: notePath, anchor: anchor, element: element)
        composerRow = row
        if let id = queue.draft?.id {
            noteCandidateKeys[id] = key
            onBindNote?(id, key)
            if let row { noteRows[id] = row }
        }
    }

    func edit(_ note: SteeringNote, row: CodeNavigation.RowID? = nil) {
        queue.commit()
        queue.edit(note.id)
        composerRow = row
        if case let .jsonPath(path) = note.anchor { jsonSelection = path }
        switch document?.kind {
        case .image: imageSelection = note.anchor
        case .webURL where isCurrentImageAnchor(noteID: note.id, path: note.path, anchor: note.anchor):
            imageSelection = note.anchor
        default: break
        }
    }

    func toggleFold(_ row: CodeNavigation.RowID) {
        finishDraft()
        navigation?.toggleFold(row)
        scrollRequest += 1
    }

    private func finishDraft() {
        queue.commit()
        queue.cancel()
    }

    func annotateImage(_ anchor: SteeringAnchor) {
        if !imageMarkers.contains(anchor) { imageMarkers.append(anchor) }
        imageSelection = anchor
        begin(anchor)
    }

    func annotateJSON(_ path: String) {
        jsonSelection = path
        begin(.jsonPath(path))
    }

    func notes(matching anchor: SteeringAnchor) -> [SteeringNote] {
        queue.notes.filter { isNoteInCurrentCandidate(noteID: $0.id, path: $0.path) && $0.anchor == anchor }
    }

    func isComposing(_ anchor: SteeringAnchor) -> Bool {
        guard let draft = queue.draft else { return false }
        return isNoteInCurrentCandidate(noteID: draft.id, path: draft.path) && draft.anchor == anchor
    }

    func abortOrDismiss() {
        if queue.draft != nil {
            queue.cancel()
        } else if document != nil, usesCode && navigation?.hasExplicitSelection == true {
            navigation?.clearSelection()
        } else if document != nil, imageSelection != nil || jsonSelection != nil {
            imageSelection = nil
            jsonSelection = nil
        } else {
            close?()
        }
    }

    func approveReview() {
        guard review?.actions.contains(.approve) == true else { return }
        completeReview(.approved)
    }

    func requestChangesReview() {
        guard review?.actions.contains(.requestChanges) == true else { return }
        completeReview(.changesRequested)
    }

    func dismissReview() {
        guard let completion = onCompleteReview else { return }
        onCompleteReview = nil
        queue = SteeringQueue()
        completion(.dismissed, [])
    }

    private func completeReview(_ decision: ReviewDecision) {
        guard let completion = onCompleteReview else { return }
        onCompleteReview = nil
        let notes = queue.flush()
        close?()
        completion(decision, notes)
    }

    func submit() {
        if let review {
            if hasNotesToSubmit || !review.actions.contains(.approve) {
                requestChangesReview()
            }
            return
        }
        guard hasNotesToSubmit else { return }
        let callback = onSubmit
        let autoEnter = queue.autoEnter
        let notes = queue.flush()
        close?()
        if !notes.isEmpty { callback?(notes, autoEnter) }
    }

    func handleKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let isReturn = [36, 76].contains(event.keyCode)
        if event.keyCode == 53 {
            abortOrDismiss()
            return true
        }
        if modifiers == [.command], event.charactersIgnoringModifiers == "," {
            onOpenSettings?()
            return true
        }
        if let review, modifiers == [.command, .shift],
           event.charactersIgnoringModifiers?.lowercased() == "a" {
            guard review.actions.contains(.approve) else { return false }
            approveReview()
            return true
        }
        if isReturn && modifiers.contains(.command) {
            submit()
            return true
        }
        let isWeb: Bool
        if case .webURL = document?.kind {
            isWeb = true
            // WebKit receives regular keystrokes. Its script handles shortcuts with the DOM focus in hand.
            if webBrowser?.hasFocus == true { return false }
            let key = event.charactersIgnoringModifiers?.lowercased()
            let typing = event.window?.firstResponder is NSTextView
            if !typing, queue.draft == nil, (modifiers.isEmpty || modifiers == [.shift]), key == "a" {
                return webBrowser?.onShortcut?(.annotate) == true
            }
            if !typing, modifiers == [.command], key == "r" {
                return webBrowser?.onShortcut?(.reload) == true
            }
        } else {
            isWeb = false
        }
        if modifiers == [.command], let key = event.charactersIgnoringModifiers, candidates.count > 1 {
            if key == "]" {
                cycleCandidate(backward: false)
                return true
            }
            if key == "[" {
                cycleCandidate(backward: true)
                return true
            }
        }
        if modifiers.contains(.command) || modifiers.contains(.control) || modifiers.contains(.option) { return false }
        if queue.draft != nil {
            if isReturn && !modifiers.contains(.shift) {
                queue.commit()
                return true
            }
            return false
        }
        if event.keyCode == 48 && candidates.count > 1 {
            cycleCandidate(backward: modifiers.contains(.shift))
            return true
        }
        if let key = event.charactersIgnoringModifiers, key.count == 1, let number = Int(key),
           number > 0, candidates.indices.contains(number - 1), candidates.count > 1 {
            selectCandidate(number - 1)
            return true
        }
        if isWeb { return false }
        guard let document else { return false }
        if isReturn || event.charactersIgnoringModifiers == "c" {
            composeSelection()
            return true
        }
        switch event.charactersIgnoringModifiers {
        case "m" where document.beforeBinaryData != nil:
            guard case .image = document.kind else { return false }
            let modes = ImageCompareMode.allCases
            if let index = modes.firstIndex(of: imageCompareMode) {
                imageCompareMode = modes[(index + 1) % modes.count]
            }
        case "d" where navigation != nil:
            toggleMode()
        case "s" where canSplitDiff:
            splitDiff.toggle()
        case "w" where usesCode:
            wrapLines.toggle()
        case "p" where !usesCode && canPreview:
            togglePreview()
        case "p" where canPreview && navigation?.isDiff != true:
            togglePreview()
        case " " where usesCode:
            guard let row = navigation?.cursor, case .fold = row else { return false }
            toggleFold(row)
        case "j", "k", "\u{f700}", "\u{f701}":
            guard usesCode else { return false }
            let forward = event.charactersIgnoringModifiers == "j" || event.keyCode == 125
            navigation?.move(by: forward ? 1 : -1)
            scrollRequest += 1
        case "V" where usesCode:
            navigation?.toggleVisualSelection()
        case "n", "p":
            guard usesCode && navigation?.isDiff == true else { return false }
            navigation?.jumpHunk(forward: event.charactersIgnoringModifiers == "n")
            scrollRequest += 1
        case "+", "=", "-", "0":
            guard case .image = document.kind else { return false }
            switch event.charactersIgnoringModifiers {
            case "0": zoom = 1
            case "-": zoom = max(0.25, zoom / 1.25)
            default: zoom = min(8, zoom * 1.25)
            }
        default:
            return false
        }
        return true
    }
}
