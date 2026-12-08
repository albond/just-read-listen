import CoreGraphics
import Foundation
import ImageIO

/// What a page's INFO chunk says: its size in pixels, its resolution and how it is turned.
struct DjVuPageInfo: Sendable, Equatable {
    var width: Int
    var height: Int
    var dpi: Int
    /// Quarter turns counter-clockwise the page is shown at: 0 to 3.
    var turns: Int

    init(width: Int, height: Int, dpi: Int = 300, turns: Int = 0) {
        self.width = width
        self.height = height
        self.dpi = dpi
        self.turns = turns
    }

    init(_ bytes: [UInt8]) throws {
        var reader = ByteReader(bytes)
        width = try reader.u16()
        height = try reader.u16()
        guard width > 0, height > 0 else { throw PageBookError.damaged }
        var dpi = 300
        var turns = 0
        if reader.remaining >= 4 {
            _ = try reader.u8()
            _ = try reader.u8()
            dpi = try reader.u8() | reader.u8() << 8
            if reader.remaining >= 2 {
                _ = try reader.u8()
                // 1 upright, 6 a quarter turn counter-clockwise, 2 upside down, 5 a quarter turn clockwise.
                switch try reader.u8() & 7 {
                case 6: turns = 1
                case 2: turns = 2
                case 5: turns = 3
                default: turns = 0
                }
            }
        }
        self.dpi = (25...6000).contains(dpi) ? dpi : 300
        self.turns = turns
    }

    /// The page in points (1/72 inch), before it is turned.
    var points: CGSize { CGSize(width: CGFloat(width) * 72 / CGFloat(dpi), height: CGFloat(height) * 72 / CGFloat(dpi)) }

    /// The page in points as it is shown.
    var shownPoints: CGSize { turns % 2 == 1 ? CGSize(width: points.height, height: points.width) : points }

    /// A rectangle of the upright page (top-left origin) where it is on the page as shown.
    func shown(_ rect: CGRect) -> CGRect {
        let size = points
        switch turns {
        case 1: return CGRect(x: rect.minY, y: size.width - rect.maxX, width: rect.height, height: rect.width)
        case 2: return CGRect(x: size.width - rect.maxX, y: size.height - rect.maxY, width: rect.width, height: rect.height)
        case 3: return CGRect(x: size.height - rect.maxY, y: rect.minX, width: rect.height, height: rect.width)
        default: return rect
        }
    }

    /// A rectangle of the page as shown, on the upright page.
    func upright(_ rect: CGRect) -> CGRect {
        let size = points
        switch turns {
        case 1: return CGRect(x: size.width - rect.maxY, y: rect.minX, width: rect.height, height: rect.width)
        case 2: return CGRect(x: size.width - rect.maxX, y: size.height - rect.maxY, width: rect.width, height: rect.height)
        case 3: return CGRect(x: rect.minY, y: size.height - rect.maxX, width: rect.height, height: rect.width)
        default: return rect
        }
    }
}

/// The colours of the shapes of a page (FGbz): a palette and, for each shape drawn, which colour it takes.
struct DjVuPalette: Sendable {
    /// Red, green, blue.
    var colours: [(UInt8, UInt8, UInt8)]
    var indices: [Int]

    init(colours: [(UInt8, UInt8, UInt8)], indices: [Int]) {
        self.colours = colours
        self.indices = indices
    }

    init(_ bytes: [UInt8]) throws {
        var reader = ByteReader(bytes)
        let version = try reader.u8()
        let count = try reader.u16()
        var colours: [(UInt8, UInt8, UInt8)] = []
        for _ in 0..<count {
            let b = try reader.u8(), g = try reader.u8(), r = try reader.u8()
            colours.append((UInt8(r), UInt8(g), UInt8(b)))
        }
        var indices: [Int] = []
        if version & 0x80 != 0 {
            let total = try reader.u24()
            var data = ByteReader(try BZZ.decode(try reader.take(reader.remaining), limit: total * 2 + 16))
            indices.reserveCapacity(total)
            for _ in 0..<total { indices.append(try data.u16()) }
        }
        self.colours = colours
        self.indices = indices
    }

