import Foundation
import GlanceCore

public struct ReviewInbox {
    public private(set) var items: [InboxItem] = []
    public var count: Int { items.count }

    private struct Program: Hashable {
        let server: String?
        let session: String?
        let block: String

        init?(_ item: InboxItem) {
            guard item.kind == .programStatus, let block = item.blockID ?? item.target?.blockID else { return nil }
            let server = item.server ?? item.target?.server
            self.server = [nil, "", "local", "localhost"].contains(server?.lowercased()) ? nil : server
            session = item.sessionID ?? item.target?.sessionID
            self.block = block
        }
    }

    // A completed program stays resolved for the duration of its current waiting state.
    private var resolvedPrograms: Set<Program> = []
    private var cursorID: UUID?
    private var nextIndexAfterRemoval: Int?

    public init() {}

    public mutating func enqueue(_ item: InboxItem) {
        guard !items.contains(where: { Self.matches($0, item) }) else { return }
        items.append(item)
    }

    public mutating func dequeueNext() -> InboxItem? {
        guard let next = items.first else { return nil }
        remove(id: next.id)
        return next
    }

    public mutating func nextItem(after currentID: UUID?) -> InboxItem? {
        guard !items.isEmpty else { return nil }
        let index: Int
        if let currentID, let current = items.firstIndex(where: { $0.id == currentID }) {
            index = (current + 1) % items.count
        } else if let currentID, currentID == cursorID, let nextIndexAfterRemoval {
            index = nextIndexAfterRemoval % items.count
        } else {
            index = 0
        }
        setTraversalCursor(items[index].id)
        return items[index]
    }

    mutating func setTraversalCursor(_ id: UUID) {
        cursorID = id
        nextIndexAfterRemoval = nil
    }

    public mutating func update(id: UUID, _ change: (inout InboxItem) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
    }

    mutating func recordDelivery(for item: InboxItem, outcome: DeliveryOutcome) -> UUID {
        if let index = items.firstIndex(where: { Self.matches($0, item) }) {
            items[index].lastDelivery = outcome
            return items[index].id
        }
        var recoverable = item
        recoverable.lastDelivery = outcome
        items.append(recoverable)
        return recoverable.id
    }

    public mutating func remove(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        if let program = Program(items[index]) { resolvedPrograms.insert(program) }
        remove(at: index)
    }

    private mutating func remove(at index: Int) {
        if items[index].id == cursorID {
            nextIndexAfterRemoval = index
        } else if let nextIndexAfterRemoval, index < nextIndexAfterRemoval {
            self.nextIndexAfterRemoval = nextIndexAfterRemoval - 1
        }
        items.remove(at: index)
    }

    public mutating func updateProgramStatusItems(_ snapshot: [InboxItem]) {
        let statuses = snapshot.filter { $0.kind == .programStatus }
        resolvedPrograms.formIntersection(statuses.compactMap(Program.init))
        let waiting = statuses.filter { item in
            Program(item).map { !resolvedPrograms.contains($0) } ?? true
        }
        for index in items.indices.reversed() {
            let existing = items[index]
            guard existing.kind == .programStatus else { continue }
            guard var updated = waiting.first(where: { Self.matches(existing, $0) }) else {
                if existing.lastDelivery?.isRecoverableFailure != true { remove(at: index) }
                continue
            }
            updated.id = existing.id
            updated.createdAt = existing.createdAt
            updated.deadlineAt = existing.deadlineAt ?? updated.deadlineAt
            updated.hasParkedDraft = existing.hasParkedDraft || updated.hasParkedDraft
            updated.isExpired = existing.isExpired || updated.isExpired
            updated.lastDelivery = existing.lastDelivery ?? updated.lastDelivery
            if updated.isExpired { updated.status = "expired" }
            items[index] = updated
        }
        for item in waiting { enqueue(item) }
    }

    private static func matches(_ lhs: InboxItem, _ rhs: InboxItem) -> Bool {
        if lhs.id == rhs.id { return true }
        guard lhs.kind == rhs.kind else { return false }
        if let reviewID = lhs.reviewRequest?.reviewID { return reviewID == rhs.reviewRequest?.reviewID }
        if let program = Program(lhs) { return program == Program(rhs) }
        return false
    }
}
