/// When the living shelf may play.
public struct LivingShelfGate: Equatable, Sendable {
    /// Seconds the shelf must be left alone before the letters come out.
    public static let idleDelay: Double = 20

    public var enabled: Bool
    public var lowPower: Bool
    public var reduceMotion: Bool
    /// The app is in front.
    public var active: Bool
    /// The shelf is on screen.
    public var visible: Bool
    /// Books with a cover in sight.
    public var books: Int

    public init(enabled: Bool, lowPower: Bool, reduceMotion: Bool, active: Bool, visible: Bool, books: Int) {
        self.enabled = enabled
        self.lowPower = lowPower
        self.reduceMotion = reduceMotion
        self.active = active
        self.visible = visible
        self.books = books
    }

    /// Low Power and Reduce Motion turn it off; a hidden or background shelf never plays.
    public var allowsPlay: Bool { enabled && !lowPower && !reduceMotion && active && visible && books > 0 }
}

/// How fast the shelf scrolls, from its offsets as they come.
public struct ScrollSpeedometer: Sendable {
    private var last: (offset: Double, time: Double)?
    /// Points per second, smoothed a little.
    public private(set) var speed: Double = 0

    public init() {}

    @discardableResult
    public mutating func add(offset: Double, time: Double) -> Double {
        defer { last = (offset, time) }
        guard let last, time > last.time else { return speed }
        let dt = time - last.time
        // After a pause the scroll starts over.
        guard dt < 0.25 else {
            speed = 0
            return speed
        }
        let now = abs(offset - last.offset) / max(dt, 1.0 / 240)
        speed = speed * 0.4 + now * 0.6
        return speed
    }

    /// A flick: more than two screens a second.
    public static func isSharp(speed: Double, viewport: Double) -> Bool { viewport > 0 && speed > 2 * viewport }
}

/// The letters each book sends out: a word of its title.
public enum ShelfCasting {
    /// For each title the longest of its first three words (at most `perBook` letters), trimmed so all books
    /// together send at most `limit` letters; a title without letters sends none.
    public static func glyphs(titles: [String], limit: Int, perBook: Int = 6) -> [[Character]] {
        var words: [[Character]] = titles.map { title in
            let candidates = title.split { !$0.isLetter }.prefix(3)
            let longest = candidates.max { $0.count < $1.count } ?? ""
            return Array(longest.prefix(perBook))
        }
        var total = words.reduce(0) { $0 + $1.count }
        // Longest words give up a letter first, down to one letter each.
        while total > limit, let index = words.indices.filter({ words[$0].count > 1 }).max(by: { words[$0].count < words[$1].count }) {
            words[index].removeLast()
            total -= 1
        }
        // Still too many: the last books keep their letters inside.
        var index = words.count - 1
        while total > limit, index >= 0 {
            total -= words[index].count
            words[index] = []
            index -= 1
        }
        return words
    }
}
