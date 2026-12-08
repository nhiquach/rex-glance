import Darwin
import Foundation
import GlanceCore
import os

public struct RemoteForwardKey: Hashable, Sendable, Codable {
    public var server: String
    public var remoteHost: String
    public var remotePort: Int

    public init(server: String, remoteHost: String, remotePort: Int) {
        self.server = server
        self.remoteHost = remoteHost
        self.remotePort = remotePort
    }

    public var displayLabel: String {
        "\(server) → \(remoteHost):\(remotePort)"
    }
}

public struct ForwardedEndpoint: Sendable, Equatable {
    public var key: RemoteForwardKey
    public var localPort: Int
    public var forwardedBaseURL: URL
    public var sessionID: String?

    public init(key: RemoteForwardKey, localPort: Int, forwardedBaseURL: URL, sessionID: String? = nil) {
        self.key = key
        self.localPort = localPort
        self.forwardedBaseURL = forwardedBaseURL
        self.sessionID = sessionID
    }

    public var statusLabel: String {
        "\(key.server) 127.0.0.1:\(localPort) → \(key.remoteHost):\(key.remotePort)"
    }
}

public protocol ForwardProcessHandle: AnyObject, Sendable {
    var localPort: Int { get }
    var isRunning: Bool { get }
    func terminate()
}

public protocol ForwardProcessBackend: Sendable {
    func startForward(
        key: RemoteForwardKey,
        scheme: String,
        sessionID: String?
    ) async throws -> any ForwardProcessHandle
}

public struct RexForwardBackend: ForwardProcessBackend {
    private let locateExecutable: @Sendable () -> String?

    public init() {
        self.init(locateExecutable: RexCLI.locate)
    }

    package init(locateExecutable: @escaping @Sendable () -> String?) {
        self.locateExecutable = locateExecutable
    }

    public static func forwardArguments(key: RemoteForwardKey, scheme: String, sessionID: String?) -> [String] {
        var arguments = ["-S", key.server, "forward", "open", "--url-only", "-b", "127.0.0.1", "-p", "0"]
        if let sessionID, !sessionID.isEmpty { arguments += ["-s", sessionID] }
        let host = key.remoteHost == "0.0.0.0" ? "127.0.0.1" : key.remoteHost
        let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return arguments + ["\(scheme)://\(formattedHost):\(key.remotePort)"]
    }

    public static func parseBoundPort(from line: String) -> Int? {
        let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = GlanceURLParser.validatedWebURL(line),
              let host = url.host(percentEncoded: false),
              GlanceURLParser.isLoopbackHost(host),
              let port = url.port, (1...65535).contains(port) else { return nil }
        return port
    }

    public func startForward(
        key: RemoteForwardKey, scheme: String, sessionID: String?
    ) async throws -> any ForwardProcessHandle {
        try await startForward(key: key, scheme: scheme, sessionID: sessionID, registry: nil)
    }

