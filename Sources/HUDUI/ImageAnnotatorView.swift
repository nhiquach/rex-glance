import AppKit
import GlanceCore
import SwiftUI

struct ImageAnnotatorView: View {
    let session: HUDSession
    let data: Data?
    let beforeData: Data?
    @State private var asset: Asset?
    @State private var beforeAsset: Asset?
    @State private var didDecodeBefore = false
    @State private var drag: CGRect?
    @State private var didDecode = false

    private static let composerID = "glanceImageComposer"
    private static let swipeSpace = "glanceImageSwipe"
    private static let comparisonSpacing: CGFloat = 12

    private struct Asset {
        let image: NSImage
        let width: Int
        let height: Int
        var pixelSize: CGSize { CGSize(width: width, height: height) }

        func size(at scale: CGFloat) -> CGSize {
            CGSize(width: CGFloat(width) * scale, height: CGFloat(height) * scale)
        }

        init?(_ data: Data?) {
            guard let data, let image = NSImage(data: data), image.isValid else { return nil }
            let size = image.size
            guard size.width > 0, size.height > 0,
                  size.width < CGFloat(Int.max), size.height < CGFloat(Int.max) else { return nil }
            let bitmap = image.representations.compactMap { $0 as? NSBitmapImageRep }.max { a, b in
                max(a.pixelsWide, a.pixelsHigh) < max(b.pixelsWide, b.pixelsHigh)
            }
            self.image = image
            width = bitmap?.pixelsWide ?? Int(size.width.rounded())
            height = bitmap?.pixelsHigh ?? Int(size.height.rounded())
            guard width > 0, height > 0 else { return nil }
        }
    }

    var body: some View {
        Group {
            if let asset {
                VStack(spacing: 0) {
                    if beforeData != nil {
                        comparisonToolbar
                    }
                    GeometryReader { geometry in
                        ScrollViewReader { proxy in
                            ScrollView([.horizontal, .vertical]) {
                                preview(asset, viewport: geometry.size)
                                    .frame(minWidth: geometry.size.width, minHeight: geometry.size.height)
                            }
                            .defaultScrollAnchor(.center, for: .initialOffset)
                            .defaultScrollAnchor(.center, for: .alignment)
                            .onChange(of: session.queue.draft?.id) {
                                if session.queue.draft != nil, session.imageSelection != nil {
                                    proxy.scrollTo(Self.composerID)
                                }
                            }
                        }
                        .overlay(alignment: .bottomTrailing) { zoomControls }
                    }
                }
            } else if didDecode {
                HUDStatusView(icon: "photo", title: "Image preview unavailable",
                              detail: data.map { ByteCountFormatter.string(fromByteCount: Int64($0.count), countStyle: .file) })
            } else {
                HUDStatusView(icon: nil, title: "Preparing image…", detail: nil)
            }
        }
        .task(id: data) {
            asset = Asset(data)
            didDecode = true
        }
        .task(id: beforeData) {
            beforeAsset = Asset(beforeData)
            didDecodeBefore = true
        }
    }

