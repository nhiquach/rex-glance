import CoreGraphics
import Foundation

public enum GlanceConstants {
    public static let appName = "Rex Glance"
    public static let bundleID = "com.local.rex-glance"
    public static let urlScheme = "glance"
    public static let defaultMaxBinaryBytes = 15 * 1024 * 1024

    public static var cacheDirectory: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Library/Caches/RexGlance", isDirectory: true)
    }

    public static var applicationSupportDirectory: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Library/Application Support/RexGlance", isDirectory: true)
    }

    public static var socketPath: String {
        cacheDirectory.appendingPathComponent("hud.sock").path
    }

    public static var sshControlPathTemplate: String {
        cacheDirectory.appendingPathComponent("ssh-%C").path
    }
}

public enum TargetMode: String, Codable, Sendable, Equatable {
    case auto
    case diff
    case file
    case asset
    case web
}

public enum CalloutSeverity: String, Codable, Sendable, Equatable {
    case info
    case warning
    case question
}

public struct AgentCallout: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: UUID
    public var path: String?
    public var startLine: Int
    public var endLine: Int
    public var message: String
    public var severity: CalloutSeverity

    public init(
        id: UUID = UUID(),
        path: String? = nil,
        startLine: Int,
        endLine: Int? = nil,
        message: String,
        severity: CalloutSeverity = .info
    ) {
        self.id = id
        self.path = path
        self.startLine = startLine
        self.endLine = max(startLine, endLine ?? startLine)
        self.message = message
        self.severity = severity
    }
}

public struct GlanceTarget: Codable, Sendable, Equatable, Hashable {
    public var server: String?
    public var blockID: String?
    public var sessionID: String?
    public var path: String?
    public var line: Int?
    public var column: Int?
    public var pwd: String?
    public var mode: TargetMode
    public var fallbackClipboard: Bool
    public var literalPath: Bool
    public var maxBinaryBytes: Int?
    public var callouts: [AgentCallout]
    public var compareBeforePath: String?
    public var diffBaseRef: String?
    public var diffContextLines: Int?

    public init(
        server: String? = nil,
        blockID: String? = nil,
        sessionID: String? = nil,
        path: String? = nil,
        line: Int? = nil,
        column: Int? = nil,
        pwd: String? = nil,
        mode: TargetMode = .auto,
        fallbackClipboard: Bool = false,
        literalPath: Bool = false,
        maxBinaryBytes: Int? = nil,
        callouts: [AgentCallout] = [],
        compareBeforePath: String? = nil,
        diffBaseRef: String? = nil,
        diffContextLines: Int? = nil
    ) {
        self.server = server
        self.blockID = blockID
        self.sessionID = sessionID
        self.path = path
        self.line = line
        self.column = column
        self.pwd = pwd
        self.mode = mode
        self.fallbackClipboard = fallbackClipboard
        self.literalPath = literalPath
        self.maxBinaryBytes = maxBinaryBytes
        self.callouts = callouts
        self.compareBeforePath = compareBeforePath
        self.diffBaseRef = diffBaseRef
        self.diffContextLines = diffContextLines
    }

    private enum CodingKeys: String, CodingKey {
        case server, blockID, sessionID, path, line, column, pwd, mode, fallbackClipboard, literalPath, maxBinaryBytes, callouts, compareBeforePath, diffBaseRef, diffContextLines
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        server = try container.decodeIfPresent(String.self, forKey: .server)
        blockID = try container.decodeIfPresent(String.self, forKey: .blockID)
        sessionID = try container.decodeIfPresent(String.self, forKey: .sessionID)
        path = try container.decodeIfPresent(String.self, forKey: .path)
        line = try container.decodeIfPresent(Int.self, forKey: .line)
        column = try container.decodeIfPresent(Int.self, forKey: .column)
        pwd = try container.decodeIfPresent(String.self, forKey: .pwd)
        mode = try container.decodeIfPresent(TargetMode.self, forKey: .mode) ?? .auto
        fallbackClipboard = try container.decodeIfPresent(Bool.self, forKey: .fallbackClipboard) ?? false
        literalPath = try container.decodeIfPresent(Bool.self, forKey: .literalPath) ?? false
        maxBinaryBytes = try container.decodeIfPresent(Int.self, forKey: .maxBinaryBytes)
        callouts = try container.decodeIfPresent([AgentCallout].self, forKey: .callouts) ?? []
        compareBeforePath = try container.decodeIfPresent(String.self, forKey: .compareBeforePath)
        diffBaseRef = try container.decodeIfPresent(String.self, forKey: .diffBaseRef)
        diffContextLines = try container.decodeIfPresent(Int.self, forKey: .diffContextLines)
    }
}

public enum ReviewAction: String, Codable, Sendable, Equatable {
    case approve
    case requestChanges = "request-changes"
}

public enum ReviewDecision: String, Codable, Sendable, Equatable {
    case approved
    case changesRequested = "changes_requested"
    case dismissed
    case timedOut = "timed_out"
}

public struct ReviewRequest: Codable, Sendable, Equatable {
    public var reviewID: UUID
    public var targets: [GlanceTarget]
    public var question: String?
    public var actions: [ReviewAction]
    public var wait: Bool
    public var timeoutSeconds: Double?
    public var idempotencyKey: String?
    public var parentReviewID: UUID?

    public init(
        reviewID: UUID = UUID(),
        targets: [GlanceTarget],
        question: String? = nil,
        actions: [ReviewAction] = [.approve, .requestChanges],
        wait: Bool = true,
        timeoutSeconds: Double? = nil,
        idempotencyKey: String? = nil,
        parentReviewID: UUID? = nil
    ) {
        self.reviewID = reviewID
        self.targets = targets
        self.question = question
        self.actions = actions
        self.wait = wait
        self.timeoutSeconds = timeoutSeconds
        self.idempotencyKey = idempotencyKey
        self.parentReviewID = parentReviewID
    }
}

