import CoreGraphics
import Foundation

/// Finds the printed part of a page, so blank margins can be cut off before it is fitted to the screen.
public enum PageCrop {
    /// The side of the small grey copy the margins are measured on, in pixels.
    static let probe = 160

    /// The part of a page picture that differs from its margin colour, as a share of the picture (0...1 each
    /// way, origin at the top left). The whole picture when nothing stands out or the margins are too thin
    /// to matter. `tolerance` is how far, out of 255, a grey may be from the margin colour and still be margin.
    public static func contentBounds(of image: CGImage, tolerance: Int = 24) -> CGRect {
        let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
        guard image.width > 0, image.height > 0 else { return whole }
        let scale = min(Double(probe) / Double(max(image.width, image.height)), 1)
        let width = max(Int(Double(image.width) * scale), 1)
        let height = max(Int(Double(image.height) * scale), 1)
        var pixels = [UInt8](repeating: 255, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return whole }
        // The margin colour is what the corners mostly are: white paper, or a dark scan border.
        let corners = [pixels[0], pixels[width - 1], pixels[(height - 1) * width], pixels[height * width - 1]].map(Int.init).sorted()
        let margin = (corners[1] + corners[2]) / 2
        // A row or column is printed when enough of it stands out, so a speck of dust does not count.
        func inked(_ values: some Sequence<UInt8>, length: Int) -> Bool {
            let marked = values.reduce(0) { $0 + (abs(Int($1) - margin) > tolerance ? 1 : 0) }
            return marked * 200 > length
        }
        let rows = (0..<height).map { y in inked(pixels[(y * width)..<((y + 1) * width)], length: width) }
        let columns = (0..<width).map { x in inked(stride(from: x, to: width * height, by: width).lazy.map { pixels[$0] }, length: height) }
        guard let top = rows.firstIndex(of: true), let bottom = rows.lastIndex(of: true),
              let left = columns.firstIndex(of: true), let right = columns.lastIndex(of: true) else { return whole }
        // A pixel of room around the print, so a letter at the edge is not cut.
        let x0 = max(left - 1, 0), x1 = min(right + 2, width)
        let y0 = max(top - 1, 0), y1 = min(bottom + 2, height)
        let found = CGRect(x: Double(x0) / Double(width), y: Double(y0) / Double(height),
                           width: Double(x1 - x0) / Double(width), height: Double(y1 - y0) / Double(height))
        // Margins of under 2% are not worth the jump when the page is cropped. A lone mark on a blank page (a library
        // stamp, an ornament) is no print with margins: cut round, it would be blown up to fill the screen.
        let lone = found.width < 0.5 && found.height < 0.5
        return found.width * found.height > 0.96 || lone ? whole : found
    }
}
