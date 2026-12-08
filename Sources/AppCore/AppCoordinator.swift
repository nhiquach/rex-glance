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
    public let forwardManager: RemoteForwardManager?
    private let defaults: UserDefaults
    private let anchor: @MainActor () -> CGRect?
    private let enrichNotes: @Sendable ([SteeringNote], LoadedDocument, GlanceTarget) async -> [SteeringNote]
    private var fetchTask: Task<Void, Never>?
    private var reloadTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var openForwardOwnerID: UUID?
    private var followUpTask: Task<Void, Never>?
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
    private var restoredBaselines: [UUID: PendingReviewBaseline] = [:]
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
        var viewedArtifacts: [String: ArtifactSnapshotDigest] = [:]
        var viewedTargetsByPath: [String: GlanceTarget] = [:]
        var viewedTextByPath: [String: String] = [:]
        var scopeTextByPath: [String: String] = [:]
        var viewedTextByKey: [String: String] = [:]
        var viewedOldLinesByKey: [String: [Int: String]] = [:]
        var viewedOldLinesByPath: [String: [Int: String]] = [:]
        var scopeCodeBaselines: [String: ScopeCodeBaseline] = [:]
        var scopePaths: [String] = []
        var baselineBranchPaths: Set<String>?
        var followUp: FollowUpReviewContext?
        var parent: ParentReview?
        var hasRestoredBaseline = false

        mutating func includeInScope(_ paths: [String]) {
            var seen = Set(scopePaths)
            scopePaths += paths.filter { seen.insert($0).inserted }
        }
    }

    @MainActor
    private struct ParentReview {
        let result: ReviewResult?
        let evidence: ReviewParentEvidence?
        let scopePaths: Set<String>

        init(entry: ReviewJournalEntry, evidence: ReviewParentEvidence?) {
            result = entry.result
            self.evidence = evidence
            scopePaths = Set(evidence?.scopePaths ?? entry.result?.reviewedManifest?.scopePaths ??
                entry.request.targets.compactMap(AppCoordinator.scopePath))
        }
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
        forwardManager: RemoteForwardManager? = nil,
        anchor: @escaping @MainActor () -> CGRect? = WindowPositioner.anchorFrame,
        enrichNotes: @escaping @Sendable ([SteeringNote], LoadedDocument, GlanceTarget) async -> [SteeringNote] = { notes, _, _ in notes }
    ) {
        self.source = source
        self.hud = hud
        self.injector = injector
        self.originJumper = originJumper
        self.defaults = defaults
        self.journal = journal
        self.forwardManager = forwardManager ?? (source as? TransportRouter)?.forwardManager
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
        hud.onValidateApprove = { [weak self] reviewID in
            await self?.validateApproval(for: reviewID) ?? .clean
        }
        hud.onReloadDocument = { [weak self] in self?.reloadDocument() }
        hud.onReconnectWebForward = { [weak self] in self?.reconnectWebForward() }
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
            bindFrame(pngData, to: current.key)
            if current.key != key {
                inspectedImages[current.key] = (snapshot, current.target)
            }
            return
        }
        if var existing = inspectedImages[key] {
            existing.0.binaryData = pngData
            inspectedImages[key] = existing
            bindFrame(pngData, to: key)
        }
    }

    private func bindFrame(_ data: Data, to key: String) {
        activeReview?.viewedArtifacts[key]?.frameDigest = DeltaDiffEngine.frameDigest(for: data)
    }

    public func activeForwardLabels() async -> [String] {
        guard let forwardManager else { return [] }
        return await forwardManager.activeForwardsSnapshot().map(\.statusLabel)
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
            let forwards = await activeForwardLabels()
            return .init(
                ok: true,
                message: "Ready — hud.sock active",
                latencyMs: Self.elapsed(since: start),
                recentTargets: recentTargets.map(Self.targetLabel),
                lastDelivery: lastDeliveryOutcome, summonMetrics: lastSummonMetrics,
                activeForwards: forwards.isEmpty ? nil : forwards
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
            if entry.state == .pending, let baseline = journal.loadPendingBaseline(for: entry.reviewID) {
                restoredBaselines[entry.reviewID] = baseline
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
        if let forwardManager {
            forwardManager.terminateAllImmediately()
            Task { await forwardManager.shutdownAll() }
        }
        if journal.directory != nil {
            if let review = activeReview {
                persistPendingBaseline(for: review)
                persistDraft(for: review.request.reviewID, images: inspectedImages)
            }
            for (id, parked) in parkedReviews {
                persistPendingBaseline(for: parked.review)
                persistDraft(for: id, images: parked.images)
            }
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

    private func releaseForward(ownerID: UUID) {
        guard let forwardManager else { return }
        Task { await forwardManager.release(ownerID: ownerID) }
    }

    private func releaseOpenForward() {
        guard let ownerID = openForwardOwnerID else { return }
        openForwardOwnerID = nil
        releaseForward(ownerID: ownerID)
    }

    private func resetPresentation() {
        fetchTask?.cancel()
        fetchTask = nil
        reloadTask?.cancel()
        reloadTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        releaseOpenForward()
        followUpTask?.cancel()
        followUpTask = nil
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
        persistPendingBaseline(for: review)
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

    private func persistPendingBaseline(for review: ActiveReview) {
        let baseline = PendingReviewBaseline(
            viewedArtifacts: review.viewedArtifacts,
            viewedTargetsByKey: review.viewedTargetsByPath,
            viewedTextByPath: review.viewedTextByPath,
            scopeCodeBaselines: review.scopeCodeBaselines,
            baselineBranchPaths: review.baselineBranchPaths?.sorted(),
            scopePaths: review.scopePaths
        )
        journal.savePendingBaseline(baseline, for: review.request.reviewID)
    }

    private func finishInboxItem(_ id: UUID, response: IPCResponse? = nil) {
        releaseForward(ownerID: id)
        inbox.remove(id: id)
        parkedReviews.removeValue(forKey: id)
        restoredDrafts.removeValue(forKey: id)
        restoredSnapshots.removeValue(forKey: id)
        restoredBaselines.removeValue(forKey: id)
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
            releaseForward(ownerID: id)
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
                rawPath: path, resolvedPath: Self.scopePath(target) ?? path,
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
        } else if let baseline = restoredBaselines.removeValue(forKey: request.reviewID) {
            activeReview?.viewedArtifacts = baseline.viewedArtifacts
            activeReview?.viewedTargetsByPath = baseline.viewedTargetsByKey
            activeReview?.viewedTextByPath = baseline.viewedTextByPath
            activeReview?.scopeCodeBaselines = baseline.scopeCodeBaselines
            activeReview?.baselineBranchPaths = baseline.baselineBranchPaths.map(Set.init)
            activeReview?.scopePaths = baseline.scopePaths
            activeReview?.hasRestoredBaseline = true
        }
        activeReview?.includeInScope(request.targets.flatMap(Self.scopePaths(for:)))
        if let parentID = request.parentReviewID, activeReview?.parent == nil,
           let entry = journal.entry(for: parentID), entry.state != .pending {
            activeReview?.parent = ParentReview(entry: entry, evidence: journal.loadParentEvidence(for: parentID))
            activeReview?.followUp = FollowUpReviewContext(parentReviewID: parentID)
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
            if case let .webURL(url) = preview.document.kind, forwardManager != nil,
               WebURLAdapter.requiresRemoteForward(url: url, target: preview.target) {
                if pendingReviews[request.reviewID] != nil {
                    currentPresentation = preview
                } else {
                    var expiredDoc = preview.document
                    expiredDoc.webOrigin = nil
                    present(expiredDoc, target: preview.target, frame: frame, session: session, reviewIndex: preview.candidateIndex)
                    if preview.candidateIndex == review.index && preview.target == review.target { return }
                }
            } else {
                present(preview.document, target: preview.target, frame: frame, session: session, reviewIndex: preview.candidateIndex)
                if preview.candidateIndex == review.index && preview.target == review.target { return }
            }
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
        failedCropCount: Int? = nil, reviewedManifest: ReviewedManifest? = nil,
        parentEvidence: ReviewParentEvidence? = nil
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
            failedCropCount: failedCropCount, reviewedManifest: reviewedManifest
        )
        guard let saved = journal.recordCompletion(result, parentEvidence: parentEvidence, for: reviewID) else {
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
        reconnectTask?.cancel()
        reconnectTask = nil
        activeReview?.target = target
        activeReview?.index = reviewIndex
        let session = self.session
        let source = self.source
        let fetchTarget = configuredTarget(target)
        fetchTask = Task { [weak self] in
            do {
                var document = try await source.fetch(target: fetchTarget)
                guard let self, !Task.isCancelled, self.session == session, self.hud.isVisible else { return }
                if case let .webURL(url) = document.kind,
                   let lease = self.forwardLease(for: url, target: target) {
                    // The loading HUD has no dismissal callback until the first document is presented.
                    let monitor = self.activeReview == nil ? self.watchOpenForwardStartup(session: session) : nil
                    defer { monitor?.cancel() }
                    document.webOrigin = try await lease.manager.acquire(for: url, target: target, ownerID: lease.ownerID)
                    guard !Task.isCancelled, self.session == session, self.hud.isVisible else {
                        self.releaseStaleOpenForward(lease.ownerID, session: session)
                        return
                    }
                }
                if target.diffBaseRef != nil, self.activeReview?.baselineBranchPaths == nil {
                    self.activeReview?.baselineBranchPaths = Self.branchPaths(in: document)
                    self.activeReview?.includeInScope(document.candidates.map(\.resolvedPath))
                }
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
                if let review = self.activeReview, review.scopeCodeBaselines.isEmpty {
                    await self.captureInitialScopeBaselines(primary: document, target: target, session: session)
                    guard !Task.isCancelled, self.session == session, self.hud.isVisible else { return }
                }
                self.fetchTask = nil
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
        var inspectedTarget = target
        inspectedTarget.path = document.resolvedPath
        inspectedTarget.line = document.target.line ?? target.line
        inspectedTarget.column = document.target.column ?? target.column
        if target.diffBaseRef != nil {
            inspectedTarget.pwd = document.target.pwd ?? target.pwd
            inspectedTarget.mode = document.target.mode
            inspectedTarget.literalPath = document.target.literalPath
        }
        remember(inspectedTarget)
        let presentationKey = reviewIndex.map { "candidate:\($0):\(document.resolvedPath)" } ?? document.resolvedPath
        let presentation = Presentation(
            key: presentationKey, document: document, target: inspectedTarget, candidateIndex: reviewIndex
        )
        currentPresentation = presentation
        activeReview?.target = inspectedTarget
        recordViewedArtifact(presentation)
        if case .webURL = document.kind, inspectedImages[presentationKey] == nil {
            // Keep the viewed web target addressable if its frame arrives after a candidate switch.
            inspectedImages[presentationKey] = (document, inspectedTarget)
        }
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
                self.fetch(next, frame: frame, candidates: self.currentPresentation?.document.candidates ?? document.candidates)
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
                canJumpToOrigin: supportsReviewLifecycle && originTarget.blockID != nil,
                parentReviewID: request.parentReviewID, followUp: review.followUp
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
            scanFollowUpSiblings(presentation)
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
                        self.reconnectTask?.cancel()
                        self.reconnectTask = nil
                        self.releaseOpenForward()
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
                if case .webURL = presentation.document.kind {
                    var document = presentation.document
                    document.binaryData = data
                    inspectedImages[key] = (document, presentation.target)
                    bindFrame(data, to: presentation.key)
                }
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

    private static func scopePath(_ target: GlanceTarget) -> String? {
        guard let path = target.path, !path.isEmpty else { return nil }
        if GlanceURLParser.hasWebScheme(path) { return path }
        return PathExtractor.resolve(path, pwd: target.pwd)
    }

    private static func scopePaths(for target: GlanceTarget) -> [String] {
        var paths: [String] = []
        if let path = scopePath(target) { paths.append(path) }
        if let before = target.compareBeforePath, !before.isEmpty {
            let resolved = GlanceURLParser.hasWebScheme(before) ? before : PathExtractor.resolve(before, pwd: target.pwd)
            if !paths.contains(resolved) { paths.append(resolved) }
        }
        return paths
    }

    private static func scopeBaselineKey(server: String?, path: String) -> String {
        "\(server ?? "local")::\(path)"
    }

    nonisolated private static func isDeletedDocument(_ document: LoadedDocument) -> Bool {
        guard isCode(document.kind) else { return false }
        let empty = (document.textContent ?? "").isEmpty
        return empty && !document.diffHunks.isEmpty &&
            document.diffHunks.allSatisfy { $0.lines.allSatisfy { $0.kind == .deletion } }
    }

    private static func oldLines(from hunks: [DiffHunk]) -> [Int: String] {
        var result: [Int: String] = [:]
        for hunk in hunks {
            for line in hunk.lines {
                if let oldNumber = line.oldLineNumber { result[oldNumber] = line.text }
            }
        }
        return result
    }

    private func captureInitialScopeBaselines(primary: LoadedDocument, target: GlanceTarget, session: UUID) async {
        guard let review = activeReview else { return }
        let primaryKey = Self.scopeBaselineKey(server: target.server, path: primary.resolvedPath)
        var pendingTargets: [(String, GlanceTarget)] = []
        var seen: Set<String> = [primaryKey]
        let candidates = review.request.targets + primary.candidates.map { candidate in
            var candidateTarget = Self.target(for: candidate, from: target)
            candidateTarget.literalPath = true
            return candidateTarget
        }
        for candidate in candidates {
            guard candidate.mode != .web, let path = Self.scopePath(candidate), !GlanceURLParser.hasWebScheme(path) else {
                continue
            }
            if case .image = UnifiedDiffParser.detectContentKind(path: path, sizeBytes: 0, limitBytes: 1) {
                continue
            }
            let key = Self.scopeBaselineKey(server: candidate.server, path: path)
            guard seen.insert(key).inserted else { continue }
            pendingTargets.append((key, configuredTarget(candidate)))
        }
        let batch = Array(pendingTargets.prefix(24))
        guard !batch.isEmpty else { return }
        let source = self.source
        let fetched: [(String, GlanceTarget, LoadedDocument?, Bool)] = await withTaskGroup(
            of: (String, GlanceTarget, LoadedDocument?, Bool).self
        ) { group in
            for (key, itemTarget) in batch {
                group.addTask {
                    do {
                        let doc = try await source.fetch(target: itemTarget)
                        return (key, itemTarget, doc, true)
                    } catch {
                        return (key, itemTarget, nil, !Self.isMissingFile(error))
                    }
                }
            }
            var results: [(String, GlanceTarget, LoadedDocument?, Bool)] = []
            for await item in group { results.append(item) }
            return results
        }
        guard !Task.isCancelled, self.session == session, var updated = activeReview,
              updated.request.reviewID == review.request.reviewID else { return }
        for (key, itemTarget, doc, existed) in fetched {
            if let doc, Self.isCode(doc.kind) {
                let resolved = resolvedTarget(itemTarget, for: doc)
                let docKey = Self.scopeBaselineKey(server: resolved.server, path: doc.resolvedPath)
                let baseline = ScopeCodeBaseline(
                    target: resolved, path: doc.resolvedPath,
                    contentDigest: DeltaDiffEngine.contentDigest(for: doc.textContent),
                    diffDigest: DeltaDiffEngine.diffDigest(for: doc.diffHunks),
                    exists: !Self.isDeletedDocument(doc)
                )
                if updated.scopeCodeBaselines[docKey] == nil {
                    updated.scopeCodeBaselines[docKey] = baseline
                }
                if let text = doc.textContent, updated.scopeTextByPath[doc.resolvedPath] == nil {
                    updated.scopeTextByPath[doc.resolvedPath] = text
                }
                updated.includeInScope([doc.resolvedPath])
            } else if !existed, let path = Self.scopePath(itemTarget) {
                if updated.scopeCodeBaselines[key] == nil {
                    updated.scopeCodeBaselines[key] = ScopeCodeBaseline(
                        target: itemTarget, path: path, contentDigest: nil, diffDigest: nil, exists: false
                    )
                }
            }
        }
        activeReview = updated
    }

    private static func branchPaths(in document: LoadedDocument) -> Set<String> {
        Set(document.candidates.isEmpty ? [document.resolvedPath] : document.candidates.map(\.resolvedPath))
    }

    private func resolvedTarget(_ target: GlanceTarget, for document: LoadedDocument) -> GlanceTarget {
        var resolved = configuredTarget(target)
        resolved.path = document.resolvedPath
        resolved.pwd = document.target.pwd ?? target.pwd
        resolved.line = document.target.line ?? target.line
        resolved.column = document.target.column ?? target.column
        resolved.literalPath = true
        if target.diffBaseRef != nil { resolved.mode = document.target.mode }
        return resolved
    }

    nonisolated private static func isCode(_ kind: ContentKind) -> Bool {
        switch kind {
        case .code, .json, .markdown: return true
        default: return false
        }
    }

    private func recordViewedArtifact(_ presentation: Presentation, isExplicitReload: Bool = false) {
        guard var review = activeReview else { return }
        let document = presentation.document
        let target = resolvedTarget(presentation.target, for: document)
        let path = document.resolvedPath
        let content = DeltaDiffEngine.contentDigest(for: document.textContent)
        let diff = DeltaDiffEngine.diffDigest(for: document.diffHunks)
        let previous = review.viewedArtifacts[presentation.key]
        let frame: String?
        switch document.kind {
        case .image: frame = DeltaDiffEngine.frameDigest(for: document.binaryData)
        case .webURL:
            frame = previous?.frameDigest ?? inspectedImages[presentation.key]?.0.binaryData.flatMap(DeltaDiffEngine.frameDigest)
        default: frame = nil
        }
        let isCodeDoc = Self.isCode(document.kind)
        let preserveRestoredCodeDigest = isCodeDoc && !isExplicitReload && review.hasRestoredBaseline && previous != nil
        if !preserveRestoredCodeDigest {
            review.viewedArtifacts[presentation.key] = ArtifactSnapshotDigest(
                host: target.server ?? "local", worktree: target.pwd, base: target.diffBaseRef, path: path,
                diffSide: isCodeDoc ? (diff != nil && target.mode != .file ? "diff" : "file") : nil,
                contentDigest: content, diffDigest: diff, frameDigest: frame
            )
        }
        if isCodeDoc {
            let baselineKey = Self.scopeBaselineKey(server: target.server, path: path)
            if isExplicitReload || review.scopeCodeBaselines[baselineKey] == nil {
                review.scopeCodeBaselines[baselineKey] = ScopeCodeBaseline(
                    target: target, path: path, contentDigest: content, diffDigest: diff,
                    exists: !Self.isDeletedDocument(document)
                )
            }
            if let text = document.textContent {
                review.viewedTextByPath[path] = text
                review.viewedTextByKey[presentation.key] = text
            }
            let oldLines = Self.oldLines(from: document.diffHunks)
            if !oldLines.isEmpty {
                review.viewedOldLinesByPath[path] = oldLines
                review.viewedOldLinesByKey[presentation.key] = oldLines
            }
        }
        review.viewedTargetsByPath[presentation.key] = target
        review.includeInScope(document.candidates.map(\.resolvedPath) + [path])
        classifyFollowUp(document, target: target, diffDigest: diff, review: &review)
        activeReview = review
        if journal.directory != nil {
            persistPendingBaseline(for: review)
        }
    }

    private static func matchingPath(_ path: String, in paths: Set<String>, pwd: String?) -> String? {
        if paths.contains(path) { return path }
        let normalized = PathExtractor.resolve(path, pwd: pwd)
        if paths.contains(normalized) { return normalized }
        let matches = paths.filter { PathExtractor.resolve($0, pwd: pwd) == normalized }
        if matches.count == 1 { return matches.first }
        // A bare filename can identify an anchor only if it is unique in the review scope.
        let filename = (path as NSString).lastPathComponent
        guard path == filename else { return nil }
        let filenames = paths.filter { ($0 as NSString).lastPathComponent == filename }
        return filenames.count == 1 ? filenames.first : nil
    }

    private func classifyFollowUp(
        _ document: LoadedDocument, target: GlanceTarget, diffDigest: String?, review: inout ActiveReview
    ) {
        guard Self.isCode(document.kind), let parent = review.parent, var followUp = review.followUp else { return }
        let path = document.resolvedPath
        let paths = Set(review.scopePaths).union(parent.scopePaths).union([path])
        let oldText = parent.evidence?.textByPath[path]
        let newText = document.textContent ?? ""
        let isNew = !parent.scopePaths.contains(path) && oldText == nil
        let notes = (parent.result?.notes ?? []).filter {
            Self.matchingPath($0.path, in: paths, pwd: target.pwd) == path
        }

        if let baseline = oldText ?? (isNew ? "" : nil) {
            followUp.deltaHunksByPath[path] = DeltaDiffEngine.diff(
                oldText: baseline, newText: newText, contextLines: appearance.diffContextLines
            )
        }
        followUp.priorNotesByPath[path] = DeltaDiffEngine.resolvePriorNotes(
            notes, anchorLinesByNoteID: parent.evidence?.anchorLinesByNoteID ?? [:],
            currentLines: DeltaDiffEngine.lines(in: newText)
        )
        let parentArtifact = parent.result?.reviewedManifest?.viewedArtifacts.first {
            $0.path == path && $0.host == (target.server ?? "local") && $0.worktree == target.pwd
        }
        if !notes.isEmpty {
            followUp.candidateTags[path] = .requestedFix
        } else if isNew {
            followUp.candidateTags[path] = .newFile
        } else if oldText != nil || parentArtifact != nil {
            let textChanged = oldText.map { $0 != newText } ??
                (DeltaDiffEngine.contentDigest(for: document.textContent) != parentArtifact?.contentDigest)
            let diffChanged = parentArtifact.map { $0.diffDigest != diffDigest } ?? false
            followUp.candidateTags[path] = textChanged || diffChanged ? .incidentalEdit : .unchangedSinceParent
        } else {
            followUp.candidateTags.removeValue(forKey: path)
        }
        review.followUp = followUp
    }

    private func scanFollowUpSiblings(_ presentation: Presentation) {
        followUpTask?.cancel()
        followUpTask = nil
        guard let review = activeReview, review.followUp != nil else { return }
        let candidates = review.request.targets + presentation.document.candidates.map { candidate in
            var target = Self.target(for: candidate, from: presentation.target)
            target.literalPath = true
            return target
        }
        var seen = Set(review.viewedArtifacts.values.map(\.path))
        let siblings = candidates.filter { target in
            guard let path = Self.scopePath(target), !GlanceURLParser.hasWebScheme(path), target.mode != .web
            else { return false }
            return seen.insert(path).inserted
        }
        let targets = Array(siblings.prefix(24)).map(configuredTarget)
        guard !targets.isEmpty else { return }
        let session = self.session
        let id = review.request.reviewID
        let source = self.source
        followUpTask = Task { [weak self] in
            for target in targets {
                guard !Task.isCancelled else { return }
                guard let document = try? await source.fetch(target: target) else { continue }
                guard let self, !Task.isCancelled, self.session == session,
                      var current = self.activeReview, current.request.reviewID == id else { return }
                guard !current.viewedArtifacts.values.contains(where: { $0.path == document.resolvedPath }) else { continue }
                current.includeInScope([document.resolvedPath])
                self.classifyFollowUp(
                    document, target: self.resolvedTarget(target, for: document),
                    diffDigest: DeltaDiffEngine.diffDigest(for: document.diffHunks), review: &current
                )
                self.activeReview = current
            }
            guard let self, !Task.isCancelled, self.session == session,
                  let current = self.activeReview, current.request.reviewID == id else { return }
            self.hud.updateFollowUpContext(current.followUp, for: id)
        }
    }

    private func validateApproval(for reviewID: UUID) async -> ApprovalValidationResult {
        guard let review = activeReview, review.request.reviewID == reviewID else { return .clean }
        guard fetchTask == nil && reloadTask == nil else {
            return .unreachable(detail: "Wait for file to finish loading.")
        }
        let session = self.session
        let viewedCode = review.viewedArtifacts.filter { $0.value.diffSide != nil }
        let viewedVisualPaths = Set(inspectedImages.values.map { $0.0.resolvedPath })
        func isVisualPath(_ path: String) -> Bool {
            if viewedVisualPaths.contains(path) || GlanceURLParser.hasWebScheme(path) { return true }
            if case .image = UnifiedDiffParser.detectContentKind(path: path, sizeBytes: 0, limitBytes: 1) { return true }
            return false
        }
        if viewedCode.isEmpty, review.scopeCodeBaselines.isEmpty, review.request.targets.allSatisfy({ target in
            if target.mode == .web { return true }
            if let path = Self.scopePath(target) { return isVisualPath(path) }
            if let paths = review.baselineBranchPaths, !paths.isEmpty { return paths.allSatisfy(isVisualPath) }
            return false
        }) {
            return .clean
        }
        var changed: Set<String> = []
        var added: Set<String> = []
        var deleted: Set<String> = []
        var branchDocuments: [(GlanceTarget, LoadedDocument)] = []

        let branchTargets = review.request.targets.filter {
            $0.diffBaseRef != nil && $0.mode != .web && !GlanceURLParser.hasWebScheme($0.path ?? "")
        }
        for branch in branchTargets {
            let target = configuredTarget(branch)
            let baseline = review.baselineBranchPaths ?? []
            do {
                let document = try await source.fetch(target: target)
                branchDocuments.append((target, document))
                let paths = Self.branchPaths(in: document)
                added.formUnion(paths.subtracting(baseline))
                deleted.formUnion(baseline.subtracting(paths))
            } catch TransportError.noBranchChanges {
                deleted.formUnion(baseline)
            } catch {
                if Self.isMissingFile(error), let path = Self.scopePath(branch) {
                    deleted.insert(path)
                } else {
                    return .unreachable(detail: error.localizedDescription)
                }
            }
        }

        // Build unified list of all code targets in scope (viewed + unopened baselines).
        struct CodeCheckItem: Sendable {
            let key: String
            let target: GlanceTarget
            let path: String
            let contentDigest: String?
            let diffDigest: String?
            let expectedExists: Bool
        }
        var checksByKey: [String: CodeCheckItem] = [:]
        for (key, baseline) in review.scopeCodeBaselines {
            checksByKey[key] = CodeCheckItem(
                key: key, target: configuredTarget(baseline.target), path: baseline.path,
                contentDigest: baseline.contentDigest, diffDigest: baseline.diffDigest, expectedExists: baseline.exists
            )
        }
        for (key, digest) in viewedCode {
            guard let target = review.viewedTargetsByPath[key] else { continue }
            let baselineKey = Self.scopeBaselineKey(server: target.server, path: digest.path)
            let expectedExists = review.scopeCodeBaselines[baselineKey]?.exists ?? true
            checksByKey[baselineKey] = CodeCheckItem(
                key: baselineKey, target: configuredTarget(target), path: digest.path,
                contentDigest: digest.contentDigest, diffDigest: digest.diffDigest, expectedExists: expectedExists
            )
        }
        let items = checksByKey.values.sorted { $0.key < $1.key }

        enum CheckOutcome: Sendable {
            case clean(CodeCheckItem, String?, String?, Bool)
            case changed(String)
            case deleted(String)
            case unreachable(String)
        }

        let source = self.source
        func runPass(_ targets: [CodeCheckItem], reuseBranchDocs: Bool) async -> [CheckOutcome] {
            await withTaskGroup(of: CheckOutcome.self) { group in
                for item in targets {
                    guard !deleted.contains(item.path) else { continue }
                    let reusable = reuseBranchDocs ? branchDocuments.first(where: { branchTarget, doc in
                        doc.resolvedPath == item.path &&
                        doc.target.server == item.target.server &&
                        branchTarget.diffBaseRef == item.target.diffBaseRef
                    })?.1 : nil
                    group.addTask {
                        do {
                            let fresh: LoadedDocument
                            if let reusable {
                                fresh = reusable
                            } else {
                                fresh = try await source.fetch(target: item.target)
                            }
                            let freshDeleted = Self.isDeletedDocument(fresh)
                            if freshDeleted && item.expectedExists {
                                return .deleted(item.path)
                            }
                            let freshContent = DeltaDiffEngine.contentDigest(for: fresh.textContent)
                            let freshDiff = DeltaDiffEngine.diffDigest(for: fresh.diffHunks)
                            if fresh.resolvedPath != item.path ||
                                freshContent != item.contentDigest ||
                                freshDiff != item.diffDigest {
                                return .changed(item.path)
                            }
                            return .clean(item, freshContent, freshDiff, !freshDeleted)
                        } catch {
                            guard Self.isMissingFile(error) else {
                                return .unreachable(error.localizedDescription)
                            }
                            return item.expectedExists ? .deleted(item.path) : .clean(item, nil, nil, false)
                        }
                    }
                }
                var outcomes: [CheckOutcome] = []
                for await outcome in group { outcomes.append(outcome) }
                return outcomes
            }
        }

        let firstPass = await runPass(items, reuseBranchDocs: true)
        var verifiedItems: [CodeCheckItem] = []
        for outcome in firstPass {
            switch outcome {
            case let .clean(item, _, _, _): verifiedItems.append(item)
            case let .changed(path): changed.insert(path)
            case let .deleted(path): deleted.insert(path)
            case let .unreachable(detail): return .unreachable(detail: detail)
            }
        }

        // Stability verification pass when validating multiple files so a file edited
        // while a slower sibling fetch was in flight is caught before approval completes.
        if changed.isEmpty && added.isEmpty && deleted.isEmpty && verifiedItems.count > 1 {
            let secondPass = await runPass(verifiedItems, reuseBranchDocs: false)
            for outcome in secondPass {
                switch outcome {
                case .clean: break
                case let .changed(path): changed.insert(path)
                case let .deleted(path): deleted.insert(path)
                case let .unreachable(detail): return .unreachable(detail: detail)
                }
            }
        }

        guard !Task.isCancelled, self.session == session, let activeReview,
              activeReview.request.reviewID == reviewID,
              fetchTask == nil && reloadTask == nil,
              activeReview.viewedArtifacts.filter({ $0.value.diffSide != nil }) == viewedCode,
              activeReview.viewedTargetsByPath == review.viewedTargetsByPath,
              activeReview.baselineBranchPaths == review.baselineBranchPaths else {
            return .unreachable(detail: "The active review changed during validation.")
        }
        changed.subtract(deleted)
        guard !changed.isEmpty || !added.isEmpty || !deleted.isEmpty else { return .clean }
        return .drifted(changedPaths: changed.sorted(), addedPaths: added.sorted(), deletedPaths: deleted.sorted())
    }

    nonisolated private static func isMissingFile(_ error: Error) -> Bool {
        if let transport = error as? TransportError {
            switch transport {
            case .missingPath, .invalidPath: return true
            case .fallbackFailed: break
            default: return false
            }
        }
        if let processError = error as? ProcessRunnerError {
            switch processError {
            case let .failed(_, exitCode, stderr):
                if exitCode == 255 { return false }
                let lower = stderr.lowercased()
                return lower.contains("no such file") || lower.contains("does not exist") || lower.contains("not found")
            case .timedOut: return false
            }
        }
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain,
           [CocoaError.fileReadNoSuchFile.rawValue, CocoaError.fileNoSuchFile.rawValue].contains(error.code) {
            return true
        }
        if error.domain == NSPOSIXErrorDomain, error.code == Int(ENOENT) { return true }
        let detail = error.localizedDescription.lowercased()
        let connectivityErrors = ["connection refused", "connection reset", "could not resolve hostname",
                                  "network is unreachable", "connection timed out", "host key verification failed",
                                  "permission denied"]
        if connectivityErrors.contains(where: detail.contains) { return false }
        return detail.contains("no such file") || detail.contains("file not found") ||
            detail.contains("does not exist") || detail.contains("file is missing") || detail.contains("missing file")
    }

    private func forwardLease(
        for url: URL, target: GlanceTarget
    ) -> (manager: RemoteForwardManager, ownerID: UUID)? {
        guard WebURLAdapter.requiresRemoteForward(url: url, target: target), let forwardManager else { return nil }
        if let id = activeReview?.request.reviewID {
            guard pendingReviews[id] != nil else { return nil }
            return (forwardManager, id)
        }
        let id = openForwardOwnerID ?? UUID()
        openForwardOwnerID = id
        return (forwardManager, id)
    }

    private func watchOpenForwardStartup(session: UUID) -> Task<Void, Never> {
        Task { [weak self] in
            while !Task.isCancelled, let self, self.session == session {
                guard hud.isVisible else {
                    resetPresentation()
                    return
                }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
        }
    }

    private func releaseStaleOpenForward(_ ownerID: UUID, session: UUID) {
        // Candidate changes in a visible presentation keep using the same lease owner.
        if self.session == session, !hud.isVisible, openForwardOwnerID == ownerID {
            releaseOpenForward()
        }
        // A session change releases the old owner in resetPresentation().
    }

    private func reconnectWebForward() {
        guard let presentation = currentPresentation, case let .webURL(url) = presentation.document.kind,
              hud.isVisible, fetchTask == nil, let lease = forwardLease(for: url, target: presentation.target) else { return }
        reloadTask?.cancel()
        reloadTask = nil
        reconnectTask?.cancel()
        let session = self.session
        reconnectTask = Task { [weak self] in
            do {
                let origin = try await lease.manager.reconnect(for: url, target: presentation.target, ownerID: lease.ownerID)
                guard let self else { return }
                guard !Task.isCancelled, self.session == session, hud.isVisible else {
                    releaseStaleOpenForward(lease.ownerID, session: session)
                    return
                }
                reconnectTask = nil
                var updated = presentation
                updated.document.webOrigin = origin
                currentPresentation = updated
                if var snapshot = inspectedImages[updated.key] {
                    snapshot.0.webOrigin = origin
                    inspectedImages[updated.key] = snapshot
                }
                hud.updateReloadResult(updated.document)
            } catch {
                guard let self, !Task.isCancelled, self.session == session, hud.isVisible else { return }
                reconnectTask = nil
                hud.showError(error.localizedDescription, anchorFrame: nil)
            }
        }
    }

    private func reloadDocument() {
        guard let presentation = currentPresentation, fetchTask == nil, hud.isVisible else { return }
        reloadTask?.cancel()
        reconnectTask?.cancel()
        reconnectTask = nil
        followUpTask?.cancel()
        activeReview?.target = presentation.target
        activeReview?.index = presentation.candidateIndex
        let session = self.session
        let target = activeReview?.viewedTargetsByPath[presentation.key] ?? configuredTarget(presentation.target)
        let branch = activeReview?.request.targets.first { $0.diffBaseRef != nil }.map(configuredTarget)
        reloadTask = Task { [weak self] in
            guard let self else { return }
            do {
                var branchDocument: LoadedDocument?
                var branchPaths: Set<String>?
                if let branch {
                    do {
                        let loaded = try await source.fetch(target: branch)
                        branchDocument = loaded
                        branchPaths = Self.branchPaths(in: loaded)
                    } catch TransportError.noBranchChanges {
                        branchPaths = []
                    }
                }
                try Task.checkCancellation()
                var document: LoadedDocument
                if let branch, let branchDocument, self.resolvedTarget(branch, for: branchDocument) == target {
                    document = branchDocument
                } else {
                    document = try await source.fetch(target: target)
                }
                guard !Task.isCancelled, self.session == session, hud.isVisible else { return }
                if case let .webURL(url) = document.kind, let lease = forwardLease(for: url, target: target) {
                    document.webOrigin = try await lease.manager.acquire(for: url, target: target, ownerID: lease.ownerID)
                    guard !Task.isCancelled, self.session == session, hud.isVisible else {
                        releaseStaleOpenForward(lease.ownerID, session: session)
                        return
                    }
                }
                reloadTask = nil
                if let branchPaths, var review = activeReview {
                    review.baselineBranchPaths = branchPaths
                    let explicit = review.request.targets.flatMap(Self.scopePaths(for:))
                    let candidateOrder = branchDocument?.candidates.map(\.resolvedPath) ?? Array(branchPaths).sorted()
                    var rebuilt: [String] = []
                    var seen: Set<String> = []
                    for path in explicit + candidateOrder + [document.resolvedPath] where seen.insert(path).inserted {
                        rebuilt.append(path)
                    }
                    review.scopePaths = rebuilt
                    let activeSet = Set(rebuilt)
                    review.scopeCodeBaselines = review.scopeCodeBaselines.filter { activeSet.contains($0.value.path) }
                    activeReview = review
                    await self.captureInitialScopeBaselines(primary: document, target: target, session: session)
                    guard !Task.isCancelled, self.session == session, hud.isVisible else { return }
                }
                if let review = activeReview, !review.candidates.isEmpty {
                    document.candidates = review.candidates
                } else if branch != nil {
                    document.candidates = branchDocument?.candidates ?? []
                } else if document.candidates.isEmpty {
                    document.candidates = presentation.document.candidates
                }
                var updated = presentation
                updated.document = document
                currentPresentation = updated
                activeReview?.target = updated.target
                recordViewedArtifact(updated, isExplicitReload: true)
                if case .image = document.kind { inspectedImages[updated.key] = (document, updated.target) }
                hud.updateReloadResult(document)
                if let review = activeReview, review.followUp != nil {
                    hud.updateFollowUpContext(review.followUp, for: review.request.reviewID)
                    scanFollowUpSiblings(updated)
                }
            } catch {
                guard !Task.isCancelled, self.session == session, hud.isVisible else { return }
                reloadTask = nil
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
        let review = isStillActive ? activeReview : parkedReviews[id]?.review
        let noteKeysForEvidence = isStillActive ? noteImageKeys : (parkedReviews[id]?.noteKeys ?? [:])
        var manifest: ReviewedManifest?
        var parentEvidence: ReviewParentEvidence?
        if let review, decision == .approved || decision == .changesRequested {
            manifest = ReviewedManifest(
                parentReviewID: request.parentReviewID,
                viewedArtifacts: review.viewedArtifacts.sorted { $0.key < $1.key }.map(\.value),
                scopePaths: review.scopePaths
            )
            let paths = Set(review.viewedTextByPath.keys)
            var linesByKey: [String: [String]] = [:]
            var anchorLines: [UUID: [String]] = [:]
            for note in notes {
                guard case let .lines(start, end, _, side) = note.anchor, start >= 1, end >= start else { continue }
                let boundKey = noteKeysForEvidence[note.id]
                let path = Self.matchingPath(note.path, in: paths, pwd: nil) ??
                    Self.matchingPath(note.path, in: paths, pwd: review.request.targets.first?.pwd)
                if side == .old {
                    let oldMap = boundKey.flatMap { review.viewedOldLinesByKey[$0] }
                        ?? path.flatMap { review.viewedOldLinesByPath[$0] }
                    if let oldMap {
                        let extracted = (start...end).compactMap { oldMap[$0] }
                        if extracted.count == end - start + 1 { anchorLines[note.id] = extracted }
                    }
                    continue
                }
                let textKey = boundKey ?? path
                let text = boundKey.flatMap { review.viewedTextByKey[$0] }
                    ?? path.flatMap { review.viewedTextByPath[$0] }
                guard let textKey, let text else { continue }
                let lines = linesByKey[textKey] ?? DeltaDiffEngine.lines(in: text)
                linesByKey[textKey] = lines
                if end <= lines.count { anchorLines[note.id] = Array(lines[(start - 1)..<end]) }
            }
            var evidenceText = review.scopeTextByPath
            for (path, text) in review.viewedTextByPath {
                evidenceText[path] = text
            }
            parentEvidence = ReviewParentEvidence(
                textByPath: evidenceText, anchorLinesByNoteID: anchorLines, scopePaths: review.scopePaths
            )
        }
        let initialResponse = reviewResponse(
            id, decision: decision, notes: notes, reviewedManifest: manifest, parentEvidence: parentEvidence
        )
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
        releaseForward(ownerID: id)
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
                failedCropCount: failures.isEmpty ? nil : failures.count, reviewedManifest: manifest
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