public struct ArtifactSnapshotDigest: Codable, Sendable, Equatable {
    public var host: String
    public var worktree: String?
    public var base: String?
    public var path: String
    public var diffSide: String?
    public var contentDigest: String?
    public var diffDigest: String?
    public var frameDigest: String?
    public var viewed: Bool

    public init(
        host: String,
        worktree: String? = nil,
        base: String? = nil,
        path: String,
        diffSide: String? = nil,
        contentDigest: String? = nil,
        diffDigest: String? = nil,
        frameDigest: String? = nil,
        viewed: Bool = true
    ) {
        self.host = host
        self.worktree = worktree
        self.base = base
        self.path = path
        self.diffSide = diffSide
        self.contentDigest = contentDigest
        self.diffDigest = diffDigest
        self.frameDigest = frameDigest
        self.viewed = viewed
    }
}

public struct ReviewedManifest: Codable, Sendable, Equatable {
    public var parentReviewID: UUID?
    public var capturedAt: Date
    public var viewedArtifacts: [ArtifactSnapshotDigest]
    public var scopePaths: [String]

    public init(
        parentReviewID: UUID? = nil,
        capturedAt: Date = Date(),
        viewedArtifacts: [ArtifactSnapshotDigest] = [],
        scopePaths: [String] = []
    ) {
        self.parentReviewID = parentReviewID
        self.capturedAt = capturedAt
        self.viewedArtifacts = viewedArtifacts
        self.scopePaths = scopePaths
    }
}

public enum PriorAnchorMatchKind: String, Codable, Sendable, Equatable {
    case exact
    case moved
    case ambiguous
    case deleted
}

public struct PriorNoteResolution: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID { note.id }
    public var note: SteeringNote
    public var originalAnchorLines: [String]
    public var kind: PriorAnchorMatchKind
    public var resolvedStartLine: Int?
    public var resolvedEndLine: Int?
    public var candidateStartLines: [Int]

    public init(
        note: SteeringNote,
        originalAnchorLines: [String] = [],
        kind: PriorAnchorMatchKind,
        resolvedStartLine: Int? = nil,
        resolvedEndLine: Int? = nil,
        candidateStartLines: [Int] = []
    ) {
        self.note = note
        self.originalAnchorLines = originalAnchorLines
        self.kind = kind
        self.resolvedStartLine = resolvedStartLine
        self.resolvedEndLine = resolvedEndLine
        self.candidateStartLines = candidateStartLines
    }
}

public enum DeltaCandidateTag: String, Codable, Sendable, Equatable {
    case requestedFix = "requested_fix"
    case incidentalEdit = "incidental_edit"
    case newFile = "new_file"
    case unchangedSinceParent = "unchanged_since_parent"
}

public struct FollowUpReviewContext: Sendable, Equatable {
    public var parentReviewID: UUID
    public var deltaHunksByPath: [String: [DiffHunk]]
    public var priorNotesByPath: [String: [PriorNoteResolution]]
    public var candidateTags: [String: DeltaCandidateTag]
    public var defaultToDelta: Bool

    public init(
        parentReviewID: UUID,
        deltaHunksByPath: [String: [DiffHunk]] = [:],
        priorNotesByPath: [String: [PriorNoteResolution]] = [:],
        candidateTags: [String: DeltaCandidateTag] = [:],
        defaultToDelta: Bool = true
    ) {
        self.parentReviewID = parentReviewID
        self.deltaHunksByPath = deltaHunksByPath
        self.priorNotesByPath = priorNotesByPath
        self.candidateTags = candidateTags
        self.defaultToDelta = defaultToDelta
    }
}

public enum ApprovalValidationResult: Sendable, Equatable {
    case clean
    case drifted(changedPaths: [String], addedPaths: [String], deletedPaths: [String])
    case unreachable(detail: String)
}

public enum ReviewReceiptState: String, Codable, Sendable, Equatable {
    case pending
    case completed
    case expired
}

public struct CropAttachmentSummary: Codable, Sendable, Equatable {
    public var noteID: UUID
    public var status: CropAttachmentStatus
    public var path: String?
    public var error: String?

    public init(noteID: UUID, status: CropAttachmentStatus, path: String? = nil, error: String? = nil) {
        self.noteID = noteID
        self.status = status
        self.path = path
        self.error = error
    }
}

public struct ReviewReceipt: Codable, Sendable, Equatable {
    public var reviewID: UUID
    public var idempotencyKey: String?
    public var state: ReviewReceiptState
    public var createdAt: Date
    public var deadlineAt: Date?
    public var completedAt: Date?
    public var hasParkedDraft: Bool
    public var result: ReviewResult?
    public var attachmentStatus: [CropAttachmentSummary]?

    public init(
        reviewID: UUID,
        idempotencyKey: String? = nil,
        state: ReviewReceiptState,
        createdAt: Date = Date(),
        deadlineAt: Date? = nil,
        completedAt: Date? = nil,
        hasParkedDraft: Bool = false,
        result: ReviewResult? = nil,
        attachmentStatus: [CropAttachmentSummary]? = nil
    ) {
        self.reviewID = reviewID
        self.idempotencyKey = idempotencyKey
        self.state = state
        self.createdAt = createdAt
        self.deadlineAt = deadlineAt
        self.completedAt = completedAt
        self.hasParkedDraft = hasParkedDraft
        self.result = result
        self.attachmentStatus = attachmentStatus
    }
}

