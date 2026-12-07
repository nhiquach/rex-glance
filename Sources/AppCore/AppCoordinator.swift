import Foundation
import GlanceCore
import RemoteTransport

@MainActor
public final class AppCoordinator {
    private let source: any RemoteSource
    private let hud: any HUDPresenting
    private let injector: any SteeringInjectorProtocol
    private let defaults: UserDefaults
    private let anchor: @MainActor () -> CGRect?
    private let enrichNotes: @Sendable ([SteeringNote], LoadedDocument, GlanceTarget) async -> [SteeringNote]
    private var fetchTask: Task<Void, Never>?
    private var session = UUID()
    private var activeReview: ActiveReview?
    private var activeInboxID: UUID?
    private var pendingReviews: [UUID: PendingReview] = [:]
    private var inspectedImages: [String: (LoadedDocument, GlanceTarget)] = [:]
    private var noteImageKeys: [UUID: String] = [:]
    private var currentPresentation: (key: String, document: LoadedDocument, target: GlanceTarget)?

    private struct ActiveReview {
        let request: ReviewRequest
        var candidates: [ExtractedCandidate]
        var hasPresented = false
        var monitor: Task<Void, Never>?
    }

    private struct PendingReview {
        let waiter: CheckedContinuation<IPCResponse, Never>
        let timeout: Task<Void, Never>
    }

    public private(set) var inbox = ReviewInbox()
    public var onInboxChange: (@MainActor (Int) -> Void)?
    public var onSettingsChange: (@MainActor () -> Void)?
    public var onHotkeyChange: (@MainActor (HotkeySpec) -> Void)?
    public var onOpenSettings: (@MainActor () -> Void)? {
        get { hud.onOpenSettings }
        set { hud.onOpenSettings = newValue }
    }
    public private(set) var recentTargets: [GlanceTarget]
    public private(set) var warmSummonCount = 0
    public private(set) var lastSummonLatencyMs: Double?

    private static let recentKey = "recentTargets"
    private static let autoEnterKey = "autoEnter"
    private static let binaryLimitKey = "maxBinaryAssetMB"
    private static let appearanceKey = "hudAppearance"
    private static let hotkeyKey = "inboxHotkey"
    private static let bytesPerMB = 1024 * 1024

    public var appearance: HUDAppearanceSettings {
        get {
            guard let data = defaults.data(forKey: Self.appearanceKey),
                  let saved = try? JSONDecoder().decode(HUDAppearanceSettings.self, from: data) else {
                return HUDAppearanceSettings()
            }
            return Self.normalizedAppearance(saved)
        }
        set {
            let value = Self.normalizedAppearance(newValue)
            guard value != appearance, let data = try? JSONEncoder().encode(value) else { return }
            defaults.set(data, forKey: Self.appearanceKey)
            hud.applyAppearance(value)
            onSettingsChange?()
        }
    }

    public var inboxHotkey: HotkeySpec {
        get {
            defaults.data(forKey: Self.hotkeyKey)
                .flatMap { try? JSONDecoder().decode(HotkeySpec.self, from: $0) }
                ?? .defaultInboxHotkey
        }
        set {
            guard newValue != inboxHotkey, let data = try? JSONEncoder().encode(newValue) else { return }
            defaults.set(data, forKey: Self.hotkeyKey)
            onHotkeyChange?(newValue)
        }
    }

    private static func normalizedAppearance(_ value: HUDAppearanceSettings) -> HUDAppearanceSettings {
        HUDAppearanceSettings(
            fontFamily: value.fontFamily, fontSize: value.fontSize, theme: value.theme,
            diffContextLines: value.diffContextLines
        )
    }

    public var autoEnter: Bool {
        get { defaults.bool(forKey: Self.autoEnterKey) }
        set { defaults.set(newValue, forKey: Self.autoEnterKey) }
    }

    public var maxBinaryAssetMB: Int {
        get {
            let value = defaults.integer(forKey: Self.binaryLimitKey)
            return value > 0 && value <= Int.max / Self.bytesPerMB
                ? value : GlanceConstants.defaultMaxBinaryBytes / Self.bytesPerMB
        }
        set {
            guard newValue > 0, newValue <= Int.max / Self.bytesPerMB else { return }
            defaults.set(newValue, forKey: Self.binaryLimitKey)
        }
    }

