import CoreGraphics
import Foundation
import ImageIO

/// Decodes, downscales, and re-encodes an image (PNG if transparent, else JPEG) for model tool results.
struct FileImage: Sendable {
    let summary: String
    let data: Data
    let mimeType: String

    static let maxPixelSize = 1568
    static let maxBytes = 3 * 1024 * 1024
    static let maxSourcePixels = 64 * 1024 * 1024
    static let sniffedBytes = 4096
    static let formats: [String: String] = [
        "public.png": "PNG", "public.jpeg": "JPEG", "com.compuserve.gif": "GIF",
        "public.heic": "HEIC", "public.heif": "HEIF", "org.webmproject.webp": "WebP",
        "public.tiff": "TIFF", "com.microsoft.bmp": "BMP",
    ]

    static func format(of head: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(head as CFData, nil),
              let type = CGImageSourceGetType(source) else { return nil }
        return formats[type as String]
    }

    static func read(_ data: Data, frame: Int?, name: String) throws -> FileImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              let type = CGImageSourceGetType(source), let format = formats[type as String] else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }
        let index = frame ?? CGImageSourceGetPrimaryImageIndex(source)
        guard (0 ..< count).contains(index) else {
            throw ToolArgumentError(count == 1 ? "\(name) has one frame; leave frame out" : "frame must be 0 to \(count - 1): \(name) has \(count) frames")
        }
        guard let facts = facts(source, index), facts.width > 0, facts.height > 0 else { return nil }
        // Division avoids width * height overflow on hostile headers.
        guard facts.width <= maxSourcePixels / facts.height else {
            throw ToolArgumentError("\(name) is a \(facts.width)×\(facts.height) \(format) image, over the \(maxSourcePixels >> 20)-megapixel limit")
        }
        // Step down if a detailed transparent PNG exceeds maxBytes at full size.
        for side in [maxPixelSize, 1024, 512] {
            let options = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: side,
                kCGImageSourceShouldCacheImmediately: true,
            ] as CFDictionary
            guard let picture = CGImageSourceCreateThumbnailAtIndex(source, index, options) else { return nil }
            guard let encoded = encode(picture, transparent: facts.transparent) else {
                throw ToolArgumentError("\(name) is a \(format) image that could not be encoded to be shown")
            }
            guard encoded.data.count <= maxBytes else { continue }
            let frameNote = count > 1 ? ", frame \(index) of \(count) (frame 0 to \(count - 1) picks another)" : ""
            let summary = "Read image \(name): \(format), \(facts.width)×\(facts.height)\(frameNote); shown as a \(picture.width)×\(picture.height) \(encoded.name)."
            return FileImage(summary: summary, data: encoded.data, mimeType: encoded.mimeType)
        }
        throw ToolArgumentError("\(name) is a \(format) image too detailed to show in \(maxBytes) bytes")
    }

    /// Reads display dimensions (swapping EXIF orientations 5–8) and source alpha (ImageIO adds alpha when scaling HEIC).
    private static func facts(_ source: CGImageSource, _ index: Int) -> (width: Int, height: Int, transparent: Bool)? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let transparent = properties[kCGImagePropertyHasAlpha] as? Bool ?? false
        return orientation >= 5 ? (height, width, transparent) : (width, height, transparent)
    }

    private static func encode(_ picture: CGImage, transparent: Bool) -> (data: Data, mimeType: String, name: String)? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, (transparent ? "public.png" : "public.jpeg") as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, picture, transparent ? nil : [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return transparent ? (data as Data, "image/png", "PNG") : (data as Data, "image/jpeg", "JPEG")
    }
}