public struct ParkedDraftSnapshot: Codable, Sendable, Equatable {
    public var notes: [SteeringNote]
    public var draftID: UUID?
    public var draftPath: String?
    public var draftAnchor: SteeringAnchor?
    public var draftText: String
    public var draftElement: DOMElementInfo?
    public var activeCandidateIndex: Int?
    public var cursorLine: Int?
    public var snapshotArtifactPaths: [String: String]
    public var noteCandidateKeys: [UUID: String]

    public init(
        notes: [SteeringNote] = [],
        draftID: UUID? = nil,
        draftPath: String? = nil,
        draftAnchor: SteeringAnchor? = nil,
        draftText: String = "",
        draftElement: DOMElementInfo? = nil,
        activeCandidateIndex: Int? = nil,
        cursorLine: Int? = nil,
        snapshotArtifactPaths: [String: String] = [:],
        noteCandidateKeys: [UUID: String] = [:]
    ) {
        self.notes = notes
        self.draftID = draftID
        self.draftPath = draftPath
        self.draftAnchor = draftAnchor
        self.draftText = draftText
        self.draftElement = draftElement
        self.activeCandidateIndex = activeCandidateIndex
        self.cursorLine = cursorLine
        self.snapshotArtifactPaths = snapshotArtifactPaths
        self.noteCandidateKeys = noteCandidateKeys
    }

    private enum CodingKeys: String, CodingKey {
        case notes, draftID, draftPath, draftAnchor, draftText, draftElement
        case activeCandidateIndex, cursorLine, snapshotArtifactPaths, noteCandidateKeys
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        notes = try container.decodeIfPresent([SteeringNote].self, forKey: .notes) ?? []
        draftID = try container.decodeIfPresent(UUID.self, forKey: .draftID)
        draftPath = try container.decodeIfPresent(String.self, forKey: .draftPath)
        draftAnchor = try container.decodeIfPresent(SteeringAnchor.self, forKey: .draftAnchor)
        draftText = try container.decodeIfPresent(String.self, forKey: .draftText) ?? ""
        draftElement = try container.decodeIfPresent(DOMElementInfo.self, forKey: .draftElement)
        activeCandidateIndex = try container.decodeIfPresent(Int.self, forKey: .activeCandidateIndex)
        cursorLine = try container.decodeIfPresent(Int.self, forKey: .cursorLine)
        snapshotArtifactPaths = try container.decodeIfPresent([String: String].self, forKey: .snapshotArtifactPaths) ?? [:]
        noteCandidateKeys = try container.decodeIfPresent([UUID: String].self, forKey: .noteCandidateKeys) ?? [:]
    }

    public var hasDraftOrNotes: Bool {
        !notes.isEmpty || draftAnchor != nil || !draftText.isEmpty
    }
}

public enum DeliveryOutcome: Codable, Sendable, Equatable {
    case rpcReturned(reviewID: UUID, decision: ReviewDecision)
    case rexBlockSent(server: String?, sessionID: String?, blockID: String, bytesSent: Int)
    case clipboardFallback(reason: String, payload: String)
    case cropUploadFailed(server: String, failedCount: Int, detail: String)

    public var isRecoverableFailure: Bool {
        switch self {
        case .clipboardFallback, .cropUploadFailed: true
        case .rpcReturned, .rexBlockSent: false
        }
    }

    public var summary: String {
        switch self {
        case let .rpcReturned(_, decision):
            return "Returned \(decision.rawValue) directly to waiting agent"
        case let .rexBlockSent(server, sessionID, blockID, _):
            let origin = [server, sessionID, blockID]
                .compactMap { $0?.isEmpty == false ? $0 : nil }
                .joined(separator: " · ")
            return "Delivered to Rex block \(origin)"
        case let .clipboardFallback(reason, _):
            return "Copied to clipboard only (\(reason))"
        case let .cropUploadFailed(server, failedCount, detail):
            let noun = failedCount == 1 ? "crop" : "crops"
            return "Failed to upload \(failedCount) visual \(noun) to \(server): \(detail)"
        }
    }
}

public enum CropAttachmentStatus: String, Codable, Sendable, Equatable {
    case attached
    case uploadFailed = "upload_failed"
}

public struct SummonMetrics: Codable, Sendable, Equatable {
    public var shortcutToPanelMs: Double
    public var shortcutToFirstSelectableMs: Double?
    public var firstSelectableKind: String?
    public var transport: TransportKind?
    public var missingDiffLabel: String?

    public init(
        shortcutToPanelMs: Double,
        shortcutToFirstSelectableMs: Double? = nil,
        firstSelectableKind: String? = nil,
        transport: TransportKind? = nil,
        missingDiffLabel: String? = nil
    ) {
        self.shortcutToPanelMs = shortcutToPanelMs
        self.shortcutToFirstSelectableMs = shortcutToFirstSelectableMs
        self.firstSelectableKind = firstSelectableKind
        self.transport = transport
        self.missingDiffLabel = missingDiffLabel
    }
}

public enum PaneJumpResult: Sendable, Equatable {
    case focused(destination: String)
    case failed(destination: String, reason: String)
}

public protocol RexOriginJumperProtocol: Sendable {
    func jump(server: String?, sessionID: String?, blockID: String) async -> PaneJumpResult
}

public struct ReviewResult: Codable, Sendable, Equatable {
    public var reviewID: UUID
    public var decision: ReviewDecision
    public var notes: [SteeringNote]
    public var formattedNotes: String
    public var deliveryOutcome: DeliveryOutcome?
    public var failedCropCount: Int?
    public var reviewedManifest: ReviewedManifest?

