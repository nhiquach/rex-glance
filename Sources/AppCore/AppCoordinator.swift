import AppKit
import Foundation
import GlanceCore
import RemoteTransport

@MainActor
public final class AppCoordinator {
    private let source: any RemoteSource
    private let hud: any HUDPresenting
    private let originJumper: any RexOriginJumperProtocol
    private let injector: any SteeringInjectorProtocol
    private let defaults: UserDefaults
    private let anchor: @MainActor () -> CGRect?
    private let enrichNotes: @Sendable ([SteeringNote], LoadedDocument, GlanceTarget) async -> [SteeringNote]
    private var fetchTask: Task<Void, Never>?
    private var reloadTask: Task<Void, Never>?
    private var jumpTask: Task<Void, Never>?
    private var summonStart: DispatchTime?
    private var parkedReviews: [UUID: ParkedReview] = [:]
    private var completingReviews: Set<UUID> = []
    private var parkingReviewID: UUID?
    private var session = UUID()
    private var activeReview: ActiveReview?
    private var activeInboxID: UUID?
    private var pendingReviews: [UUID: PendingReview] = [:]
    private var inspectedImages: [String: (LoadedDocument, GlanceTarget)] = [:]
    private var noteImageKeys: [UUID: String] = [:]
    private var currentPresentation: Presentation?

    private struct ActiveReview {
        let request: ReviewRequest
        var candidates: [ExtractedCandidate]
        var target: GlanceTarget
        var index: Int?
        var hasPresented = false
        var monitor: Task<Void, Never>?
    }

    private struct Presentation {
        let key: String
        var document: LoadedDocument
        var target: GlanceTarget
        let candidateIndex: Int?
    }

    private struct ParkedReview {
        var review: ActiveReview
        let presentation: Presentation?
        let images: [String: (LoadedDocument, GlanceTarget)]
        let noteKeys: [UUID: String]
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
    public private(set) var lastSummonMetrics: SummonMetrics?
    public private(set) var lastDeliveryOutcome: DeliveryOutcome?

    // Older HUD adapters use the original dismissal and review-result contract.
    private var supportsReviewLifecycle: Bool { hud.onParkReview != nil }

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
        originJumper: any RexOriginJumperProtocol = RexOriginJumper(),
        defaults: UserDefaults = .standard,
        anchor: @escaping @MainActor () -> CGRect? = WindowPositioner.anchorFrame,
        enrichNotes: @escaping @Sendable ([SteeringNote], LoadedDocument, GlanceTarget) async -> [SteeringNote] = { notes, _, _ in notes }
    ) {
        self.source = source
        self.hud = hud
        self.injector = injector
        self.originJumper = originJumper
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
        hud.onParkReview = { [weak self] id in
            guard let self else { return }
            if self.hud.isVisible, self.parkingReviewID != id {
                self.parkReview(id)
            } else {
                self.didParkReview(id)
            }
        }
        hud.onDismissLoadingReview = { [weak self] id in
            self?.dismissLoadingReview(id)
        }
        hud.onSelectInboxItem = { [weak self] id in self?.openInboxItem(id: id) }
        hud.onJumpToOrigin = { [weak self] id in self?.jumpToOrigin(id) }
        hud.onReloadDocument = { [weak self] in self?.reloadDocument() }
        hud.onCopyRecoverablePayload = { payload in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(payload, forType: .string)
        }
        hud.onFirstSelectableReady = { [weak self] kind, label in
            self?.recordFirstSelectable(kind: kind, missingDiffLabel: label)
        }
    }