    public init(
        source: any RemoteSource,
        hud: any HUDPresenting,
        injector: any SteeringInjectorProtocol,
        defaults: UserDefaults = .standard,
        anchor: @escaping @MainActor () -> CGRect? = WindowPositioner.anchorFrame,
        enrichNotes: @escaping @Sendable ([SteeringNote], LoadedDocument, GlanceTarget) async -> [SteeringNote] = { notes, _, _ in notes }
    ) {
        self.source = source
        self.hud = hud
        self.injector = injector
        self.defaults = defaults
        self.anchor = anchor
        self.enrichNotes = enrichNotes

        let saved = defaults.data(forKey: Self.recentKey)
        let targets = saved.flatMap { try? JSONDecoder().decode([GlanceTarget].self, from: $0) }
        recentTargets = Array((targets ?? []).prefix(10))
        hud.applyAppearance(appearance)
        hud.onCaptureSnapshot = { [weak self] key, pngData in
            self?.recordSnapshot(key: key, pngData: pngData)
        }
        hud.onBindNote = { [weak self] id, key in
            self?.noteImageKeys[id] = key
        }
    }

    private func recordSnapshot(key: String, pngData: Data) {
        if var current = currentPresentation, current.key == key || current.document.resolvedPath == key {
            current.document.binaryData = pngData
            currentPresentation = current
            inspectedImages[key] = (current.document, current.target)
            if current.key != key {
                inspectedImages[current.key] = (current.document, current.target)
            }
            return
        }
        if var existing = inspectedImages[key] {
            existing.0.binaryData = pngData
            inspectedImages[key] = existing
        }
    }