    public init(
        reviewID: UUID,
        decision: ReviewDecision,
        notes: [SteeringNote] = [],
        formattedNotes: String = "",
        deliveryOutcome: DeliveryOutcome? = nil,
        failedCropCount: Int? = nil,
        reviewedManifest: ReviewedManifest? = nil
    ) {
        self.reviewID = reviewID
        self.decision = decision
        self.notes = notes
        self.formattedNotes = formattedNotes
        self.deliveryOutcome = deliveryOutcome
        self.failedCropCount = failedCropCount
        self.reviewedManifest = reviewedManifest
    }
}

public struct ReviewContext: Sendable, Equatable {
    public var reviewID: UUID
    public var question: String?
    public var actions: [ReviewAction]
    public var deadlineAt: Date?
    public var originLabel: String?
    public var canJumpToOrigin: Bool
    public var parentReviewID: UUID?
    public var followUp: FollowUpReviewContext?

    public init(
        reviewID: UUID,
        question: String? = nil,
        actions: [ReviewAction] = [.approve, .requestChanges],
        deadlineAt: Date? = nil,
        originLabel: String? = nil,
        canJumpToOrigin: Bool = false,
        parentReviewID: UUID? = nil,
        followUp: FollowUpReviewContext? = nil
    ) {
        self.reviewID = reviewID
        self.question = question
        self.actions = actions
        self.deadlineAt = deadlineAt
        self.originLabel = originLabel
        self.canJumpToOrigin = canJumpToOrigin
        self.parentReviewID = parentReviewID
        self.followUp = followUp
    }
}

public enum InboxItemKind: String, Codable, Sendable, Equatable {
    case reviewRequest = "review_request"
    case programStatus = "program_status"
}

public struct InboxItem: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var kind: InboxItemKind
    public var server: String?
    public var sessionID: String?
    public var blockID: String?
    public var label: String
    public var status: String
    public var question: String?
    public var createdAt: Date
    public var deadlineAt: Date?
    public var hasParkedDraft: Bool
    public var isExpired: Bool
    public var lastDelivery: DeliveryOutcome?
    public var target: GlanceTarget?
    public var reviewRequest: ReviewRequest?

    public init(
        id: UUID = UUID(),
        kind: InboxItemKind,
        server: String? = nil,
        sessionID: String? = nil,
        blockID: String? = nil,
        label: String,
        status: String,
        question: String? = nil,
        createdAt: Date = Date(),
        deadlineAt: Date? = nil,
        hasParkedDraft: Bool = false,
        isExpired: Bool = false,
        lastDelivery: DeliveryOutcome? = nil,
        target: GlanceTarget? = nil,
        reviewRequest: ReviewRequest? = nil
    ) {
        self.id = id
        self.kind = kind
        self.server = server
        self.sessionID = sessionID
        self.blockID = blockID
        self.label = label
        self.status = status
        self.question = question
        self.createdAt = createdAt
        self.deadlineAt = deadlineAt
        self.hasParkedDraft = hasParkedDraft
        self.isExpired = isExpired
        self.lastDelivery = lastDelivery
        self.target = target
        self.reviewRequest = reviewRequest
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, server, sessionID, blockID, label, status, question, createdAt
        case deadlineAt, hasParkedDraft, isExpired, lastDelivery, target, reviewRequest
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        kind = try container.decode(InboxItemKind.self, forKey: .kind)
        server = try container.decodeIfPresent(String.self, forKey: .server)
        sessionID = try container.decodeIfPresent(String.self, forKey: .sessionID)
        blockID = try container.decodeIfPresent(String.self, forKey: .blockID)
        label = try container.decode(String.self, forKey: .label)
        status = try container.decode(String.self, forKey: .status)
        question = try container.decodeIfPresent(String.self, forKey: .question)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        deadlineAt = try container.decodeIfPresent(Date.self, forKey: .deadlineAt)
        hasParkedDraft = try container.decodeIfPresent(Bool.self, forKey: .hasParkedDraft) ?? false
        isExpired = try container.decodeIfPresent(Bool.self, forKey: .isExpired) ?? false
        lastDelivery = try container.decodeIfPresent(DeliveryOutcome.self, forKey: .lastDelivery)
        target = try container.decodeIfPresent(GlanceTarget.self, forKey: .target)
        reviewRequest = try container.decodeIfPresent(ReviewRequest.self, forKey: .reviewRequest)
    }
}

public enum IPCCommand: String, Codable, Sendable, Equatable {
    case open
    case review
    case reviewStatus = "review_status"
    case inbox
    case inboxNext = "inbox_next"
    case ping
    case status
    case close
}

public struct IPCRequest: Codable, Sendable, Equatable {
    public var command: IPCCommand
    public var target: GlanceTarget?
    public var review: ReviewRequest?
    public var reviewID: UUID?
    public var idempotencyKey: String?
    public var wait: Bool?
    public var timeoutSeconds: Double?
    public var sentAtEpochMs: Double?

    public init(
        command: IPCCommand,
        target: GlanceTarget? = nil,
        review: ReviewRequest? = nil,
        reviewID: UUID? = nil,
        idempotencyKey: String? = nil,
        wait: Bool? = nil,
        timeoutSeconds: Double? = nil,
        sentAtEpochMs: Double? = nil
    ) {
        self.command = command
        self.target = target
        self.review = review
        self.reviewID = reviewID
        self.idempotencyKey = idempotencyKey
        self.wait = wait
        self.timeoutSeconds = timeoutSeconds
        self.sentAtEpochMs = sentAtEpochMs
    }
}

