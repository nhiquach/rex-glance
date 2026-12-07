import CryptoKit
import Darwin
import Foundation
import os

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
    case storageFailure
}

public final class ReviewJournal: Sendable {
    public let directory: URL?

    private struct State {
        var entries: [UUID: ReviewJournalEntry] = [:]
        var reviewIDsByKey: [String: UUID] = [:]
        var readable = true
    }

    private struct NormalizedCallout: Encodable {
        let path: String?
        let startLine: Int
        let endLine: Int
        let message: String
        let severity: CalloutSeverity

        init(_ callout: AgentCallout) {
            path = callout.path
            startLine = callout.startLine
            endLine = callout.endLine
            message = callout.message
            severity = callout.severity
        }
    }

    private struct NormalizedTarget: Encodable {
        let server: String?
        let blockID: String?
        let sessionID: String?
        let path: String?
        let line: Int?
        let column: Int?
        let pwd: String?
        let mode: TargetMode
        let fallbackClipboard: Bool
        let literalPath: Bool
        let maxBinaryBytes: Int?
        let callouts: [NormalizedCallout]
        let compareBeforePath: String?
        let diffBaseRef: String?
        let diffContextLines: Int?

        init(_ target: GlanceTarget) {
            server = target.server
            blockID = target.blockID
            sessionID = target.sessionID
            path = target.path
            line = target.line
            column = target.column
            pwd = target.pwd
            mode = target.mode
            fallbackClipboard = target.fallbackClipboard
            literalPath = target.literalPath
            maxBinaryBytes = target.maxBinaryBytes
            callouts = target.callouts.map(NormalizedCallout.init)
            compareBeforePath = target.compareBeforePath
            diffBaseRef = target.diffBaseRef
            diffContextLines = target.diffContextLines
        }
    }

    private struct Payload: Encodable {
        let targets: [NormalizedTarget]
        let question: String?
        let actions: [ReviewAction]
        let timeoutSeconds: Double?
    }

    private let state: OSAllocatedUnfairLock<State>
    private static let processLocks = OSAllocatedUnfairLock<[String: NSLock]>(initialState: [:])
    private static let logger = Logger(subsystem: "rex-glance", category: "ReviewJournal")
    private var journalFile: URL? { directory?.appendingPathComponent("review-journal.json") }

    public init(directory: URL? = nil) {
        self.directory = directory
        var initial = State()
        if let directory {
            Self.withFileLock(in: directory) {
                Self.loadFromDisk(into: &initial, directory: directory)
                if initial.readable {
                    Self.sweepOrphans(in: directory, entries: initial.entries)
                }
            }
        }
        state = OSAllocatedUnfairLock(initialState: initial)
    }

    public static func inMemory() -> ReviewJournal {
        ReviewJournal()
    }

