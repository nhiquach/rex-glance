import Foundation
import GlanceCore
import os

public struct ProgramStatusUpdate: Sendable, Equatable {
    public let server: String?
    public let sessionID: String?
    public let blockID: String
    public let recordID: String
    public let status: String
    public let isActive: Bool
    public let clearsBlock: Bool
    public let label: String?
    public let question: String?
    public let createdAt: Date?

    public init(
        server: String?,
        sessionID: String?,
        blockID: String,
        recordID: String = "",
        status: String,
        isActive: Bool,
        clearsBlock: Bool = false,
        label: String? = nil,
        question: String? = nil,
        createdAt: Date? = nil
    ) {
        self.server = server
        self.sessionID = sessionID
        self.blockID = blockID
        self.recordID = recordID
        self.status = status
        self.isActive = isActive
        self.clearsBlock = clearsBlock
        self.label = label
        self.question = question
        self.createdAt = createdAt
    }
}

public final class RexInboxWatcher: Sendable {
    private struct Watch {
        let id: UUID
        let task: Task<Void, Never>
        let onUpdate: @Sendable ([InboxItem]) -> Void
        var recordsByBlock: [String?: [String: [String: ProgramStatusUpdate]]] = [:]
        var items: [String?: [String: InboxItem]] = [:]
        var blocksUpdatedDuringPoll: [String?: Set<String>] = [:]
    }

    private enum Change: Sendable {
        case beginPoll(server: String?)
        case snapshot(server: String?, updates: [ProgramStatusUpdate])
        case event(ProgramStatusUpdate)
    }

    private let watch = OSAllocatedUnfairLock(initialState: Optional<Watch>.none)
    private let delivery = DispatchQueue(label: "Glance.RexInboxWatcher")

    public init() {}

    deinit { stop() }

    public func start(onUpdate: @escaping @Sendable ([InboxItem]) -> Void) {
        guard let executable = RexCLI.locate() else { return }
        watch.withLock { watch in
            guard watch == nil else { return }
            let id = UUID()
            let task = Task.detached(priority: .utility) { [weak self] in
                await Self.run(executable: executable) { [weak self] change in
                    self?.apply(change, id: id)
                }
            }
            watch = Watch(id: id, task: task, onUpdate: onUpdate)
            deliver([], id: id)
        }
    }

    public func stop() {
        let task = watch.withLock { watch in
            let task = watch?.task
            watch = nil
            return task
        }
        task?.cancel()
    }

    public static func parseStatusEvent(jsonLine: String, server: String?) -> ProgramStatusUpdate? {
        guard let envelope = object(RexScreen.json(from: jsonLine)) else { return nil }
        var fields = envelope
        var eventNames: [String] = []
        var body: [String: Any]? = envelope
        while let current = body {
            for key in ["type", "event", "name"] {
                if let name = current[key] as? String {
                    eventNames.append(String(name.split(separator: ".").last ?? ""))
                }
            }
            fields.merge(current) { _, inner in inner }
            body = object(current["event"]) ?? object(current["payload"]) ?? object(current["data"])
        }

        guard let block = identifier(in: fields, field: "block") else { return nil }
        let session = identifier(in: fields, field: "session")
        if eventNames.contains(where: ["block_closed", "block_close", "block_removed"].contains) {
            return statusUpdate(fields, status: "clear", clearsBlock: true, server: server, session: session, block: block)
        }
        if eventNames.contains("program_status_removed") {
            let recordObj = object(fields["record"]) ?? object(fields["program_status"])
            let recordID = recordObj.flatMap { firstString(in: $0, keys: ["id", "record_id"]) }
                ?? firstString(in: fields, keys: ["record_id", "status_id"])
                ?? ""
            return statusUpdate(fields, status: "clear", recordID: recordID, clearsBlock: false, server: server, session: session, block: block)
        }
        guard eventNames.contains(where: ["program_status", "program_status_changed", "osc_7501", "osc_program_status", "7501"].contains)
                || String(describing: fields["osc"] ?? "") == "7501"
                || fields["program_status"] != nil else { return nil }
        let recordObj = object(fields["record"]) ?? object(fields["program_status"]) ?? object(fields["status"])
        let recordID = recordObj.flatMap { firstString(in: $0, keys: ["id", "record_id"]) }
            ?? firstString(in: fields, keys: ["record_id", "status_id"])
            ?? ""
        if let recordObj {
            fields.merge(recordObj) { _, inner in inner }
        }
        return statusUpdate(fields, recordID: recordID, server: server, session: session, block: block)
    }

