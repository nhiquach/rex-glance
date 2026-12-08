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

    init(_ document: LoadedDocument, hunks: [DiffHunk]) {
        let highlighter = SyntaxHighlighter()
        let language = document.language
        let source = document.textContent ?? ""
        syntax = highlighter.analyze(source, language: language)
        deletedLines = Self.analyzeDeletedLines(in: hunks, language: language)
        json = document.kind == .json ? try? JSONTreeNode.parse(source) : nil
        markdown = document.kind == .markdown ? try? AttributedString(markdown: source) : nil
    }

    static func analyzeDeletedLines(in hunks: [DiffHunk], language: String?) -> [CodeNavigation.RowID: SyntaxHighlighter.Analysis] {
        let highlighter = SyntaxHighlighter()
        var deletedLines: [CodeNavigation.RowID: SyntaxHighlighter.Analysis] = [:]
        for (index, hunk) in hunks.enumerated() {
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
        return deletedLines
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

struct SearchMatch: Equatable {
    let rowID: CodeNavigation.RowID
    let lineNumber: Int?
    let side: DiffSide?
    let range: NSRange
    var foldedRange: ClosedRange<Int>?
}

struct QuickSwitcherItem: Identifiable, Equatable {
    enum ID: Hashable {
        case inbox(UUID)
        case candidate(Int)
        case symbol(Int)
    }

    let id: ID
    let title: String
    let detail: String
    var status: String? = nil

    var category: String {
        switch id {
        case .inbox: "Review"
        case .candidate: "File"
        case .symbol: "Symbol"
        }
    }
}

// A review session can restore complete notes, including their IDs and attachment metadata.
struct HUDSteeringQueue {
    typealias Draft = SteeringQueue.Draft

    private(set) var notes: [SteeringNote] = []
    private(set) var draft: Draft?
    var autoEnter = false

    var draftText: String {
        get { draft?.text ?? "" }
        set { draft?.text = newValue }
    }

    mutating func restore(_ snapshot: ParkedDraftSnapshot) {
        notes = snapshot.notes
        draft = nil
        if let path = snapshot.draftPath, let anchor = snapshot.draftAnchor {
            draft = Draft(
                id: snapshot.draftID ?? UUID(), path: path, anchor: anchor,
                text: snapshot.draftText, element: snapshot.draftElement
            )
        }
    }

    mutating func begin(path: String, anchor: SteeringAnchor, element: DOMElementInfo? = nil) {
        draft = Draft(id: UUID(), path: path, anchor: anchor, text: "", element: element)
    }

    mutating func edit(_ id: UUID) {
        guard let note = notes.first(where: { $0.id == id }) else { return }
        draft = Draft(id: id, path: note.path, anchor: note.anchor, text: note.note, element: note.element)
    }

    @discardableResult
    mutating func commit() -> Bool {
        guard let draft else { return false }
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        let note = SteeringNote(id: draft.id, path: draft.path, anchor: draft.anchor, note: text, element: draft.element)
        if let index = notes.firstIndex(where: { $0.id == draft.id }) {
            notes[index] = note
        } else {
            notes.append(note)
        }
        self.draft = nil
        return true
    }

    mutating func cancel() { draft = nil }

    mutating func delete(_ id: UUID) {
        notes.removeAll { $0.id == id }
        if draft?.id == id { cancel() }
    }

    mutating func flush() -> [SteeringNote] {
        commit()
        cancel()
        let submitted = notes
        notes = []
        return submitted
    }
}

enum ApprovalBlockNotice: Equatable {
    case drifted(changedPaths: [String], addedPaths: [String], deletedPaths: [String])
    case unreachable(detail: String)

    var title: String {
        switch self {
        case .drifted: "File changed — Reload (⌘R)"
        case .unreachable: "Host unreachable — Retry Approve"
        }
    }

    var detail: String {
        switch self {
        case let .drifted(changed, added, deleted):
            return [("Changed", changed), ("Added", added), ("Deleted", deleted)].compactMap { label, paths in
                guard !paths.isEmpty else { return nil }
                let names = paths.map { URL(fileURLWithPath: $0).lastPathComponent }
                return "\(label) (\(paths.count)) · \(names.joined(separator: ", "))"
            }.joined(separator: "\n")
        case let .unreachable(detail):
            return detail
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
    var queue = HUDSteeringQueue()
    var review: ReviewContext? {
        didSet {
            if oldValue?.reviewID != review?.reviewID {
                cancelApprovalValidation()
                approvalBlockNotice = nil
                showDeltaOnly = review?.followUp?.defaultToDelta ?? true
                resolvedAmbiguousAnchors = [:]
            } else if showDeltaOnly, oldValue?.followUp != review?.followUp,
                      let document, navigation?.hunks != effectiveDiffHunks(for: document) {
                rebuildScopeNavigation(for: document)
            }
        }
    }
    var showDeltaOnly = true
    var resolvedAmbiguousAnchors: [UUID: Int] = [:]
    var isValidatingApproval = false
    private(set) var isLoadingCandidate = false
    var approvalBlockNotice: ApprovalBlockNotice?
    var navigation: CodeNavigation?
    var code: [NSAttributedString] = []
    var deletedCode: [CodeNavigation.RowID: NSAttributedString] = [:]
    var preview: PreparedPreview?
    var showsPreview = false
    var wrapLines = false
    var splitDiff = false
    var isExpanded = false
    var scrollRequest = 0
    var isSearching = false
    var searchQuery = ""
    private(set) var searchMatches: [SearchMatch] = []
    private(set) var activeSearchMatchIndex = 0
    private var searchIndicesByRow: [CodeNavigation.RowID: [Int]] = [:]
    var isSearchFieldFocused = false
    private(set) var searchFocusRequest = 0
    var isSwitcherOpen = false
    var switcherQuery = "" {
        didSet { switcherSelectionIndex = 0 }
    }
    private(set) var switcherSelectionIndex = 0
    var zoom: CGFloat = 1
    var webReconnectGeneration = 0
    var webLastDisplayURL: URL?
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
        cancelApprovalValidation()
        isReviewExpired = true
    }

    func parkReview() {
        cancelApprovalValidation()
        guard let review else {
            close?()
            return
        }
        onParkReview?(review.reviewID)
    }

    var isLoadingReview: Bool {
        review == nil && inboxItems.contains { $0.id == activeInboxID && $0.kind == .reviewRequest }
    }
    var webAnnotating = false
    var imageMarkers: [SteeringAnchor] = []
    var composerRow: CodeNavigation.RowID?
    var noteRows: [UUID: CodeNavigation.RowID] = [:]

    var document: LoadedDocument? {
        if case let .document(document) = phase { return document }
        return nil
    }

    var isFollowUpReview: Bool { review?.followUp != nil }

    var activeDeltaHunks: [DiffHunk] {
        guard let path = document?.resolvedPath else { return [] }
        return review?.followUp?.deltaHunksByPath[path] ?? []
    }

    private var priorNotesForDocument: [PriorNoteResolution] {
        guard let path = document?.resolvedPath else { return [] }
        return review?.followUp?.priorNotesByPath[path] ?? []
    }

    var activePriorNotes: [PriorNoteResolution] {
        priorNotesForDocument.map(resolvingPriorNote)
    }

    private func validAmbiguousStart(for resolution: PriorNoteResolution) -> Int? {
        guard resolution.kind == .ambiguous,
              let start = resolvedAmbiguousAnchors[resolution.id],
              resolution.candidateStartLines.contains(start) else { return nil }
        return start
    }

    private func resolvingPriorNote(_ resolution: PriorNoteResolution) -> PriorNoteResolution {
        guard let start = validAmbiguousStart(for: resolution) else {
            return resolution
        }
        var resolved = resolution
        resolved.resolvedStartLine = start
        if case let .lines(originalStart, originalEnd, _, _) = resolution.note.anchor {
            resolved.resolvedEndLine = start + max(0, originalEnd - originalStart)
        } else {
            resolved.resolvedEndLine = start
        }
        return resolved
    }

    var unresolvedPriorNotes: [PriorNoteResolution] {
        priorNotesForDocument.filter {
            $0.kind == .deleted || ($0.kind == .ambiguous && validAmbiguousStart(for: $0) == nil)
        }
    }

    var fileLevelPriorNotes: [PriorNoteResolution] {
        priorNotesForDocument.filter {
            if case .lines = $0.note.anchor { return false }
            return true
        }
    }

    func priorNotes(atNewLine line: Int) -> [PriorNoteResolution] {
        priorNotesForDocument.compactMap { resolution in
            let start: Int? = switch resolution.kind {
            case .deleted: nil
            case .ambiguous: validAmbiguousStart(for: resolution)
            case .exact, .moved: resolution.resolvedStartLine
            }
            return start == line ? resolvingPriorNote(resolution) : nil
        }
    }

    func candidateDeltaTag(for candidate: ExtractedCandidate) -> DeltaCandidateTag? {
        review?.followUp?.candidateTags[candidate.resolvedPath]
    }

    func effectiveDiffHunks(for document: LoadedDocument) -> [DiffHunk] {
        if let followUp = review?.followUp, showDeltaOnly {
            return followUp.deltaHunksByPath[document.resolvedPath] ?? []
        }
        return document.diffHunks
    }

    var canPreview: Bool { document?.kind == .json && preview?.json != nil || document?.kind == .markdown }
    var usesCode: Bool { navigation != nil && !showsPreview }
    var canSplitDiff: Bool { usesCode && navigation?.isDiff == true && navigation?.hunks.isEmpty == false }
    var usesSplitDiff: Bool { canSplitDiff && splitDiff }
    var canJumpToOrigin: Bool {
        review?.canJumpToOrigin == true || document?.target.blockID != nil || activeInboxID != nil
    }
    var canReloadDocument: Bool {
        switch document?.kind {
        case .code, .json, .markdown: true
        default: false
        }
    }
    var displacedNotes: [SteeringNote] {
        queue.notes.filter {
            displacedNoteIDs.contains($0.id) && isNoteInCurrentCandidate(noteID: $0.id, path: $0.path)
        }
    }
    var hasNotesToSubmit: Bool {
        !queue.notes.isEmpty || !queue.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var requestChangesTitle: String {
        queue.notes.isEmpty ? "Request Changes (⌘↩)" : "Request Changes (\(queue.notes.count)) ⌘↩"
    }

    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private var approvalValidationTask: Task<Void, Never>?
    @ObservationIgnored private var awaitsFirstSelectable = false
    @ObservationIgnored var onSelect: (@Sendable (ExtractedCandidate) -> Void)?
    @ObservationIgnored var onSubmit: (@Sendable ([SteeringNote], Bool) -> Void)?
    @ObservationIgnored var onDismiss: (@Sendable () -> Void)?
    @ObservationIgnored var onCompleteReview: (@Sendable (ReviewDecision, [SteeringNote]) -> Void)?
    @ObservationIgnored var onValidateApprove: (@MainActor (UUID) async -> ApprovalValidationResult)?
    @ObservationIgnored var onReconnectWebForward: (@MainActor () -> Void)?
    @ObservationIgnored var onCaptureSnapshot: (@MainActor (String, Data) -> Void)?
    @ObservationIgnored var onBindNote: (@MainActor (UUID, String) -> Void)?
    @ObservationIgnored var onOpenSettings: (@MainActor () -> Void)?
    @ObservationIgnored var onToggleExpand: (() -> Void)?
    @ObservationIgnored var resolveWebElement: ((SteeringAnchor) -> DOMElementInfo?)?
    @ObservationIgnored var close: (() -> Void)?
    @ObservationIgnored weak var webBrowser: WebBrowser?
    private var webSnapshots: [String: WebSnapshot] = [:]
    private var restoredCursorLine: Int?
    private var needsRestoredNoteRows = false
    private var noteCandidateKeys: [UUID: String] = [:]
    private var displacedAnchorText: [UUID: [String]] = [:]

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

    func exportParkedDraft() -> ParkedDraftSnapshot {
        ParkedDraftSnapshot(
            notes: queue.notes, draftID: queue.draft?.id, draftPath: queue.draft?.path,
            draftAnchor: queue.draft?.anchor, draftText: queue.draftText, draftElement: queue.draft?.element,
            activeCandidateIndex: candidateIndex,
            cursorLine: restoredCursorLine ?? navigation?.rows.first { $0.id == navigation?.cursor }?.lineNumber,
            noteCandidateKeys: noteCandidateKeys
        )
    }

    func exportActiveSnapshots() -> [String: Data] {
        webSnapshots.mapValues(\.pngData)
    }

    func restoreParkedDraft(_ snapshot: ParkedDraftSnapshot, snapshots: [String: Data] = [:]) {
        queue.restore(snapshot)
        if let index = snapshot.activeCandidateIndex, candidates.indices.contains(index) {
            candidateIndex = index
        }
        for (key, data) in snapshots {
            let parts = key.split(separator: ":", maxSplits: 2)
            let page = parts.count == 3 && parts[0] == "candidate" ? String(parts[2]) : key
            guard let url = URL(string: page), GlanceURLParser.hasWebScheme(page) else { continue }
            webSnapshots[key] = WebSnapshot(pngData: data, url: url, viewport: .auto, domIndex: nil)
        }
        for (noteID, key) in snapshot.noteCandidateKeys {
            noteCandidateKeys[noteID] = key
            onBindNote?(noteID, key)
        }
        // Web previews can redirect between capture and annotation.
        if let key = activeCandidateKey {
            if let draft = queue.draft, noteCandidateKeys[draft.id] == nil {
                noteCandidateKeys[draft.id] = key
                onBindNote?(draft.id, key)
            }
            for note in queue.notes where noteCandidateKeys[note.id] == nil {
                if note.path == document?.resolvedPath || note.path == webSnapshot?.url.absoluteString {
                    noteCandidateKeys[note.id] = key
                    onBindNote?(note.id, key)
                }
            }
        }
        if let draft = queue.draft {
            if case let .jsonPath(path) = draft.anchor { jsonSelection = path }
            if case .imagePin = draft.anchor { imageSelection = draft.anchor }
            if case .imageBox = draft.anchor { imageSelection = draft.anchor }
        }
        if webSnapshot != nil { webAnnotating = true }
        restoredCursorLine = snapshot.cursorLine
        needsRestoredNoteRows = canReloadDocument
        if var navigation {
            applyRestoredNavigation(&navigation)
            self.navigation = navigation
            scrollRequest += 1
        }
    }

    private func applyRestoredNavigation(_ navigation: inout CodeNavigation) {
        if needsRestoredNoteRows {
            rebindReloadedNotes(in: &navigation, previous: nil)
            needsRestoredNoteRows = false
        }
        if let line = restoredCursorLine {
            expandFold(containing: line, in: &navigation)
            if let row = navigation.rows.first(where: { $0.line?.newLineNumber == line })
                ?? navigation.rows.first(where: { $0.line?.oldLineNumber == line }) {
                navigation.select(row.id, extending: false)
                showsPreview = false
            }
            restoredCursorLine = nil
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

    func isNoteInCurrentCandidate(noteID: UUID, path: String?) -> Bool {
        guard let key = activeCandidateKey else { return false }
        if let bound = noteCandidateKeys[noteID] { return bound == key }
        return path != nil && path == document?.resolvedPath
    }

    func candidateLabel(_ candidate: ExtractedCandidate) -> String {
        guard let url = Self.candidateWebURL(candidate), let host = url.host(percentEncoded: false) else {
            return URL(fileURLWithPath: candidate.resolvedPath).lastPathComponent
        }
        let authority = url.port.map { "\(host):\($0)" } ?? host
        let label = authority + url.path
        guard GlanceURLParser.isRemoteServer(candidate.sourceHint) else { return label }

        let normalizedHost = host.lowercased()
        let port = GlanceURLParser.effectivePort(for: url)
        let matchingCount = candidates.lazy.filter { other in
            guard let otherURL = Self.candidateWebURL(other) else { return false }
            return other.resolvedPath == candidate.resolvedPath || (
                otherURL.host(percentEncoded: false)?.lowercased() == normalizedHost &&
                GlanceURLParser.effectivePort(for: otherURL) == port
            )
        }.prefix(2).count
        guard matchingCount > 1 else { return label }
        let origin = candidate.sourceHint.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(origin) · \(url.path.isEmpty ? authority + "/" : label)"
    }

    private static func candidateWebURL(_ candidate: ExtractedCandidate) -> URL? {
        GlanceURLParser.validatedWebURL(candidate.resolvedPath) ?? GlanceURLParser.validatedWebURL(candidate.rawPath)
    }

    func finishWebAnnotation() {
        if isCurrentDraftImageAnchor { finishDraft() }
        imageSelection = nil
    }

    func load(_ message: String) {
        cancelApprovalValidation()
        preparation?.cancel()
        preparation = nil
        phase = .loading(message)
    }

    func empty(title: String, detail: String) {
        isLoadingCandidate = false
        preparation?.cancel()
        candidates = []
        candidateIndex = 0
        phase = .empty(title: title, detail: detail)
    }

    func fail(_ message: String) {
        isLoadingCandidate = false
        preparation?.cancel()
        phase = .error(message)
    }

    func present(_ document: LoadedDocument) {
        isLoadingCandidate = false
        webLastDisplayURL = nil
        cancelApprovalValidation()
        if review == nil { approvalBlockNotice = nil }
        closeSearch()
        awaitsFirstSelectable = true
        prepareDocument(document, reloading: false)
    }

    func applyReloadedDocument(_ document: LoadedDocument) {
        isLoadingCandidate = false
        cancelApprovalValidation()
        if case let .drifted(changed, _, _) = approvalBlockNotice {
            let remaining = changed.filter { path in
                path != document.resolvedPath && candidates.contains { $0.resolvedPath == path }
            }
            approvalBlockNotice = remaining.isEmpty
                ? nil
                : .drifted(changedPaths: remaining, addedPaths: [], deletedPaths: [])
        } else {
            approvalBlockNotice = nil
        }
        // Publishing the new document updates the live web URL while keeping the candidate's review state.
        if case .webURL = document.kind {
            webReconnectGeneration += 1
        }
        prepareDocument(document, reloading: true)
    }

    private func prepareDocument(_ document: LoadedDocument, reloading: Bool) {
        preparation?.cancel()
        preparation = nil
        let previous = reloading ? navigation : nil
        let previousLine = previous?.rows.first { $0.id == previous?.cursor }?.line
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
        if !reloading {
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
        }

        switch document.kind {
        case .code, .json, .markdown:
            let targetLine = previousLine?.newLineNumber ?? previousLine?.oldLineNumber ??
                document.target.line ?? document.callouts.first?.startLine
            let initialHunks = effectiveDiffHunks(for: document)
            preparation = Task { [weak self] in
                let preview = await Task.detached(priority: .userInitiated) {
                    PreparedPreview(document, hunks: initialHunks)
                }.value
                guard !Task.isCancelled, let self else { return }
                self.preparation = nil
                let hunks = self.effectiveDiffHunks(for: document)
                let deltaScope = self.isFollowUpReview && self.showDeltaOnly
                let showDiff = deltaScope ? !hunks.isEmpty :
                    previous?.isDiff ?? (document.target.mode != .file && !hunks.isEmpty)
                if deltaScope {
                    self.showsPreview = false
                } else if !reloading {
                    self.showsPreview = !showDiff && document.target.mode != .file && document.callouts.isEmpty &&
                        (preview.json != nil || preview.markdown != nil)
                } else if self.showsPreview && preview.json == nil && preview.markdown == nil {
                    self.showsPreview = false
                }
                self.preview = preview
                self.code = preview.syntax.attributedLines()
                let deletedLines = hunks == initialHunks ? preview.deletedLines :
                    PreparedPreview.analyzeDeletedLines(in: hunks, language: document.language)
                self.deletedCode = deletedLines.compactMapValues { $0.attributedLines().first }
                let source = preview.syntax.code as NSString
                var navigation = CodeNavigation(fileLines: preview.syntax.lines.map { source.substring(with: $0) },
                                                hunks: hunks, showDiff: showDiff,
                                                targetLine: targetLine)
                if reloading {
                    self.rebindReloadedNotes(in: &navigation, previous: previous)
                    if previousLine?.kind == .deletion, let oldLine = previousLine?.oldLineNumber,
                       let row = navigation.rows.first(where: { $0.line?.kind == .deletion && $0.line?.oldLineNumber == oldLine }) {
                        navigation.select(row.id, extending: false)
                    }
                }
                self.applyRestoredNavigation(&navigation)
                self.navigation = navigation
                if self.isSearching { self.refreshSearch() }
                self.scrollRequest += 1
                if navigation.isDiff {
                    self.reportFirstSelectable("hunk", nil)
                } else {
                    self.reportFirstSelectable("line_file_only",
                        !deltaScope && hunks.isEmpty && document.transportUsed == .rexTransport
                            ? "Diff unavailable (file only)" : nil)
                }
            }
        case .image, .webURL, .binaryTooLarge, .binaryUnsupported:
            showsPreview = false
            preview = nil
            navigation = nil
            code = []
            deletedCode = [:]
            closeSearch()
            if case .image = document.kind { reportFirstSelectable("image", nil) }
            if case .webURL = document.kind {
                if let snapshot = webSnapshot { recordSnapshot(snapshot.pngData) }
                reportFirstSelectable("web", nil)
            }
        }
    }

    func toggleDeltaScope() {
        guard isFollowUpReview else { return }
        showDeltaOnly.toggle()
        if let document { rebuildScopeNavigation(for: document) }
    }

    func updateFollowUp(_ followUp: FollowUpReviewContext?) {
        review?.followUp = followUp
        if let notes = followUp?.priorNotesByPath.values.joined() {
            let validByID = Dictionary(notes.map { ($0.id, Set($0.candidateStartLines)) }, uniquingKeysWith: { _, latest in latest })
            resolvedAmbiguousAnchors = resolvedAmbiguousAnchors.filter { id, line in
                validByID[id]?.contains(line) == true
            }
        }
    }

    private func rebuildScopeNavigation(for document: LoadedDocument) {
        guard preparation == nil, let previous = navigation else { return }
        let cursor = previous.rows.first { $0.id == previous.cursor }
        let targetLine: Int?
        if case let .fold(range) = cursor?.id {
            targetLine = range.lowerBound
        } else {
            targetLine = cursor?.lineNumber ?? document.target.line
        }
        let hunks = effectiveDiffHunks(for: document)
        var updated = CodeNavigation(fileLines: previous.fileLines, hunks: hunks,
                                     showDiff: !hunks.isEmpty, targetLine: targetLine)
        if hunks != previous.hunks {
            deletedCode = PreparedPreview.analyzeDeletedLines(in: hunks, language: document.language)
                .compactMapValues { $0.attributedLines().first }
        }
        rebindReloadedNotes(in: &updated, previous: previous)
        navigation = updated
        showsPreview = false
        if isSearching { refreshSearch() }
        scrollRequest += 1
    }

    func selectAmbiguousPriorAnchor(noteID: UUID, startLine: Int) {
        guard let note = priorNotesForDocument.first(where: { $0.id == noteID && $0.kind == .ambiguous }),
              note.candidateStartLines.contains(startLine) else { return }
        resolvedAmbiguousAnchors[noteID] = startLine
        jumpToLine(startLine)
    }

    func jumpToPriorNote(_ resolution: PriorNoteResolution) {
        if let line = resolution.resolvedStartLine { jumpToLine(line) }
    }

    private func jumpToLine(_ line: Int) {
        guard var navigation else { return }
        expandFold(containing: line, in: &navigation)
        guard let row = navigation.rows.first(where: { $0.line?.newLineNumber == line }) else { return }
        navigation.select(row.id, extending: false)
        self.navigation = navigation
        showsPreview = false
        scrollRequest += 1
    }

    private func reportFirstSelectable(_ kind: String, _ missingDiffLabel: String?) {
        guard awaitsFirstSelectable else { return }
        awaitsFirstSelectable = false
        onFirstSelectableReady?(kind, missingDiffLabel)
    }

    private func rebindReloadedNotes(in navigation: inout CodeNavigation, previous: CodeNavigation?) {
        var oldRows: [Int: (id: CodeNavigation.RowID, line: DiffLine)] = [:]
        var newRows: [Int: CodeNavigation.RowID] = [:]
        for (hunk, change) in navigation.hunks.enumerated() {
            for (offset, line) in change.lines.enumerated() {
                let id = CodeNavigation.RowID.change(hunk: hunk, offset: offset)
                if let number = line.oldLineNumber { oldRows[number] = (id, line) }
                if let number = line.newLineNumber { newRows[number] = id }
            }
        }
        var previousOldText: [Int: String] = [:]
        for line in (previous?.hunks ?? []).lazy.flatMap(\.lines) {
            if let number = line.oldLineNumber { previousOldText[number] = line.displayText }
        }

        func anchorText(_ anchor: SteeringAnchor, fileLines: [String], oldText: (Int) -> String?) -> [String]? {
            guard case let .lines(start, end, _, side) = anchor, start > 0, end >= start else { return nil }
            if side == .old {
                guard end - start < max(previousOldText.count, oldRows.count) else { return nil }
                let lines = (start...end).compactMap(oldText)
                return lines.count == end - start + 1 ? lines : nil
            }
            guard end <= fileLines.count else { return nil }
            return Array(fileLines[(start - 1)..<end])
        }

        func row(for anchor: SteeringAnchor?) -> CodeNavigation.RowID? {
            guard case let .lines(start, end, symbol, side) = anchor,
                  start > 0, end >= start else { return nil }
            if side == .old {
                guard end - start < oldRows.count, (start...end).allSatisfy({ oldRows[$0] != nil }),
                      let last = oldRows[end],
                      last.line.kind == .deletion else { return nil }
                return last.id
            }
            guard end <= navigation.fileLines.count else { return nil }
            if let symbol, let syntax = preview?.syntax, !syntax.symbols.isEmpty,
               syntax.symbol(at: start) != symbol || syntax.symbol(at: end) != symbol {
                return nil
            }
            return navigation.isDiff ? newRows[end] ?? .file(end) : .file(end)
        }

        for note in queue.notes where isNoteInCurrentCandidate(noteID: note.id, path: note.path) {
            guard case .lines = note.anchor else { continue }
            // A line number can remain valid after its original text has been deleted or moved.
            let originalText = displacedAnchorText[note.id] ??
                previous.flatMap { anchorText(note.anchor, fileLines: $0.fileLines) { previousOldText[$0] } }
            let currentText = anchorText(note.anchor, fileLines: navigation.fileLines) { oldRows[$0]?.line.displayText }
            let rebound = originalText == nil || originalText == currentText ? row(for: note.anchor) : nil
            noteRows[note.id] = rebound
            if rebound == nil {
                displacedNoteIDs.insert(note.id)
                displacedAnchorText[note.id] = originalText
            } else {
                displacedNoteIDs.remove(note.id)
                displacedAnchorText[note.id] = nil
            }
        }
        if let draft = queue.draft, isNoteInCurrentCandidate(noteID: draft.id, path: draft.path),
           case .lines = draft.anchor {
            let originalText = displacedAnchorText[draft.id] ??
                previous.flatMap { anchorText(draft.anchor, fileLines: $0.fileLines) { previousOldText[$0] } }
            let currentText = anchorText(draft.anchor, fileLines: navigation.fileLines) { oldRows[$0]?.line.displayText }
            let rebound = originalText == nil || originalText == currentText ? row(for: draft.anchor) : nil
            if let rebound {
                if case let .file(line) = rebound {
                    expandFold(containing: line, in: &navigation)
                }
                if navigation.hasRow(rebound) {
                    composerRow = rebound
                    noteRows[draft.id] = rebound
                    displacedNoteIDs.remove(draft.id)
                    displacedAnchorText[draft.id] = nil
                } else {
                    composerRow = nil
                    noteRows[draft.id] = nil
                    displacedNoteIDs.insert(draft.id)
                    displacedAnchorText[draft.id] = originalText
                }
            } else {
                composerRow = nil
                noteRows[draft.id] = nil
                displacedNoteIDs.insert(draft.id)
                displacedAnchorText[draft.id] = originalText
            }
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
        isLoadingCandidate = true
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
        refreshSearch()
        scrollRequest += 1
    }

    func showFile() {
        guard navigation != nil else { return }
        if showsPreview || navigation?.isDiff == true { finishDraft() }
        showsPreview = false
        if navigation?.isDiff == true { navigation?.toggleMode() }
        refreshSearch()
        scrollRequest += 1
    }

    func showDiff() {
        guard navigation?.hunks.isEmpty == false else { return }
        if showsPreview || navigation?.isDiff == false { finishDraft() }
        showsPreview = false
        if navigation?.isDiff == false { navigation?.toggleMode() }
        refreshSearch()
        scrollRequest += 1
    }

    func togglePreview() {
        guard canPreview else { return }
        finishDraft()
        showsPreview.toggle()
        if showsPreview { closeSearch() }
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
        refreshSearch()
        scrollRequest += 1
    }

    func openSearch() {
        guard document != nil, usesCode else { return }
        isSearching = true
        searchFocusRequest += 1
    }

    func closeSearch() {
        isSearching = false
        isSearchFieldFocused = false
        searchQuery = ""
        searchMatches = []
        searchIndicesByRow = [:]
        activeSearchMatchIndex = 0
    }

    func updateSearchQuery(_ query: String) {
        searchQuery = query
        activeSearchMatchIndex = 0
        refreshSearch(preservingMatch: false)
        revealSearchMatch()
    }

    private func refreshSearch(preservingMatch: Bool = true) {
        guard isSearching, let navigation else { return }
        let previous = preservingMatch && searchMatches.indices.contains(activeSearchMatchIndex)
            ? searchMatches[activeSearchMatchIndex] : nil
        var matches: [SearchMatch] = []
        if !searchQuery.isEmpty {
            func scan(_ text: String, rowID: CodeNavigation.RowID, line: Int?,
                      side: DiffSide?, fold: ClosedRange<Int>? = nil) {
                let source = text as NSString
                var start = 0
                while start < source.length {
                    let range = source.range(of: searchQuery, options: [.caseInsensitive, .literal],
                                             range: NSRange(location: start, length: source.length - start))
                    guard range.location != NSNotFound else { break }
                    matches.append(SearchMatch(rowID: rowID, lineNumber: line, side: side,
                                               range: range, foldedRange: fold))
                    start = NSMaxRange(range)
                }
            }
            for row in navigation.rows {
                if case let .fold(range) = row.id, !navigation.isExpanded(row.id) {
                    for line in range {
                        let text = navigation.fileLines[line - 1]
                        scan(text.last == "\r" ? String(text.dropLast()) : text,
                             rowID: .file(line), line: line, side: nil, fold: range)
                    }
                } else if let line = row.line {
                    let side: DiffSide? = switch line.kind {
                    case .addition: .new
                    case .deletion: .old
                    case .context: nil
                    }
                    scan(line.displayText, rowID: row.id, line: row.lineNumber, side: side)
                }
            }
        }
        searchMatches = matches
        searchIndicesByRow = Dictionary(grouping: matches.indices, by: { matches[$0].rowID })
        activeSearchMatchIndex = previous.flatMap { previous in
            matches.firstIndex { $0.rowID == previous.rowID && $0.range == previous.range }
        } ?? 0
    }

    func searchHighlights(for row: CodeNavigation.RowID, side: DiffSide?) -> [(range: NSRange, active: Bool)] {
        (searchIndicesByRow[row] ?? []).compactMap { index in
            let match = searchMatches[index]
            guard side == nil || match.side == nil || match.side == side else { return nil }
            return (match.range, index == activeSearchMatchIndex)
        }
    }

    func nextSearchMatch() { moveSearchMatch(by: 1) }
    func previousSearchMatch() { moveSearchMatch(by: -1) }

    private func moveSearchMatch(by offset: Int) {
        guard !searchMatches.isEmpty else { return }
        activeSearchMatchIndex = (activeSearchMatchIndex + offset + searchMatches.count) % searchMatches.count
        revealSearchMatch()
    }

    private func revealSearchMatch() {
        guard searchMatches.indices.contains(activeSearchMatchIndex), var navigation else { return }
        let match = searchMatches[activeSearchMatchIndex]
        if let range = match.foldedRange, !navigation.isExpanded(.fold(range)) {
            navigation.toggleFold(.fold(range))
            for index in searchMatches.indices where searchMatches[index].foldedRange == range {
                searchMatches[index].foldedRange = nil
            }
        }
        navigation.select(match.rowID, extending: false)
        self.navigation = navigation
        scrollRequest += 1
    }

    private func expandFold(containing line: Int, in navigation: inout CodeNavigation) {
        if let fold = navigation.rows.first(where: {
            guard case let .fold(range) = $0.id else { return false }
            return range.contains(line) && !navigation.isExpanded($0.id)
        }) {
            navigation.expand(fold.id)
        }
    }

    var quickSwitcherItems: [QuickSwitcherItem] {
        var items = inboxItems.map { item in
            let origin = [item.server ?? "Local", item.sessionID].compactMap { $0 }.joined(separator: " · ")
            let question = item.question?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let detail = question.isEmpty ? origin : "\(origin) · \(item.label)"
            let status = [(item.isExpired ? "Expired" : nil), (item.hasParkedDraft ? "Parked" : nil)]
                .compactMap { $0 }.joined(separator: " · ")
            return QuickSwitcherItem(id: .inbox(item.id), title: question.isEmpty ? item.label : question,
                                     detail: detail, status: status.isEmpty ? nil : status)
        }
        items += candidates.enumerated().map { index, candidate in
            QuickSwitcherItem(id: .candidate(index), title: candidateLabel(candidate), detail: candidate.resolvedPath)
        }
        if document != nil, let symbols = preview?.syntax.symbols {
            items += symbols.enumerated().map { index, symbol in
                QuickSwitcherItem(id: .symbol(index), title: symbol.name, detail: "Line \(symbol.lines.lowerBound)")
            }
        }
        let query = switcherQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return items }
        return items.enumerated().compactMap { index, item -> (index: Int, score: Int, item: QuickSwitcherItem)? in
            let score = [item.title, item.detail, item.status ?? ""].compactMap {
                Self.switcherScore(query, in: $0.lowercased())
            }.max()
            return score.map { (index, $0, item) }
        }.sorted { lhs, rhs in
            lhs.score == rhs.score ? lhs.index < rhs.index : lhs.score > rhs.score
        }.map(\.item)
    }

    private static func switcherScore(_ query: String, in text: String) -> Int? {
        if text.hasPrefix(query) { return 3 }
        if text.contains(query) { return 2 }
        var remaining = query[...]
        for character in text where character == remaining.first {
            remaining = remaining.dropFirst()
            if remaining.isEmpty { return 1 }
        }
        return nil
    }

    func toggleSwitcher() {
        if isSwitcherOpen {
            closeSwitcher()
        } else {
            switcherQuery = ""
            isSwitcherOpen = true
        }
    }

    func closeSwitcher() {
        isSwitcherOpen = false
    }

    func moveSwitcherSelection(by offset: Int) {
        let count = quickSwitcherItems.count
        guard count > 0 else { return }
        let current = min(switcherSelectionIndex, count - 1)
        switcherSelectionIndex = (current + offset + count) % count
    }

    func activateSwitcherSelection() {
        let items = quickSwitcherItems
        guard !items.isEmpty else { return }
        activateSwitcherItem(items[min(switcherSelectionIndex, items.count - 1)].id)
    }

    func activateSwitcherItem(_ id: QuickSwitcherItem.ID) {
        closeSwitcher()
        switch id {
        case let .inbox(id):
            onSelectInboxItem?(id)
        case let .candidate(index):
            selectCandidate(index)
        case let .symbol(index):
            guard let symbols = preview?.syntax.symbols, symbols.indices.contains(index),
                  var navigation else { return }
            let line = symbols[index].lines.lowerBound
            expandFold(containing: line, in: &navigation)
            guard let row = navigation.rows.first(where: { $0.line?.newLineNumber == line }) else { return }
            navigation.select(row.id, extending: false)
            self.navigation = navigation
            showsPreview = false
            refreshSearch()
            scrollRequest += 1
        }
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

    var canApproveReview: Bool {
        guard review?.actions.contains(.approve) == true, !isValidatingApproval,
              onCompleteReview != nil, !isLoadingCandidate else { return false }
        if case .error = phase { return false }
        return true
    }

    func approveReview() {
        guard canApproveReview, let review else { return }
        guard let validate = onValidateApprove else {
            completeReview(.approved)
            return
        }
        let reviewID = review.reviewID
        isValidatingApproval = true
        approvalBlockNotice = nil
        approvalValidationTask = Task { @MainActor [weak self] in
            let result = await validate(reviewID)
            guard !Task.isCancelled, let self, self.review?.reviewID == reviewID else { return }
            self.isValidatingApproval = false
            self.approvalValidationTask = nil
            switch result {
            case .clean:
                self.completeReview(.approved)
            case let .drifted(changed, added, deleted):
                self.approvalBlockNotice = .drifted(changedPaths: changed, addedPaths: added, deletedPaths: deleted)
            case let .unreachable(detail):
                self.approvalBlockNotice = .unreachable(detail: detail)
            }
        }
    }

    func cancelApprovalValidation() {
        approvalValidationTask?.cancel()
        approvalValidationTask = nil
        isValidatingApproval = false
    }

    func requestChangesReview() {
        guard review?.actions.contains(.requestChanges) == true else { return }
        completeReview(.changesRequested)
    }

    func dismissReview() {
        cancelApprovalValidation()
        guard let completion = onCompleteReview else { return }
        onCompleteReview = nil
        queue = HUDSteeringQueue()
        completion(.dismissed, [])
        close?()
    }

    private func completeReview(_ decision: ReviewDecision) {
        cancelApprovalValidation()
        guard let completion = onCompleteReview else { return }
        onCompleteReview = nil
        let notes = queue.flush()
        completion(decision, notes)
        close?()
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
        let key = event.charactersIgnoringModifiers
        if event.keyCode == 53 {
            if isSwitcherOpen {
                closeSwitcher()
            } else if isSearching {
                closeSearch()
            } else if showsInboxPopover {
                showsInboxPopover = false
            } else if review != nil, modifiers.contains(.shift) {
                dismissReview()
            } else if review != nil, onParkReview != nil {
                parkReview()
            } else {
                abortOrDismiss()
            }
            return true
        }
        if modifiers == [.command], key?.lowercased() == "k" {
            toggleSwitcher()
            return true
        }
        if isSwitcherOpen {
            guard modifiers.isEmpty else { return false }
            switch event.keyCode {
            case 125: moveSwitcherSelection(by: 1)
            case 126: moveSwitcherSelection(by: -1)
            case 36, 76: activateSwitcherSelection()
            default: return false
            }
            return true
        }
        if modifiers == [.command] {
            switch key?.lowercased() {
            case "f" where document != nil && usesCode:
                openSearch()
                return true
            case "j" where canJumpToOrigin:
                onJumpToOrigin?(activeInboxID)
                return true
            case "r" where canReloadDocument:
                onReloadDocument?()
                return true
            default: break
            }
        }
        let typing = event.window?.firstResponder is NSTextView || isSearchFieldFocused
        if !typing, webBrowser?.hasFocus != true, modifiers.isEmpty,
           key == "/", document != nil, usesCode {
            openSearch()
            return true
        }
        if isSearching, modifiers.isEmpty || modifiers == [.shift] {
            if isSearchFieldFocused, isReturn {
                if modifiers.contains(.shift) { previousSearchMatch() } else { nextSearchMatch() }
                return true
            }
            if !typing, key?.lowercased() == "n" {
                if key == "N" || modifiers.contains(.shift) { previousSearchMatch() } else { nextSearchMatch() }
                return true
            }
        }
        if modifiers == [.command], event.charactersIgnoringModifiers == "," {
            onOpenSettings?()
            return true
        }
        if let review, modifiers == [.command, .shift],
           event.charactersIgnoringModifiers?.lowercased() == "a" {
            guard review.actions.contains(.approve) else { return false }
            guard canApproveReview else { return true }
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
        if isSearchFieldFocused { return false }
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