    public static func fingerprint(for request: ReviewRequest) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN"
        )
        let payload = Payload(
            targets: request.targets.map(NormalizedTarget.init), question: request.question, actions: request.actions,
            timeoutSeconds: request.timeoutSeconds
        )
        // Payload contains only types with nonthrowing JSON representations under this strategy.
        return digest(try! encoder.encode(payload))
    }

    private static func matchesFingerprint(_ entry: ReviewJournalEntry, fingerprint: String) -> Bool {
        entry.payloadFingerprint == fingerprint || Self.fingerprint(for: entry.request) == fingerprint
    }

    public func enqueue(_ request: ReviewRequest, deadlineAt: Date?) -> ReviewJournalEnqueueOutcome {
        let key = Self.normalizedKey(request.idempotencyKey)
        let fingerprint = Self.fingerprint(for: request)
        return withTransaction { state in
            if let key, let id = state.reviewIDsByKey[key], let entry = state.entries[id] {
                return Self.matchesFingerprint(entry, fingerprint: fingerprint)
                    ? .existing(entry) : .conflict(existingReviewID: id, key: key)
            }
            if let entry = state.entries[request.reviewID] {
                return Self.matchesFingerprint(entry, fingerprint: fingerprint)
                    ? .existing(entry) : .conflict(existingReviewID: entry.reviewID, key: request.reviewID.uuidString)
            }
            var normalized = request
            normalized.idempotencyKey = key
            let now = Date()
            let entry = ReviewJournalEntry(
                reviewID: request.reviewID, idempotencyKey: key, payloadFingerprint: fingerprint,
                request: normalized, createdAt: now, deadlineAt: deadlineAt, updatedAt: now
            )
            var entries = state.entries
            entries[entry.reviewID] = entry
            guard commit(entries, to: &state) else { return .storageFailure }
            if let key { state.reviewIDsByKey[key] = entry.reviewID }
            return .created(entry)
        }
    }

    public func entry(for reviewID: UUID) -> ReviewJournalEntry? {
        withReadReload { $0.entries[reviewID] }
    }

    public func entry(forIdempotencyKey key: String) -> ReviewJournalEntry? {
        guard let key = Self.normalizedKey(key) else { return nil }
        return withReadReload { state in
            state.reviewIDsByKey[key].flatMap { state.entries[$0] }
        }
    }

    public func allEntries() -> [ReviewJournalEntry] {
        withReadReload { $0.entries.values.sorted(by: Self.precedes) }
    }

    @discardableResult
    public func saveParkedDraft(_ draft: ParkedDraftSnapshot, snapshots: [String: Data], for reviewID: UUID) -> Bool {
        withTransaction { state in
            guard var entry = state.entries[reviewID], entry.state == .pending else { return false }
            var draft = draft
            let previousPaths = Set(entry.parkedDraft?.snapshotArtifactPaths.values.map { $0 } ?? [])
            var created: [URL] = []
            var committed = false
            defer {
                if !committed { for file in created { Self.remove(file) } }
            }
            do {
                if let folder = artifactFolder(for: reviewID), !snapshots.isEmpty {
                    try Self.createPrivateDirectory(folder)
                    for (key, data) in snapshots {
                        let file = folder.appendingPathComponent("\(Self.digest(data).prefix(32)).png")
                        if !FileManager.default.fileExists(atPath: file.path) {
                            try Self.atomicWrite(data, to: file)
                            created.append(file)
                        }
                        draft.snapshotArtifactPaths[key] = file.path
                    }
                }
                entry.parkedDraft = draft
                entry.updatedAt = Date()
                var entries = state.entries
                entries[reviewID] = entry
                committed = commit(entries, to: &state)
                if committed, let folder = artifactFolder(for: reviewID) {
                    for path in previousPaths.subtracting(draft.snapshotArtifactPaths.values) {
                        let file = URL(fileURLWithPath: path)
                        if file.deletingLastPathComponent().path == folder.path { Self.remove(file) }
                    }
                }
                return committed
            } catch {
                Self.logger.error("Cannot save review artifacts: \(error.localizedDescription, privacy: .public)")
                return false
            }
        }
    }

    public func loadSnapshotData(at path: String, for reviewID: UUID) -> Data? {
        state.withLock { _ in
            guard let folder = artifactFolder(for: reviewID) else { return nil }
            let expectedParent = folder.resolvingSymlinksInPath().standardizedFileURL.path
            let fileURL = URL(fileURLWithPath: path)
            let resolved = fileURL.resolvingSymlinksInPath().standardizedFileURL
            guard resolved.deletingLastPathComponent().path == expectedParent else { return nil }
            return Self.readRegularFileNoFollow(at: resolved.path)
        }
    }

    public func loadSnapshotData(at path: String) -> Data? {
        state.withLock { _ in
            guard let directory else { return nil }
            let root = directory.appendingPathComponent("artifacts").resolvingSymlinksInPath().standardizedFileURL.path
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
            let parent = resolved.deletingLastPathComponent()
            guard UUID(uuidString: parent.lastPathComponent) != nil,
                  parent.deletingLastPathComponent().path == root else { return nil }
            return Self.readRegularFileNoFollow(at: resolved.path)
        }
    }

    public func recordCompletion(
        _ result: ReviewResult, state receiptState: ReviewReceiptState = .completed, for reviewID: UUID
    ) -> ReviewJournalEntry? {
        withTransaction { state in
            guard var entry = state.entries[reviewID] else { return nil }
            guard entry.state == .pending else { return entry }
            let now = Date()
            entry.state = result.decision == .timedOut ? .expired : receiptState
            entry.completedAt = now
            entry.updatedAt = now
            entry.result = result
            if entry.state != .expired || entry.parkedDraft?.hasDraftOrNotes != true {
                entry.parkedDraft = nil
            }
            var entries = state.entries
            entries[reviewID] = entry
            guard commit(entries, to: &state) else { return nil }
            if entry.parkedDraft == nil, let folder = artifactFolder(for: reviewID) { Self.remove(folder) }
            return entry
        }
    }

    public func updateCompletion(_ result: ReviewResult, for reviewID: UUID) -> ReviewJournalEntry? {
        withTransaction { state in
            guard var entry = state.entries[reviewID], entry.state != .pending else { return nil }
            entry.result = result
            entry.updatedAt = Date()
            var entries = state.entries
            entries[reviewID] = entry
            guard commit(entries, to: &state) else { return nil }
            return entry
        }
    }

    public func discardExpiredDraft(for reviewID: UUID) {
        withTransaction { state in
            guard var entry = state.entries[reviewID], entry.state == .expired, entry.parkedDraft != nil else { return }
            entry.parkedDraft = nil
            entry.updatedAt = Date()
            var entries = state.entries
            entries[reviewID] = entry
            if commit(entries, to: &state), let folder = artifactFolder(for: reviewID) { Self.remove(folder) }
        }
    }

    public func pruneOldCompleted(keepingMostRecent limit: Int = 200) {
        withTransaction { state in
            let pruned = state.entries.values.filter { $0.state != .pending }.sorted { lhs, rhs in
                let left = lhs.completedAt ?? lhs.updatedAt
                let right = rhs.completedAt ?? rhs.updatedAt
                return left == right ? Self.precedes(rhs, lhs) : left > right
            }.dropFirst(max(0, limit))
            guard !pruned.isEmpty else { return }
            var entries = state.entries
            for entry in pruned { entries.removeValue(forKey: entry.reviewID) }
            guard commit(entries, to: &state) else { return }
            for entry in pruned {
                if let key = entry.idempotencyKey { state.reviewIDsByKey.removeValue(forKey: key) }
                if let folder = artifactFolder(for: entry.reviewID) { Self.remove(folder) }
            }
        }
    }

    private func withTransaction<T: Sendable>(_ body: @Sendable (inout State) -> T) -> T {
        guard let directory else { return state.withLock(body) }
        return Self.withFileLock(in: directory) {
            state.withLock { state in
                Self.loadFromDisk(into: &state, directory: directory)
                return body(&state)
            }
        }
    }

    private func withReadReload<T: Sendable>(_ body: @Sendable (State) -> T) -> T {
        guard let directory else { return state.withLock { body($0) } }
        return Self.withFileLock(in: directory) {
            state.withLock { state in
                Self.loadFromDisk(into: &state, directory: directory)
                return body(state)
            }
        }
    }

    private static func withFileLock<T>(in directory: URL, _ body: () -> T) -> T {
        let key = directory.standardizedFileURL.path
        let inProcessLock = processLocks.withLock { locks -> NSLock in
            if let existing = locks[key] { return existing }
            let created = NSLock()
            locks[key] = created
            return created
        }
        inProcessLock.lock()
        defer { inProcessLock.unlock() }
        try? createPrivateDirectory(directory)
        let lockPath = directory.appendingPathComponent(".review-journal.lock").path
        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR, 0o600)
        if fd >= 0 {
            var lock = Darwin.flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
            _ = Darwin.fcntl(fd, F_SETLKW, &lock)
            defer {
                lock.l_type = Int16(F_UNLCK)
                _ = Darwin.fcntl(fd, F_SETLK, &lock)
                _ = Darwin.close(fd)
            }
            return body()
        }
        return body()
    }

    private static func loadFromDisk(into state: inout State, directory: URL) {
        let file = directory.appendingPathComponent("review-journal.json")
        do {
            let data = try Data(contentsOf: file)
            let entries = try JSONDecoder().decode([ReviewJournalEntry].self, from: data)
            state.entries.removeAll(keepingCapacity: true)
            state.reviewIDsByKey.removeAll(keepingCapacity: true)
            for entry in entries.sorted(by: Self.precedes) {
                state.entries[entry.reviewID] = entry
                if let key = Self.normalizedKey(entry.idempotencyKey) {
                    state.reviewIDsByKey[key] = entry.reviewID
                }
            }
            state.readable = true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            state.readable = true
        } catch {
            // Check POSIX ENOENT or ENOTDIR (if directory was replaced by a file)
            let ns = error as NSError
            if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT) {
                state.readable = true
            } else if ns.domain == NSCocoaErrorDomain && ns.code == CocoaError.fileReadNoSuchFile.rawValue {
                state.readable = true
            } else {
                state.readable = false
                Self.logger.error("Cannot read review journal: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private static func sweepOrphans(in directory: URL, entries: [UUID: ReviewJournalEntry]) {
        let fm = FileManager.default
        if let items = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for item in items where item.lastPathComponent.hasPrefix("review-journal.json.tmp.") {
                remove(item)
            }
        }
        let artifactsRoot = directory.appendingPathComponent("artifacts")
        if let folders = try? fm.contentsOfDirectory(at: artifactsRoot, includingPropertiesForKeys: nil) {
            for folder in folders {
                guard let id = UUID(uuidString: folder.lastPathComponent),
                      let entry = entries[id], entry.parkedDraft != nil else {
                    remove(folder)
                    continue
                }
                let referenced = Set(entry.parkedDraft?.snapshotArtifactPaths.values.map {
                    URL(fileURLWithPath: $0).lastPathComponent
                } ?? [])
                if let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                    for file in files where !referenced.contains(file.lastPathComponent) {
                        remove(file)
                    }
                }
            }
        }
    }

    private static func readRegularFileNoFollow(at path: String) -> Data? {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        return try? handle.readToEnd()
    }

    private func commit(_ entries: [UUID: ReviewJournalEntry], to state: inout State) -> Bool {
        guard state.readable else { return false }
        do {
            if let directory, let journalFile {
                try Self.createPrivateDirectory(directory)
                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                try Self.atomicWrite(encoder.encode(entries.values.sorted(by: Self.precedes)), to: journalFile)
            }
            state.entries = entries
            return true
        } catch {
            Self.logger.error("Cannot commit review journal: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func artifactFolder(for reviewID: UUID) -> URL? {
        directory?.appendingPathComponent("artifacts").appendingPathComponent(reviewID.uuidString)
    }

    private static func normalizedKey(_ key: String?) -> String? {
        guard let key = key?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { return nil }
        return key
    }

    private static func precedes(_ lhs: ReviewJournalEntry, _ rhs: ReviewJournalEntry) -> Bool {
        lhs.createdAt == rhs.createdAt ? lhs.reviewID.uuidString < rhs.reviewID.uuidString : lhs.createdAt < rhs.createdAt
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func createPrivateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        _ = Darwin.chmod(url.path, 0o700)
    }

    private static func atomicWrite(_ data: Data, to file: URL) throws {
        let temporary = file.appendingPathExtension("tmp.\(UUID().uuidString)")
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { remove(temporary) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard Darwin.rename(temporary.path, file.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        // Sync the directory entry after the commit point.
        let parent = Darwin.open(file.deletingLastPathComponent().path, O_RDONLY)
        if parent >= 0 {
            _ = Darwin.fsync(parent)
            _ = Darwin.close(parent)
        }
    }

    private static func remove(_ file: URL) {
        try? FileManager.default.removeItem(at: file)
    }
}
