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

    public mutating func remove(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        if let program = Program(items[index]) { resolvedPrograms.insert(program) }
        items.remove(at: index)
    }

    public mutating func updateProgramStatusItems(_ snapshot: [InboxItem]) {
        let statuses = snapshot.filter { $0.kind == .programStatus }
        resolvedPrograms.formIntersection(statuses.compactMap(Program.init))
        let waiting = statuses.filter { item in
            Program(item).map { !resolvedPrograms.contains($0) } ?? true
        }
        items = items.compactMap { existing in
            guard existing.kind == .programStatus else { return existing }
            guard var updated = waiting.first(where: { Self.matches(existing, $0) }) else { return nil }
            updated.id = existing.id
            updated.createdAt = existing.createdAt
            return updated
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
