import Foundation
import GlanceCore

public struct SteeringQueue {
    public struct Draft: Equatable, Identifiable {
        public let id: UUID
        public let path: String
        public let anchor: SteeringAnchor
        public var text: String
    }

    public private(set) var notes: [SteeringNote] = []
    public private(set) var draft: Draft?
    public var autoEnter = false

    public init() {}

    public var draftText: String {
        get { draft?.text ?? "" }
        set { draft?.text = newValue }
    }

    public mutating func begin(path: String, anchor: SteeringAnchor) {
        draft = Draft(id: UUID(), path: path, anchor: anchor, text: "")
    }

    public mutating func edit(_ id: UUID) {
        guard let note = notes.first(where: { $0.id == id }) else { return }
        draft = Draft(id: note.id, path: note.path, anchor: note.anchor, text: note.note)
    }

    @discardableResult
    public mutating func commit() -> Bool {
        guard let draft else { return false }
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        let note = SteeringNote(id: draft.id, path: draft.path, anchor: draft.anchor, note: text)
        if let index = notes.firstIndex(where: { $0.id == note.id }) {
            notes[index] = note
        } else {
            notes.append(note)
        }
        self.draft = nil
        return true
    }

    public mutating func cancel() { draft = nil }

    public mutating func delete(_ id: UUID) {
        notes.removeAll { $0.id == id }
        if draft?.id == id { cancel() }
    }

    public mutating func flush() -> [SteeringNote] {
        commit()
        cancel()
        let submitted = notes
        notes = []
        return submitted
    }
}
