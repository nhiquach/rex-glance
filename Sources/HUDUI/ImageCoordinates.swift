import CoreGraphics
import GlanceCore

/// Converts top-left view coordinates to top-left natural image pixel coordinates.
public struct ImageCoordinates: Sendable {
    public let bounds: CGRect
    public let pixelWidth: Int
    public let pixelHeight: Int

    public init(bounds: CGRect, pixelWidth: Int, pixelHeight: Int) {
        self.bounds = bounds
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    static func fittedScale(pixelSize: CGSize, available: CGSize, zoom: CGFloat) -> CGFloat {
        min(available.width / pixelSize.width, available.height / pixelSize.height, 1) * zoom
    }

    func viewRect(for anchor: SteeringAnchor) -> CGRect {
        let scaleX = bounds.width / CGFloat(pixelWidth)
        let scaleY = bounds.height / CGFloat(pixelHeight)
        switch anchor {
        case let .imagePin(x, y):
            return CGRect(x: bounds.minX + CGFloat(x) * scaleX, y: bounds.minY + CGFloat(y) * scaleY,
                          width: 0, height: 0)
        case let .imageBox(x, y, width, height):
            return CGRect(x: bounds.minX + CGFloat(x) * scaleX, y: bounds.minY + CGFloat(y) * scaleY,
                          width: CGFloat(width) * scaleX, height: CGFloat(height) * scaleY)
        default:
            return .zero
        }
    }

    public func pin(at point: CGPoint) -> SteeringAnchor? {
        guard let point = pixelPoint(point, allowFarEdge: false) else { return nil }
        return .imagePin(x: point.x, y: point.y)
    }

    public func box(from start: CGPoint, to end: CGPoint) -> SteeringAnchor? {
        let clipped = CGPoint(x: min(max(end.x, bounds.minX), bounds.maxX),
                              y: min(max(end.y, bounds.minY), bounds.maxY))
        guard let a = pixelPoint(start, allowFarEdge: true),
              let b = pixelPoint(clipped, allowFarEdge: true) else { return nil }
        let width = abs(a.x - b.x)
        let height = abs(a.y - b.y)
        guard width > 0, height > 0 else { return pin(at: start) }
        return .imageBox(x: min(a.x, b.x), y: min(a.y, b.y), width: width, height: height)
    }

    private func pixelPoint(_ point: CGPoint, allowFarEdge: Bool) -> (x: Int, y: Int)? {
        guard bounds.width > 0, bounds.height > 0, pixelWidth > 0, pixelHeight > 0,
              bounds.width.isFinite, bounds.height.isFinite, bounds.minX.isFinite, bounds.minY.isFinite,
              point.x >= bounds.minX, point.x <= bounds.maxX,
              point.y >= bounds.minY, point.y <= bounds.maxY else { return nil }
        func pixel(_ fraction: CGFloat, count: Int) -> Int {
            let index = (fraction * CGFloat(count)).rounded(.down)
            let last = count - (allowFarEdge ? 0 : 1)
            return index >= CGFloat(last) ? last : Int(index)
        }
        return (pixel((point.x - bounds.minX) / bounds.width, count: pixelWidth),
                pixel((point.y - bounds.minY) / bounds.height, count: pixelHeight))
    }
}
