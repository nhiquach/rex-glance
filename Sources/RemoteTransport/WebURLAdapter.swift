import Foundation
import GlanceCore

public struct WebURLAdapter: RemoteSource {
    public let kind: TransportKind = .local
    private static let invalidURL = TransportError.invalidWebURL("Web preview requires an HTTP or HTTPS URL with a host.")

    public init() {}

    public func canHandle(target: GlanceTarget) -> Bool {
        target.mode == .web || target.path.map(GlanceURLParser.hasWebScheme) == true
    }

    public static func validatedURL(for target: GlanceTarget) throws -> URL? {
        guard Self().canHandle(target: target) else { return nil }
        guard let path = target.path, let url = GlanceURLParser.validatedWebURL(path) else {
            throw invalidURL
        }
        guard target.diffBaseRef == nil else {
            throw TransportError.invalidWebURL("--base cannot be combined with a web URL.")
        }
        guard target.compareBeforePath == nil else {
            throw TransportError.invalidWebURL("--compare cannot be combined with a web URL.")
        }
        return url
    }

    public static func requiresRemoteForward(url: URL, target: GlanceTarget) -> Bool {
        GlanceURLParser.isRemoteServer(target.server) &&
            url.host(percentEncoded: false).map(GlanceURLParser.isLoopbackHost) == true &&
            GlanceURLParser.effectivePort(for: url) != nil
    }

    public func fetch(target: GlanceTarget) async throws -> LoadedDocument {
        let started = DispatchTime.now()
        try Task.checkCancellation()
        guard let url = try Self.validatedURL(for: target) else {
            throw Self.invalidURL
        }
        var normalized = target
        normalized.path = url.absoluteString
        normalized.mode = .web
        normalized.literalPath = true
        return LoadedDocument(
            target: normalized, displayPath: url.absoluteString, resolvedPath: url.absoluteString,
            kind: .webURL(url), transportUsed: kind,
            fetchDurationMs: Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
        )
    }
}