    func colour(ofBlit blit: Int) -> (UInt8, UInt8, UInt8) {
        guard !colours.isEmpty else { return (0, 0, 0) }
        let index = blit < indices.count ? indices[blit] : 0
        return colours[min(max(index, 0), colours.count - 1)]
    }
}

/// The decoded layers of a page, kept a little while so the tiles of a zoomed page do not decode it again.
struct DjVuLayers: Sendable {
    var mask: JB2Image?
    var background: IW44Image?
    var foreground: IW44Image?
    /// JPEG (or JPEG 2000) layers, decoded by ImageIO at the size a render needs.
    var backgroundPicture: Data?
    var foregroundPicture: Data?
    var palette: DjVuPalette?

    var byteCount: Int {
        (mask?.byteCount ?? 0) + (background?.byteCount ?? 0) + (foreground?.byteCount ?? 0) + 256
    }

    var isColour: Bool {
        if background?.isColour == true || foreground != nil || backgroundPicture != nil || foregroundPicture != nil { return true }
        if let palette { return palette.colours.contains { !($0.0 == $0.1 && $0.1 == $0.2) } }
        return false
    }
}

/// A layer of a page made into a picture: an IW44 layer rebuilt at one scale, or a JPEG layer decoded at one
/// size, with the pixels it stands for at that scale and the bytes it holds.
struct DjVuPicture: @unchecked Sendable {
    // @unchecked: CGImage is immutable.
    var image: CGImage
    var bytes: Int
}

/// Gives a picture made of a layer, from a cache or by making it. The key tells pictures apart within a page: an
/// IW44 layer (0 background, 1 foreground) is `[layer, subsample, band, rows a band]`, a JPEG layer `[layer + 2, side]`.
typealias DjVuPictureSource = (_ key: [Int], _ make: () -> DjVuPicture?) -> DjVuPicture?

/// Draws a page from its layers: the background picture, then the shapes of the mask in the foreground colour,
/// each output pixel the average of the page pixels under it, so text stays smooth at any size.
enum DjVuCompositor {
    @inline(__always)
    private static func clampedInt(_ value: CGFloat, min lower: Int, max upper: Int) -> Int {
        guard value.isFinite else { return lower }
        if value <= CGFloat(lower) { return lower }
        if value >= CGFloat(upper) { return upper }
        return Int(value)
    }

    /// `region` is in page pixels from the top left of the upright page.
    static func draw(_ layers: DjVuLayers, info: DjVuPageInfo, region: CGRect, width: Int, height: Int, bandBytes: Int = bandBytes,
                     pictures: DjVuPictureSource = { _, make in make() }) throws -> CGImage {
        let colour = layers.isColour
        let space = colour ? CGColorSpace(name: CGColorSpace.sRGB) : CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)
        let (totalPixels, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, width > 0, height > 0, totalPixels <= DjVuBook.maxPixels,
              region.origin.x.isFinite, region.origin.y.isFinite, region.width.isFinite, region.height.isFinite,
              region.maxX.isFinite, region.maxY.isFinite,
              let space,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: colour ? CGImageAlphaInfo.noneSkipLast.rawValue : CGImageAlphaInfo.none.rawValue)
        else { throw PageBookError.damaged }
        context.interpolationQuality = .high
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let kx = region.width / CGFloat(width), ky = region.height / CGFloat(height)
        guard kx > 0, ky > 0 else { throw PageBookError.damaged }

        // The background.
        if let background = layers.background, !background.isEmpty {
            try drawPicture(iw44: background, layer: 0, pictures: pictures, info: info, region: region, kx: kx, ky: ky, into: context, height: height,
                            bandBytes: bandBytes)
        } else if let data = layers.backgroundPicture {
            drawPicture(data: data, layer: 0, pictures: pictures, info: info, region: region, kx: kx, ky: ky, into: context, height: height)
        }
        try Task.checkCancellation()