    private static func statusUpdate(
        _ fields: [String: Any],
        status explicitStatus: String? = nil,
        recordID explicitRecordID: String? = nil,
        clearsBlock: Bool = false,
        server: String?,
        session: String?,
        block: String
    ) -> ProgramStatusUpdate? {
        guard let status = (explicitStatus ?? firstString(in: fields, keys: ["state", "status"]))?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
        let isActive: Bool
        switch status {
        case "blocked", "needs_input", "waiting", "attention", "paused":
            isActive = true
        case "working", "running", "idle", "done", "clear", "error", "failed", "canceled", "cancelled", "completed", "finished", "exited":
            isActive = false
        default:
            return nil
        }
        let date = (fields["updated_at"] as? String).flatMap { value in
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions.insert(.withFractionalSeconds)
            if let date = formatter.date(from: value) { return date }
            formatter.formatOptions.remove(.withFractionalSeconds)
            return formatter.date(from: value)
        }
        let recordID = explicitRecordID ?? firstString(in: fields, keys: ["id", "record_id"]) ?? ""
        return ProgramStatusUpdate(
            server: server, sessionID: session, blockID: block, recordID: recordID,
            status: status, isActive: isActive, clearsBlock: clearsBlock,
            label: firstString(in: fields, keys: ["title", "label", "effective_app", "app"]),
            question: firstString(in: fields, keys: ["msg", "question", "message", "detail"]), createdAt: date
        )
    }

    private static func object(_ value: Any?) -> [String: Any]? {
        if let json = value as? String { return RexScreen.json(from: json) as? [String: Any] }
        return value as? [String: Any]
    }

    private static func firstString(in fields: [String: Any], keys: [String]) -> String? {
        keys.lazy.compactMap { fields[$0] as? String }.first { !$0.isEmpty }
    }

    private static func identifier(in fields: [String: Any], field: String) -> String? {
        let id = field + "_id"
        return firstString(in: fields, keys: [id, field + "ID", field])
            ?? object(fields[field]).flatMap { firstString(in: $0, keys: [id, "id"]) }
    }

