import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Encodes screenshots with ImageIO (§5.2, §7.1): HEIC for the record, JPEG for an agent's read. CoreGraphics and ImageIO
/// only, so it runs and is tested in Core on a synthetic `CGImage`.
///
/// Every image is redrawn into an 8-bit sRGB context with no alpha at its target size before it is encoded, so what is
/// written holds pixels and their size only: no location, no window title, no EXIF beyond what the encoder itself must
/// write. Never on an audio queue: the controller calls it from a detached task.
public enum ScreenshotEncoder {
    /// The record's defaults (Decided: compress hard).
    public static let defaultMaxLongEdge = 2560
    public static let defaultQuality = 0.55
    public static let longEdgeRange = 1280...5120
    public static let qualityRange = 0.3...0.9

    /// An agent's copy: about what MCP clients scale an image to anyway.
    public static let agentMaxLongEdge = 1568
    public static let agentQuality = 0.7

    public enum Failure: Error, Equatable {
        case cannotDraw
        case cannotEncode
        case cannotDecode
    }

    public struct Encoded: Equatable, Sendable {
        public let data: Data
        public let pixelWidth: Int
        public let pixelHeight: Int
        public var sha256: String { ScreenshotEncoder.sha256(data) }
    }

    /// The record's HEIC: long edge at most `maxLongEdge`, `quality` (both clamped to their ranges).
    public static func heic(_ image: CGImage, maxLongEdge: Int = defaultMaxLongEdge, quality: Double = defaultQuality) throws -> Encoded {
        let edge = min(max(maxLongEdge, longEdgeRange.lowerBound), longEdgeRange.upperBound)
        let q = min(max(quality, qualityRange.lowerBound), qualityRange.upperBound)
        return try encode(image, type: UTType.heic, maxLongEdge: edge, quality: q)
    }

    /// An agent's JPEG from the stored image's bytes (HEIC), decoded and re-encoded at most `maxLongEdge` px.
    public static func jpeg(fromStored data: Data, maxLongEdge: Int = agentMaxLongEdge, quality: Double = agentQuality) throws -> Encoded {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0 else { throw Failure.cannotDecode }
        // Decoded straight to the target size: a 5K HEIC is never held at full size to make a 1568 px copy.
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: max(1, maxLongEdge),
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceShouldCacheImmediately: false]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw Failure.cannotDecode }
        return try encode(image, type: UTType.jpeg, maxLongEdge: maxLongEdge, quality: quality)
    }

    /// A thumbnail for the Meetings window, from the stored image's bytes.
    public static func thumbnail(fromStored data: Data, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
                                        kCGImageSourceCreateThumbnailWithTransform: true]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    static func encode(_ image: CGImage, type: UTType, maxLongEdge: Int, quality: Double) throws -> Encoded {
        let size = ScreenGeometry.capped(width: image.width, height: image.height, maxLongEdge: maxLongEdge)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw Failure.cannotDraw
        }
        context.interpolationQuality = .high
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: size.width, height: size.height))
        context.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        guard let drawn = context.makeImage() else { throw Failure.cannotDraw }

        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out as CFMutableData, type.identifier as CFString, 1, nil)
        else { throw Failure.cannotEncode }
        let properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality,
                                           kCGImageDestinationEmbedThumbnail: false]
        CGImageDestinationAddImage(destination, drawn, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Failure.cannotEncode }
        return Encoded(data: out as Data, pixelWidth: size.width, pixelHeight: size.height)
    }

    public static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
