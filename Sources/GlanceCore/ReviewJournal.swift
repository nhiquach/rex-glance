import Foundation

public struct ReviewJournalEntry: Codable, Sendable, Equatable {
    public var reviewID: UUID
    public var idempotencyKey: String?
    public var payloadFingerprint: String
    public var request: ReviewRequest
    public var state: ReviewReceiptState
    public var createdAt: Date
    public var deadlineAt: Date?
    public var updatedAt: Date
    public var completedAt: Date?
    public var parkedDraft: ParkedDraftSnapshot?
    public var result: ReviewResult?

    public init(
        reviewID: UUID,
        idempotencyKey: String? = nil,
        payloadFingerprint: String,
        request: ReviewRequest,
        state: ReviewReceiptState = .pending,
        createdAt: Date = Date(),
        deadlineAt: Date? = nil,
        updatedAt: Date = Date(),
        completedAt: Date? = nil,
        parkedDraft: ParkedDraftSnapshot? = nil,
        result: ReviewResult? = nil
    ) {
        self.reviewID = reviewID
        self.idempotencyKey = idempotencyKey
        self.payloadFingerprint = payloadFingerprint
        self.request = request
        self.state = state
        self.createdAt = createdAt
        self.deadlineAt = deadlineAt
        self.updatedAt = updatedAt
        self.completedAt = completedAt
        self.parkedDraft = parkedDraft
        self.result = result
    }

    public var receipt: ReviewReceipt {
        let attachments: [CropAttachmentSummary]? = result?.notes.compactMap { note in
            guard let status = note.cropStatus else { return nil }
            return CropAttachmentSummary(noteID: note.id, status: status, path: note.cropPath, error: note.cropError)
        }
        return ReviewReceipt(
            reviewID: reviewID,
            idempotencyKey: idempotencyKey,
            state: state,
            createdAt: createdAt,
            deadlineAt: deadlineAt,
            completedAt: completedAt,
            hasParkedDraft: parkedDraft?.hasDraftOrNotes == true,
            result: result,
            attachmentStatus: attachments?.isEmpty == true ? nil : attachments
        )
    }
}

public enum ReviewJournalEnqueueOutcome: Sendable, Equatable {
    case created(ReviewJournalEntry)
    case existing(ReviewJournalEntry)
    case conflict(existingReviewID: UUID, key: String)
}

/// Local transactional review journal (Phase 0 stub; Worker 1 implements atomic persistence & SHA-256 fingerprinting).
public final class ReviewJournal: @unchecked Sendable {
    public let directory: URL?

    public init(directory: URL? = nil) {
        self.directory = directory
    }

    public static func inMemory() -> ReviewJournal {
        ReviewJournal(directory: nil)
    }
}
