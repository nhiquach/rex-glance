import Foundation
import GlanceCore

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

/// Manages Mac loopback `-L` forwards owned by Rex Glance for remote dev-server web previews.
/// Phase 0 stub; Worker 1 implements the full lifecycle, reuse, reconnect, and Rex backend.
public actor RemoteForwardManager: Sendable {
    public init() {}

    public init(backend: any ForwardProcessBackend) {
        _ = backend
    }

    public func acquire(
        for url: URL,
        target: GlanceTarget,
        ownerID: UUID
    ) async throws -> WebOriginContext {
        let server = target.server ?? "remote"
        let port = GlanceURLParser.effectivePort(for: url) ?? 80
        throw TransportError.forwardFailed(server: server, remotePort: port, detail: "Forward manager not implemented yet")
    }

    public func reconnect(
        for url: URL,
        target: GlanceTarget,
        ownerID: UUID
    ) async throws -> WebOriginContext {
        try await acquire(for: url, target: target, ownerID: ownerID)
    }

    public func release(ownerID: UUID) {}

    public func shutdownAll() {}

    public func activeForwardsSnapshot() -> [ForwardedEndpoint] {
        []
    }
}
