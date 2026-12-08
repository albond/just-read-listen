import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A file mapped into memory. The mapping stays valid while the object lives, even if the file is deleted, so
/// pictures read from a cache folder never break under an eviction.
final class MappedBytes: @unchecked Sendable {
    // @unchecked: the mapping is read-only and never changes after init.
    private let storage: NSData
    let count: Int

    /// `.mappedIfSafe` reads the file into memory on network or removable volumes, where a mapping could
    /// fault once the volume goes away.
    init(url: URL, options: NSData.ReadingOptions = .alwaysMapped) throws {
        storage = try NSData(contentsOf: url, options: options)
        count = storage.length
    }

    init(data: Data) {
        storage = data as NSData
        count = storage.length
    }

    var base: UnsafeRawPointer { storage.bytes }

    func u16(_ offset: Int) -> Int? {
        guard offset >= 0, offset <= count - 2 else { return nil }
        return Int(UInt16(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt16.self)))
    }

    func u32(_ offset: Int) -> Int? {
        guard offset >= 0, offset <= count - 4 else { return nil }
        return Int(UInt32(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
    }

    func u64(_ offset: Int) -> Int? {
        guard offset >= 0, offset <= count - 8 else { return nil }
        let value = UInt64(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
        return value > UInt64(Int.max) ? nil : Int(value)
    }

    /// A copy of some bytes, for small reads such as names.
    func data(_ range: Range<Int>) -> Data {
        guard range.lowerBound >= 0, range.upperBound <= count, !range.isEmpty else { return Data() }
        // Written so that no offset taken from a file can overflow.
        return Data(bytes: base + range.lowerBound, count: range.count)
    }

    /// A part of the mapping as data, without copying it; the data keeps the mapping alive. ImageIO decodes
    /// from data several times faster than from a data provider.
    func slice(_ range: Range<Int>) -> NSData? {
        guard range.lowerBound >= 0, range.upperBound <= count, !range.isEmpty else { return nil }
        return NSData(bytesNoCopy: UnsafeMutableRawPointer(mutating: base + range.lowerBound), length: range.count) { _, _ in
            withExtendedLifetime(self) {}
        }
    }
}

/// The bytes of one picture: a part of a mapped file (a stored ZIP entry, a picture in a folder or the cache) or
/// bytes decoded into memory.
enum ComicBytes: @unchecked Sendable {
    // @unchecked: both cases are immutable.
    case mapped(MappedBytes, Range<Int>)
    case data(Data)

    var count: Int {
        switch self {
        case .mapped(_, let range): range.count
        case .data(let data): data.count
        }
    }

    func source(hint: String?) -> CGImageSource? {
        let options = hint.map { [kCGImageSourceTypeIdentifierHint: $0] as CFDictionary }
        switch self {
        case .mapped(let file, let range):
            guard let data = file.slice(range) else { return nil }
            return CGImageSourceCreateWithData(data as CFData, options)
        case .data(let data):
            guard !data.isEmpty else { return nil }
            return CGImageSourceCreateWithData(data as CFData, options)
        }
    }
}

/// Reading and drawing comic pictures with ImageIO.
enum ComicImage {
    /// File name endings of pictures a comic book holds. Whether ImageIO decodes one (JPEG XL, AVIF on older
    /// hardware) is found out when the page is drawn.
    static let extensions: Set<String> = ["jpg", "jpeg", "jpe", "jfif", "png", "gif", "webp", "bmp", "tif", "tiff",
                                          "heic", "heif", "avif", "jxl", "jp2", "j2k", "tga"]

    static func isPicture(_ name: String) -> Bool {
        guard let dot = name.lastIndex(of: ".") else { return false }
        return extensions.contains(name[name.index(after: dot)...].lowercased())
    }

    /// The type ImageIO should try first for a file name.
    static func typeHint(for name: String) -> String? {
        guard let dot = name.lastIndex(of: ".") else { return nil }
        return UTType(filenameExtension: String(name[name.index(after: dot)...]))?.identifier
    }

    /// The picture's size in pixels as shown, after its EXIF orientation, read from the header only.
    /// `complete` false means the bytes are only the start of the file.
    static func pixelSize(_ bytes: ComicBytes, complete: Bool, hint: String?) -> CGSize? {
        let source: CGImageSource?
        if complete {
            source = bytes.source(hint: hint)
        } else if case .data(let data) = bytes {
            let incremental = CGImageSourceCreateIncremental(hint.map { [kCGImageSourceTypeIdentifierHint: $0] as CFDictionary })
            CGImageSourceUpdateData(incremental, data as CFData, false)
            source = incremental
        } else {
            source = bytes.source(hint: hint)
        }
        guard let source, CGImageSourceGetCount(source) > 0 else { return nil }
        let index = complete ? CGImageSourceGetPrimaryImageIndex(source) : 0
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { return nil }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        // Orientations 5 to 8 turn the picture a quarter.
        return (5...8).contains(orientation) ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    /// Decodes the picture upright with its longest side at least `longest` pixels where the picture has them, and
    /// not much more: the caller scales the rest of the way. JPEG decodes straight at a half, a quarter or an eighth
    /// of its size, so a small view never pays for the full picture; near full size a plain decode is fastest.
    /// Whatever is asked, the picture made never holds more than `maxPixels` pixels.
    static func decode(_ bytes: ComicBytes, longest: Int, maxPixels: Int = Int.max, hint: String?) -> CGImage? {
        guard let source = bytes.source(hint: hint), CGImageSourceGetCount(source) > 0 else { return nil }
        // The first frame of an animation, the main picture of a HEIC holding several.
        let index = CGImageSourceGetPrimaryImageIndex(source)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
        let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let upright = ((properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1) == 1
        let jpeg = CGImageSourceGetType(source) as String? == UTType.jpeg.identifier
        let size = decodedSide(width: width, height: height, longest: longest, maxPixels: maxPixels, jpeg: jpeg)
        let full = max(width, height)
        if full > 0, size >= full, upright {
            return CGImageSourceCreateImageAtIndex(source, index, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: size,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
    }

    /// The longest side to decode a picture of `width` x `height` at, for a wish of `longest`, never above
    /// `maxPixels` pixels in all. The full side means a plain full decode.
    static func decodedSide(width: Int, height: Int, longest: Int, maxPixels: Int, jpeg: Bool) -> Int {
        let full = max(width, height)
        let wanted = max(longest, 1)
        guard full > 0 else { return wanted }
        // The longest side the cap allows, keeping the proportions.
        let area = Double(width) * Double(height)
        let cap = area > Double(maxPixels) ? max(Int((Double(full) * (Double(maxPixels) / area).squareRoot()).rounded(.down)), 1) : full
        var size: Int
        if jpeg {
            // Only these sizes come out of the scaled decoder; any other costs a full decode and a resample.
            var step = full
            for _ in 0..<3 where (step + 1) / 2 >= wanted || step > cap { step = (step + 1) / 2 }
            size = step
        } else if wanted * 2 <= full {
            size = wanted
        } else {
            size = full
        }
        size = min(size, cap)
        return size
    }

    /// A white picture, for a region outside the page.
    static func blank(width: Int, height: Int) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// Draws `region` (page points, top left origin) of a page of `pageSize` points, decoded as `image`, as a
    /// picture of `width` x `height` pixels on white. Scaling goes through vImage, several times faster than a
    /// CoreGraphics draw at high quality; a region reaching outside the page is drawn by CoreGraphics.
    static func render(_ image: CGImage, pageSize: CGSize, region: CGRect, width: Int, height: Int) -> CGImage? {
        let kx = CGFloat(image.width) / pageSize.width, ky = CGFloat(image.height) / pageSize.height
        let exact = CGRect(x: region.minX * kx, y: region.minY * ky, width: region.width * kx, height: region.height * ky)
        let crop = exact.insetBy(dx: 0.01, dy: 0.01).integral
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard bounds.contains(crop), crop.width >= 1, crop.height >= 1, exact.width > 0, exact.height > 0,
              let part = crop == bounds ? image : image.cropping(to: crop) else {
            return draw(image, pageSize: pageSize, region: region, width: width, height: height)
        }
        // The part on white, in the output's pixel format, at its own size: a plain copy.
        let cw = Int(crop.width), ch = Int(crop.height)
        guard let flat = context(width: cw, height: ch) else { return nil }
        flat.draw(part, in: CGRect(x: 0, y: 0, width: cw, height: ch))
        // Output pixels per decoded pixel; the whole cut part is scaled, then the region's window taken from it.
        let fx = CGFloat(width) / exact.width, fy = CGFloat(height) / exact.height
        let sw = max(Int((crop.width * fx).rounded()), 1), sh = max(Int((crop.height * fy).rounded()), 1)
        let scaled: CGContext
        if sw == cw, sh == ch {
            scaled = flat
        } else {
            guard let target = context(width: sw, height: sh, fill: false), let from = flat.data, let to = target.data else { return nil }
            var source = vImage_Buffer(data: from, height: vImagePixelCount(ch), width: vImagePixelCount(cw), rowBytes: flat.bytesPerRow)
            var destination = vImage_Buffer(data: to, height: vImagePixelCount(sh), width: vImagePixelCount(sw), rowBytes: target.bytesPerRow)
            guard vImageScale_ARGB8888(&source, &destination, nil, vImage_Flags(kvImageHighQualityResampling)) == kvImageNoError else {
                return draw(image, pageSize: pageSize, region: region, width: width, height: height)
            }
            scaled = target
        }
        guard sw >= width, sh >= height, let picture = scaled.makeImage() else {
            return draw(image, pageSize: pageSize, region: region, width: width, height: height)
        }
        let ox = min(max(Int(((exact.minX - crop.minX) * fx).rounded()), 0), sw - width)
        let oy = min(max(Int(((exact.minY - crop.minY) * fy).rounded()), 0), sh - height)
        if ox == 0, oy == 0, sw == width, sh == height { return picture }
        return picture.cropping(to: CGRect(x: ox, y: oy, width: width, height: height))
    }

    /// An sRGB context without alpha, white unless `fill` is false.
    private static func context(width: Int, height: Int, fill: Bool = true) -> CGContext? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        if fill {
            context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return context
    }

    /// Draws `region` with CoreGraphics: slower, but any region, also one reaching outside the page.
    static func draw(_ image: CGImage, pageSize: CGSize, region: CGRect, width: Int, height: Int) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        // Decoded pixels per page point, and output pixels per page point.
        let kx = CGFloat(image.width) / pageSize.width, ky = CGFloat(image.height) / pageSize.height
        let sx = CGFloat(width) / region.width, sy = CGFloat(height) / region.height
        // Cut the decoded picture to the region first, so a tile of a huge page draws only its pixels.
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let crop = CGRect(x: region.minX * kx, y: region.minY * ky, width: region.width * kx, height: region.height * ky)
            .integral.intersection(bounds)
        guard !crop.isNull, crop.width >= 1, crop.height >= 1 else { return context.makeImage() }
        let part = crop == bounds ? image : (image.cropping(to: crop) ?? image)
        let used = part === image ? bounds : crop
        let left = used.minX / kx, top = used.minY / ky
        let rect = CGRect(x: (left - region.minX) * sx,
                          y: CGFloat(height) - (top - region.minY) * sy - used.height / ky * sy,
                          width: used.width / kx * sx, height: used.height / ky * sy)
        context.draw(part, in: rect)
        return context.makeImage()
    }
}
