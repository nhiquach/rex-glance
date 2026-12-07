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
    private let journal: ReviewJournal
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
    private var restoredDrafts: [UUID: ParkedDraftSnapshot] = [:]
    private var restoredSnapshots: [UUID: [String: Data]] = [:]
    private var isShuttingDown = false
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
        var waiters: [UUID: CheckedContinuation<IPCResponse, Never>] = [:]
        let timeout: Task<Void, Never>?
        let deadlineAt: Date?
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
        journal: ReviewJournal = .inMemory(),
        anchor: @escaping @MainActor () -> CGRect? = WindowPositioner.anchorFrame,
        enrichNotes: @escaping @Sendable ([SteeringNote], LoadedDocument, GlanceTarget) async -> [SteeringNote] = { notes, _, _ in notes }
    ) {
        self.source = source
        self.hud = hud
        self.injector = injector
        self.originJumper = originJumper
        self.defaults = defaults
        self.journal = journal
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
        restorePendingFromJournal()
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
            return await handleReview(request.review)
        case .reviewStatus:
            return await handleReviewStatus(request)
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

    private func handleReview(_ request: ReviewRequest?) async -> IPCResponse {
        guard var review = request, !review.targets.isEmpty, !review.actions.isEmpty else {
            return .init(ok: false, message: "A review requires at least one target and one action.")
        }
        let seconds = review.timeoutSeconds ?? ReviewTiming.defaultSeconds
        guard ReviewTiming.isValid(seconds) else {
            return .init(ok: false, message: "A review timeout must be a positive duration in seconds.")
        }
        review.idempotencyKey = review.idempotencyKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard review.idempotencyKey?.isEmpty != true else {
            return .init(ok: false, message: "An idempotency key cannot be empty.")
        }
        guard !isShuttingDown else { return .init(ok: false, message: "Review coordinator is shutting down.") }
        let deadlineAt = review.wait || review.timeoutSeconds != nil ? Date().addingTimeInterval(seconds) : nil
        switch journal.enqueue(review, deadlineAt: deadlineAt) {
        case let .conflict(id, key):
            return .init(
                ok: false, message: "Idempotency key '\(key)' was already used with a different review payload.",
                reviewID: id, conflict: true
            )
        case .storageFailure:
            return .init(ok: false, message: "Could not persist review.")
        case let .existing(entry):
            if entry.state != .pending && !completingReviews.contains(entry.reviewID) {
                return Self.receiptResponse(entry)
            }
            if review.wait { return await waitForReview(entry) }
            return Self.receiptResponse(entry, message: "Review already pending")
        case let .created(entry):
            scheduleReview(entry)
            enqueueReview(entry)
            if review.wait { return await waitForReview(entry) }
            return Self.receiptResponse(
                entry, message: activeInboxID == entry.reviewID ? "Review summoned" : "Review queued"
            )
        }
    }

    private func handleReviewStatus(_ request: IPCRequest) async -> IPCResponse {
        let entry = request.reviewID.flatMap { journal.entry(for: $0) }
            ?? request.idempotencyKey.flatMap { journal.entry(forIdempotencyKey: $0) }
        guard let entry else { return .init(ok: false, message: "Review not found.") }
        let inFlight = entry.state == .pending || completingReviews.contains(entry.reviewID)
        guard inFlight, request.wait == true else { return Self.receiptResponse(entry) }
        if let seconds = request.timeoutSeconds, !ReviewTiming.isValid(seconds) {
            return .init(ok: false, message: "A review status timeout must be a positive duration in seconds.")
        }
        return await waitForReview(entry, pollTimeout: request.timeoutSeconds)
    }

    private static func receiptResponse(_ entry: ReviewJournalEntry, message: String? = nil) -> IPCResponse {
        .init(
            ok: true, message: message ?? entry.result?.decision.rawValue ?? entry.state.rawValue,
            reviewID: entry.reviewID, reviewResult: entry.result, reviewReceipt: entry.receipt,
            lastDelivery: entry.result?.deliveryOutcome
        )
    }

    private func waitForReview(_ entry: ReviewJournalEntry, pollTimeout: Double? = nil) async -> IPCResponse {
        let reviewID = entry.reviewID
        let waiterID = UUID()
        guard !isShuttingDown else { return shutdownResponse(reviewID) }
        guard pendingReviews[reviewID] != nil else {
            return Self.receiptResponse(journal.entry(for: reviewID) ?? entry)
        }
        var poll: Task<Void, Never>?
        defer { poll?.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiter in
                if isShuttingDown {
                    waiter.resume(returning: shutdownResponse(reviewID))
                } else if Task.isCancelled || pendingReviews[reviewID] == nil {
                    waiter.resume(returning: Self.receiptResponse(journal.entry(for: reviewID) ?? entry))
                } else {
                    pendingReviews[reviewID]?.waiters[waiterID] = waiter
                    if let pollTimeout {
                        poll = Task { [weak self] in
                            do { try await Task.sleep(for: .seconds(pollTimeout)) } catch { return }
                            self?.detachWaiter(waiterID, from: reviewID)
                        }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in self.detachWaiter(waiterID, from: reviewID) }
        }
    }

    private func detachWaiter(_ waiterID: UUID, from reviewID: UUID) {
        guard let waiter = pendingReviews[reviewID]?.waiters.removeValue(forKey: waiterID) else { return }
        let response = journal.entry(for: reviewID).map { Self.receiptResponse($0) }
            ?? IPCResponse(ok: false, message: "Review not found.")
        waiter.resume(returning: response)
    }

    private func scheduleReview(_ entry: ReviewJournalEntry) {
        let id = entry.reviewID
        let timeout = entry.deadlineAt.map { deadlineAt in
            let deadline = ContinuousClock.now + .seconds(max(0.01, deadlineAt.timeIntervalSinceNow))
            return Task { [weak self] in
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                self?.expireReview(id)
            }
        }
        pendingReviews[id] = PendingReview(timeout: timeout, deadlineAt: entry.deadlineAt)
    }

    private func restorePendingFromJournal() {
        for entry in journal.allEntries() where entry.state == .pending {
            if let deadline = entry.deadlineAt, deadline <= Date() {
                let result = ReviewResult(reviewID: entry.reviewID, decision: .timedOut)
                _ = journal.recordCompletion(result, state: .expired, for: entry.reviewID)
            }
        }
        journal.pruneOldCompleted()
        for entry in journal.allEntries() {
            guard entry.state == .pending || (entry.state == .expired && entry.receipt.hasParkedDraft) else { continue }
            if let draft = entry.parkedDraft {
                restoredDrafts[entry.reviewID] = draft
                restoredSnapshots[entry.reviewID] = draft.snapshotArtifactPaths.compactMapValues {
                    journal.loadSnapshotData(at: $0, for: entry.reviewID)
                }
            }
            if entry.state == .pending { scheduleReview(entry) }
            enqueueReview(entry, summon: false)
        }
        publishInbox()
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

    private func enqueueReview(_ entry: ReviewJournalEntry, summon shouldSummon: Bool = true) {
        let review = entry.request
        guard let target = review.targets.first else { return }
        let expired = entry.state == .expired
        inbox.enqueue(InboxItem(
            id: entry.reviewID, kind: .reviewRequest, server: target.server, sessionID: target.sessionID,
            blockID: target.blockID, label: Self.targetLabel(target), status: expired ? "expired" : "waiting",
            question: review.question, createdAt: entry.createdAt, deadlineAt: entry.deadlineAt,
            hasParkedDraft: entry.receipt.hasParkedDraft, isExpired: expired, target: target, reviewRequest: review
        ))
        if shouldSummon {
            publishInbox()
            if activeInboxID == nil || (activeReview == nil && !hud.isVisible) { openInboxItem(id: entry.reviewID) }
        }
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
        guard !isShuttingDown else { return }
        isShuttingDown = true
        if journal.directory != nil {
            if let id = activeReview?.request.reviewID { persistDraft(for: id, images: inspectedImages) }
            for (id, parked) in parkedReviews { persistDraft(for: id, images: parked.images) }
            resetPresentation()
            for id in Array(pendingReviews.keys) { resolveWaiters(id, response: shutdownResponse(id)) }
            for item in inbox.items where item.kind == .reviewRequest {
                hud.clearParkedState(for: item.id)
            }
            hud.dismiss()
            return
        }
        close()
        for id in Array(pendingReviews.keys) {
            finishInboxItem(id, response: reviewResponse(id, decision: .dismissed))
        }
        for item in inbox.items where item.kind == .reviewRequest { finishInboxItem(item.id) }
    }

    private func shutdownResponse(_ id: UUID) -> IPCResponse {
        .init(
            ok: false, message: "Review coordinator is shutting down.", reviewID: id,
            reviewReceipt: journal.entry(for: id)?.receipt
        )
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
        defer { parkingReviewID = nil }
        let parked = hud.parkActiveReview()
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
        persistDraft(for: id, images: inspectedImages)
        let hasDraft = hud.hasParkedDraft(for: id) || restoredDrafts[id]?.hasDraftOrNotes == true
        inbox.update(id: id) { $0.hasParkedDraft = hasDraft }
        resetPresentation()
    }

    private func persistDraft(for id: UUID, images: [String: (LoadedDocument, GlanceTarget)]) {
        guard var draft = hud.exportParkedDraft(for: id) else { return }
        // The journal chooses paths for the snapshots exported by this session.
        draft.snapshotArtifactPaths = [:]
        let snapshots = images.compactMapValues { $0.0.binaryData }
            .merging(hud.exportActiveSnapshots(for: id)) { _, exported in exported }
        journal.saveParkedDraft(draft, snapshots: snapshots, for: id)
    }

    private func dismissLoadingReview(_ id: UUID) {
        guard !completingReviews.contains(id) else { return }
        let response = reviewResponse(id, decision: .dismissed)
        guard response.ok else {
            hud.showError(response.message ?? "Could not persist review dismissal.", anchorFrame: nil)
            return
        }
        if activeReview?.request.reviewID == id || activeInboxID == id {
            resetPresentation()
        }
        finishInboxItem(id, response: response)
        if !hud.isVisible { advanceInbox() }
    }

    private func finishInboxItem(_ id: UUID, response: IPCResponse? = nil) {
        inbox.remove(id: id)
        parkedReviews.removeValue(forKey: id)
        restoredDrafts.removeValue(forKey: id)
        restoredSnapshots.removeValue(forKey: id)
        hud.clearParkedState(for: id)
        publishInbox()
        if let response { resolveWaiters(id, response: response) }
    }

    private func resolveWaiters(_ id: UUID, response: IPCResponse) {
        guard let pending = pendingReviews.removeValue(forKey: id) else { return }
        pending.timeout?.cancel()
        for waiter in pending.waiters.values { waiter.resume(returning: response) }
    }

    private func expireReview(_ id: UUID) {
        guard pendingReviews[id]?.deadlineAt != nil, !completingReviews.contains(id) else { return }
        let wasActive = activeReview?.request.reviewID == id
        if wasActive { parkReview(id) }
        hud.markReviewExpired(id)
        let response = reviewResponse(id, decision: .timedOut)
        if hud.hasParkedState(for: id) || response.reviewReceipt?.hasParkedDraft == true {
            inbox.update(id: id) {
                $0.isExpired = true
                $0.status = "expired"
            }
            publishInbox()
            resolveWaiters(id, response: response)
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
        let savedIndex = restoredDrafts[request.reviewID]?.activeCandidateIndex ?? 0
        let index = candidates.indices.contains(savedIndex) ? savedIndex : 0
        activeReview = parked?.review ?? ActiveReview(
            request: request, candidates: candidates, target: index == 0 ? first : request.targets[index],
            index: candidates.isEmpty ? nil : index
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
        let entry = journal.entry(for: reviewID)
        if let entry, entry.state != .pending {
            if entry.state == .expired, decision == .dismissed { journal.discardExpiredDraft(for: reviewID) }
            return Self.receiptResponse(entry)
        }
        let outcome = outcome ?? (entry?.request.wait == true
            ? DeliveryOutcome.rpcReturned(reviewID: reviewID, decision: decision) : nil)
        let result = ReviewResult(
            reviewID: reviewID, decision: decision, notes: notes,
            formattedNotes: notes.isEmpty ? "" : SteeringFormatter.format(notes),
            deliveryOutcome: supportsReviewLifecycle || failedCropCount != nil ? outcome : nil,
            failedCropCount: failedCropCount
        )
        guard let saved = journal.recordCompletion(result, for: reviewID) else {
            return .init(ok: false, message: "Could not persist review decision.", reviewID: reviewID, reviewReceipt: entry?.receipt)
        }
        if let outcome { lastDeliveryOutcome = outcome }
        journal.pruneOldCompleted()
        return Self.receiptResponse(saved)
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
                if candidates.isEmpty, let review = self.activeReview, review.candidates.isEmpty,
                   let index = self.restoredDrafts[review.request.reviewID]?.activeCandidateIndex,
                   document.candidates.indices.contains(index),
                   document.candidates[index].resolvedPath != document.resolvedPath {
                    let next = Self.target(for: document.candidates[index], from: target)
                    self.fetch(next, frame: frame, candidates: document.candidates)
                    return
                }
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
                        if self.currentPresentation != nil || self.hud.hasParkedState(for: id) || self.restoredDrafts[id]?.hasDraftOrNotes == true {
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
                    if self.currentPresentation != nil || self.hud.hasParkedState(for: id) || self.restoredDrafts[id]?.hasDraftOrNotes == true {
                        self.hud.showError(error.localizedDescription, anchorFrame: frame)
                        return
                    }
                    self.resetPresentation()
                    var response = self.reviewResponse(id, decision: .dismissed)
                    response.ok = false
                    response.message = error.localizedDescription
                    self.finishInboxItem(id, response: response)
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
                let next = Self.target(for: candidate, from: inspectedTarget)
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
            let restored = restoredDrafts.removeValue(forKey: request.reviewID)
            let snapshots = restoredSnapshots.removeValue(forKey: request.reviewID)
            if let restored {
                for (noteID, key) in restored.noteCandidateKeys {
                    noteImageKeys[noteID] = key
                }
                hud.restoreParkedDraft(restored, snapshots: snapshots ?? [:], for: request.reviewID)
            }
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
            if restored != nil, item?.isExpired == true { hud.markReviewExpired(request.reviewID) }
            if let snapshots {
                restoreInspectedImages(snapshots, request: request, presentation: presentation)
            }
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

    private static func target(for candidate: ExtractedCandidate, from target: GlanceTarget) -> GlanceTarget {
        var target = target
        target.path = candidate.resolvedPath
        target.line = candidate.line
        target.column = candidate.column
        return target
    }

    private func restoreInspectedImages(
        _ snapshots: [String: Data], request: ReviewRequest, presentation: Presentation
    ) {
        for (key, data) in snapshots {
            if key == presentation.key || key == presentation.document.resolvedPath {
                var document = presentation.document
                document.binaryData = data
                inspectedImages[key] = (document, presentation.target)
                continue
            }
            let parts = key.split(separator: ":", maxSplits: 2)
            let indexed = parts.count == 3 && parts[0] == "candidate"
            let index = indexed ? Int(parts[1]) ?? 0 : 0
            let path = indexed ? String(parts[2]) : key
            guard request.targets.indices.contains(index) else { continue }
            var target = request.targets[index]
            target.path = path
            let kind: ContentKind
            if GlanceURLParser.hasWebScheme(path), let url = URL(string: path) {
                kind = .webURL(url)
            } else {
                kind = .image(mimeType: "image/png")
            }
            let document = LoadedDocument(
                target: target, displayPath: path, resolvedPath: path, kind: kind,
                binaryData: data, transportUsed: presentation.document.transportUsed
            )
            inspectedImages[key] = (document, target)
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
        guard !isShuttingDown, decision != .dismissed || parkingReviewID != id else { return }
        let item = inbox.items.first { $0.id == id }
        let canDismissRecovery = decision == .dismissed &&
            (item?.isExpired == true || item?.lastDelivery?.isRecoverableFailure == true)
        guard pendingReviews[id] != nil || canDismissRecovery, completingReviews.insert(id).inserted else { return }
        let isStillActive = session == originSession || activeReview?.request.reviewID == id
        if decision == .dismissed, notes.isEmpty {
            let response = reviewResponse(id, decision: decision)
            guard response.ok || canDismissRecovery else {
                completingReviews.remove(id)
                hud.showError(response.message ?? "Could not persist review dismissal.", anchorFrame: frame)
                return
            }
            pendingReviews[id]?.timeout?.cancel()
            parkedReviews.removeValue(forKey: id)
            if isStillActive { resetPresentation() }
            finishInboxItem(id, response: response)
            completingReviews.remove(id)
            if isStillActive {
                hud.dismiss()
                advanceInbox()
            }
            return
        }
        // Write-ahead commit: durably persist the accepted decision BEFORE removing inbox/UI or awaiting enrichment.
        // If journal storage is temporarily unavailable, keep the inbox item, timer, waiters, and notes recoverable!
        let initialResponse = reviewResponse(id, decision: decision, notes: notes)
        guard initialResponse.ok else {
            completingReviews.remove(id)
            let recovered = ParkedDraftSnapshot(
                notes: notes, activeCandidateIndex: activeReview?.index,
                noteCandidateKeys: isStillActive ? noteImageKeys : (parkedReviews[id]?.noteKeys ?? [:])
            )
            if recovered.hasDraftOrNotes {
                restoredDrafts[id] = recovered
                inbox.update(id: id) { $0.hasParkedDraft = true }
                publishInbox()
            }
            hud.showError(initialResponse.message ?? "Could not persist review decision.", anchorFrame: frame)
            return
        }
        pendingReviews[id]?.timeout?.cancel()
        let parked = parkedReviews.removeValue(forKey: id)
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
            let failures = enriched.filter { $0.cropStatus == .uploadFailed }
            var outcome: DeliveryOutcome?
            if let failure = failures.first {
                let key = noteKeys[failure.id] ?? failure.path
                outcome = .cropUploadFailed(
                    server: images[key]?.1.server ?? presentation.target.server ?? "Rex",
                    failedCount: failures.count, detail: failure.cropError ?? "Upload failed"
                )
            }
            if !request.wait, item?.isExpired != true, !self.isShuttingDown,
               decision == .changesRequested, !enriched.isEmpty {
                let target = Self.reviewOriginTarget(request: request, item: item, fallback: presentation.target)
                let delivery = await self.inject(
                    enriched, target: target, inboxItem: item, images: images, noteKeys: noteKeys,
                    autoEnter: self.autoEnter, frame: frame, session: closedSession
                )
                recoverableID = delivery.recoverableID
                outcome = delivery.outcome
            }
            let finalOutcome = outcome ?? (request.wait ? DeliveryOutcome.rpcReturned(reviewID: id, decision: decision) : nil)
            let finalResult = ReviewResult(
                reviewID: id, decision: decision, notes: enriched,
                formattedNotes: enriched.isEmpty ? "" : SteeringFormatter.format(enriched),
                deliveryOutcome: self.supportsReviewLifecycle || !failures.isEmpty ? finalOutcome : nil,
                failedCropCount: failures.isEmpty ? nil : failures.count
            )
            let updatedEntry = self.journal.updateCompletion(finalResult, for: id)
            if let finalOutcome { self.lastDeliveryOutcome = finalOutcome }
            let response: IPCResponse
            if let updatedEntry {
                response = Self.receiptResponse(updatedEntry)
            } else {
                response = IPCResponse(
                    ok: true, message: decision.rawValue, reviewID: id, reviewResult: finalResult,
                    reviewReceipt: self.journal.entry(for: id)?.receipt, lastDelivery: finalOutcome
                )
            }
            self.resolveWaiters(id, response: response)
            self.restoredDrafts.removeValue(forKey: id)
            self.restoredSnapshots.removeValue(forKey: id)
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
            let delivery = await self.inject(
                enriched, target: presentation.target, inboxItem: item, images: images, noteKeys: noteKeys,
                autoEnter: shouldAutoEnter, frame: frame, session: closedSession
            )
            guard let closedSession, self.session == closedSession else { return }
            if let recoverableID = delivery.recoverableID {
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
    ) async -> (recoverableID: UUID?, outcome: DeliveryOutcome) {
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
                    return (id, cropFailureOutcome)
                }
                let outcome = DeliveryOutcome.rexBlockSent(
                    server: result.targetServer ?? target.server, sessionID: result.targetSessionID ?? target.sessionID,
                    blockID: result.targetBlockID ?? target.blockID ?? "Focused pane", bytesSent: result.bytesSent
                )
                lastDeliveryOutcome = outcome
                if let inboxItem { finishInboxItem(inboxItem.id) }
                return (nil, outcome)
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
                return (id, outcome)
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
            return (id, outcome)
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