    private func recordSnapshot(key: String, pngData: Data) {
        if let current = currentPresentation, current.key == key || current.document.resolvedPath == key {
            var snapshot = current.document
            snapshot.binaryData = pngData
            inspectedImages[key] = (snapshot, current.target)
            if current.key != key {
                inspectedImages[current.key] = (snapshot, current.target)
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
            guard pendingReviews[review.reviewID] == nil, !completingReviews.contains(review.reviewID),
                  !inbox.items.contains(where: { $0.id == review.reviewID }) else {
                return .init(ok: false, message: "This review is already pending.")
            }
            if review.wait {
                let deadlineAt = Date().addingTimeInterval(seconds)
                let deadline = ContinuousClock.now + .seconds(seconds)
                return await withCheckedContinuation { waiter in
                    let timeout = Task { [weak self] in
                        do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                        self?.expireReview(review.reviewID)
                    }
                    pendingReviews[review.reviewID] = PendingReview(waiter: waiter, timeout: timeout)
                    enqueueReview(review, target: target, deadlineAt: deadlineAt)
                }
            }
            enqueueReview(review, target: target)
            return .init(ok: true, message: activeInboxID == review.reviewID ? "Review summoned" : "Review queued")
        case .reviewStatus:
            return .init(ok: false, message: "Review status lookup not yet implemented.")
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
                recentTargets: recentTargets.map(Self.targetLabel),
                lastDelivery: lastDeliveryOutcome, summonMetrics: lastSummonMetrics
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
        if previous != inbox.items { publishInbox() }
    }

    @discardableResult
    public func openNextInboxItem() -> Bool {
        if let item = inbox.nextItem(after: hud.isVisible ? activeInboxID : nil) {
            openInboxItem(id: item.id)
            return true
        }
        parkOrHide()
        hud.showEmpty(
            title: "Review Inbox is empty", detail: "No agents are currently waiting for review.", anchorFrame: anchor()
        )
        return false
    }

    public func openInboxItem(id: UUID) {
        guard let item = inbox.items.first(where: { $0.id == id }),
              !completingReviews.contains(id), activeInboxID != id || !hud.isVisible else { return }
        let frame = summon(item.kind == .reviewRequest ? "Loading review…" : "Inspecting…", inboxID: id)
        if let review = item.reviewRequest, let first = review.targets.first {
            startReview(review, first: first, frame: frame)
        } else {
            let target = item.target ?? GlanceTarget(server: item.server, blockID: item.blockID, sessionID: item.sessionID)
            fetch(target, frame: frame)
        }
        hud.updateDeliveryNotice(item.lastDelivery)
    }

    private func enqueueReview(_ review: ReviewRequest, target: GlanceTarget, deadlineAt: Date? = nil) {
        inbox.enqueue(InboxItem(
            id: review.reviewID, kind: .reviewRequest, server: target.server, sessionID: target.sessionID,
            blockID: target.blockID, label: Self.targetLabel(target), status: "waiting", question: review.question,
            deadlineAt: deadlineAt, target: target, reviewRequest: review
        ))
        publishInbox()
        if activeInboxID == nil || (activeReview == nil && !hud.isVisible) { openInboxItem(id: review.reviewID) }
    }

    private func summon(_ message: String, inboxID: UUID? = nil) -> CGRect? {
        let start = DispatchTime.now()
        parkOrHide()
        let frame = anchor()
        activeInboxID = inboxID
        if let inboxID { inbox.setTraversalCursor(inboxID) }
        publishInbox()
        hud.showLoading(message: message, anchorFrame: frame)
        warmSummonCount += 1
        let panelMs = Self.elapsed(since: start)
        summonStart = start
        lastSummonLatencyMs = panelMs
        lastSummonMetrics = SummonMetrics(shortcutToPanelMs: panelMs)
        return frame
    }

    public func showError(_ message: String) {
        parkOrHide()
        hud.showError(message, anchorFrame: anchor())
    }

    public func close() {
        let id = activeReview?.request.reviewID
        resetPresentation()
        if let id {
            finishInboxItem(id, response: reviewResponse(id, decision: .dismissed))
        }
        hud.dismiss()
    }

    public func shutdown() {
        close()
        for item in inbox.items where item.kind == .reviewRequest {
            finishInboxItem(item.id, response: reviewResponse(item.id, decision: .dismissed))
        }
        for id in Array(pendingReviews.keys) {
            finishInboxItem(id, response: reviewResponse(id, decision: .dismissed))
        }
    }

    private func publishInbox() {
        hud.updateInboxItems(inbox.items, activeID: activeInboxID)
        onInboxChange?(inbox.count)
    }

    private func resetPresentation() {
        fetchTask?.cancel()
        fetchTask = nil
        reloadTask?.cancel()
        reloadTask = nil
        jumpTask?.cancel()
        jumpTask = nil
        session = UUID()
        summonStart = nil
        activeReview?.monitor?.cancel()
        activeReview = nil
        activeInboxID = nil
        inspectedImages.removeAll()
        noteImageKeys.removeAll()
        currentPresentation = nil
        publishInbox()
    }

    private func parkOrHide() {
        if let id = activeReview?.request.reviewID {
            parkReview(id)
        } else {
            resetPresentation()
            if hud.isVisible { hud.dismiss() }
        }
    }

    private func parkReview(_ id: UUID) {
        guard activeReview?.request.reviewID == id else { return }
        // The real HUD reports parking synchronously. Older adapters only have dismiss().
        parkingReviewID = id
        let parked = hud.parkActiveReview()
        parkingReviewID = nil
        if activeReview?.request.reviewID == id { didParkReview(id) }
        if !parked && hud.isVisible { hud.dismiss() }
    }

    private func didParkReview(_ id: UUID) {
        guard var review = activeReview, review.request.reviewID == id else { return }
        review.monitor?.cancel()
        review.monitor = nil
        parkedReviews[id] = ParkedReview(
            review: review, presentation: currentPresentation, images: inspectedImages, noteKeys: noteImageKeys
        )
        let hasDraft = hud.hasParkedDraft(for: id)
        inbox.update(id: id) { $0.hasParkedDraft = hasDraft }
        resetPresentation()
    }

    private func dismissLoadingReview(_ id: UUID) {
        guard !completingReviews.contains(id) else { return }
        if activeReview?.request.reviewID == id || activeInboxID == id {
            resetPresentation()
        }
        finishInboxItem(id, response: reviewResponse(id, decision: .dismissed))
        if !hud.isVisible { advanceInbox() }
    }

    private func finishInboxItem(_ id: UUID, response: IPCResponse? = nil) {
        inbox.remove(id: id)
        parkedReviews.removeValue(forKey: id)
        hud.clearParkedState(for: id)
        publishInbox()
        if let response { resolveWaiter(id, response: response) }
    }

    private func resolveWaiter(_ id: UUID, response: IPCResponse) {
        guard let pending = pendingReviews.removeValue(forKey: id) else { return }
        pending.timeout.cancel()
        pending.waiter.resume(returning: response)
    }

    private func expireReview(_ id: UUID) {
        guard pendingReviews[id] != nil, !completingReviews.contains(id) else { return }
        let wasActive = activeReview?.request.reviewID == id
        if wasActive { parkReview(id) }
        hud.markReviewExpired(id)
        let response = reviewResponse(id, decision: .timedOut)
        if hud.hasParkedState(for: id) {
            inbox.update(id: id) {
                $0.isExpired = true
                $0.status = "expired"
            }
            publishInbox()
            resolveWaiter(id, response: response)
        } else {
            finishInboxItem(id, response: response)
        }
        if wasActive { advanceInbox() }
    }

    private func advanceInbox() {
        if let next = inbox.items.first(where: {
            !$0.isExpired && $0.lastDelivery?.isRecoverableFailure != true && !completingReviews.contains($0.id)
        }) {
            openInboxItem(id: next.id)
        }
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
        let parked = parkedReviews.removeValue(forKey: request.reviewID)
        activeReview = parked?.review ?? ActiveReview(
            request: request, candidates: candidates, target: first, index: candidates.isEmpty ? nil : 0
        )
        if let parked {
            inspectedImages = parked.images
            noteImageKeys = parked.noteKeys
        }
        let session = self.session
        // Loading has no completion callback. A HUD park clears the active review synchronously.
        activeReview?.hasPresented = false
        activeReview?.monitor = Task { [weak self] in
            while !Task.isCancelled, self?.checkLoadingReview(session: session) == true {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
        }
        guard let review = activeReview else { return }
        if let preview = parked?.presentation {
            present(preview.document, target: preview.target, frame: frame, session: session, reviewIndex: preview.candidateIndex)
            if preview.candidateIndex == review.index && preview.target == review.target { return }
        }
        fetch(review.target, frame: frame, reviewIndex: review.index,
              candidates: parked?.presentation?.document.candidates ?? [])
    }

    private func checkLoadingReview(session: UUID) -> Bool {
        guard self.session == session, let review = activeReview, !review.hasPresented else { return false }
        guard hud.isVisible else {
            let id = review.request.reviewID
            resetPresentation()
            finishInboxItem(id, response: reviewResponse(id, decision: .dismissed))
            advanceInbox()
            return false
        }
        return true
    }

    private func reviewResponse(
        _ reviewID: UUID, decision: ReviewDecision, notes: [SteeringNote] = [], outcome: DeliveryOutcome? = nil,
        failedCropCount: Int? = nil
    ) -> IPCResponse {
        let outcome = outcome ?? pendingReviews[reviewID].map { _ in
            DeliveryOutcome.rpcReturned(reviewID: reviewID, decision: decision)
        }
        if let outcome { lastDeliveryOutcome = outcome }
        let result = ReviewResult(
            reviewID: reviewID, decision: decision, notes: notes,
            formattedNotes: notes.isEmpty ? "" : SteeringFormatter.format(notes),
            deliveryOutcome: supportsReviewLifecycle || failedCropCount != nil ? outcome : nil,
            failedCropCount: failedCropCount
        )
        return IPCResponse(ok: true, message: decision.rawValue, reviewResult: result, lastDelivery: outcome)
    }

    private func configuredTarget(_ target: GlanceTarget) -> GlanceTarget {
        var configured = target
        if configured.maxBinaryBytes == nil { configured.maxBinaryBytes = maxBinaryAssetMB * Self.bytesPerMB }
        if configured.diffContextLines == nil { configured.diffContextLines = appearance.diffContextLines }
        return configured
    }

    private func fetch(
        _ target: GlanceTarget,
        frame: CGRect?,
        reviewIndex: Int? = nil,
        candidates: [ExtractedCandidate] = []
    ) {
        fetchTask?.cancel()
        reloadTask?.cancel()
        reloadTask = nil
        activeReview?.target = target
        activeReview?.index = reviewIndex
        let session = self.session
        let source = self.source
        let fetchTarget = configuredTarget(target)
        fetchTask = Task { [weak self] in
            do {
                var document = try await source.fetch(target: fetchTarget)
                guard let self, !Task.isCancelled, self.session == session, self.hud.isVisible else { return }
                self.fetchTask = nil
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
                self.fetchTask = nil
                if let transportError = error as? TransportError, case .noBranchChanges = transportError {
                    if let id = self.activeReview?.request.reviewID {
                        if self.currentPresentation != nil || self.hud.hasParkedState(for: id) {
                            self.hud.showError(error.localizedDescription, anchorFrame: frame)
                            return
                        }
                        self.resetPresentation()
                        self.finishInboxItem(id, response: self.reviewResponse(id, decision: .dismissed))
                        self.hud.dismiss()
                        if !self.inbox.items.isEmpty {
                            self.advanceInbox()
                            return
                        }
                    }
                    self.hud.showEmpty(title: error.localizedDescription, detail: "Press Esc to close.", anchorFrame: frame)
                    return
                }
                if let id = self.activeReview?.request.reviewID {
                    let recoveryItem = self.inbox.items.first { $0.id == id && $0.lastDelivery?.isRecoverableFailure == true }
                    if let recoveryItem {
                        self.hud.showError(error.localizedDescription, anchorFrame: frame)
                        self.hud.updateDeliveryNotice(recoveryItem.lastDelivery)
                        return
                    }
                    if self.currentPresentation != nil || self.hud.hasParkedState(for: id) {
                        self.hud.showError(error.localizedDescription, anchorFrame: frame)
                        return
                    }
                    self.resetPresentation()
                    self.finishInboxItem(id, response: IPCResponse(ok: false, message: error.localizedDescription))
                    self.hud.dismiss()
                    if !self.inbox.items.isEmpty {
                        self.advanceInbox()
                        return
                    }
                }
                if let activeID = self.activeInboxID,
                   let recoveryItem = self.inbox.items.first(where: { $0.id == activeID && $0.lastDelivery?.isRecoverableFailure == true }) {
                    self.hud.showError(error.localizedDescription, anchorFrame: frame)
                    self.hud.updateDeliveryNotice(recoveryItem.lastDelivery)
                    return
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
        let presentation = Presentation(
            key: presentationKey, document: document, target: inspectedTarget, candidateIndex: reviewIndex
        )
        currentPresentation = presentation
        activeReview?.target = inspectedTarget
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
            activeReview?.monitor?.cancel()
            activeReview?.monitor = nil
            let request = review.request
            let item = inbox.items.first { $0.id == request.reviewID }
            let originTarget = Self.reviewOriginTarget(request: request, item: item, fallback: inspectedTarget)
            let context = ReviewContext(
                reviewID: request.reviewID, question: request.question, actions: item?.isExpired == true ? [] : request.actions,
                deadlineAt: supportsReviewLifecycle ? item?.deadlineAt : nil,
                originLabel: supportsReviewLifecycle ? Self.originLabel(originTarget) : nil,
                canJumpToOrigin: supportsReviewLifecycle && originTarget.blockID != nil
            )
            hud.presentReview(
                document: document, review: context, anchorFrame: frame, onSelectCandidate: selectCandidate,
                onCompleteReview: { [weak self] decision, notes in
                    let accept: @MainActor () -> Void = { [weak self] in
                        self?.acceptReviewCompletion(
                            request, decision: decision, notes: notes, fallbackPresentation: presentation,
                            originSession: session, frame: frame
                        )
                    }
                    if Thread.isMainThread {
                        MainActor.assumeIsolated(accept)
                    } else {
                        Task { @MainActor in accept() }
                    }
                }
            )
            hud.updateDeliveryNotice(item?.lastDelivery)
            if item?.hasParkedDraft == true {
                inbox.update(id: request.reviewID) { $0.hasParkedDraft = false }
                publishInbox()
            }
        } else {
            let inboxID = activeInboxID
            hud.present(
                document: document,
                anchorFrame: frame,
                onSelectCandidate: selectCandidate,
                onSubmitNotes: { [weak self] notes, requestedAutoEnter in
                    let accept: @MainActor () -> Void = { [weak self] in
                        self?.acceptSubmittedNotes(
                            notes, fallbackPresentation: presentation, inboxID: inboxID,
                            requestedAutoEnter: requestedAutoEnter, originSession: session, frame: frame
                        )
                    }
                    if Thread.isMainThread {
                        MainActor.assumeIsolated(accept)
                    } else {
                        Task { @MainActor in accept() }
                    }
                },
                onDismiss: { [weak self] in
                    Task { @MainActor in
                        guard let self, self.session == session else { return }
                        self.fetchTask?.cancel()
                        self.fetchTask = nil
                        self.reloadTask?.cancel()
                        self.reloadTask = nil
                    }
                }
            )
        }
        if hud.onFirstSelectableReady == nil {
            switch document.kind {
            case .image: recordFirstSelectable(kind: "image", missingDiffLabel: nil)
            case .webURL: recordFirstSelectable(kind: "web", missingDiffLabel: nil)
            case .code, .json, .markdown:
                let showsDiff = document.target.mode != .file && !document.diffHunks.isEmpty
                let label = document.diffHunks.isEmpty && document.target.mode != .file ? "Diff unavailable (file only)" : nil
                recordFirstSelectable(kind: showsDiff ? "hunk" : "line_file_only", missingDiffLabel: label)
            case .binaryTooLarge, .binaryUnsupported: break
            }
        }
    }

    private func recordFirstSelectable(kind: String, missingDiffLabel: String?) {
        guard let start = summonStart, let presentation = currentPresentation, var metrics = lastSummonMetrics,
              metrics.shortcutToFirstSelectableMs == nil else { return }
        metrics.shortcutToFirstSelectableMs = Self.elapsed(since: start)
        metrics.firstSelectableKind = kind
        metrics.transport = presentation.document.transportUsed
        metrics.missingDiffLabel = missingDiffLabel
        lastSummonMetrics = metrics
    }

    private static func originLabel(_ target: GlanceTarget) -> String {
        let server = [nil, "", "local", "localhost"].contains(target.server?.lowercased()) ? nil : target.server
        return ([server ?? "Local"] + [target.sessionID, target.blockID].compactMap { $0 }).joined(separator: " · ")
    }

    private static func reviewOriginTarget(
        request: ReviewRequest, item: InboxItem?, fallback: GlanceTarget
    ) -> GlanceTarget {
        let base = request.targets.first ?? item?.target ?? fallback
        var origin = base
        if let server = item?.server { origin.server = server }
        if let sessionID = item?.sessionID { origin.sessionID = sessionID }
        if let blockID = item?.blockID { origin.blockID = blockID }
        return origin
    }

    private func jumpToOrigin(_ requestedID: UUID?) {
        let targetID = requestedID ?? activeInboxID
        let item = targetID.flatMap { id in inbox.items.first { $0.id == id } }
        let block: String?
        let server: String?
        let sessionID: String?
        if let item {
            let origin = item.reviewRequest.map { Self.reviewOriginTarget(request: $0, item: item, fallback: item.target ?? GlanceTarget()) }
            block = item.blockID ?? origin?.blockID ?? item.target?.blockID
            server = item.server ?? origin?.server ?? item.target?.server
            sessionID = item.sessionID ?? origin?.sessionID ?? item.target?.sessionID
        } else if let review = activeReview {
            let origin = review.request.targets.first ?? review.target
            block = origin.blockID
            server = origin.server
            sessionID = origin.sessionID
        } else {
            let target = currentPresentation?.target
            block = target?.blockID
            server = target?.server
            sessionID = target?.sessionID
        }
        guard let block else { return }
        jumpTask?.cancel()
        let session = self.session
        jumpTask = Task { [weak self] in
            guard let self else { return }
            let result = await originJumper.jump(server: server, sessionID: sessionID, blockID: block)
            guard !Task.isCancelled, self.session == session else { return }
            switch result {
            case .focused:
                parkOrHide()
            case let .failed(destination, reason):
                hud.showError("Could not jump to \(destination) — \(reason)", anchorFrame: nil)
            }
        }
    }

    private func reloadDocument() {
        guard let presentation = currentPresentation, fetchTask == nil, hud.isVisible else { return }
        reloadTask?.cancel()
        activeReview?.target = presentation.target
        activeReview?.index = presentation.candidateIndex
        let session = self.session
        let target = configuredTarget(presentation.target)
        reloadTask = Task { [weak self] in
            guard let self else { return }
            do {
                var document = try await source.fetch(target: target)
                guard !Task.isCancelled, self.session == session, hud.isVisible else { return }
                if document.candidates.isEmpty { document.candidates = presentation.document.candidates }
                var updated = presentation
                updated.document = document
                currentPresentation = updated
                if case .image = document.kind { inspectedImages[updated.key] = (document, updated.target) }
                hud.updateReloadResult(document)
            } catch {
                guard !Task.isCancelled, self.session == session, hud.isVisible else { return }
                hud.showError(error.localizedDescription, anchorFrame: nil)
            }
        }
    }

    private func acceptReviewCompletion(
        _ request: ReviewRequest, decision: ReviewDecision, notes: [SteeringNote],
        fallbackPresentation: Presentation, originSession: UUID, frame: CGRect?
    ) {
        let id = request.reviewID
        guard completingReviews.insert(id).inserted else { return }
        let item = inbox.items.first { $0.id == id }
        let waiting = pendingReviews[id] != nil
        pendingReviews[id]?.timeout.cancel()
        let parked = parkedReviews.removeValue(forKey: id)
        let isStillActive = session == originSession || activeReview?.request.reviewID == id
        let presentation = (isStillActive ? currentPresentation : parked?.presentation) ?? fallbackPresentation
        let images = isStillActive ? inspectedImages : (parked?.images ?? [:])
        let noteKeys = isStillActive ? noteImageKeys : (parked?.noteKeys ?? [:])
        inbox.remove(id: id)
        hud.clearParkedState(for: id)
        if isStillActive {
            resetPresentation()
            hud.dismiss()
        } else {
            publishInbox()
        }
        let closedSession = isStillActive ? session : nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            let enriched = await self.enriched(
                notes, document: presentation.document, target: presentation.target,
                presentationKey: presentation.key, images: images, noteKeys: noteKeys
            )
            var recoverableID: UUID?
            if waiting, self.pendingReviews[id] != nil {
                let failures = enriched.filter { $0.cropStatus == .uploadFailed }
                let outcome: DeliveryOutcome
                if let failure = failures.first {
                    let key = noteKeys[failure.id] ?? failure.path
                    let server = images[key]?.1.server ?? presentation.target.server ?? "Rex"
                    outcome = .cropUploadFailed(
                        server: server, failedCount: failures.count, detail: failure.cropError ?? "Upload failed"
                    )
                } else {
                    outcome = .rpcReturned(reviewID: id, decision: decision)
                }
                self.resolveWaiter(id, response: self.reviewResponse(
                    id, decision: decision, notes: enriched, outcome: outcome,
                    failedCropCount: failures.isEmpty ? nil : failures.count
                ))
            } else if !request.wait, item?.isExpired != true, decision == .changesRequested, !enriched.isEmpty {
                let target = Self.reviewOriginTarget(request: request, item: item, fallback: presentation.target)
                recoverableID = await self.inject(
                    enriched, target: target, inboxItem: item, images: images, noteKeys: noteKeys,
                    autoEnter: self.autoEnter, frame: frame, session: closedSession
                )
            }
            self.completingReviews.remove(id)
            guard let closedSession, self.session == closedSession else { return }
            if let recoverableID { self.openInboxItem(id: recoverableID) } else { self.advanceInbox() }
        }
    }

    private func acceptSubmittedNotes(
        _ notes: [SteeringNote], fallbackPresentation: Presentation, inboxID: UUID?,
        requestedAutoEnter: Bool, originSession: UUID, frame: CGRect?
    ) {
        let isStillActive = session == originSession
        let presentation = (isStillActive ? currentPresentation : nil) ?? fallbackPresentation
        let images = isStillActive ? inspectedImages : [:]
        let noteKeys = isStillActive ? noteImageKeys : [:]
        let item = inbox.items.first { $0.id == inboxID }
        if isStillActive { close() }
        guard !notes.isEmpty else { return }
        let closedSession = isStillActive ? session : nil
        let shouldAutoEnter = autoEnter || requestedAutoEnter
        Task { @MainActor [weak self] in
            guard let self else { return }
            let enriched = await self.enriched(
                notes, document: presentation.document, target: presentation.target,
                presentationKey: presentation.key, images: images, noteKeys: noteKeys
            )
            let recoverableID = await self.inject(
                enriched, target: presentation.target, inboxItem: item, images: images, noteKeys: noteKeys,
                autoEnter: shouldAutoEnter, frame: frame, session: closedSession
            )
            guard let closedSession, self.session == closedSession else { return }
            if let recoverableID {
                self.openInboxItem(id: recoverableID)
            } else if inboxID != nil {
                self.advanceInbox()
            }
        }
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
        _ notes: [SteeringNote], target: GlanceTarget, inboxItem: InboxItem?,
        images: [String: (LoadedDocument, GlanceTarget)], noteKeys: [UUID: String],
        autoEnter: Bool, frame: CGRect?, session: UUID?
    ) async -> UUID? {
        let failedCrops = notes.filter { $0.cropStatus == .uploadFailed }
        let cropFailureOutcome: DeliveryOutcome? = failedCrops.first.map { failure in
            let key = noteKeys[failure.id] ?? failure.path
            let server = images[key]?.1.server ?? target.server ?? "Rex"
            return .cropUploadFailed(
                server: server, failedCount: failedCrops.count, detail: failure.cropError ?? "Upload failed"
            )
        }
        do {
            let result = try await injector.inject(notes: notes, target: target, autoEnter: autoEnter)
            switch result.channel {
            case .rexSend:
                if let cropFailureOutcome {
                    lastDeliveryOutcome = cropFailureOutcome
                    let item = inboxItem ?? InboxItem(
                        kind: .programStatus, server: target.server, sessionID: target.sessionID, blockID: target.blockID,
                        label: Self.targetLabel(target), status: "crop upload failed", target: target
                    )
                    let id = inbox.recordDelivery(for: item, outcome: cropFailureOutcome)
                    publishInbox()
                    return id
                }
                lastDeliveryOutcome = .rexBlockSent(
                    server: result.targetServer ?? target.server, sessionID: result.targetSessionID ?? target.sessionID,
                    blockID: result.targetBlockID ?? target.blockID ?? "Focused pane", bytesSent: result.bytesSent
                )
                if let inboxItem { finishInboxItem(inboxItem.id) }
                return nil
            case .clipboard:
                var reason = result.fallbackReason ?? "No Rex block delivery"
                if let cropFailureOutcome {
                    reason += "; \(cropFailureOutcome.summary)"
                }
                let outcome = DeliveryOutcome.clipboardFallback(reason: reason, payload: result.payload)
                lastDeliveryOutcome = outcome
                let item = inboxItem ?? InboxItem(
                    kind: .programStatus, server: target.server, sessionID: target.sessionID, blockID: target.blockID,
                    label: Self.targetLabel(target), status: "clipboard fallback", target: target
                )
                let id = inbox.recordDelivery(for: item, outcome: outcome)
                publishInbox()
                return id
            }
        } catch {
            var reason = "Delivery and clipboard failed: \(error.localizedDescription)"
            if let cropFailureOutcome {
                reason += "; \(cropFailureOutcome.summary)"
            }
            let outcome = DeliveryOutcome.clipboardFallback(
                reason: reason, payload: SteeringFormatter.format(notes)
            )
            lastDeliveryOutcome = outcome
            let item = inboxItem ?? InboxItem(
                kind: .programStatus, server: target.server, sessionID: target.sessionID, blockID: target.blockID,
                label: Self.targetLabel(target), status: "delivery failed", target: target
            )
            let id = inbox.recordDelivery(for: item, outcome: outcome)
            publishInbox()
            if let session, self.session == session {
                hud.showError(error.localizedDescription, anchorFrame: frame)
                hud.updateDeliveryNotice(outcome)
            }
            return id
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
