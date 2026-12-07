import AppKit

public final class LocalEventMonitorToken {
    private var token: Any?
    private let remover: (Any) -> Void

    public init?(token: Any?, remover: @escaping (Any) -> Void = { NSEvent.removeMonitor($0) }) {
        guard let token else { return nil }
        self.token = token
        self.remover = remover
    }

    public func invalidate() {
        guard let token else { return }
        self.token = nil
        remover(token)
    }

    deinit {
        invalidate()
    }
}