public struct IPCResponse: Codable, Sendable, Equatable {
    public var ok: Bool
    public var message: String?
    public var latencyMs: Double?
    public var recentTargets: [String]?
    public var reviewID: UUID?
    public var reviewResult: ReviewResult?
    public var reviewReceipt: ReviewReceipt?
    public var conflict: Bool?
    public var inboxItems: [InboxItem]?
    public var lastDelivery: DeliveryOutcome?
    public var summonMetrics: SummonMetrics?
    public var activeForwards: [String]?

    public init(
        ok: Bool,
        message: String? = nil,
        latencyMs: Double? = nil,
        recentTargets: [String]? = nil,
        reviewID: UUID? = nil,
        reviewResult: ReviewResult? = nil,
        reviewReceipt: ReviewReceipt? = nil,
        conflict: Bool? = nil,
        inboxItems: [InboxItem]? = nil,
        lastDelivery: DeliveryOutcome? = nil,
        summonMetrics: SummonMetrics? = nil,
        activeForwards: [String]? = nil
    ) {
        self.ok = ok
        self.message = message
        self.latencyMs = latencyMs
        self.recentTargets = recentTargets
        self.reviewID = reviewID
        self.reviewResult = reviewResult
        self.reviewReceipt = reviewReceipt
        self.conflict = conflict
        self.inboxItems = inboxItems
        self.lastDelivery = lastDelivery
        self.summonMetrics = summonMetrics
        self.activeForwards = activeForwards
    }
}

public struct ExtractedCandidate: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String { "\(resolvedPath):\(line ?? 0):\(column ?? 0)" }
    public var rawPath: String
    public var resolvedPath: String
    public var line: Int?
    public var column: Int?
    public var sourceHint: String
    public var score: Int

    public init(
        rawPath: String,
        resolvedPath: String,
        line: Int? = nil,
        column: Int? = nil,
        sourceHint: String = "screen",
        score: Int = 0
    ) {
        self.rawPath = rawPath
        self.resolvedPath = resolvedPath
        self.line = line
        self.column = column
        self.sourceHint = sourceHint
        self.score = score
    }
}

public enum TransportKind: String, Codable, Sendable, Equatable {
    case local
    case sshControlMaster
    case rexTransport
}

public enum ContentKind: Codable, Sendable, Equatable {
    case code(language: String?)
    case image(mimeType: String)
    case webURL(URL)
    case json
    case markdown
    case binaryUnsupported(sizeBytes: Int)
    case binaryTooLarge(sizeBytes: Int, limitBytes: Int)
}

public enum DiffLineKind: String, Codable, Sendable, Equatable {
    case context
    case addition
    case deletion
}

public struct DiffLine: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(kind.rawValue):\(oldLineNumber ?? -1):\(newLineNumber ?? -1):\(text.hashValue)" }
    public var kind: DiffLineKind
    public var oldLineNumber: Int?
    public var newLineNumber: Int?
    public var text: String

    public init(kind: DiffLineKind, oldLineNumber: Int?, newLineNumber: Int?, text: String) {
        self.kind = kind
        self.oldLineNumber = oldLineNumber
        self.newLineNumber = newLineNumber
        self.text = text
    }
}

public struct DiffHunk: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(oldStart),\(oldCount)-\(newStart),\(newCount)" }
    public var oldStart: Int
    public var oldCount: Int
    public var newStart: Int
    public var newCount: Int
    public var headerContext: String?
    public var lines: [DiffLine]

    public init(
        oldStart: Int,
        oldCount: Int,
        newStart: Int,
        newCount: Int,
        headerContext: String? = nil,
        lines: [DiffLine]
    ) {
        self.oldStart = oldStart
        self.oldCount = oldCount
        self.newStart = newStart
        self.newCount = newCount
        self.headerContext = headerContext
        self.lines = lines
    }
}

public struct WebOriginContext: Codable, Sendable, Equatable {
    public var originHost: String
    public var originalURL: URL
    public var forwardedURL: URL
    public var localPort: Int
    public var remoteHost: String
    public var remotePort: Int
    public var sessionID: String?

    public init(
        originHost: String,
        originalURL: URL,
        forwardedURL: URL,
        localPort: Int,
        remoteHost: String,
        remotePort: Int,
        sessionID: String? = nil
    ) {
        self.originHost = originHost
        self.originalURL = originalURL
        self.forwardedURL = forwardedURL
        self.localPort = localPort
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        self.sessionID = sessionID
    }

    /// Rewrites a URL served through the Mac loopback forward back to its remote origin URL
    /// while preserving path, query, and fragment. Non-forwarded URLs are returned unchanged.
    public func displayURL(for loadedURL: URL) -> URL {
        guard let loaded = URLComponents(url: loadedURL, resolvingAgainstBaseURL: false),
              let origin = URLComponents(url: originalURL, resolvingAgainstBaseURL: false),
              let forward = URLComponents(url: forwardedURL, resolvingAgainstBaseURL: false),
              loaded.scheme?.lowercased() == forward.scheme?.lowercased(),
              let host = loaded.host?.lowercased(),
              GlanceURLParser.isLoopbackHost(host),
              loaded.port == localPort else {
            return loadedURL
        }
        var rewritten = loaded
        rewritten.scheme = origin.scheme
        rewritten.host = origin.host
        rewritten.port = origin.port
        return rewritten.url ?? loadedURL
    }

    /// Rewrites an origin URL targeting the forwarded remote service into its Mac loopback URL.
    public func loadURL(for originURL: URL) -> URL {
        guard let candidate = URLComponents(url: originURL, resolvingAgainstBaseURL: false),
              let origin = URLComponents(url: originalURL, resolvingAgainstBaseURL: false),
              let forward = URLComponents(url: forwardedURL, resolvingAgainstBaseURL: false),
              candidate.scheme?.lowercased() == origin.scheme?.lowercased(),
              let host = candidate.host?.lowercased(),
              GlanceURLParser.isLoopbackHost(host),
              GlanceURLParser.effectivePort(for: originURL) == remotePort else {
            return originURL
        }
        var rewritten = candidate
        rewritten.scheme = forward.scheme
        rewritten.host = forward.host
        rewritten.port = localPort
        return rewritten.url ?? originURL
    }
}