    fileprivate func startForward(
        key: RemoteForwardKey, scheme: String, sessionID: String?, registry: ForwardHandleRegistry?
    ) async throws -> any ForwardProcessHandle {
        try Task.checkCancellation()
        guard let executable = locateExecutable() else { throw TransportError.rexNotFound }
        let session = sessionID.flatMap { $0.isEmpty ? nil : $0 }
        let deadline = ContinuousClock.now + .seconds(10)
        do {
            return try await launch(
                executable, key: key, scheme: scheme, sessionID: session, registry: registry, deadline: deadline
            )
        } catch let error as StartupError where error.exitCode == 3 && session != nil {
            do {
                return try await launch(
                    executable, key: key, scheme: scheme, sessionID: nil, registry: registry, deadline: deadline
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw TransportError.forwardFailed(server: key.server, remotePort: key.remotePort, detail: error.localizedDescription)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw TransportError.forwardFailed(server: key.server, remotePort: key.remotePort, detail: error.localizedDescription)
        }
    }

    private struct StartupError: LocalizedError {
        var detail: String
        var exitCode: Int32? = nil
        var errorDescription: String? { detail }
    }

    private func launch(
        _ executable: String, key: RemoteForwardKey, scheme: String, sessionID: String?,
        registry: ForwardHandleRegistry?, deadline: ContinuousClock.Instant
    ) async throws -> RexForwardProcess {
        try Task.checkCancellation()
        let child = RexForwardProcess(sessionID: sessionID)
        if let registry, !registry.insert(child) { throw CancellationError() }
        do {
            return try await withTaskCancellationHandler {
                try child.launch(executable, arguments: Self.forwardArguments(key: key, scheme: scheme, sessionID: sessionID))
                while true {
                    try Task.checkCancellation()
                    if registry?.isStopped == true { throw CancellationError() }
                    let output = child.output
                    if let line = output.line, let port = Self.parseBoundPort(from: line) {
                        if child.bind(port: port) { return child }
                    }
                    if let exit = child.exitStatus, output.stdoutClosed, output.stderrClosed {
                        let detail = String(decoding: output.stderr, as: UTF8.self)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        let retryStatus = exit.reason == .exit && output.line.flatMap(Self.parseBoundPort) == nil ? exit.status : nil
                        throw StartupError(
                            detail: detail.isEmpty ? "rex exited with status \(exit.status) before opening a forward." : detail,
                            exitCode: retryStatus
                        )
                    }
                    guard ContinuousClock.now < deadline else {
                        throw StartupError(detail: "Timed out waiting for rex to print the bound URL.")
                    }
                    try await Task.sleep(until: min(deadline, ContinuousClock.now + .milliseconds(10)), clock: .continuous)
                }
            } onCancel: {
                child.terminate()
            }
        } catch {
            child.terminate()
            registry?.remove(child)
            throw error
        }
    }
}

private final class RexForwardProcess: Sendable, ForwardProcessHandle {
    struct Output: Sendable {
        var line: String?
        var stdout = Data()
        var stderr = Data()
        var stdoutClosed = false
        var stderrClosed = false

        mutating func append(_ buffer: ArraySlice<UInt8>, isStderr: Bool) {
            // Keep draining the pipes after startup while bounding captured diagnostics.
            let limit = 16 * 1024
            if isStderr {
                stderr.append(contentsOf: buffer.prefix(limit - stderr.count))
            } else if line == nil {
                if let newline = buffer.firstIndex(of: 0x0A) {
                    if stdout.count + buffer.distance(from: buffer.startIndex, to: newline) < limit {
                        stdout.append(contentsOf: buffer[..<newline])
                        line = String(decoding: stdout, as: UTF8.self)
                    } else {
                        line = ""
                    }
                    stdout.removeAll()
                } else {
                    stdout.append(contentsOf: buffer.prefix(limit - stdout.count))
                }
            }
        }
    }

    private struct State {
        var process: Process?
        var terminated = false
        var localPort = 0
        var readers: [any DispatchSourceRead] = []
    }

    let sessionID: String?
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let capturedOutput = OSAllocatedUnfairLock(initialState: Output())
    private let readQueue = DispatchQueue(label: "glance.rex-forward.output")

    init(sessionID: String?) { self.sessionID = sessionID }

    deinit { terminate() }

    var output: Output { capturedOutput.withLock { $0 } }
    var localPort: Int { state.withLock { $0.localPort } }
    var isRunning: Bool { state.withLock { !$0.terminated && $0.process?.isRunning == true } }

    var exitStatus: (status: Int32, reason: Process.TerminationReason)? {
        state.withLock {
            guard let process = $0.process, !process.isRunning else { return nil }
            return (process.terminationStatus, process.terminationReason)
        }
    }

    func bind(port: Int) -> Bool {
        state.withLock {
            guard !$0.terminated, $0.process?.isRunning == true else { return false }
            $0.localPort = port
            return true
        }
    }

    func launch(_ executable: String, arguments: [String]) throws {
        try state.withLock {
            guard !$0.terminated else { throw CancellationError() }
            let process = Process()
            let stdout = Pipe()
            let stderr = Pipe()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = stdout
            process.standardError = stderr
            try process.run()
            $0.process = process
            $0.readers = [
                read(stdout.fileHandleForReading, isStderr: false),
                read(stderr.fileHandleForReading, isStderr: true)
            ]
        }
    }

    private func read(_ handle: FileHandle, isStderr: Bool) -> any DispatchSourceRead {
        let reader = DispatchSource.makeReadSource(fileDescriptor: handle.fileDescriptor, queue: readQueue)
        reader.setEventHandler { [weak self, weak reader] in
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = Darwin.read(handle.fileDescriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { return }
            if count > 0 {
                let bytes = buffer.prefix(count)
                self?.capturedOutput.withLock { $0.append(bytes, isStderr: isStderr) }
            } else {
                self?.capturedOutput.withLock {
                    if isStderr { $0.stderrClosed = true }
                    else { $0.stdoutClosed = true }
                }
                reader?.cancel()
            }
        }
        reader.setCancelHandler { try? handle.close() }
        reader.activate()
        return reader
    }

    func terminate() {
        let runningProcess: Process? = state.withLock {
            guard !$0.terminated else { return nil }
            $0.terminated = true
            let proc = $0.process
            if let proc, proc.isRunning { proc.terminate() }
            $0.readers.forEach { $0.cancel() }
            $0.readers.removeAll()
            return proc
        }
        if let proc = runningProcess, proc.isRunning {
            let pid = proc.processIdentifier
            readQueue.asyncAfter(deadline: .now() + 1.5) {
                if proc.isRunning, pid > 0 {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
        }
    }
}

private final class ForwardHandleRegistry: Sendable {
    private struct State {
        var handles: [ObjectIdentifier: any ForwardProcessHandle] = [:]
        var stopped = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    var isStopped: Bool { state.withLock { $0.stopped } }

    func insert(_ handle: any ForwardProcessHandle) -> Bool {
        state.withLock {
            guard !$0.stopped else { return false }
            $0.handles[ObjectIdentifier(handle)] = handle
            return true
        }
    }

    func remove(_ handle: any ForwardProcessHandle) {
        state.withLock { $0.handles[ObjectIdentifier(handle)] = nil }
    }

    func terminateAll() {
        state.withLock {
            $0.stopped = true
            for handle in $0.handles.values { handle.terminate() }
            $0.handles.removeAll()
        }
    }
}

/// Manages Mac loopback forwards owned by Rex Glance for remote dev-server web previews.
public actor RemoteForwardManager {
    private struct Entry {
        let handle: any ForwardProcessHandle
        let scheme: String
        let sessionID: String?
        var owners: Set<UUID>
    }

    private struct Waiter {
        let ownerID: UUID
        let cancelled: OSAllocatedUnfairLock<Bool>
        let continuation: CheckedContinuation<Entry, any Error>
    }

    private struct Startup {
        let id: UUID
        let task: Task<Void, Never>
        var retainedOwners: Set<UUID>
        var waiters: [UUID: Waiter]
    }

    private let backend: any ForwardProcessBackend
    private let registry = ForwardHandleRegistry()
    private var entries: [RemoteForwardKey: Entry] = [:]
    // A dead or failed replacement handle can leave existing leases waiting for the next attempt.
    private var inactiveOwners: [RemoteForwardKey: Set<UUID>] = [:]
    private var startups: [RemoteForwardKey: Startup] = [:]

    public init(backend: any ForwardProcessBackend = RexForwardBackend()) {
        self.backend = backend
    }

    public func acquire(for url: URL, target: GlanceTarget, ownerID: UUID) async throws -> WebOriginContext {
        try await forward(for: url, target: target, ownerID: ownerID, reconnect: false)
    }

    public func reconnect(for url: URL, target: GlanceTarget, ownerID: UUID) async throws -> WebOriginContext {
        try await forward(for: url, target: target, ownerID: ownerID, reconnect: true)
    }

    private func forward(
        for url: URL, target: GlanceTarget, ownerID: UUID, reconnect: Bool
    ) async throws -> WebOriginContext {
        try Task.checkCancellation()
        guard !registry.isStopped else { throw CancellationError() }
        guard let server = target.server?.trimmingCharacters(in: .whitespacesAndNewlines),
              let host = url.host(percentEncoded: false),
              let scheme = url.scheme?.lowercased(), let port = GlanceURLParser.effectivePort(for: url),
              WebURLAdapter.requiresRemoteForward(url: url, target: target), (1...65535).contains(port) else {
            throw TransportError.invalidWebURL("A remote forward requires an HTTP or HTTPS loopback URL with a valid port.")
        }
        var normalizedHost = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if normalizedHost == "0.0.0.0" { normalizedHost = "127.0.0.1" }
        let key = RemoteForwardKey(server: server, remoteHost: normalizedHost, remotePort: port)
        let entry: Entry
        if !reconnect, var active = entries[key], active.handle.isRunning {
            active.owners.insert(ownerID)
            entries[key] = active
            entry = active
        } else {
            entry = try await waitForStartup(key: key, scheme: scheme, sessionID: target.sessionID, ownerID: ownerID)
        }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: true)!
        components.host = "127.0.0.1"
        components.port = entry.handle.localPort
        return WebOriginContext(
            originHost: key.server, originalURL: url, forwardedURL: components.url!,
            localPort: entry.handle.localPort, remoteHost: key.remoteHost, remotePort: key.remotePort,
            sessionID: entry.sessionID
        )
    }

    private func waitForStartup(
        key: RemoteForwardKey, scheme: String, sessionID: String?, ownerID: UUID
    ) async throws -> Entry {
        let waiterID = UUID()
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled, !registry.isStopped else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let waiter = Waiter(ownerID: ownerID, cancelled: cancelled, continuation: continuation)
                if startups[key] != nil {
                    startups[key]?.waiters[waiterID] = waiter
                    return
                }
                let previous = entries[key]
                if let previous, !previous.handle.isRunning {
                    entries.removeValue(forKey: key)
                    stop(previous.handle)
                }
                let owners = previous?.owners ?? inactiveOwners.removeValue(forKey: key) ?? []
                let id = UUID()
                let sessionID = sessionID.flatMap { $0.isEmpty ? nil : $0 }
                let task = Task {
                    do {
                        let handle: any ForwardProcessHandle
                        if let rex = backend as? RexForwardBackend {
                            handle = try await rex.startForward(key: key, scheme: scheme, sessionID: sessionID, registry: registry)
                        } else {
                            handle = try await backend.startForward(key: key, scheme: scheme, sessionID: sessionID)
                        }
                        guard handle.isRunning, (1...65535).contains(handle.localPort) else {
                            stop(handle)
                            throw TransportError.forwardFailed(
                                server: key.server, remotePort: key.remotePort, detail: "The forward closed during startup."
                            )
                        }
                        let actualSessionID: String?
                        if let rexHandle = handle as? RexForwardProcess { actualSessionID = rexHandle.sessionID }
                        else { actualSessionID = sessionID }
                        completeStartup(key, id: id, result: .success(
                            Entry(handle: handle, scheme: scheme, sessionID: actualSessionID, owners: [])
                        ))
                    } catch {
                        completeStartup(key, id: id, result: .failure(error))
                    }
                }
                startups[key] = Startup(
                    id: id, task: task, retainedOwners: owners, waiters: [waiterID: waiter]
                )
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
            Task { await self.cancelWaiter(waiterID, key: key) }
        }
    }

    private func completeStartup(_ key: RemoteForwardKey, id: UUID, result: Result<Entry, any Error>) {
        guard let startup = startups[key], startup.id == id else {
            if case let .success(entry) = result { stop(entry.handle) }
            return
        }
        startups[key] = nil
        let waiters = startup.waiters.values.filter { waiter in
            if waiter.cancelled.withLock({ $0 }) {
                waiter.continuation.resume(throwing: CancellationError())
                return false
            }
            return true
        }
        switch result {
        case var .success(entry):
            let previous = entries[key]
            let existingOwners = previous?.owners ?? []
            entry.owners = existingOwners.union(startup.retainedOwners).union(waiters.map(\.ownerID))
            guard !entry.owners.isEmpty, registry.insert(entry.handle) else {
                stop(entry.handle)
                for waiter in waiters { waiter.continuation.resume(throwing: CancellationError()) }
                return
            }
            entries[key] = entry
            if let previous, previous.handle !== entry.handle {
                stop(previous.handle)
            }
            for waiter in waiters { waiter.continuation.resume(returning: entry) }
        case let .failure(error):
            if let existing = entries[key], existing.handle.isRunning {
                // Keep the still-healthy tunnel intact if a replacement attempt fails.
                var preserved = existing
                preserved.owners.formUnion(startup.retainedOwners)
                entries[key] = preserved
            } else if !startup.retainedOwners.isEmpty, !registry.isStopped {
                inactiveOwners[key] = startup.retainedOwners
            }
            for waiter in waiters { waiter.continuation.resume(throwing: error) }
        }
    }

    private func cancelWaiter(_ id: UUID, key: RemoteForwardKey) {
        guard let waiter = startups[key]?.waiters.removeValue(forKey: id) else { return }
        waiter.continuation.resume(throwing: CancellationError())
        cancelUnownedStartup(key)
    }

    private func cancelUnownedStartup(_ key: RemoteForwardKey) {
        guard let startup = startups[key], startup.retainedOwners.isEmpty, startup.waiters.isEmpty else { return }
        startups.removeValue(forKey: key)?.task.cancel()
    }

    private func stop(_ handle: any ForwardProcessHandle) {
        handle.terminate()
        registry.remove(handle)
    }

    public func release(ownerID: UUID) {
        for key in inactiveOwners.keys {
            inactiveOwners[key]?.remove(ownerID)
            if inactiveOwners[key]?.isEmpty == true { inactiveOwners[key] = nil }
        }
        for key in entries.keys {
            entries[key]?.owners.remove(ownerID)
            if entries[key]?.owners.isEmpty == true, let entry = entries.removeValue(forKey: key) {
                stop(entry.handle)
            }
        }
        for key in startups.keys {
            startups[key]?.retainedOwners.remove(ownerID)
            let waiters = startups[key]?.waiters.compactMap { id, waiter in
                waiter.ownerID == ownerID ? id : nil
            } ?? []
            for id in waiters { cancelWaiter(id, key: key) }
            cancelUnownedStartup(key)
        }
    }

    public nonisolated func terminateAllImmediately() {
        registry.terminateAll()
    }

    public func shutdownAll() {
        terminateAllImmediately()
        entries.removeAll()
        inactiveOwners.removeAll()
        let pending = startups
        startups.removeAll()
        for startup in pending.values {
            startup.task.cancel()
            for waiter in startup.waiters.values { waiter.continuation.resume(throwing: CancellationError()) }
        }
    }

    public func activeForwardsSnapshot() -> [ForwardedEndpoint] {
        guard !registry.isStopped else { return [] }
        for (key, entry) in entries where !entry.handle.isRunning {
            entries[key] = nil
            inactiveOwners[key] = entry.owners
            stop(entry.handle)
        }
        return entries.map { key, entry in
            var base = URLComponents()
            base.scheme = entry.scheme
            base.host = "127.0.0.1"
            base.port = entry.handle.localPort
            return ForwardedEndpoint(
                key: key, localPort: entry.handle.localPort, forwardedBaseURL: base.url!, sessionID: entry.sessionID
            )
        }.sorted {
            ($0.key.server, $0.key.remoteHost, $0.key.remotePort) < ($1.key.server, $1.key.remoteHost, $1.key.remotePort)
        }
    }
}