    private static func run(executable: String, apply: @escaping @Sendable (Change) -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await monitor(executable: executable, server: nil, apply: apply) }
            for server in await discoverHosts() where !Task.isCancelled {
                group.addTask { await monitor(executable: executable, server: server, apply: apply) }
            }
            await group.waitForAll()
        }
    }

    private static func discoverHosts() async -> [String] {
        let hosts: [String]
        if let result = try? await RexCLI.run(["hosts", "--json"]),
           let rows = (object(RexScreen.json(from: result.stdoutText))?["hosts"] ?? RexScreen.json(from: result.stdoutText))
            as? [[String: Any]] {
            hosts = rows.compactMap { firstString(in: object($0["host"]) ?? $0, keys: ["label", "name"]) }
        } else if !Task.isCancelled, let result = try? await RexCLI.run(["hosts"]) {
            let lines = result.stdoutText.split(whereSeparator: \.isNewline)
            hosts = lines.first?.hasPrefix("LABEL") == true
                ? lines.dropFirst().compactMap { $0.split(whereSeparator: \.isWhitespace).first.map(String.init) }
                : []
        } else {
            hosts = []
        }
        return Set(hosts).filter { !LocalAdapter().canHandle(target: GlanceTarget(server: $0)) }.sorted()
    }

    private static func monitor(
        executable: String, server: String?, apply: @escaping @Sendable (Change) -> Void
    ) async {
        let arguments = (server.map { ["-S", $0] } ?? []) + ["events", "--all", "--json"]
        while !Task.isCancelled {
            apply(.beginPoll(server: server))
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    if let updates = await initialStatuses(server: server), !Task.isCancelled {
                        apply(.snapshot(server: server, updates: updates))
                    }
                }
                // --all includes block events such as program_status_changed from every session.
                _ = try? await ProcessRunner.streamLines(executable, arguments: arguments) { line in
                    if let update = parseStatusEvent(jsonLine: line, server: server) { apply(.event(update)) }
                }
                group.cancelAll()
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private static func initialStatuses(server: String?) async -> [ProgramStatusUpdate]? {
        guard let sessions = await list("sessions", arguments: ["ls", "--json"], server: server) else { return nil }
        var updates: [ProgramStatusUpdate] = []
        for row in sessions {
            guard !Task.isCancelled else { return nil }
            guard let session = firstString(in: row, keys: ["session_id", "id"]),
                  let blocks = await list("blocks", arguments: ["block", "ls", "-s", session, "--json"], server: server)
            else { continue }
            for row in blocks {
                guard !Task.isCancelled else { return nil }
                guard let block = firstString(in: row, keys: ["block_id", "id"]),
                      let output = try? await RexScreen.call("program_status", block: block, session: session, server: server),
                      let records = object(RexScreen.json(from: output))?["records"] as? [[String: Any]]
                else { continue }
                let active = records.compactMap { statusUpdate($0, server: server, session: session, block: block) }
                    .filter(\.isActive)
                updates.append(contentsOf: active)
            }
        }
        return updates
    }

    private static func list(_ key: String, arguments: [String], server: String?) async -> [[String: Any]]? {
        guard let result = try? await RexCLI.run(arguments, server: server) else { return nil }
        let json = RexScreen.json(from: result.stdoutText)
        return (object(json)?[key] ?? json) as? [[String: Any]]
    }

    private func apply(_ change: Change, id: UUID) {
        watch.withLock { watch in
            guard var current = watch, current.id == id else { return }
            let previous = current.items
            switch change {
            case let .beginPoll(server):
                current.blocksUpdatedDuringPoll[server] = []
            case let .snapshot(server, updates):
                let touched = current.blocksUpdatedDuringPoll.removeValue(forKey: server) ?? []
                let existingItems = current.items[server, default: [:]]
                let existingRecords = current.recordsByBlock[server, default: [:]]
                var nextRecords = existingRecords.filter { touched.contains($0.key) }
                var snapshot = existingItems.filter { touched.contains($0.key) }
                for update in updates where !touched.contains(update.blockID) {
                    nextRecords[update.blockID, default: [:]][update.recordID] = update
                }
                for (blockID, blockRecords) in nextRecords where !touched.contains(blockID) {
                    if let chosen = Self.preferredRecord(in: blockRecords) {
                        snapshot[blockID] = Self.inboxItem(chosen, existing: existingItems[blockID])
                    }
                }
                current.recordsByBlock[server] = nextRecords
                current.items[server] = snapshot
            case let .event(update):
                current.blocksUpdatedDuringPoll[update.server]?.insert(update.blockID)
                var serverRecords = current.recordsByBlock[update.server, default: [:]]
                var items = current.items[update.server, default: [:]]
                if update.clearsBlock {
                    serverRecords.removeValue(forKey: update.blockID)
                    items.removeValue(forKey: update.blockID)
                } else {
                    var blockRecords = serverRecords[update.blockID, default: [:]]
                    if update.isActive {
                        blockRecords[update.recordID] = update
                    } else {
                        blockRecords.removeValue(forKey: update.recordID)
                    }
                    if blockRecords.isEmpty {
                        serverRecords.removeValue(forKey: update.blockID)
                        items.removeValue(forKey: update.blockID)
                    } else {
                        serverRecords[update.blockID] = blockRecords
                        if let chosen = Self.preferredRecord(in: blockRecords) {
                            items[update.blockID] = Self.inboxItem(chosen, existing: items[update.blockID])
                        }
                    }
                }
                current.recordsByBlock[update.server] = serverRecords
                current.items[update.server] = items
            }
            watch = current
            guard current.items != previous else { return }
            let items = current.items.values.flatMap(\.values).sorted {
                if $0.createdAt == $1.createdAt { return $0.id.uuidString < $1.id.uuidString }
                return $0.createdAt < $1.createdAt
            }
            deliver(items, id: id)
        }
    }

    private static func preferredRecord(in records: [String: ProgramStatusUpdate]) -> ProgramStatusUpdate? {
        records.values.max { lhs, rhs in
            let lDate = lhs.createdAt ?? .distantPast
            let rDate = rhs.createdAt ?? .distantPast
            if lDate != rDate { return lDate < rDate }
            return lhs.recordID < rhs.recordID
        }
    }

    public static func reduceStatusUpdates(_ updates: [ProgramStatusUpdate]) -> [InboxItem] {
        var recordsByBlock: [String?: [String: [String: ProgramStatusUpdate]]] = [:]
        var items: [String?: [String: InboxItem]] = [:]
        for update in updates {
            var serverRecords = recordsByBlock[update.server, default: [:]]
            var serverItems = items[update.server, default: [:]]
            if update.clearsBlock {
                serverRecords.removeValue(forKey: update.blockID)
                serverItems.removeValue(forKey: update.blockID)
            } else {
                var blockRecords = serverRecords[update.blockID, default: [:]]
                if update.isActive {
                    blockRecords[update.recordID] = update
                } else {
                    blockRecords.removeValue(forKey: update.recordID)
                }
                if blockRecords.isEmpty {
                    serverRecords.removeValue(forKey: update.blockID)
                    serverItems.removeValue(forKey: update.blockID)
                } else {
                    serverRecords[update.blockID] = blockRecords
                    if let chosen = preferredRecord(in: blockRecords) {
                        serverItems[update.blockID] = inboxItem(chosen, existing: serverItems[update.blockID])
                    }
                }
            }
            recordsByBlock[update.server] = serverRecords
            items[update.server] = serverItems
        }
        return items.values.flatMap(\.values).sorted {
            if $0.createdAt == $1.createdAt { return $0.id.uuidString < $1.id.uuidString }
            return $0.createdAt < $1.createdAt
        }
    }

    private static func inboxItem(_ update: ProgramStatusUpdate, existing: InboxItem?) -> InboxItem {
        let session = update.sessionID ?? existing?.sessionID
        return InboxItem(
            id: existing?.id ?? UUID(), kind: .programStatus, server: update.server, sessionID: session,
            blockID: update.blockID, label: update.label ?? existing?.label ?? update.blockID, status: update.status,
            question: update.question, createdAt: existing?.createdAt ?? update.createdAt ?? Date(),
            target: GlanceTarget(server: update.server, blockID: update.blockID, sessionID: session)
        )
    }

    private func deliver(_ items: [InboxItem], id: UUID) {
        delivery.async { [weak self] in
            let callback = self?.watch.withLock { $0?.id == id ? $0?.onUpdate : nil }
            callback?(items)
        }
    }
}
