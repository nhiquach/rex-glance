import Darwin
import Dispatch
import Foundation
import os

public enum UnixSocketError: LocalizedError {
    case pathTooLong(String)
    case systemCall(String, Int32)
    case timedOut
    case incompleteMessage
    case messageTooLarge

    public var errorDescription: String? {
        switch self {
        case let .pathTooLong(path): return "Unix socket path is too long: \(path)"
        case let .systemCall(operation, code): return "\(operation): \(String(cString: strerror(code)))"
        case .timedOut: return "Unix socket operation timed out"
        case .incompleteMessage: return "Socket closed before a complete JSON message arrived"
        case .messageTooLarge: return "Unix socket message exceeds the size limit"
        }
    }
}

public enum UnixSocketClient {
    public static func send(
        _ request: IPCRequest,
        to path: String = GlanceConstants.socketPath,
        timeout: TimeInterval = 2
    ) throws -> IPCResponse {
        let deadline = DispatchTime.now() + max(0, timeout)
        let fd = try SocketIO.open()
        defer { Darwin.close(fd) }
        try SocketIO.connect(fd, to: path, deadline: deadline)
        try SocketIO.write(request, to: fd, deadline: deadline)
        return try SocketIO.read(IPCResponse.self, from: fd, deadline: deadline)
    }
}

public final class UnixSocketServer: Sendable {
    public typealias Handler = @Sendable (IPCRequest) async -> IPCResponse

    private let path: String
    private let handler: Handler
    private let queue = DispatchQueue(label: "com.local.rex-glance.socket-listener")
    private let state = OSAllocatedUnfairLock<DispatchSourceRead?>(initialState: nil)

    public init(path: String = GlanceConstants.socketPath, handler: @escaping Handler) {
        self.path = path
        self.handler = handler
    }

    public func start() throws {
        try state.withLock { listener in
            guard listener == nil else { return }
            try FileManager.default.createDirectory(
                at: URL(fileURLWithPath: path).deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let fd = try SocketIO.open()
            var bound = false
            do {
                try SocketIO.withAddress(path) { address, length in
                    if Darwin.bind(fd, address, length) != 0 {
                        guard errno == EADDRINUSE else { throw SocketIO.error("bind") }
                        try Self.removeStaleSocket(path)
                        guard Darwin.bind(fd, address, length) == 0 else { throw SocketIO.error("bind") }
                    }
                }
                bound = true
                guard chmod(path, S_IRUSR | S_IWUSR) == 0 else { throw SocketIO.error("chmod") }
                guard Darwin.listen(fd, 32) == 0 else { throw SocketIO.error("listen") }
            } catch {
                if bound { unlink(path) }
                Darwin.close(fd)
                throw error
            }

            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [handler] in
                while true {
                    let client = Darwin.accept(fd, nil, nil)
                    if client < 0 {
                        if errno == EINTR { continue }
                        break
                    }
                    DispatchQueue.global(qos: .userInitiated).async {
                        Self.handle(client, handler: handler)
                    }
                }
            }
            source.setCancelHandler { Darwin.close(fd) }
            listener = source
            source.activate()
        }
    }

    public func stop() {
        state.withLock { listener in
            guard let source = listener else { return }
            unlink(path)
            source.cancel()
            listener = nil
        }
    }

    deinit { stop() }

    private static func removeStaleSocket(_ path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return }
            throw SocketIO.error("lstat")
        }
        guard info.st_mode & S_IFMT == S_IFSOCK else {
            throw UnixSocketError.systemCall("bind", EADDRINUSE)
        }

        let probe = try SocketIO.open()
        defer { Darwin.close(probe) }
        do {
            try SocketIO.connect(probe, to: path, deadline: DispatchTime.now() + 0.1)
        } catch UnixSocketError.systemCall(_, let code) where code == ECONNREFUSED || code == ENOENT {
            guard unlink(path) == 0 || errno == ENOENT else { throw SocketIO.error("unlink") }
            return
        }
        throw UnixSocketError.systemCall("bind", EADDRINUSE)
    }

    private static func handle(_ fd: Int32, handler: @escaping Handler) {
        do {
            try SocketIO.configure(fd)
            let request = try SocketIO.read(IPCRequest.self, from: fd, deadline: DispatchTime.now() + 5)
            let connection = ClientConnection(fd: fd)
            let work = Task {
                let response = await handler(request)
                connection.finish(response: response)
            }
            connection.watchDisconnect(canceling: work)
        } catch {
            respond(IPCResponse(ok: false, message: error.localizedDescription), on: fd)
        }
    }

    private final class ClientConnection: Sendable {
        private enum CancelAction {
            case none
            case closeOnly
            case respond(IPCResponse)
        }

        private struct State {
            var closed = false
            var cancelAction: CancelAction = .none
            var monitor: DispatchSourceRead?
        }

        private let fd: Int32
        private let state = OSAllocatedUnfairLock<State>(initialState: State())

        init(fd: Int32) {
            self.fd = fd
        }

        func watchDisconnect(canceling task: Task<Void, Never>) {
            let monitorQueue = DispatchQueue.global(qos: .utility)
            state.withLock { state in
                guard !state.closed, state.monitor == nil else { return }
                let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: monitorQueue)
                source.setEventHandler { [weak self] in
                    guard let self else { return }
                    let alreadyClosed = self.state.withLock { $0.closed }
                    guard !alreadyClosed else { return }
                    var probe: UInt8 = 0
                    let count = Darwin.recv(self.fd, &probe, 1, MSG_PEEK)
                    if count == 0 || (count < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                        task.cancel()
                        self.closeWithoutResponse()
                    }
                }
                source.setCancelHandler { [fd, state = self.state] in
                    let action = state.withLock { state -> CancelAction in
                        let pending = state.cancelAction
                        state.cancelAction = .none
                        return pending
                    }
                    switch action {
                    case .none:
                        break
                    case .closeOnly:
                        Darwin.close(fd)
                    case .respond(let response):
                        DispatchQueue.global(qos: .userInitiated).async {
                            UnixSocketServer.respond(response, on: fd)
                        }
                    }
                }
                state.monitor = source
                source.activate()
            }
        }

        func finish(response: IPCResponse) {
            let outcome: (didClose: Bool, monitor: DispatchSourceRead?) = state.withLock { state in
                guard !state.closed else { return (false, nil) }
                state.closed = true
                if let active = state.monitor {
                    state.cancelAction = .respond(response)
                    state.monitor = nil
                    return (true, active)
                }
                return (true, nil)
            }
            guard outcome.didClose else { return }
            if let monitor = outcome.monitor {
                monitor.cancel()
            } else {
                DispatchQueue.global(qos: .userInitiated).async { [fd] in
                    UnixSocketServer.respond(response, on: fd)
                }
            }
        }

        private func closeWithoutResponse() {
            let monitor: DispatchSourceRead? = state.withLock { state in
                guard !state.closed else { return nil }
                state.closed = true
                let active = state.monitor
                if active != nil {
                    state.cancelAction = .closeOnly
                    state.monitor = nil
                }
                return active
            }
            if let monitor {
                monitor.cancel()
            }
        }
    }

    private static func respond(_ response: IPCResponse, on fd: Int32) {
        defer { Darwin.close(fd) }
        try? SocketIO.write(response, to: fd, deadline: DispatchTime.now() + 5)
    }
}

