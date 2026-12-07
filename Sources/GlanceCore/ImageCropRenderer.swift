import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum ImageCropRenderer {
    public static func renderCrop(
        imageData: Data,
        anchor: SteeringAnchor,
        outputDirectory: URL = GlanceConstants.cacheDirectory.appendingPathComponent("crops", isDirectory: true)
    ) -> URL? {
        let selection: CGRect
        let isPin: Bool
        switch anchor {
        case let .imagePin(x, y):
            selection = CGRect(x: x, y: y, width: 1, height: 1)
            isPin = true
        case let .imageBox(x, y, width, height):
            guard width > 0, height > 0 else { return nil }
            selection = CGRect(x: x, y: y, width: width, height: height)
            isPin = false
        default:
            return nil
        }
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard selection.intersects(bounds) else { return nil }

        let requestedCrop = isPin
            ? CGRect(x: selection.minX - 120, y: selection.minY - 120, width: 240, height: 240)
            : selection.insetBy(dx: -48, dy: -48)
        let crop = requestedCrop.intersection(bounds)
        guard let pixels = image.cropping(to: crop),
              let context = CGContext(
                data: nil, width: pixels.width, height: pixels.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        context.draw(pixels, in: CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height))

        // Image anchors use top-left pixels. The bitmap context draws from the bottom left.
        let mark = CGRect(
            x: selection.minX - crop.minX, y: crop.maxY - selection.maxY,
            width: selection.width, height: selection.height
        )
        context.setStrokeColor(red: 1, green: 0.25, blue: 0.22, alpha: 1)
        context.setLineWidth(2)
        if isPin {
            let x = mark.midX.rounded(.down)
            let y = mark.midY.rounded(.up)
            context.strokeEllipse(in: CGRect(x: x - 10, y: y - 10, width: 20, height: 20))
            context.move(to: CGPoint(x: x - 15, y: y))
            context.addLine(to: CGPoint(x: x + 15, y: y))
            context.move(to: CGPoint(x: x, y: y - 15))
            context.addLine(to: CGPoint(x: x, y: y + 15))
            context.strokePath()
        } else {
            context.stroke(mark)
        }

        guard let rendered = context.makeImage() else { return nil }
        let png = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, rendered, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        let output = outputDirectory.appendingPathComponent("crop-\(UUID()).png")
        do {
            let files = FileManager.default
            try files.createDirectory(at: outputDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try (png as Data).write(to: output, options: .atomic)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: output.path)
            return output
        } catch {
            try? FileManager.default.removeItem(at: output)
            return nil
        }
    }
}
