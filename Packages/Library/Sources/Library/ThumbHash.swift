import CoreGraphics
import Foundation
import ImageIO

/// A tiny description of a picture (ThumbHash, about 20 bytes) that draws a blurred likeness of it.
/// Written from the published description of the format.
public enum ThumbHash {
    /// The hash of a picture of `width` × `height` pixels (each at most 100), RGBA, 8 bits a channel.
    public static func encode(width w: Int, height h: Int, rgba: [UInt8]) -> [UInt8]? {
        guard w > 0, h > 0, w <= 100, h <= 100, rgba.count >= w * h * 4 else { return nil }
        var avgR = 0.0, avgG = 0.0, avgB = 0.0, avgA = 0.0
        for i in 0..<(w * h) {
            let j = i * 4
            let alpha = Double(rgba[j + 3]) / 255
            avgR += alpha / 255 * Double(rgba[j])
            avgG += alpha / 255 * Double(rgba[j + 1])
            avgB += alpha / 255 * Double(rgba[j + 2])
            avgA += alpha
        }
        if avgA > 0 {
            avgR /= avgA
            avgG /= avgA
            avgB /= avgA
        }
        let hasAlpha = avgA < Double(w * h)
        let lLimit = hasAlpha ? 5.0 : 7.0
        let longest = Double(max(w, h))
        let lx = max(1, Int(round(lLimit * Double(w) / longest)))
        let ly = max(1, Int(round(lLimit * Double(h) / longest)))
        var l = [Double](repeating: 0, count: w * h), p = l, q = l, a = l
        for i in 0..<(w * h) {
            let j = i * 4
            let alpha = Double(rgba[j + 3]) / 255
            let r = avgR * (1 - alpha) + alpha / 255 * Double(rgba[j])
            let g = avgG * (1 - alpha) + alpha / 255 * Double(rgba[j + 1])
            let b = avgB * (1 - alpha) + alpha / 255 * Double(rgba[j + 2])
            l[i] = (r + g + b) / 3
            p[i] = (r + g) / 2 - b
            q[i] = r - g
            a[i] = alpha
        }

        func channel(_ values: [Double], _ nx: Int, _ ny: Int) -> (dc: Double, ac: [Double], scale: Double) {
            var dc = 0.0, ac: [Double] = [], scale = 0.0
            var fx = [Double](repeating: 0, count: w)
            for cy in 0..<ny {
                var cx = 0
                while cx * ny < nx * (ny - cy) {
                    for x in 0..<w { fx[x] = cos(.pi / Double(w) * Double(cx) * (Double(x) + 0.5)) }
                    var f = 0.0
                    for y in 0..<h {
                        let fy = cos(.pi / Double(h) * Double(cy) * (Double(y) + 0.5))
                        for x in 0..<w { f += values[x + y * w] * fx[x] * fy }
                    }
                    f /= Double(w * h)
                    if cx > 0 || cy > 0 {
                        ac.append(f)
                        scale = max(scale, abs(f))
                    } else {
                        dc = f
                    }
                    cx += 1
                }
            }
            if scale > 0 { ac = ac.map { 0.5 + 0.5 / scale * $0 } }
            return (dc, ac, scale)
        }

        let lc = channel(l, max(3, lx), max(3, ly))
        let pc = channel(p, 3, 3)
        let qc = channel(q, 3, 3)
        let ac = hasAlpha ? channel(a, 5, 5) : nil

        let isLandscape = w > h
        let header24 = Int(round(63 * lc.dc)) | (Int(round(31.5 + 31.5 * pc.dc)) << 6) | (Int(round(31.5 + 31.5 * qc.dc)) << 12)
            | (Int(round(31 * lc.scale)) << 18) | ((hasAlpha ? 1 : 0) << 23)
        let header16 = (isLandscape ? ly : lx) | (Int(round(63 * pc.scale)) << 3) | (Int(round(63 * qc.scale)) << 9)
            | ((isLandscape ? 1 : 0) << 15)
        let factors = [lc.ac, pc.ac, qc.ac] + (ac.map { [$0.ac] } ?? [])
        let start = hasAlpha ? 6 : 5
        let count = factors.reduce(0) { $0 + $1.count }
        var hash = [UInt8](repeating: 0, count: start + (count + 1) / 2)
        hash[0] = UInt8(header24 & 255)
        hash[1] = UInt8((header24 >> 8) & 255)
        hash[2] = UInt8((header24 >> 16) & 255)
        hash[3] = UInt8(header16 & 255)
        hash[4] = UInt8((header16 >> 8) & 255)
        if let ac { hash[5] = UInt8(Int(round(15 * ac.dc)) | (Int(round(15 * ac.scale)) << 4)) }
        var index = 0
        for list in factors {
            for f in list {
                hash[start + (index >> 1)] |= UInt8(Int(round(15 * f)) << ((index & 1) << 2))
                index += 1
            }
        }
        return hash
    }

