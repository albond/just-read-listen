import Foundation

/// Decides when a change is worth a complication update. Complications have a small daily budget, so a new
/// sentence is not one; a new book, a new chapter, starting or stopping, or a whole percent more is. Starting and
/// stopping wait `playingInterval` after the last update, so many quick toggles cost one; whoever holds the
/// throttle asks again later, and the change then goes.
public struct ComplicationThrottle: Sendable {
    public struct Mark: Hashable, Sendable {
        public var bookID: UUID?
        public var chapter: Int
        public var playing: Bool
        public var progress: Double

        public init(bookID: UUID?, chapter: Int, playing: Bool, progress: Double) {
            self.bookID = bookID
            self.chapter = chapter
            self.playing = playing
            self.progress = progress
        }

        public init(_ reading: NowReading?) {
            self.init(bookID: reading?.bookID, chapter: reading?.chapter ?? 0, playing: reading?.playing ?? false,
                      progress: reading?.progress ?? 0)
        }
    }

    /// The least progress that counts on its own, and the least time between two such updates.
    public var step: Double
    public var minInterval: TimeInterval
    public var playingInterval: TimeInterval
    private(set) var last: Mark?
    private(set) var lastAt: Date?

    public init(step: Double = 0.01, minInterval: TimeInterval = 60, playingInterval: TimeInterval = 15) {
        self.step = step
        self.minInterval = minInterval
        self.playingInterval = playingInterval
    }

    /// True when the complications should be updated for `mark`; the mark is then remembered.
    public mutating func shouldUpdate(_ mark: Mark, now: Date = .now) -> Bool {
        let update = decide(mark, now: now)
        if update {
            last = mark
            lastAt = now
        }
        return update
    }

    private func decide(_ mark: Mark, now: Date) -> Bool {
        guard let last, let lastAt else { return true }
        if mark.bookID != last.bookID || mark.chapter != last.chapter { return true }
        if mark.playing != last.playing { return now.timeIntervalSince(lastAt) >= playingInterval }
        guard abs(mark.progress - last.progress) >= step else { return false }
        return now.timeIntervalSince(lastAt) >= minInterval
    }
}

/// Where the watch app and its complications share the last state: an App Group named after the phone app.
public enum SharedContainer {
    /// The App Group of a bundle: the phone app's identifier with "group." before it. The watch app and its
    /// extension have identifiers that start with the phone app's, and so does the phone's widget extension.
    public static func groupID(forBundleID bundleID: String) -> String {
        var base = bundleID
        if let range = base.range(of: ".watchkitapp") {
            base = String(base[..<range.lowerBound])
        } else if base.hasSuffix(phoneWidgetsSuffix) {
            base = String(base.dropLast(phoneWidgetsSuffix.count))
        }
        return "group." + base
    }

    /// The end of the phone's widget extension's identifier.
    public static let phoneWidgetsSuffix = ".widgets"

    public static let stateKey = "watch.state"
    /// A command a control gave while the watch app was not running, sent when it next starts.
    public static let pendingKey = "watch.pending"

    public static func defaults(bundleID: String? = Bundle.main.bundleIdentifier) -> UserDefaults? {
        guard let bundleID else { return nil }
        return UserDefaults(suiteName: groupID(forBundleID: bundleID))
    }

    public static func save(_ state: RemoteState, to defaults: UserDefaults) {
        // The covers of other books are not needed by the complications.
        var state = state
        state.recent = []
        guard let data = RemoteCodec.data(state) else { return }
        defaults.set(data, forKey: stateKey)
    }

    public static func load(from defaults: UserDefaults) -> RemoteState? {
        guard let data = defaults.data(forKey: stateKey) else { return nil }
        return RemoteCodec.state(from: data)
    }

    public static func savePending(_ command: CommandEnvelope, to defaults: UserDefaults) {
        guard let data = RemoteCodec.data(command) else { return }
        defaults.set(data, forKey: pendingKey)
    }

    /// The pending command, taken out so it is sent once.
    public static func takePending(from defaults: UserDefaults) -> CommandEnvelope? {
        guard let data = defaults.data(forKey: pendingKey) else { return nil }
        defaults.removeObject(forKey: pendingKey)
        return RemoteCodec.command(from: data)
    }
}

/// The key colour of the watch face, taken from the cover's average colour as the concept asks: a light, clear
/// tint on the dark face and a deep one on the light face, whatever the cover.
public enum KeyColor {
    public static let defaultDark = RGB(red: 0x9d / 255, green: 0xb4 / 255, blue: 0xff / 255)
    public static let defaultLight = RGB(red: 0x2f / 255, green: 0x4f / 255, blue: 0xb0 / 255)

    public static func keys(fromAverage rgb: RGB) -> (dark: RGB, light: RGB) {
        let (hue, saturation, _) = hsl(rgb)
        // A grey cover has no colour to give; the app's blue is used.
        guard saturation > 0.08 else { return (defaultDark, defaultLight) }
        let s = min(max(saturation, 0.45), 0.9)
        // Yellows and greens are bright at any lightness: the light face's key is darkened until it reads on
        // near-white, the dark face's lightened until it reads on black.
        var light = 0.36, dark = 0.76
        while luminance(fromHSL(hue, s, light)) > 0.16, light > 0.12 { light -= 0.02 }
        while luminance(fromHSL(hue, s, dark)) < 0.35, dark < 0.9 { dark += 0.02 }
        return (fromHSL(hue, s, dark), fromHSL(hue, s, light))
    }

    static func hsl(_ c: RGB) -> (Double, Double, Double) {
        let r = c.red, g = c.green, b = c.blue
        let high = max(r, g, b), low = min(r, g, b)
        let l = (high + low) / 2
        guard high != low else { return (0, 0, l) }
        let d = high - low
        let s = l > 0.5 ? d / (2 - high - low) : d / (high + low)
        var h: Double
        switch high {
        case r: h = (g - b) / d + (g < b ? 6 : 0)
        case g: h = (b - r) / d + 2
        default: h = (r - g) / d + 4
        }
        h /= 6
        return (h, s, l)
    }

    static func fromHSL(_ h: Double, _ s: Double, _ l: Double) -> RGB {
        func part(_ p: Double, _ q: Double, _ t: Double) -> Double {
            var t = t
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1 / 6 { return p + (q - p) * 6 * t }
            if t < 1 / 2 { return q }
            if t < 2 / 3 { return p + (q - p) * (2 / 3 - t) * 6 }
            return p
        }
        let q = l < 0.5 ? l * (1 + s) : l + s - l * s
        let p = 2 * l - q
        return RGB(red: part(p, q, h + 1 / 3), green: part(p, q, h), blue: part(p, q, h - 1 / 3))
    }

    /// Relative luminance, to check the key stands out from the face.
    public static func luminance(_ c: RGB) -> Double {
        func linear(_ v: Double) -> Double { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(c.red) + 0.7152 * linear(c.green) + 0.0722 * linear(c.blue)
    }
}

/// A sentence cut to what fits on the watch, at a word.
public enum Snippet {
    public static func cut(_ text: String, limit: Int = 140) -> String {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard flat.count > limit else { return flat }
        let prefix = flat.prefix(limit)
        let end = prefix.lastIndex(of: " ") ?? prefix.endIndex
        return String(prefix[..<end]) + "…"
    }
}