public struct LoadedDocument: Sendable, Equatable {
    public var target: GlanceTarget
    public var displayPath: String
    public var resolvedPath: String
    public var repoRoot: String?
    public var kind: ContentKind
    public var textContent: String?
    public var binaryData: Data?
    public var beforeDisplayPath: String?
    public var beforeBinaryData: Data?
    public var callouts: [AgentCallout]
    public var diffRaw: String?
    public var diffHunks: [DiffHunk]
    public var candidates: [ExtractedCandidate]
    public var webOrigin: WebOriginContext?
    public var transportUsed: TransportKind
    public var fetchDurationMs: Double

    public init(
        target: GlanceTarget,
        displayPath: String,
        resolvedPath: String,
        repoRoot: String? = nil,
        kind: ContentKind,
        textContent: String? = nil,
        binaryData: Data? = nil,
        beforeDisplayPath: String? = nil,
        beforeBinaryData: Data? = nil,
        callouts: [AgentCallout] = [],
        diffRaw: String? = nil,
        diffHunks: [DiffHunk] = [],
        candidates: [ExtractedCandidate] = [],
        webOrigin: WebOriginContext? = nil,
        transportUsed: TransportKind,
        fetchDurationMs: Double = 0
    ) {
        self.target = target
        self.displayPath = displayPath
        self.resolvedPath = resolvedPath
        self.repoRoot = repoRoot
        self.kind = kind
        self.textContent = textContent
        self.binaryData = binaryData
        self.beforeDisplayPath = beforeDisplayPath
        self.beforeBinaryData = beforeBinaryData
        self.callouts = callouts
        self.diffRaw = diffRaw
        self.diffHunks = diffHunks
        self.candidates = candidates
        self.webOrigin = webOrigin
        self.transportUsed = transportUsed
        self.fetchDurationMs = fetchDurationMs
    }
}

public enum DiffSide: String, Codable, Sendable, Equatable, Hashable {
    case old
    case new
}

public enum SteeringAnchor: Codable, Sendable, Equatable {
    case lines(start: Int, end: Int, symbol: String?, side: DiffSide? = nil)
    case imagePin(x: Int, y: Int)
    case imageBox(x: Int, y: Int, width: Int, height: Int)
    case jsonPath(String)
    case file

    private enum OuterKeys: String, CodingKey {
        case lines, imagePin, imageBox, jsonPath, file
    }

    private enum LinesKeys: String, CodingKey {
        case start, end, symbol, side
    }

    private enum PinKeys: String, CodingKey {
        case x, y
    }

    private enum BoxKeys: String, CodingKey {
        case x, y, width, height
    }

    private enum JSONPathKeys: String, CodingKey {
        case _0
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: OuterKeys.self)
        if container.contains(.lines) {
            let nested = try container.nestedContainer(keyedBy: LinesKeys.self, forKey: .lines)
            self = .lines(
                start: try nested.decode(Int.self, forKey: .start),
                end: try nested.decode(Int.self, forKey: .end),
                symbol: try nested.decodeIfPresent(String.self, forKey: .symbol),
                side: try nested.decodeIfPresent(DiffSide.self, forKey: .side)
            )
        } else if container.contains(.imagePin) {
            let nested = try container.nestedContainer(keyedBy: PinKeys.self, forKey: .imagePin)
            self = .imagePin(x: try nested.decode(Int.self, forKey: .x), y: try nested.decode(Int.self, forKey: .y))
        } else if container.contains(.imageBox) {
            let nested = try container.nestedContainer(keyedBy: BoxKeys.self, forKey: .imageBox)
            self = .imageBox(
                x: try nested.decode(Int.self, forKey: .x),
                y: try nested.decode(Int.self, forKey: .y),
                width: try nested.decode(Int.self, forKey: .width),
                height: try nested.decode(Int.self, forKey: .height)
            )
        } else if container.contains(.jsonPath) {
            let nested = try container.nestedContainer(keyedBy: JSONPathKeys.self, forKey: .jsonPath)
            self = .jsonPath(try nested.decode(String.self, forKey: ._0))
        } else if container.contains(.file) {
            self = .file
        } else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown SteeringAnchor"))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: OuterKeys.self)
        switch self {
        case let .lines(start, end, symbol, side):
            var nested = container.nestedContainer(keyedBy: LinesKeys.self, forKey: .lines)
            try nested.encode(start, forKey: .start)
            try nested.encode(end, forKey: .end)
            try nested.encodeIfPresent(symbol, forKey: .symbol)
            try nested.encodeIfPresent(side, forKey: .side)
        case let .imagePin(x, y):
            var nested = container.nestedContainer(keyedBy: PinKeys.self, forKey: .imagePin)
            try nested.encode(x, forKey: .x)
            try nested.encode(y, forKey: .y)
        case let .imageBox(x, y, width, height):
            var nested = container.nestedContainer(keyedBy: BoxKeys.self, forKey: .imageBox)
            try nested.encode(x, forKey: .x)
            try nested.encode(y, forKey: .y)
            try nested.encode(width, forKey: .width)
            try nested.encode(height, forKey: .height)
        case let .jsonPath(path):
            var nested = container.nestedContainer(keyedBy: JSONPathKeys.self, forKey: .jsonPath)
            try nested.encode(path, forKey: ._0)
        case .file:
            _ = container.nestedContainer(keyedBy: PinKeys.self, forKey: .file)
        }
    }
}