    /// The likeness a hash describes: at most 32 pixels on its longest side, RGBA.
    public static func decode(_ hash: [UInt8]) -> (width: Int, height: Int, rgba: [UInt8])? {
        guard hash.count >= 5 else { return nil }
        let header24 = Int(hash[0]) | (Int(hash[1]) << 8) | (Int(hash[2]) << 16)
        let header16 = Int(hash[3]) | (Int(hash[4]) << 8)
        let lDC = Double(header24 & 63) / 63
        let pDC = Double((header24 >> 6) & 63) / 31.5 - 1
        let qDC = Double((header24 >> 12) & 63) / 31.5 - 1
        let lScale = Double((header24 >> 18) & 31) / 31
        let hasAlpha = (header24 >> 23) != 0
        let pScale = Double((header16 >> 3) & 63) / 63
        let qScale = Double((header16 >> 9) & 63) / 63
        let isLandscape = (header16 >> 15) != 0
        let lx = max(3, isLandscape ? (hasAlpha ? 5 : 7) : header16 & 7)
        let ly = max(3, isLandscape ? header16 & 7 : (hasAlpha ? 5 : 7))
        guard !hasAlpha || hash.count >= 6 else { return nil }
        let aDC = hasAlpha ? Double(hash[5] & 15) / 15 : 1
        let aScale = hasAlpha ? Double(hash[5] >> 4) / 15 : 0
        let start = hasAlpha ? 6 : 5
        var index = 0
        var truncated = false
        func channel(_ nx: Int, _ ny: Int, _ scale: Double) -> [Double] {
            var ac: [Double] = []
            for cy in 0..<ny {
                var cx = cy > 0 ? 0 : 1
                while cx * ny < nx * (ny - cy) {
                    let byte = start + (index >> 1)
                    guard byte < hash.count else { truncated = true; return ac }
                    let nibble = (Int(hash[byte]) >> ((index & 1) << 2)) & 15
                    ac.append((Double(nibble) / 7.5 - 1) * scale)
                    index += 1
                    cx += 1
                }
            }
            return ac
        }
        let lAC = channel(lx, ly, lScale)
        let pAC = channel(3, 3, pScale * 1.25)
        let qAC = channel(3, 3, qScale * 1.25)
        let aAC = hasAlpha ? channel(5, 5, aScale) : []
        guard !truncated else { return nil }

        let ratio = aspectRatio(hash) ?? 1
        let w = Int(round(ratio > 1 ? 32 : 32 * ratio))
        let h = Int(round(ratio > 1 ? 32 / ratio : 32))
        guard w > 0, h > 0 else { return nil }
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        var fx = [Double](repeating: 0, count: max(lx, hasAlpha ? 5 : 3))
        var fy = [Double](repeating: 0, count: max(ly, hasAlpha ? 5 : 3))
        func byte(_ v: Double) -> UInt8 { UInt8(max(0, min(255, 255 * min(1, v)))) }
        var i = 0
        for y in 0..<h {
            for x in 0..<w {
                var l = lDC, p = pDC, q = qDC, a = aDC
                for cx in 0..<fx.count { fx[cx] = cos(.pi / Double(w) * (Double(x) + 0.5) * Double(cx)) }
                for cy in 0..<fy.count { fy[cy] = cos(.pi / Double(h) * (Double(y) + 0.5) * Double(cy)) }
                var j = 0
                for cy in 0..<ly {
                    var cx = cy > 0 ? 0 : 1
                    let fy2 = fy[cy] * 2
                    while cx * ly < lx * (ly - cy) {
                        l += lAC[j] * fx[cx] * fy2
                        j += 1
                        cx += 1
                    }
                }
                j = 0
                for cy in 0..<3 {
                    var cx = cy > 0 ? 0 : 1
                    let fy2 = fy[cy] * 2
                    while cx < 3 - cy {
                        let f = fx[cx] * fy2
                        p += pAC[j] * f
                        q += qAC[j] * f
                        j += 1
                        cx += 1
                    }
                }
                if hasAlpha {
                    j = 0
                    for cy in 0..<5 {
                        var cx = cy > 0 ? 0 : 1
                        let fy2 = fy[cy] * 2
                        while cx < 5 - cy {
                            a += aAC[j] * fx[cx] * fy2
                            j += 1
                            cx += 1
                        }
                    }
                }
                let b = l - 2.0 / 3.0 * p
                let r = (3 * l - b + q) / 2
                let g = r - q
                rgba[i] = byte(r)
                rgba[i + 1] = byte(g)
                rgba[i + 2] = byte(b)
                rgba[i + 3] = byte(a)
                i += 4
            }
        }
        return (w, h, rgba)
    }

    /// Width over height of the picture a hash describes, roughly.
    public static func aspectRatio(_ hash: [UInt8]) -> Double? {
        guard hash.count >= 5 else { return nil }
        let header = Int(hash[3])
        let hasAlpha = (hash[2] & 0x80) != 0
        let isLandscape = (hash[4] & 0x80) != 0
        let lx = isLandscape ? (hasAlpha ? 5 : 7) : header & 7
        let ly = isLandscape ? header & 7 : (hasAlpha ? 5 : 7)
        guard lx > 0, ly > 0 else { return nil }
        return Double(lx) / Double(ly)
    }

    // MARK: Pictures

    /// The hash of a picture file's bytes (JPEG, PNG…), as base64; nil when it cannot be read.
    public static func of(imageData data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 100,
                                        kCGImageSourceCreateThumbnailWithTransform: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let w = min(100, image.width), h = min(100, image.height)
        guard w > 0, h > 0 else { return nil }
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn, let hash = encode(width: w, height: h, rgba: rgba) else { return nil }
        return Data(hash).base64EncodedString()
    }

    /// The likeness a base64 hash describes, as a picture to draw; nil for a hash that cannot be read.
    public static func image(_ base64: String) -> CGImage? {
        guard let data = Data(base64Encoded: base64), let decoded = decode([UInt8](data)) else { return nil }
        let provider = CGDataProvider(data: Data(decoded.rgba) as CFData)
        return provider.flatMap {
            CGImage(width: decoded.width, height: decoded.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: decoded.width * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                    provider: $0, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
    }
}