        // The shapes.
        if let mask = layers.mask, !mask.blits.isEmpty {
            var foreground: CGContext?
            if let fg = layers.foreground, !fg.isEmpty {
                foreground = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                if let foreground {
                    foreground.interpolationQuality = .medium
                    try drawPicture(iw44: fg, layer: 1, pictures: pictures, info: info, region: region, kx: kx, ky: ky, into: foreground, height: height,
                                    bandBytes: bandBytes)
                }
            } else if let data = layers.foregroundPicture {
                foreground = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                if let foreground {
                    drawPicture(data: data, layer: 1, pictures: pictures, info: info, region: region, kx: kx, ky: ky, into: foreground, height: height)
                }
            }
            try ink(mask, palette: foreground == nil ? layers.palette : nil, foreground: foreground, region: region, kx: kx, ky: ky,
                    into: context, width: width, height: height, colour: colour)
        }
        guard let image = context.makeImage() else { throw PageBookError.damaged }
        return image
    }

    /// The reduction of a layer against the page: the whole number n with ceil(page / n) == layer each way, else
    /// the plain ratio.
    static func reduction(page: Int, layer: Int, pageHeight: Int, layerHeight: Int) -> CGFloat {
        guard layer > 0, layerHeight > 0 else { return 1 }
        for n in 1...12 where (page + n - 1) / n == layer && (pageHeight + n - 1) / n == layerHeight { return CGFloat(n) }
        return CGFloat(page) / CGFloat(layer)
    }

    /// The finest IW44 scale a layer is rebuilt at: on a phone or tablet a layer of more than 16 megapixels is
    /// rebuilt at half size at most, which bounds the memory a zoomed page takes.
    static func finestSubsample(width: Int, height: Int) -> Int {
        #if os(iOS) || os(visionOS)
        width * height > 16 << 20 ? 2 : 1
        #else
        1
        #endif
    }

    /// Rows of a rebuilt IW44 layer go in bands of about this many bytes: a tile rebuilds and keeps only the bands
    /// under it, never the whole layer.
    static let bandBytes = 4 << 20
    /// Rows each band is rebuilt with beyond its own, so drawing smooths across the seam as it would over one picture.
    static let bandOverlap = 2

    private static func drawPicture(iw44 picture: IW44Image, layer: Int, pictures: DjVuPictureSource, info: DjVuPageInfo, region: CGRect, kx: CGFloat, ky: CGFloat,
                                    into context: CGContext, height: Int, bandBytes: Int) throws {
        let red = reduction(page: info.width, layer: picture.width, pageHeight: info.height, layerHeight: picture.height)
        // The coarsest wavelet scale whose pixels are still no bigger than the output's.
        var subsample = finestSubsample(width: picture.width, height: picture.height)
        while subsample < 16 && CGFloat(subsample * 2) * red <= min(kx, ky) { subsample *= 2 }
        subsample = picture.subsample(subsample)
        let size = picture.size(subsample: subsample)
        // Page pixels a rebuilt pixel spans; the layer covers the page from its lower left corner, and its pixels may
        // run past the top and right edges.
        let step = CGFloat(subsample) * red
        let top = CGFloat(info.height) - CGFloat(size.height) * step
        let first = clampedInt(((region.minY - top) / step).rounded(.down) - 1, min: 0, max: size.height)
        let last = clampedInt(((region.maxY - top) / step).rounded(.up) + 1, min: 0, max: size.height)
        guard first < last else { return }
        let bandRows = max(16, min(size.height, bandBytes / max(1, size.width * (picture.isColour ? 3 : 1))))
        for band in (first / bandRows)...((last - 1) / bandRows) {
            try Task.checkCancellation()
            let start = band * bandRows, end = min(size.height, start + bandRows)
            let from = max(0, start - bandOverlap), to = min(size.height, end + bandOverlap)
            guard let made = pictures([layer, subsample, band, bandRows], {
                guard let pixels = picture.pixels(subsample: subsample, rows: from..<to),
                      let image = makeImage(pixels.bytes, width: pixels.width, height: pixels.height, bytesPerPixel: pixels.bytesPerPixel)
                else { return nil }
                return DjVuPicture(image: image, bytes: pixels.bytes.count)
            }) else { continue }
            // Page rows to output rows from the bottom left.
            func rect(_ a: Int, _ b: Int) -> CGRect {
                CGRect(x: -region.minX / kx, y: CGFloat(height) - (top + CGFloat(b) * step - region.minY) / ky,
                       width: CGFloat(size.width) * step / kx, height: CGFloat(b - a) * step / ky)
            }
            context.saveGState()
            context.clip(to: rect(start, end))
            context.draw(made.image, in: rect(from, to))
            context.restoreGState()
        }
    }

    /// A JPEG layer, decoded by ImageIO at a size the output needs, rounded up to a power of two so the tiles of a
    /// zoomed page share one decode through `pictures`.
    private static func drawPicture(data: Data, layer: Int, pictures: DjVuPictureSource, info: DjVuPageInfo, region: CGRect,
                                    kx: CGFloat, ky: CGFloat, into context: CGContext, height: Int) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let fullWidth = properties[kCGImagePropertyPixelWidth] as? Int,
              let fullHeight = properties[kCGImagePropertyPixelHeight] as? Int, fullWidth > 0, fullHeight > 0 else { return }
        let red = reduction(page: info.width, layer: fullWidth, pageHeight: info.height, layerHeight: fullHeight)
        let full = max(fullWidth, fullHeight)
        // Decode only as large as the output needs.
        let needed = clampedInt((CGFloat(full) * red / min(kx, ky)).rounded(.up), min: 16, max: full)
        var side = 16
        while side < needed, side < full { side *= 2 }
        side = min(side, full)
        guard let made = pictures([layer + 2, side], {
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                            kCGImageSourceThumbnailMaxPixelSize: side,
                                            kCGImageSourceShouldCacheImmediately: true]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            return DjVuPicture(image: image, bytes: image.bytesPerRow * image.height)
        }) else { return }
        let covered = CGSize(width: CGFloat(fullWidth) * red, height: CGFloat(fullHeight) * red)
        place(made.image, covering: covered, info: info, region: region, kx: kx, ky: ky, into: context, height: height)
    }

    private static func place(_ image: CGImage, covering covered: CGSize, info: DjVuPageInfo, region: CGRect, kx: CGFloat, ky: CGFloat,
                              into context: CGContext, height: Int) {
        let pageHeight = CGFloat(info.height)
        // Page pixels from the top left to output pixels from the bottom left.
        let rect = CGRect(x: -region.minX / kx, y: CGFloat(height) - (pageHeight - region.minY) / ky,
                          width: covered.width / kx, height: covered.height / ky)
        context.draw(image, in: rect)
    }

    static func makeImage(_ bytes: PixelBuffer, width: Int, height: Int, bytesPerPixel: Int) -> CGImage? {
        let space = bytesPerPixel == 3 ? CGColorSpace(name: CGColorSpace.sRGB) : CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)
        guard let space, bytes.count >= width * height * bytesPerPixel, let provider = bytes.provider() else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8 * bytesPerPixel, bytesPerRow: width * bytesPerPixel,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider, decode: nil,
                       shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Lays the shapes over the picture in the context.
    private static func ink(_ mask: JB2Image, palette: DjVuPalette?, foreground: CGContext?, region: CGRect, kx: CGFloat, ky: CGFloat,
                            into context: CGContext, width: Int, height: Int, colour: Bool) throws {
        guard let output = context.data?.assumingMemoryBound(to: UInt8.self) else { throw PageBookError.damaged }
        let outputRow = context.bytesPerRow
        let channels = colour ? 4 : 1
        let fgPixels = foreground?.data?.assumingMemoryBound(to: UInt8.self)
        let fgRow = foreground?.bytesPerRow ?? 0

        // The page pixels under the region, clipped to the mask.
        let x0 = clampedInt(region.minX.rounded(.down), min: 0, max: mask.width)
        let x1 = clampedInt(region.maxX.rounded(.up), min: 0, max: mask.width)
        let y0 = clampedInt(region.minY.rounded(.down), min: 0, max: mask.height)
        let y1 = clampedInt(region.maxY.rounded(.up), min: 0, max: mask.height)
        guard x0 < x1, y0 < y1 else { return }
        let sourceWidth = x1 - x0

        // Colours by slot: 0 is blank, 1 ... the shapes' colours (one slot, black, without a palette).
        var slots: [(Float, Float, Float)] = [(0, 0, 0), (0, 0, 0)]
        var slotOfBlit: [UInt8] = []
        if let palette, !palette.colours.isEmpty {
            slots = [(0, 0, 0)]
            var known: [UInt32: UInt8] = [:]
            slotOfBlit.reserveCapacity(mask.blits.count)
            for blit in mask.blits.indices {
                let c = palette.colour(ofBlit: blit)
                let key = UInt32(c.0) << 16 | UInt32(c.1) << 8 | UInt32(c.2)
                if let slot = known[key] {
                    slotOfBlit.append(slot)
                } else if slots.count < 255 {
                    slots.append((Float(c.0) / 255, Float(c.1) / 255, Float(c.2) / 255))
                    known[key] = UInt8(slots.count - 1)
                    slotOfBlit.append(UInt8(slots.count - 1))
                } else {
                    slotOfBlit.append(1)
                }
            }
        }
        let single = slots.count == 2
        let singleColour = slots[1]

        // The shapes that touch the region, with their boxes in page pixels from the top.
        struct Placed { var shape: Int; var left: Int; var top: Int; var slot: UInt8 }
        var placed: [Placed] = []
        for (index, blit) in mask.blits.enumerated() {
            let shape = mask.shapes[Int(blit.shape)]
            guard shape.width > 0, shape.height > 0 else { continue }
            let left = Int(blit.left), top = mask.height - (Int(blit.bottom) + shape.height)
            guard left < x1, left + shape.width > x0, top < y1, top + shape.height > y0 else { continue }
            placed.append(Placed(shape: Int(blit.shape), left: left, top: top, slot: slotOfBlit.isEmpty ? 1 : slotOfBlit[index]))
        }
        guard !placed.isEmpty else { return }
        placed.sort { $0.top < $1.top }

        // Bands of output rows, each with the page rows under it drawn into a small buffer.
        let rowsPerBand = clampedInt(CGFloat(1 << 20) / (CGFloat(sourceWidth) * max(ky, 1)), min: 1, max: height)
        var band: [UInt8] = []
        var column = [Float](repeating: 0, count: sourceWidth * (single ? 1 : 4))
        var prefix = [Float](repeating: 0, count: (sourceWidth + 1) * (single ? 1 : 4))
        let area = Float(kx * ky)
        var first = 0
        var bandStart = 0
        while bandStart < height {
            try Task.checkCancellation()
            let bandEnd = min(height, bandStart + rowsPerBand)
            let top = clampedInt((region.minY + CGFloat(bandStart) * ky).rounded(.down), min: y0, max: y1)
            let bottom = clampedInt((region.minY + CGFloat(bandEnd) * ky).rounded(.up), min: y0, max: y1)
            if top < bottom {
                let rows = bottom - top
                band = [UInt8](repeating: 0, count: rows * sourceWidth)
                while first < placed.count && placed[first].top + mask.shapes[placed[first].shape].height <= top { first += 1 }
                band.withUnsafeMutableBufferPointer { b in
                    var index = first
                    while index < placed.count && placed[index].top < bottom {
                        let p = placed[index]
                        index += 1
                        let shape = mask.shapes[p.shape]
                        let rowFrom = max(top, p.top), rowTo = min(bottom, p.top + shape.height)
                        let colFrom = max(x0, p.left), colTo = min(x1, p.left + shape.width)
                        guard rowFrom < rowTo, colFrom < colTo else { continue }
                        shape.bits.withUnsafeBufferPointer { bits in
                            for y in rowFrom..<rowTo {
                                // Shape rows run from the bottom up.
                                let sourceRow = (shape.height - 1 - (y - p.top)) * shape.width - p.left
                                let target = (y - top) * sourceWidth - x0
                                for x in colFrom..<colTo where bits[sourceRow + x] != 0 { b[target + x] = p.slot }
                            }
                        }
                    }
                }
                // Each output row: weigh the page rows under it, then the columns.
                for oy in bandStart..<bandEnd {
                    let from = region.minY + CGFloat(oy) * ky, to = from + ky
                    let r0 = clampedInt(from.rounded(.down), min: top, max: bottom)
                    let r1 = clampedInt(to.rounded(.up), min: top, max: bottom)
                    guard r0 < r1 else { continue }
                    for i in column.indices { column[i] = 0 }
                    var any = false
                    band.withUnsafeBufferPointer { b in
                        column.withUnsafeMutableBufferPointer { c in
                            for r in r0..<r1 {
                                let weight = Float(min(to, CGFloat(r + 1)) - max(from, CGFloat(r)))
                                guard weight > 0 else { continue }
                                let row = (r - top) * sourceWidth
                                if single {
                                    for x in 0..<sourceWidth where b[row + x] != 0 {
                                        c[x] += weight
                                        any = true
                                    }
                                } else {
                                    for x in 0..<sourceWidth {
                                        let slot = Int(b[row + x])
                                        guard slot != 0 else { continue }
                                        let k = slots[slot]
                                        c[x * 4] += weight
                                        c[x * 4 + 1] += weight * k.0
                                        c[x * 4 + 2] += weight * k.1
                                        c[x * 4 + 3] += weight * k.2
                                        any = true
                                    }
                                }
                            }
                        }
                    }
                    guard any else { continue }
                    let lanes = single ? 1 : 4
                    prefix.withUnsafeMutableBufferPointer { p in
                        column.withUnsafeBufferPointer { c in
                            for lane in 0..<lanes { p[lane] = 0 }
                            for x in 0..<sourceWidth {
                                for lane in 0..<lanes { p[(x + 1) * lanes + lane] = p[x * lanes + lane] + c[x * lanes + lane] }
                            }
                            // The sum of a lane over page columns 0 ..< t, t fractional.
                            func integral(_ t: CGFloat, _ lane: Int) -> Float {
                                let clamped = max(0, min(CGFloat(sourceWidth), t))
                                let whole = Int(clamped)
                                var sum = p[whole * lanes + lane]
                                if whole < sourceWidth { sum += Float(clamped - CGFloat(whole)) * c[whole * lanes + lane] }
                                return sum
                            }
                            let line = output + oy * outputRow
                            let fgLine = fgPixels.map { $0 + oy * fgRow }
                            for ox in 0..<width {
                                let a0 = region.minX + CGFloat(ox) * kx - CGFloat(x0), a1 = a0 + kx
                                let alpha = (integral(a1, 0) - integral(a0, 0)) / area
                                guard alpha > 0.002 else { continue }
                                let a = min(alpha, 1)
                                var r: Float, g: Float, bl: Float
                                if single {
                                    if let fgLine {
                                        r = Float(fgLine[ox * 4]) / 255
                                        g = Float(fgLine[ox * 4 + 1]) / 255
                                        bl = Float(fgLine[ox * 4 + 2]) / 255
                                    } else {
                                        (r, g, bl) = singleColour
                                    }
                                } else {
                                    let w = max(alpha, 1e-6)
                                    r = (integral(a1, 1) - integral(a0, 1)) / area / w
                                    g = (integral(a1, 2) - integral(a0, 2)) / area / w
                                    bl = (integral(a1, 3) - integral(a0, 3)) / area / w
                                }
                                if channels == 4 {
                                    let o = ox * 4
                                    line[o] = blend(line[o], r, a)
                                    line[o + 1] = blend(line[o + 1], g, a)
                                    line[o + 2] = blend(line[o + 2], bl, a)
                                } else {
                                    line[ox] = blend(line[ox], 0.299 * r + 0.587 * g + 0.114 * bl, a)
                                }
                            }
                        }
                    }
                }
            }
            bandStart = bandEnd
        }
    }

    @inline(__always) private static func blend(_ base: UInt8, _ ink: Float, _ alpha: Float) -> UInt8 {
        let value = Float(base) * (1 - alpha) + ink * 255 * alpha
        return UInt8(max(0, min(255, value.rounded())))
    }
}
