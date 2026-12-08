import SwiftUI
import WatchLink

/// The colours of the watch face from the concept: a black or a near-white face, a dim fill for buttons and chips,
/// and the key colour taken from the cover for Play, the chapter number and the progress ring.
struct WatchPalette {
    var background: Color
    var foreground: Color
    var dim: Color
    var key: Color
    /// How strongly the cover's glow shows.
    var auraOpacity: Double
    var isLight: Bool

    init(look: WatchLook, reading: NowReading?) {
        isLight = look == .light
        if isLight {
            background = Color(red: 0xF4 / 255, green: 0xF4 / 255, blue: 0xF6 / 255)
            foreground = Color(red: 0x15 / 255, green: 0x17 / 255, blue: 0x1A / 255)
            dim = .black.opacity(0.08)
            key = Color(rgb: reading?.keyLight ?? KeyColor.defaultLight)
            auraOpacity = 0.62
        } else {
            background = .black
            foreground = .white
            dim = .white.opacity(0.16)
            key = Color(rgb: reading?.keyDark ?? KeyColor.defaultDark)
            auraOpacity = 0.9
        }
    }
}

extension Color {
    init(rgb: RGB) {
        self.init(red: rgb.red, green: rgb.green, blue: rgb.blue)
    }
}

/// Covers arrive as small JPEGs; each is decoded once.
@MainActor
enum CoverImages {
    private static var cache: [Data: Image] = [:]

    static func image(_ data: Data?) -> Image? {
        guard let data else { return nil }
        if let known = cache[data] { return known }
        guard let picture = UIImage(data: data) else { return nil }
        if cache.count > 16 { cache.removeAll() }
        let image = Image(uiImage: picture)
        cache[data] = image
        return image
    }
}

extension NowReading {
    /// "38%", for labels.
    var percentText: String { progress.formatted(.percent.precision(.fractionLength(0))) }
}