public struct DOMRect: Codable, Sendable, Equatable, Hashable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = max(0, width)
        self.height = max(0, height)
    }
}

public struct DOMElementInfo: Codable, Sendable, Equatable, Hashable {
    public var tag: String
    public var selector: String
    public var role: String?
    public var label: String?
    public var text: String?
    public var rect: DOMRect?

    public init(
        tag: String,
        selector: String,
        role: String? = nil,
        label: String? = nil,
        text: String? = nil,
        rect: DOMRect? = nil
    ) {
        self.tag = tag
        self.selector = selector
        self.role = role
        self.label = label
        self.text = text
        self.rect = rect
    }

    private var normalizedSelector: String {
        selector
            .replacingOccurrences(of: #"[ \t]*[\r\n]+[ \t]*"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    public var summary: String {
        let cleanSelector = normalizedSelector
        let cleanTag = tag
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let base = cleanSelector.isEmpty ? cleanTag : cleanSelector
        let rawCaption = [text, label]
            .compactMap { $0?.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .first { !$0.isEmpty }
        var parts: [String] = []
        if !base.isEmpty { parts.append(base) }
        if let caption = rawCaption {
            let escaped = caption.replacingOccurrences(of: "\"", with: "'")
            let clipped = escaped.count > 48 ? String(escaped.prefix(47)) + "…" : escaped
            parts.append("\"\(clipped)\"")
        } else if let role = role?.split(whereSeparator: \.isWhitespace).joined(separator: " "), !role.isEmpty {
            parts.append("role=\(role)")
        }
        return parts.joined(separator: " ")
    }

    /// Escaped summary safe inside outer `[...]` delimiters while preserving selector whitespace.
    public var bracketSafeSummary: String {
        let cleanSelector = normalizedSelector
        let cleanTag = tag
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let base = cleanSelector.isEmpty ? cleanTag : cleanSelector
        let rawCaption = [text, label]
            .compactMap { $0?.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .first { !$0.isEmpty }
        var parts: [String] = []
        if !base.isEmpty {
            parts.append(base)
        }
        if let caption = rawCaption {
            let clipped = caption.count > 48 ? String(caption.prefix(47)) + "…" : caption
            let escaped = clipped
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "[", with: "\\[")
                .replacingOccurrences(of: "]", with: "\\]")
            parts.append("\"\(escaped)\"")
        } else if let role = role?.split(whereSeparator: \.isWhitespace).joined(separator: " "), !role.isEmpty {
            let escapedRole = role
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "[", with: "\\[")
                .replacingOccurrences(of: "]", with: "\\]")
            parts.append("role=\(escapedRole)")
        }
        return parts.joined(separator: " ")
    }
}

public struct SteeringNote: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var path: String
    public var anchor: SteeringAnchor
    public var note: String
    public var cropPath: String?
    public var cropStatus: CropAttachmentStatus?
    public var cropError: String?
    public var element: DOMElementInfo?

    public init(
        id: UUID = UUID(),
        path: String,
        anchor: SteeringAnchor,
        note: String,
        cropPath: String? = nil,
        cropStatus: CropAttachmentStatus? = nil,
        cropError: String? = nil,
        element: DOMElementInfo? = nil
    ) {
        self.id = id
        self.path = path
        self.anchor = anchor
        self.note = note
        self.cropPath = cropPath
        self.cropStatus = cropStatus
        self.cropError = cropError
        self.element = element
    }
}

public enum InjectionChannel: String, Codable, Sendable, Equatable {
    case rexSend
    case clipboard
}

public struct InjectionResult: Codable, Sendable, Equatable {
    public var channel: InjectionChannel
    public var payload: String
    public var bytesSent: Int
    public var targetServer: String?
    public var targetSessionID: String?
    public var targetBlockID: String?
    public var fallbackReason: String?

    public init(
        channel: InjectionChannel,
        payload: String,
        bytesSent: Int,
        targetServer: String? = nil,
        targetSessionID: String? = nil,
        targetBlockID: String? = nil,
        fallbackReason: String? = nil
    ) {
        self.channel = channel
        self.payload = payload
        self.bytesSent = bytesSent
        self.targetServer = targetServer
        self.targetSessionID = targetSessionID
        self.targetBlockID = targetBlockID
        self.fallbackReason = fallbackReason
    }
}

public protocol EmptyPaneError: Error {
    var isEmptyPane: Bool { get }
}

public protocol RemoteSource: Sendable {
    var kind: TransportKind { get }
    func canHandle(target: GlanceTarget) -> Bool
    func fetch(target: GlanceTarget) async throws -> LoadedDocument
}

public protocol SteeringInjectorProtocol: Sendable {
    func inject(notes: [SteeringNote], target: GlanceTarget, autoEnter: Bool) async throws -> InjectionResult
}

