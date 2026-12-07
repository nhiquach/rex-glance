import CoreGraphics
import Foundation
import GlanceCore

public struct DOMSnapshotIndex: Sendable, Equatable {
    public let elements: [DOMElementInfo]
    public let viewportPixelSize: CGSize
    private let coveredBy: [Int: Set<Int>]

    public init(elements: [DOMElementInfo], viewportPixelSize: CGSize) {
        self.elements = elements
        self.viewportPixelSize = viewportPixelSize
        self.coveredBy = [:]
    }

    init(elements: [DOMElementInfo], viewportPixelSize: CGSize, coveredBy: [Int: Set<Int>]) {
        self.elements = elements
        self.viewportPixelSize = viewportPixelSize
        self.coveredBy = coveredBy
    }

    public static func parse(jsonData: Data, scaleX: Double, scaleY: Double) -> DOMSnapshotIndex {
        guard let capture = try? JSONDecoder().decode(Capture.self, from: jsonData),
              let index = capture.index(scaleX: scaleX, scaleY: scaleY) else {
            return DOMSnapshotIndex(elements: [], viewportPixelSize: .zero)
        }
        return index
    }

    static func parse(jsonData: Data, pixelSize: CGSize) -> DOMSnapshotIndex? {
        guard let capture = try? JSONDecoder().decode(Capture.self, from: jsonData) else { return nil }
        return capture.index(scaleX: Double(pixelSize.width) / capture.viewportWidth,
                             scaleY: Double(pixelSize.height) / capture.viewportHeight)
    }

    public func element(for anchor: SteeringAnchor) -> DOMElementInfo? {
        let viewport = CGRect(origin: .zero, size: viewportPixelSize)
        let isPin: Bool
        let score: (CGRect) -> Double?
        switch anchor {
        case let .imagePin(x, y):
            isPin = true
            let point = CGPoint(x: x, y: y)
            guard viewport.contains(point) else { return nil }
            score = { rect in
                rect.contains(point) ? -(rect.width * rect.height) : nil
            }
        case let .imageBox(x, y, width, height):
            isPin = false
            guard width > 0, height > 0 else { return nil }
            let box = CGRect(x: x, y: y, width: width, height: height).intersection(viewport)
            guard !box.isEmpty else { return nil }
            let boxArea = box.width * box.height
            score = { rect in
                let visibleRect = rect.intersection(viewport)
                let overlap = visibleRect.intersection(box)
                guard !overlap.isEmpty else { return nil }
                let overlapArea = overlap.width * overlap.height
                return overlapArea / (boxArea + visibleRect.width * visibleRect.height - overlapArea)
            }
        default:
            return nil
        }

        var hits: [(index: Int, element: DOMElementInfo, score: Double, priority: Bool)] = []
        for (index, element) in elements.enumerated() {
            guard let rect = element.rect, rect.width > 0, rect.height > 0 else { continue }
            let bounds = CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
            guard let candidateScore = score(bounds) else { continue }
            let priority = element.role?.isEmpty == false || Self.interactiveTags.contains(element.tag.lowercased())
            hits.append((index, element, candidateScore, priority))
        }
        guard !hits.isEmpty else { return nil }

        let activeHits: [(index: Int, element: DOMElementInfo, score: Double, priority: Bool)]
        if isPin, !coveredBy.isEmpty {
            let hittingIndices = Set(hits.map(\.index))
            let unoccluded = hits.filter { hit in
                guard let covers = coveredBy[hit.index] else { return true }
                return covers.isDisjoint(with: hittingIndices)
            }
            activeHits = unoccluded.isEmpty ? hits : unoccluded
        } else {
            activeHits = hits
        }

        var best: DOMElementInfo?
        var bestScore = -Double.infinity
        var bestPriority = false
        for hit in activeHits {
            // Entries are in document order. On an otherwise equal hit, use the later entry.
            if hit.score > bestScore || (hit.score == bestScore && (hit.priority || !bestPriority)) {
                best = hit.element
                bestScore = hit.score
                bestPriority = hit.priority
            }
        }
        return best
    }

    private static let interactiveTags: Set<String> = ["a", "button", "input", "select", "textarea"]

    private struct Capture: Decodable {
        let viewportWidth: Double
        let viewportHeight: Double
        let elements: [Entry]

        func index(scaleX: Double, scaleY: Double) -> DOMSnapshotIndex? {
            guard scaleX > 0, scaleY > 0,
                  let width = Int(exactly: (viewportWidth * scaleX).rounded()), width > 0,
                  let height = Int(exactly: (viewportHeight * scaleY).rounded()), height > 0 else { return nil }
            var scaledElements: [DOMElementInfo] = []
            var oldToNewIndex: [Int: Int] = [:]
            var rawCovers: [(newIndex: Int, rawCoveredBy: [Int])] = []
            for (oldIndex, entry) in elements.enumerated() {
                guard let scaled = entry.scaled(scaleX: scaleX, scaleY: scaleY) else { continue }
                let newIndex = scaledElements.count
                oldToNewIndex[oldIndex] = newIndex
                scaledElements.append(scaled)
                if let covers = entry.coveredBy, !covers.isEmpty {
                    rawCovers.append((newIndex, covers))
                }
            }
            var mappedCovers: [Int: Set<Int>] = [:]
            for (newIndex, covers) in rawCovers {
                let mapped = Set(covers.compactMap { oldToNewIndex[$0] })
                if !mapped.isEmpty { mappedCovers[newIndex] = mapped }
            }
            return DOMSnapshotIndex(
                elements: scaledElements,
                viewportPixelSize: CGSize(width: width, height: height),
                coveredBy: mappedCovers
            )
        }
    }

    private struct Entry: Decodable {
        let tag: String
        let selector: String
        let role: String?
        let label: String?
        let text: String?
        let rect: Rect
        let coveredBy: [Int]?

        struct Rect: Decodable {
            let x: Double
            let y: Double
            let width: Double
            let height: Double
        }

        func scaled(scaleX: Double, scaleY: Double) -> DOMElementInfo? {
            guard let x = Int(exactly: (rect.x * scaleX).rounded()),
                  let y = Int(exactly: (rect.y * scaleY).rounded()),
                  let width = Int(exactly: (rect.width * scaleX).rounded()), width > 0,
                  let height = Int(exactly: (rect.height * scaleY).rounded()), height > 0 else { return nil }
            return DOMElementInfo(
                tag: Self.clean(tag, limit: 32) ?? "",
                selector: Self.clean(selector, limit: 140, collapseWhitespace: false) ?? "",
                role: Self.clean(role, limit: 48),
                label: Self.clean(label, limit: 80),
                text: Self.clean(text, limit: 80),
                rect: DOMRect(x: x, y: y, width: width, height: height)
            )
        }

        private static func clean(_ value: String?, limit: Int, collapseWhitespace: Bool = true) -> String? {
            guard let value else { return nil }
            let scalars = value.unicodeScalars.compactMap { scalar -> Unicode.Scalar? in
                let control = CharacterSet.controlCharacters.contains(scalar)
                if CharacterSet.newlines.contains(scalar) || (control && CharacterSet.whitespaces.contains(scalar)) {
                    return " "
                }
                return control ? nil : scalar
            }
            let cleaned = String(String.UnicodeScalarView(scalars))
            let line = collapseWhitespace ? cleaned.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                : cleaned.trimmingCharacters(in: .whitespaces)
            return line.isEmpty ? nil : String(line.prefix(limit))
        }
    }
}
