import Darwin
import Foundation
import os

public struct ProcessResult: Sendable {
    public let stdout: Data
    public let stderr: Data
    public let exitCode: Int32

    public var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    public var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}

public enum ProcessRunnerError: LocalizedError {
    case timedOut(executable: String)
    case failed(executable: String, exitCode: Int32, stderr: String)

    public var errorDescription: String? {
        switch self {
        case let .timedOut(executable): return "\(executable) timed out"
        case let .failed(executable, exitCode, stderr):
            return "\(executable) exited with status \(exitCode)\(stderr.isEmpty ? "" : ": " + stderr)"
        }
    }
}

public enum ProcessRunner {
    public static func run(
        _ executable: String,
        arguments: [String] = [],
        stdin: Data? = nil,
        timeout: TimeInterval = 10,
        workingDirectory: URL? = nil
    ) async throws -> ProcessResult {
        try Task.checkCancellation()
        let execution = Execution()
        let deadline = DispatchTime.now() + max(0, timeout)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timer = DispatchSource.makeTimerSource()
                timer.schedule(deadline: deadline)
                timer.setEventHandler {
                    execution.stop(with: ProcessRunnerError.timedOut(executable: executable))
                }
                timer.activate()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { timer.cancel() }
                    continuation.resume(with: Result {
                        try execute(
                            executable, arguments: arguments, stdin: stdin,
                            workingDirectory: workingDirectory, execution: execution, deadline: deadline
                        )
                    })
                }
            }
        } onCancel: {
            execution.stop(with: CancellationError())
        }
    }

    static func checked(
        _ executable: String, arguments: [String], stdin: Data? = nil,
        timeout: TimeInterval = 10, workingDirectory: URL? = nil
    ) async throws -> ProcessResult {
        let result = try await run(
            executable, arguments: arguments, stdin: stdin,
            timeout: timeout, workingDirectory: workingDirectory
        )
        guard result.exitCode == 0 else {
            throw ProcessRunnerError.failed(
                executable: executable, exitCode: result.exitCode,
                stderr: result.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return result
    }

    static func streamLines(
        _ executable: String, arguments: [String], onLine: @escaping @Sendable (String) -> Void
    ) async throws {
        let execution = Execution()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result {
                        let output = Pipe()
                        let process = Process()
                        process.executableURL = URL(fileURLWithPath: executable)
                        process.arguments = arguments
                        process.standardInput = FileHandle.nullDevice
                        process.standardOutput = output
                        process.standardError = FileHandle.nullDevice
                        try execution.launch(process)
                        defer { try? output.fileHandleForReading.close() }

                        var pending = Data()
                        while true {
                            let bytes = output.fileHandleForReading.availableData
                            guard !bytes.isEmpty else { break }
                            pending.append(bytes)
                            var start = pending.startIndex
                            while let end = pending[start...].firstIndex(of: 0x0A) {
                                onLine(String(decoding: pending[start..<end], as: UTF8.self))
                                start = end + 1
                            }
                            pending.removeSubrange(..<start)
                        }
                        if !pending.isEmpty { onLine(String(decoding: pending, as: UTF8.self)) }
                        process.waitUntilExit()
                        try execution.finish()
                    })
                }
            }
        } onCancel: {
            execution.stop(with: CancellationError())
        }
    }

    private static func execute(
        _ executable: String, arguments: [String], stdin: Data?, workingDirectory: URL?,
        execution: Execution, deadline: DispatchTime
    ) throws -> ProcessResult {
        let files = FileManager.default
        let scratch = files.temporaryDirectory.appendingPathComponent("glance-process-\(UUID())")
        try files.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: scratch) }

        let stdoutURL = scratch.appendingPathComponent("stdout")
        let stderrURL = scratch.appendingPathComponent("stderr")
        try Data().write(to: stdoutURL)
        try Data().write(to: stderrURL)
        let stdout = try FileHandle(forWritingTo: stdoutURL)
        defer { try? stdout.close() }
        let stderr = try FileHandle(forWritingTo: stderrURL)
        defer { try? stderr.close() }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory
        // Files let both output streams drain even when the child is blocked on stdin.
        process.standardOutput = stdout
        process.standardError = stderr

        let input = stdin.map { _ in Pipe() }
        if let input {
            let fd = input.fileHandleForWriting.fileDescriptor
            guard fcntl(fd, F_SETNOSIGPIPE, 1) != -1, fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            process.standardInput = input
        } else {
            process.standardInput = FileHandle.nullDevice
        }

        try execution.launch(process)
        if let input, let stdin {
            let writer = input.fileHandleForWriting
            DispatchQueue.global(qos: .userInitiated).async {
                writeInput(stdin, to: writer, deadline: deadline)
            }
        }
        process.waitUntilExit()
        try execution.finish()
        return try ProcessResult(
            stdout: Data(contentsOf: stdoutURL), stderr: Data(contentsOf: stderrURL),
            exitCode: process.terminationStatus
        )
    }

    private static func writeInput(_ data: Data, to handle: FileHandle, deadline: DispatchTime) {
        defer { try? handle.close() }
        let fd = handle.fileDescriptor
        data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let now = DispatchTime.now().uptimeNanoseconds
                guard deadline.uptimeNanoseconds > now else { return }
                let remaining = deadline.uptimeNanoseconds - now
                var writable = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let milliseconds = Int32(clamping: (remaining - 1) / 1_000_000 + 1)
                let result = poll(&writable, 1, milliseconds)
                if result < 0, errno == EINTR { continue }
                guard result > 0 else { return }
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR || errno == EAGAIN { continue }
                guard count > 0 else { return }
                offset += count
            }
        }
    }

    private final class Execution: Sendable {
        private struct State {
            var pid: pid_t?
            var error: (any Error)?
            var finished = false
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func launch(_ process: Process) throws {
            try state.withLock {
                if let error = $0.error { throw error }
                try process.run()
                $0.pid = process.processIdentifier
            }
        }

        func stop(with error: any Error) {
            state.withLock {
                guard !$0.finished, $0.error == nil else { return }
                $0.error = error
                if let pid = $0.pid {
                    if getpgid(pid) == pid { kill(-pid, SIGKILL) }
                    else { kill(pid, SIGKILL) }
                }
            }
        }

        func finish() throws {
            try state.withLock {
                $0.finished = true
                $0.pid = nil
                if let error = $0.error { throw error }
            }
        }
    }
}

public enum RexCLI {
    public static func locate() -> String? {
        let files = FileManager.default
        let env = ProcessInfo.processInfo.environment
        let path = env["PATH"] ?? ""
        let installPath = "Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
        var candidates: [String] = []
        if let configured = env["REX_BIN"], !configured.isEmpty {
            candidates.append(configured)
        }
        candidates += path.split(separator: ":", omittingEmptySubsequences: false).map {
            URL(fileURLWithPath: $0.isEmpty ? "." : String($0)).appendingPathComponent("rex").path
        }
        candidates += [
            files.homeDirectoryForCurrentUser.appendingPathComponent(installPath).path,
            "/opt/homebrew/bin/rex",
            "/usr/local/bin/rex"
        ]
        return candidates.first(where: files.isExecutableFile(atPath:))
    }

    static func run(_ arguments: [String], server: String? = nil, stdin: Data? = nil) async throws -> ProcessResult {
        guard let executable = locate() else { throw TransportError.rexNotFound }
        let serverArguments = server.map { ["-S", $0] } ?? []
        return try await ProcessRunner.checked(executable, arguments: serverArguments + arguments, stdin: stdin)
    }
}