    private var comparisonToolbar: some View {
        HStack(spacing: 10) {
            @Bindable var session = session
            Picker("Image comparison", selection: $session.imageCompareMode) {
                Text("Swipe").tag(ImageCompareMode.swipe)
                Text("Side-by-Side").tag(ImageCompareMode.sideBySide)
                Text("After").tag(ImageCompareMode.afterOnly)
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .labelsHidden()
            .fixedSize()
            .disabled(beforeAsset == nil)
            .help("Cycle comparison modes (M)")
            if didDecodeBefore && beforeAsset == nil {
                Text("Before image unavailable")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
    }

    @ViewBuilder
    private func preview(_ asset: Asset, viewport: CGSize) -> some View {
        let available = CGSize(width: max(1, viewport.width - 32), height: max(1, viewport.height - 52))
        if let beforeAsset, session.imageCompareMode == .sideBySide {
            let panel = CGSize(width: max(1, (available.width - Self.comparisonSpacing) / 2),
                               height: max(1, available.height - 24))
            let largest = CGSize(width: max(asset.width, beforeAsset.width),
                                 height: max(asset.height, beforeAsset.height))
            let scale = ImageCoordinates.fittedScale(pixelSize: largest, available: panel, zoom: session.zoom)
            let beforeSize = beforeAsset.size(at: scale)
            let afterSize = asset.size(at: scale)
            HStack(alignment: .top, spacing: Self.comparisonSpacing) {
                VStack(spacing: 6) {
                    comparisonLabel("Before", path: session.document?.beforeDisplayPath)
                    image(beforeAsset, size: beforeSize)
                }
                .frame(width: max(beforeSize.width, panel.width))
                VStack(spacing: 6) {
                    comparisonLabel("After", path: session.document?.displayPath)
                    canvas(asset, scale: scale, viewport: panel)
                }
                .frame(width: max(afterSize.width, panel.width, 150))
            }
            .padding(16)
        } else {
            let scale = ImageCoordinates.fittedScale(pixelSize: asset.pixelSize, available: available, zoom: session.zoom)
            canvas(asset, scale: scale, viewport: viewport, swipeBefore: session.imageCompareMode == .swipe ? beforeAsset : nil)
                .padding(16)
        }
    }

    private func comparisonLabel(_ role: String, path: String?) -> some View {
        let name = path.map { URL(fileURLWithPath: $0).lastPathComponent }
        return HStack(spacing: 5) {
            Text(role).fontWeight(.semibold)
            if let name, !name.isEmpty {
                Text(verbatim: name).foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .lineLimit(1)
        .truncationMode(.middle)
        .help(path ?? role)
    }

    private func canvas(_ asset: Asset, scale: CGFloat, viewport: CGSize, swipeBefore: Asset? = nil) -> some View {
        let size = asset.size(at: scale)
        let coordinates = ImageCoordinates(bounds: CGRect(origin: .zero, size: size),
                                           pixelWidth: asset.width, pixelHeight: asset.height)
        let anchors = displayedAnchors
        let composerWidth = max(150, min(320, viewport.width - 30))
        let canvasWidth = max(size.width, composerWidth)
        let leading = (canvasWidth - size.width) / 2
        let imageDraft = anchors.first { session.isComposing($0) }
        let needsAnnotationSpace = imageDraft != nil || anchors.contains { !session.notes(matching: $0).isEmpty }
        return ZStack(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                if let swipeBefore {
                    swipeImages(after: asset, before: swipeBefore, size: size, scale: scale)
                } else {
                    image(asset, size: size)
                }
            }
                .frame(width: size.width, height: size.height)
                .contentShape(Rectangle())
                .overlay(alignment: .topLeading) {
                    if let drag {
                        Rectangle().strokeBorder(Color.accentColor, lineWidth: 1.5)
                            .background(Color.accentColor.opacity(0.16))
                            .frame(width: drag.width, height: drag.height)
                            .offset(x: drag.minX, y: drag.minY)
                            .allowsHitTesting(false)
                    }
                }
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard hypot(value.translation.width, value.translation.height) >= 4 else { return }
                        let end = CGPoint(x: min(max(value.location.x, 0), size.width),
                                          y: min(max(value.location.y, 0), size.height))
                        drag = rectangle(from: value.startLocation, to: end)
                    }
                    .onEnded { value in
                        let anchor = hypot(value.translation.width, value.translation.height) >= 4
                            ? coordinates.box(from: value.startLocation, to: value.location)
                            : coordinates.pin(at: value.startLocation)
                        drag = nil
                        if let anchor { session.annotateImage(anchor) }
                    })
                .overlay(alignment: .topLeading) {
                    if swipeBefore != nil { swipeDivider(size: size) }
                }
                .coordinateSpace(name: Self.swipeSpace)
                .offset(x: leading)

            ForEach(Array(anchors.enumerated()), id: \.offset) { index, anchor in
                let mark = coordinates.viewRect(for: anchor).offsetBy(dx: leading, dy: 0)
                let selected = session.imageSelection == anchor
                if case .imageBox = anchor {
                    Rectangle().strokeBorder(selected ? Color.accentColor : .white.opacity(0.85), lineWidth: 1.5)
                        .frame(width: mark.width, height: mark.height)
                        .offset(x: mark.minX, y: mark.minY)
                        .allowsHitTesting(false)
                }
                Button { session.annotateImage(anchor) } label: {
                    Text("\(index + 1)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .frame(width: 20, height: 20)
                        .background(selected ? Color.accentColor : Color.black.opacity(0.78), in: Circle())
                        .overlay { Circle().strokeBorder(.white.opacity(0.8)) }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Annotation \(index + 1)")
                .offset(x: mark.minX - 10, y: mark.minY - 10)

                let notes = session.notes(matching: anchor)
                if !notes.isEmpty || session.isComposing(anchor) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(notes) { note in
                            InlineNoteBadge(note: note) { session.edit(note) }
                        }
                        if session.isComposing(anchor) {
                            InlineSteeringComposer(session: session)
                        }
                    }
                    .frame(width: composerWidth, alignment: .leading)
                    .offset(x: min(max(0, mark.minX), canvasWidth - composerWidth), y: mark.maxY + 13)
                    .zIndex(session.isComposing(anchor) ? 2 : 1)
                    .id(session.isComposing(anchor) ? Self.composerID : "glanceImageNotes-\(index)")
                }
            }
        }
        .frame(width: canvasWidth, height: size.height + (needsAnnotationSpace ? (imageDraft == nil ? 52 : 160) : 0),
               alignment: .topLeading)
    }

    private func image(_ asset: Asset, size: CGSize) -> some View {
        Image(nsImage: asset.image)
            .resizable()
            .interpolation(session.zoom > 2 ? .none : .high)
            .frame(width: size.width, height: size.height)
            .background(.background.opacity(0.35))
    }

    private func swipeImages(after: Asset, before: Asset, size: CGSize, scale: CGFloat) -> some View {
        let split = size.width * session.swipePosition
        return ZStack(alignment: .topLeading) {
            // Keep the screenshots aligned to the same top-left pixel at the same scale.
            Color.clear
                .frame(width: size.width, height: size.height)
                .overlay(alignment: .topLeading) { image(before, size: before.size(at: scale)) }
                .mask(alignment: .leading) { Rectangle().frame(width: split) }
            image(after, size: size)
                .mask(alignment: .trailing) { Rectangle().frame(width: size.width - split) }
        }
        .overlay(alignment: .topLeading) { swipeLabel("Before") }
        .overlay(alignment: .topTrailing) { swipeLabel("After") }
    }

    private func swipeLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(.black.opacity(0.75), in: Capsule())
            .padding(7)
    }

    private func swipeDivider(size: CGSize) -> some View {
        let hitWidth = min(20, size.width)
        return ZStack {
            Rectangle()
                .fill(.white)
                .frame(width: 2)
                .shadow(color: .black.opacity(0.7), radius: 2)
            Image(systemName: "arrow.left.and.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 26, height: 24)
                .background(.black.opacity(0.8), in: Capsule())
        }
        .frame(width: hitWidth, height: size.height)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.swipeSpace))
            .onChanged { session.swipePosition = $0.location.x / size.width })
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Before and after divider")
        .accessibilityValue(Text(session.swipePosition, format: .percent.precision(.fractionLength(0))))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: session.swipePosition += 0.05
            case .decrement: session.swipePosition -= 0.05
            @unknown default: break
            }
        }
        .offset(x: size.width * session.swipePosition - hitWidth / 2)
    }

    private var displayedAnchors: [SteeringAnchor] {
        var anchors = session.imageMarkers
        for note in session.queue.notes where note.path == session.document?.resolvedPath {
            switch note.anchor {
            case .imageBox, .imagePin:
                if !anchors.contains(note.anchor) { anchors.append(note.anchor) }
            default:
                break
            }
        }
        return anchors
    }

    private func rectangle(from a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    private var zoomControls: some View {
        HStack(spacing: 7) {
            Button { session.zoom = max(0.25, session.zoom / 1.25) } label: {
                Image(systemName: "minus").accessibilityLabel("Zoom out")
            }
            Button("\(Int(session.zoom * 100))%") { session.zoom = 1 }
                .monospacedDigit()
                .help("Reset zoom (0)")
            Button { session.zoom = min(8, session.zoom * 1.25) } label: {
                Image(systemName: "plus").accessibilityLabel("Zoom in")
            }
        }
        .font(.system(size: 11, weight: .medium))
        .buttonStyle(.borderless)
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
        .padding(12)
    }
}