    public func handle(_ request: IPCRequest) async -> IPCResponse {
        let start = DispatchTime.now()
        switch request.command {
        case .open:
            guard let target = request.target else {
                return .init(ok: false, message: "An open request requires a target.", latencyMs: Self.elapsed(since: start))
            }
            open(target)
            return .init(ok: true, message: "HUD summoned", latencyMs: lastSummonLatencyMs)
        case .review:
            guard let review = request.review, let target = review.targets.first, !review.actions.isEmpty else {
                return .init(ok: false, message: "A review requires at least one target and one action.")
            }
            let seconds = review.timeoutSeconds ?? ReviewTiming.defaultSeconds
            guard ReviewTiming.isValid(seconds) else {
                return .init(ok: false, message: "A review timeout must be a positive duration in seconds.")
            }
            guard pendingReviews[review.reviewID] == nil, !inbox.items.contains(where: { $0.id == review.reviewID }) else {
                return .init(ok: false, message: "This review is already pending.")
            }
            if review.wait {
                return await withCheckedContinuation { waiter in
                    let timeout = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                        self?.expireReview(review.reviewID)
                    }
                    pendingReviews[review.reviewID] = PendingReview(waiter: waiter, timeout: timeout)
                    enqueueReview(review, target: target)
                }
            }
            enqueueReview(review, target: target)
            return .init(ok: true, message: activeInboxID == review.reviewID ? "Review summoned" : "Review queued")
        case .inbox:
            return .init(ok: true, inboxItems: inbox.items)
        case .inboxNext:
            let opened = openNextInboxItem()
            return .init(ok: true, message: opened ? "Inbox item opened" : "Inbox empty", inboxItems: inbox.items)
        case .ping:
            return .init(ok: true, message: "pong", latencyMs: Self.elapsed(since: start))
        case .status:
            return .init(
                ok: true,
                message: "Ready — hud.sock active",
                latencyMs: Self.elapsed(since: start),
                recentTargets: recentTargets.map(Self.targetLabel)
            )
        case .close:
            close()
            return .init(ok: true, message: "HUD closed", latencyMs: Self.elapsed(since: start))
        }
    }

    public func open(_ target: GlanceTarget) {
        let frame = summon("Inspecting…")
        fetch(target, frame: frame)
    }

    public func updateProgramStatusItems(_ items: [InboxItem]) {
        let previous = inbox.items
        inbox.updateProgramStatusItems(items)
        if previous != inbox.items { onInboxChange?(inbox.count) }
    }

    @discardableResult
    public func openNextInboxItem() -> Bool {
        let next = hud.isVisible ? inbox.items.first(where: { $0.id != activeInboxID }) : nil
        if let next = next ?? inbox.items.first {
            openInboxItem(id: next.id)
            return true
        }
        close()
        hud.showEmpty(
            title: "Review Inbox is empty", detail: "No agents are currently waiting for review.", anchorFrame: anchor()
        )
        return false
    }

    public func openInboxItem(id: UUID) {
        guard let item = inbox.items.first(where: { $0.id == id }),
              activeInboxID != id || !hud.isVisible else { return }
        let frame = summon(item.kind == .reviewRequest ? "Loading review…" : "Inspecting…", preserveReview: true)
        activeInboxID = id
        if let review = item.reviewRequest, let first = review.targets.first {
            startReview(review, first: first, frame: frame)
        } else {
            let target = item.target ?? GlanceTarget(server: item.server, blockID: item.blockID, sessionID: item.sessionID)
            fetch(target, frame: frame)
        }
    }

    private func enqueueReview(_ review: ReviewRequest, target: GlanceTarget) {
        inbox.enqueue(InboxItem(
            id: review.reviewID, kind: .reviewRequest, server: target.server, sessionID: target.sessionID,
            blockID: target.blockID, label: Self.targetLabel(target), status: "waiting", question: review.question,
            target: target, reviewRequest: review
        ))
        onInboxChange?(inbox.count)
        if activeInboxID == nil || (activeReview == nil && !hud.isVisible) { openInboxItem(id: review.reviewID) }
    }

    private func summon(_ message: String, preserveReview: Bool = false) -> CGRect? {
        let start = DispatchTime.now()
        endSession(preserveReview: preserveReview)
        let frame = anchor()
        if hud.isVisible { hud.dismiss() }
        hud.showLoading(message: message, anchorFrame: frame)
        warmSummonCount += 1
        lastSummonLatencyMs = Self.elapsed(since: start)
        return frame
    }

    public func showError(_ message: String) {
        endSession()
        if hud.isVisible { hud.dismiss() }
        hud.showError(message, anchorFrame: anchor())
    }

    public func close() {
        endSession()
        hud.dismiss()
    }

    public func shutdown() {
        close()
        for item in inbox.items where item.kind == .reviewRequest {
            finishInboxItem(item.id, response: Self.reviewResponse(item.id, decision: .dismissed))
        }
        for id in Array(pendingReviews.keys) {
            finishInboxItem(id, response: Self.reviewResponse(id, decision: .dismissed))
        }
    }

    private func endSession(reviewResponse: IPCResponse? = nil, preserveReview: Bool = false) {
        fetchTask?.cancel()
        fetchTask = nil
        session = UUID()
        let review = activeReview
        activeReview = nil
        activeInboxID = nil
        inspectedImages.removeAll()
        noteImageKeys.removeAll()
        currentPresentation = nil
        review?.monitor?.cancel()
        if let id = review?.request.reviewID, !preserveReview {
            finishInboxItem(id, response: reviewResponse ?? Self.reviewResponse(id, decision: .dismissed))
        }
    }

    private func finishInboxItem(_ id: UUID, response: IPCResponse? = nil) {
        let previous = inbox.count
        inbox.remove(id: id)
        if previous != inbox.count { onInboxChange?(inbox.count) }
        if let response, let pending = pendingReviews.removeValue(forKey: id) {
            pending.timeout.cancel()
            pending.waiter.resume(returning: response)
        }
    }

    private func expireReview(_ id: UUID) {
        let response = Self.reviewResponse(id, decision: .timedOut)
        if activeReview?.request.reviewID == id {
            endSession(reviewResponse: response)
            hud.dismiss()
            advanceInbox()
        } else {
            finishInboxItem(id, response: response)
        }
    }

    private func advanceInbox() {
        if let next = inbox.items.first { openInboxItem(id: next.id) }
    }

    public static func targetLabel(_ target: GlanceTarget) -> String {
        var label = target.path ?? target.blockID ?? target.pwd ?? "Focused pane"
        if let line = target.line {
            label += ":\(line)"
            if let column = target.column { label += ":\(column)" }
        }
        if let server = target.server { label = "\(server) · \(label)" }
        return label
    }

    private func startReview(
        _ request: ReviewRequest,
        first: GlanceTarget,
        frame: CGRect?
    ) {
        let candidates: [ExtractedCandidate] = request.targets.count > 1 ? request.targets.map { target in
            let path = target.path ?? Self.targetLabel(target)
            return ExtractedCandidate(
                rawPath: path, resolvedPath: PathExtractor.resolve(path, pwd: target.pwd),
                line: target.line, column: target.column, sourceHint: target.server ?? "review"
            )
        } : []
        activeReview = ActiveReview(request: request, candidates: candidates)
        let session = self.session
        // Before the first preview, showLoading has no dismissal callback.
        activeReview?.monitor = Task { [weak self] in
            while !Task.isCancelled, self?.checkLoadingReview(session: session) == true {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
        }
        fetch(first, frame: frame, reviewIndex: candidates.isEmpty ? nil : 0)
    }

    private func checkLoadingReview(session: UUID) -> Bool {
        guard self.session == session, let review = activeReview, !review.hasPresented else { return false }
        guard hud.isVisible else {
            endSession()
            advanceInbox()
            return false
        }
        return true
    }

    private static func reviewResponse(
        _ reviewID: UUID, decision: ReviewDecision, notes: [SteeringNote] = []
    ) -> IPCResponse {
        let result = ReviewResult(
            reviewID: reviewID, decision: decision, notes: notes,
            formattedNotes: notes.isEmpty ? "" : SteeringFormatter.format(notes)
        )
        return IPCResponse(ok: true, message: decision.rawValue, reviewResult: result)
    }

    private func fetch(
        _ target: GlanceTarget,
        frame: CGRect?,
        candidates: [ExtractedCandidate] = [],
        reviewIndex: Int? = nil
    ) {
        fetchTask?.cancel()
        let session = self.session
        let source = self.source
        var fetchTarget = target
        if fetchTarget.maxBinaryBytes == nil { fetchTarget.maxBinaryBytes = maxBinaryAssetMB * Self.bytesPerMB }
        if fetchTarget.diffContextLines == nil { fetchTarget.diffContextLines = appearance.diffContextLines }
        fetchTask = Task { [weak self] in
            do {
                var document = try await source.fetch(target: fetchTarget)
                guard let self, !Task.isCancelled, self.session == session, self.hud.isVisible else { return }
                // An explicit-path fetch may not include the terminal's original candidates.
                if !candidates.isEmpty { document.candidates = candidates }
                if let reviewIndex, var review = self.activeReview {
                    review.candidates[reviewIndex].resolvedPath = document.resolvedPath
                    review.candidates[reviewIndex].line = document.target.line
                    review.candidates[reviewIndex].column = document.target.column
                    document.candidates = review.candidates
                    self.activeReview = review
                }
                self.present(document, target: target, frame: frame, session: session, reviewIndex: reviewIndex)
            } catch {
                guard let self, !Task.isCancelled, self.session == session, self.hud.isVisible else { return }
                if let transportError = error as? TransportError, case .noBranchChanges = transportError {
                    if self.activeReview != nil {
                        self.endSession()
                        self.hud.dismiss()
                        if !self.inbox.items.isEmpty {
                            self.advanceInbox()
                            return
                        }
                    }
                    self.hud.showEmpty(title: error.localizedDescription, detail: "Press Esc to close.", anchorFrame: frame)
                    return
                }
                if self.activeReview != nil {
                    self.endSession(reviewResponse: IPCResponse(ok: false, message: error.localizedDescription))
                    self.hud.dismiss()
                    if !self.inbox.items.isEmpty {
                        self.advanceInbox()
                        return
                    }
                }
                if let empty = error as? EmptyPaneError, empty.isEmptyPane {
                    self.hud.showEmpty(
                        title: "No files to inspect in this pane",
                        detail: "Print a file path, edit files in a git repo, or run glance open <path>. Press Esc to close.",
                        anchorFrame: frame
                    )
                } else {
                    self.hud.showError(error.localizedDescription, anchorFrame: frame)
                }
            }
        }
    }

    private func present(
        _ document: LoadedDocument, target: GlanceTarget, frame: CGRect?, session: UUID, reviewIndex: Int? = nil
    ) {
        var resolved = target
        resolved.path = document.resolvedPath
        resolved.line = document.target.line ?? target.line
        resolved.column = document.target.column ?? target.column
        if let base = target.diffBaseRef, !base.isEmpty {
            resolved.pwd = document.target.pwd ?? target.pwd
            resolved.mode = document.target.mode
            resolved.literalPath = document.target.literalPath
        }
        let inspectedTarget = resolved
        remember(inspectedTarget)
        let presentationKey = reviewIndex.map { "candidate:\($0):\(document.resolvedPath)" } ?? document.resolvedPath
        currentPresentation = (key: presentationKey, document: document, target: inspectedTarget)
        if case .image = document.kind {
            inspectedImages[presentationKey] = (document, inspectedTarget)
            if reviewIndex == nil { inspectedImages[document.resolvedPath] = (document, inspectedTarget) }
        }

        let selectCandidate: @Sendable (ExtractedCandidate) -> Void = { [weak self] candidate in
            Task { @MainActor in
                guard let self, self.session == session, self.hud.isVisible else { return }
                if let review = self.activeReview, !review.candidates.isEmpty {
                    guard let index = review.candidates.firstIndex(of: candidate) else { return }
                    self.fetch(review.request.targets[index], frame: frame, reviewIndex: index)
                    return
                }
                var next = inspectedTarget
                next.path = candidate.resolvedPath
                next.line = candidate.line
                next.column = candidate.column
                self.fetch(next, frame: frame, candidates: document.candidates)
            }
        }

        if let review = activeReview {
            activeReview?.hasPresented = true
            let request = review.request
            hud.presentReview(
                document: document,
                review: ReviewContext(reviewID: request.reviewID, question: request.question, actions: request.actions),
                anchorFrame: frame,
                onSelectCandidate: selectCandidate,
                onCompleteReview: { [weak self] decision, notes in
                    Task { @MainActor in
                        guard let self, self.session == session else { return }
                        let id = request.reviewID
                        self.pendingReviews[id]?.timeout.cancel()
                        let images = self.inspectedImages
                        let noteKeys = self.noteImageKeys
                        self.endSession(preserveReview: true)
                        self.hud.dismiss()
                        self.finishInboxItem(id)
                        let closedSession = self.session
                        let enriched = await self.enriched(
                            notes, document: document, target: inspectedTarget,
                            presentationKey: presentationKey, images: images, noteKeys: noteKeys
                        )
                        self.finishInboxItem(id, response: Self.reviewResponse(id, decision: decision, notes: enriched))
                        if !request.wait, decision == .changesRequested, !enriched.isEmpty {
                            await self.inject(
                                enriched, target: inspectedTarget, autoEnter: self.autoEnter, frame: frame, session: closedSession
                            )
                        }
                        if self.session == closedSession { self.advanceInbox() }
                    }
                }
            )
            return
        }

        let inboxID = activeInboxID
        hud.present(
            document: document,
            anchorFrame: frame,
            onSelectCandidate: selectCandidate,
            onSubmitNotes: { [weak self] notes, requestedAutoEnter in
                Task { @MainActor in
                    guard let self, self.session == session else { return }
                    let images = self.inspectedImages
                    let noteKeys = self.noteImageKeys
                    self.close()
                    guard !notes.isEmpty else { return }
                    if let inboxID { self.finishInboxItem(inboxID) }
                    let closedSession = self.session
                    let enriched = await self.enriched(
                        notes, document: document, target: inspectedTarget,
                        presentationKey: presentationKey, images: images, noteKeys: noteKeys
                    )
                    await self.inject(
                        enriched, target: inspectedTarget, autoEnter: self.autoEnter || requestedAutoEnter,
                        frame: frame, session: closedSession
                    )
                    if inboxID != nil, self.session == closedSession { self.advanceInbox() }
                }
            },
            onDismiss: { [weak self] in
                Task { @MainActor in
                    guard let self, self.session == session else { return }
                    self.fetchTask?.cancel()
                    self.fetchTask = nil
                }
            }
        )
    }

    private func enriched(
        _ notes: [SteeringNote], document: LoadedDocument, target: GlanceTarget,
        presentationKey: String, images: [String: (LoadedDocument, GlanceTarget)], noteKeys: [UUID: String]
    ) async -> [SteeringNote] {
        // A HUD session can keep image/web notes from earlier candidates as the user switches previews.
        func imageKey(_ note: SteeringNote) -> String {
            if let bound = noteKeys[note.id], images[bound] != nil { return bound }
            if images[note.path] != nil { return note.path }
            return presentationKey
        }
        var remaining = notes[...]
        var result: [SteeringNote] = []
        while let first = remaining.first {
            let key = imageKey(first)
            let group = remaining.prefix { imageKey($0) == key }
            let (sourceDocument, sourceTarget) = images[key] ?? (document, target)
            result += await enrichNotes(Array(group), sourceDocument, sourceTarget)
            remaining = remaining[group.endIndex...]
        }
        return result
    }

    private func inject(
        _ notes: [SteeringNote], target: GlanceTarget, autoEnter: Bool, frame: CGRect?, session: UUID
    ) async {
        do {
            _ = try await injector.inject(notes: notes, target: target, autoEnter: autoEnter)
        } catch {
            guard self.session == session else { return }
            hud.showError(error.localizedDescription, anchorFrame: frame)
        }
    }

    private func remember(_ target: GlanceTarget) {
        let label = Self.targetLabel(target)
        recentTargets.removeAll { $0 == target || Self.targetLabel($0) == label }
        recentTargets.insert(target, at: 0)
        recentTargets = Array(recentTargets.prefix(10))
        if let data = try? JSONEncoder().encode(recentTargets) {
            defaults.set(data, forKey: Self.recentKey)
        }
    }

    private static func elapsed(since start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
    }
}
