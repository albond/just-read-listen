#if DEBUG
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Comics made for a test run (`-uiTestComic <kind>`): a CBZ of numbered pages, the same every time, so the tests
/// read the same book on every device. Each page carries its number in large print; a wide page carries its
/// number with "L" on its left half (blue) and "R" on its right half (orange), so a picture of the screen shows
/// which half stands where.
///
/// - `tall` — 12 tall pages (opens in Scroll);
/// - `wide` — a tall cover and 11 wide pages (opens in Pages);
/// - `mixed` — 8 tall pages and 4 wide ones (the majority is tall: Scroll);
/// - `rtl` — as `wide`, its ComicInfo says it is a manga read from right to left;
/// - `arabic` — as `wide`, its ComicInfo gives Arabic as its language and nothing of its direction.
nonisolated enum TestComic {
    static func data(kind: String) -> Data? {
        let pages: [Bool]
        var info: String?
        switch kind {
        case "tall": pages = Array(repeating: false, count: 12)
        case "wide": pages = [false] + Array(repeating: true, count: 11)
        case "mixed": pages = (0..<12).map { $0 % 3 == 2 }
        case "rtl":
            pages = [false] + Array(repeating: true, count: 11)
            info = "<?xml version=\"1.0\"?><ComicInfo><Title>Test manga</Title><Manga>YesAndRightToLeft</Manga></ComicInfo>"
        case "arabic":
            pages = [false] + Array(repeating: true, count: 11)
            info = "<?xml version=\"1.0\"?><ComicInfo><Title>Test Arabic comic</Title><LanguageISO>ar</LanguageISO></ComicInfo>"
        default: return nil
        }
        var entries: [(String, Data)] = []
        if let info { entries.append(("ComicInfo.xml", Data(info.utf8))) }
        for (index, wide) in pages.enumerated() {
            entries.append((String(format: "page%03d.png", index + 1), picture(number: index + 1, wide: wide)))
        }
        return StoredZip.archive(entries)
    }

    private static func picture(number: Int, wide: Bool) -> Data {
        let height = 900, width = wide ? 1300 : 620
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return Data() }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let halves: [(CGRect, CGColor, String)] = wide
            ? [(CGRect(x: 0, y: 0, width: width / 2, height: height), CGColor(red: 0.62, green: 0.78, blue: 0.98, alpha: 1), "\(number)L"),
               (CGRect(x: width / 2, y: 0, width: width / 2, height: height), CGColor(red: 0.99, green: 0.76, blue: 0.52, alpha: 1), "\(number)R")]
            : [(CGRect(x: 0, y: 0, width: width, height: height), CGColor(red: 0.80, green: 0.92, blue: 0.80, alpha: 1), "\(number)")]
        for (rect, colour, label) in halves {
            context.setFillColor(colour)
            context.fill(rect.insetBy(dx: 24, dy: 24))
            let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 150, nil)
            let text = NSAttributedString(string: label, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1),
            ])
            let line = CTLineCreateWithAttributedString(text)
            let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
            context.textPosition = CGPoint(x: rect.midX - bounds.width / 2, y: rect.midY - bounds.height / 2)
            CTLineDraw(line, context)
            // A line of small boxes along the top, so a page cut too short shows at once.
            // Boxes apart, so the line never reads as a control of the reader.
            context.setFillColor(CGColor(red: 0.2, green: 0.2, blue: 0.2, alpha: 1))
            for x in stride(from: rect.minX + 40, through: rect.maxX - 52, by: 48) {
                context.fill(CGRect(x: x, y: rect.maxY - 70, width: 12, height: 12))
            }
        }
        guard let image = context.makeImage() else { return Data() }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return Data() }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }
}

/// A ZIP archive with its files stored as they are (no compression), which every reader of comics opens.
nonisolated enum StoredZip {
    static func archive(_ entries: [(name: String, data: Data)]) -> Data {
        var out = Data()
        var central = Data()
        for (name, data) in entries {
            let offset = UInt32(out.count)
            let crc = crc32(data)
            let nameBytes = Data(name.utf8)
            var local = Data()
            local.append(le: UInt32(0x0403_4B50))
            local.append(le: UInt16(20)); local.append(le: UInt16(0)); local.append(le: UInt16(0))
            local.append(le: UInt16(0)); local.append(le: UInt16(0x21))
            local.append(le: crc); local.append(le: UInt32(data.count)); local.append(le: UInt32(data.count))
            local.append(le: UInt16(nameBytes.count)); local.append(le: UInt16(0))
            out.append(local); out.append(nameBytes); out.append(data)
            central.append(le: UInt32(0x0201_4B50))
            central.append(le: UInt16(20)); central.append(le: UInt16(20)); central.append(le: UInt16(0)); central.append(le: UInt16(0))
            central.append(le: UInt16(0)); central.append(le: UInt16(0x21))
            central.append(le: crc); central.append(le: UInt32(data.count)); central.append(le: UInt32(data.count))
            central.append(le: UInt16(nameBytes.count)); central.append(le: UInt16(0)); central.append(le: UInt16(0))
            central.append(le: UInt16(0)); central.append(le: UInt16(0)); central.append(le: UInt32(0))
            central.append(le: offset)
            central.append(nameBytes)
        }
        let start = UInt32(out.count)
        out.append(central)
        out.append(le: UInt32(0x0605_4B50))
        out.append(le: UInt16(0)); out.append(le: UInt16(0))
        out.append(le: UInt16(entries.count)); out.append(le: UInt16(entries.count))
        out.append(le: UInt32(central.count)); out.append(le: start); out.append(le: UInt16(0))
        return out
    }

    private static let table: [UInt32] = (0..<256).map { index -> UInt32 in
        var value = UInt32(index)
        for _ in 0..<8 { value = value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
        return value
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }
}

private nonisolated extension Data {
    mutating func append<T: FixedWidthInteger>(le value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
#endif