private enum SocketIO {
    static let messageLimit = 1024 * 1024

    static func error(_ operation: String) -> UnixSocketError {
        .systemCall(operation, errno)
    }

    static func open() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw error("socket") }
        do {
            try configure(fd)
            return fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    static func configure(_ fd: Int32) throws {
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) != -1 else { throw error("fcntl FD_CLOEXEC") }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw error("fcntl O_NONBLOCK") }
        var enabled: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw error("setsockopt SO_NOSIGPIPE")
        }
    }

    static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> T) throws -> T {
        var address = sockaddr_un()
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path), !path.utf8.contains(0) else {
            throw UnixSocketError.pathTooLong(path)
        }
        address.sun_family = sa_family_t(AF_UNIX)
        let length = MemoryLayout<sockaddr_un>.offset(of: \.sun_path)! + bytes.count
        address.sun_len = UInt8(length)
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            bytes.withUnsafeBytes { destination.copyBytes(from: $0) }
        }
        return try withUnsafePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { try body($0, socklen_t(length)) }
        }
    }

    static func connect(_ fd: Int32, to path: String, deadline: DispatchTime) throws {
        try withAddress(path) { address, length in
            if Darwin.connect(fd, address, length) == 0 { return }
            guard errno == EINPROGRESS || errno == EINTR else { throw error("connect") }
            try wait(fd, events: Int16(POLLOUT), deadline: deadline)
            var code: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &size) == 0 else { throw error("getsockopt") }
            guard code == 0 else { throw UnixSocketError.systemCall("connect", code) }
        }
    }

    static func read<T: Decodable>(_ type: T.Type, from fd: Int32, deadline: DispatchTime) throws -> T {
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            try wait(fd, events: Int16(POLLIN), deadline: deadline)
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count == 0 { throw UnixSocketError.incompleteMessage }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw error("read")
            }
            let bytes = buffer.prefix(count)
            let newline = bytes.firstIndex(of: 10)
            let frame = bytes.prefix(upTo: newline ?? bytes.endIndex)
            guard received.count + frame.count <= messageLimit else { throw UnixSocketError.messageTooLarge }
            received.append(contentsOf: frame)
            if newline != nil { return try JSONDecoder().decode(type, from: received) }
        }
    }

    static func write<T: Encodable>(_ value: T, to fd: Int32, deadline: DispatchTime) throws {
        var data = try JSONEncoder().encode(value)
        guard data.count <= messageLimit else { throw UnixSocketError.messageTooLarge }
        data.append(10)
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                try wait(fd, events: Int16(POLLOUT), deadline: deadline)
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 {
                    if errno == EINTR || errno == EAGAIN { continue }
                    throw error("write")
                }
                guard count > 0 else { throw UnixSocketError.incompleteMessage }
                offset += count
            }
        }
    }

    private static func wait(_ fd: Int32, events: Int16, deadline: DispatchTime) throws {
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard deadline.uptimeNanoseconds > now else { throw UnixSocketError.timedOut }
            let remaining = deadline.uptimeNanoseconds - now
            let milliseconds = Int32(clamping: (remaining - 1) / 1_000_000 + 1)
            var pollFD = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&pollFD, 1, milliseconds)
            if result > 0 { return }
            if result == 0 || errno == EINTR { continue }
            throw error("poll")
        }
    }
}