@MainActor
public protocol HUDPresenting: AnyObject {
    var isVisible: Bool { get }
    var onCaptureSnapshot: (@MainActor (String, Data) -> Void)? { get set }
    var onBindNote: (@MainActor (UUID, String) -> Void)? { get set }
    var onOpenSettings: (@MainActor () -> Void)? { get set }
    var onParkReview: (@MainActor (UUID) -> Void)? { get set }
    var onDismissLoadingReview: (@MainActor (UUID) -> Void)? { get set }
    var onSelectInboxItem: (@MainActor (UUID) -> Void)? { get set }
    var onJumpToOrigin: (@MainActor (UUID?) -> Void)? { get set }
    var onReloadDocument: (@MainActor () -> Void)? { get set }
    var onCopyRecoverablePayload: (@MainActor (String) -> Void)? { get set }
    var onFirstSelectableReady: (@MainActor (String, String?) -> Void)? { get set }
    var onValidateApprove: (@MainActor (UUID) async -> ApprovalValidationResult)? { get set }
    var onReconnectWebForward: (@MainActor () -> Void)? { get set }
    func applyAppearance(_ appearance: HUDAppearanceSettings)
    func showLoading(message: String, anchorFrame: CGRect?)
    func showEmpty(title: String, detail: String, anchorFrame: CGRect?)
    func showError(_ message: String, anchorFrame: CGRect?)
    func present(
        document: LoadedDocument,
        anchorFrame: CGRect?,
        onSelectCandidate: @escaping @Sendable (ExtractedCandidate) -> Void,
        onSubmitNotes: @escaping @Sendable ([SteeringNote], Bool) -> Void,
        onDismiss: @escaping @Sendable () -> Void
    )
    func presentReview(
        document: LoadedDocument,
        review: ReviewContext,
        anchorFrame: CGRect?,
        onSelectCandidate: @escaping @Sendable (ExtractedCandidate) -> Void,
        onCompleteReview: @escaping @Sendable (ReviewDecision, [SteeringNote]) -> Void
    )
    func dismiss()
    @discardableResult
    func parkActiveReview() -> Bool
    func hasParkedState(for reviewID: UUID) -> Bool
    func hasParkedDraft(for reviewID: UUID) -> Bool
    func clearParkedState(for reviewID: UUID)
    func markReviewExpired(_ reviewID: UUID)
    func updateInboxItems(_ items: [InboxItem], activeID: UUID?)
    func updateDeliveryNotice(_ outcome: DeliveryOutcome?)
    func updateReloadResult(_ document: LoadedDocument)
    func updateFollowUpContext(_ followUp: FollowUpReviewContext?, for reviewID: UUID)
    func exportParkedDraft(for reviewID: UUID) -> ParkedDraftSnapshot?
    func restoreParkedDraft(_ draft: ParkedDraftSnapshot, for reviewID: UUID)
    func restoreParkedDraft(_ draft: ParkedDraftSnapshot, snapshots: [String: Data], for reviewID: UUID)
    func exportActiveSnapshots(for reviewID: UUID) -> [String: Data]
}

public extension HUDPresenting {
    var onCaptureSnapshot: (@MainActor (String, Data) -> Void)? {
        get { nil }
        set {}
    }

    var onBindNote: (@MainActor (UUID, String) -> Void)? {
        get { nil }
        set {}
    }

    var onOpenSettings: (@MainActor () -> Void)? {
        get { nil }
        set {}
    }

    var onParkReview: (@MainActor (UUID) -> Void)? {
        get { nil }
        set {}
    }

    var onDismissLoadingReview: (@MainActor (UUID) -> Void)? {
        get { nil }
        set {}
    }

    var onSelectInboxItem: (@MainActor (UUID) -> Void)? {
        get { nil }
        set {}
    }

    var onJumpToOrigin: (@MainActor (UUID?) -> Void)? {
        get { nil }
        set {}
    }

    var onReloadDocument: (@MainActor () -> Void)? {
        get { nil }
        set {}
    }

    var onCopyRecoverablePayload: (@MainActor (String) -> Void)? {
        get { nil }
        set {}
    }

    var onFirstSelectableReady: (@MainActor (String, String?) -> Void)? {
        get { nil }
        set {}
    }

    var onValidateApprove: (@MainActor (UUID) async -> ApprovalValidationResult)? {
        get { nil }
        set {}
    }

    var onReconnectWebForward: (@MainActor () -> Void)? {
        get { nil }
        set {}
    }

    func applyAppearance(_ appearance: HUDAppearanceSettings) {}

    @discardableResult
    func parkActiveReview() -> Bool { false }

    func hasParkedState(for reviewID: UUID) -> Bool { false }

    func hasParkedDraft(for reviewID: UUID) -> Bool { hasParkedState(for: reviewID) }

    func clearParkedState(for reviewID: UUID) {}

    func markReviewExpired(_ reviewID: UUID) {}

    func updateInboxItems(_ items: [InboxItem], activeID: UUID?) {}

    func updateDeliveryNotice(_ outcome: DeliveryOutcome?) {}

    func updateReloadResult(_ document: LoadedDocument) {}

    func updateFollowUpContext(_ followUp: FollowUpReviewContext?, for reviewID: UUID) {}

    func exportParkedDraft(for reviewID: UUID) -> ParkedDraftSnapshot? { nil }

    func restoreParkedDraft(_ draft: ParkedDraftSnapshot, for reviewID: UUID) {}

    func restoreParkedDraft(_ draft: ParkedDraftSnapshot, snapshots: [String: Data], for reviewID: UUID) {
        restoreParkedDraft(draft, for: reviewID)
    }

    func exportActiveSnapshots(for reviewID: UUID) -> [String: Data] { [:] }

    func showEmpty(title: String, detail: String, anchorFrame: CGRect?) {
        showError("\(title)\n\(detail)", anchorFrame: anchorFrame)
    }

    func presentReview(
        document: LoadedDocument,
        review: ReviewContext,
        anchorFrame: CGRect?,
        onSelectCandidate: @escaping @Sendable (ExtractedCandidate) -> Void,
        onCompleteReview: @escaping @Sendable (ReviewDecision, [SteeringNote]) -> Void
    ) {
        present(
            document: document,
            anchorFrame: anchorFrame,
            onSelectCandidate: onSelectCandidate,
            onSubmitNotes: { notes, _ in
                onCompleteReview(notes.isEmpty ? .approved : .changesRequested, notes)
            },
            onDismiss: {
                onCompleteReview(.dismissed, [])
            }
        )
    }
}
