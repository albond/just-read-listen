import CoreText
import Foundation
import ReaderCore

/// The lines of paragraphs already set, kept so that a chapter set again with a few changed paragraphs reuses the rest.
/// Bounded by size; emptied on a memory warning.
public final class ParagraphLineCache: @unchecked Sendable {
    struct Key: Hashable, @unchecked Sendable {
        let text: NSAttributedString
        let shape: ParagraphShape
        let width: CGFloat
        let ascent: CGFloat
        let descent: CGFloat
        let extra: CGFloat
        let space: CGFloat
        let hyphenation: Locale?
        let softHyphens: Bool
        let kerned: Bool
        private let digest: Int

        /// Nil for a paragraph with a picture in its lines: its run delegate is made anew with every set of segments
        /// and compares by identity, so it would never be found again.
        init?(stretch: TextStretch, paragraph shape: ParagraphShape, end: Int, width: CGFloat, metrics: Typography.Metrics, kerned: Bool) {
            let start = shape.range.location
            let range = NSRange(location: start, length: end - start)
            var picture = false
            stretch.text.enumerateAttribute(InlineMarks.delegateKey, in: range, options: .longestEffectiveRangeNotRequired) { value, _, stop in
                if value != nil {
                    picture = true
                    stop.pointee = true
                }
            }
            if picture { return nil }
            text = stretch.text.attributedSubstring(from: range)
            // Where the paragraph stands in its stretch, and the space around it, do not change its lines.
            var own = shape
            own.range.location = 0
            own.before = 0
            own.after = 0
            self.shape = own
            self.width = width
            ascent = metrics.ascent
            descent = metrics.descent
            extra = metrics.extra
            space = metrics.space
            hyphenation = stretch.hyphenation
            softHyphens = stretch.softHyphens
            self.kerned = kerned
            var hasher = Hasher()
            // The text's own hash (its characters); equal texts give equal hashes, and `==` compares them whole.
            hasher.combine(text.hash)
            hasher.combine(text.length)
            hasher.combine(own)
            hasher.combine(width)
            digest = hasher.finalize()
        }

        static func == (a: Key, b: Key) -> Bool {
            a.digest == b.digest && a.width == b.width && a.ascent == b.ascent && a.descent == b.descent && a.extra == b.extra
                && a.space == b.space && a.softHyphens == b.softHyphens && a.kerned == b.kerned && a.hyphenation == b.hyphenation
                && a.shape == b.shape && a.text.isEqual(to: b.text)
        }

        func hash(into hasher: inout Hasher) { hasher.combine(digest) }
    }

    /// One line of a paragraph, without where the paragraph stands: its characters from the paragraph's start, and
    /// the heights the line adds up from its top.
    struct Line {
        let line: CTLine
        let x: CGFloat
        let ascent: CGFloat
        let descent: CGFloat
        let leading: CGFloat
        let start: Int
        let length: Int
        let hyphenated: Bool
        let width: CGFloat
        let advance: CGFloat
        let paint: LinePaint?

        init(_ line: TypesetLine, paragraphStart: Int) {
            self.line = line.line
            x = line.x
            ascent = line.ascent
            descent = line.descent
            leading = line.leading
            start = line.range.location - paragraphStart
            length = line.range.length
            hyphenated = line.hyphenated
            width = line.width
            advance = line.advance
            paint = line.paint
        }

        /// The line with its top at `y` in a paragraph starting at `paragraphStart`: what `Typesetter.Shaper.finish`
        /// makes there, every height added in the same order.
        func placed(top y: CGFloat, paragraphStart: Int, heading: Bool, extra: CGFloat) -> TypesetLine {
            TypesetLine(line: line, x: x, top: y, baseline: y + ascent, ascent: ascent, descent: descent,
                        bottom: y + ascent + descent + leading + extra, range: NSRange(location: paragraphStart + start, length: length),
                        heading: heading, hyphenated: hyphenated, width: width, advance: advance, leading: leading, paint: paint)
        }
    }

    private struct Slot {
        let lines: [Line]
        let cost: Int
        var used: UInt64
    }

    /// Bytes a kept line holds once no column holds it too (its CTLine and runs), and bytes a character of a kept
    /// paragraph's text holds (the key's copy with its attributes): measured on a phone-width column, rounded up.
    static let lineCost = 2_048
    static let characterCost = 8

    public let limit: Int
    private let lock = NSLock()
    private var slots: [Key: Slot] = [:]
    private var cost = 0
    private var clock: UInt64 = 0
    private var registration: MemoryPressure.Registration?
    /// Columns set before keeping began, taken apart the first time a paragraph is looked for.
    private var pending: [ChapterLines] = []
    private var _hits = 0
    private var _misses = 0

    /// - Parameter limit: Bytes the kept lines and their texts may hold together.
    public init(limit: Int = ProcessMemory.budget(share: 256, lower: 8 << 20, upper: 32 << 20)) {
        self.limit = max(limit, 0)
        registration = MemoryPressure.shared.register { [weak self] in self?.removeAll() }
    }

    /// How often a paragraph was found, and how often it was set; for the tests.
    public var hits: Int { lock.withLock { _hits } }
    public var misses: Int { lock.withLock { _misses } }
    /// Paragraphs kept.
    public var count: Int { lock.withLock { slots.count } }

    /// Keeps the paragraphs of columns set already (searched ones; a column from a stored table has no lines of its own),
    /// so the first chapter set again after keeping began finds them too. They are taken apart later, by whoever sets
    /// a chapter next, never by the caller.
    public func adopt(_ columns: [ChapterLines]) {
        let searched = columns.filter { !$0.isGiven && $0.isComplete }
        guard !searched.isEmpty else { return }
        lock.withLock { pending += searched }
    }

    public func removeAll() {
        lock.withLock {
            slots = [:]
            pending = []
            cost = 0
        }
    }

    func lines(for key: Key) -> [Line]? {
        lock.withLock {
            takeApartPending()
            guard var slot = slots[key] else {
                _misses += 1
                return nil
            }
            _hits += 1
            clock += 1
            slot.used = clock
            slots[key] = slot
            return slot.lines
        }
    }

    func keep(_ lines: [Line], for key: Key) {
        guard !lines.isEmpty else { return }
        lock.withLock { put(lines, for: key) }
    }

    private func put(_ lines: [Line], for key: Key) {
        clock += 1
        if let old = slots[key] { cost -= old.cost }
        let added = lines.count * Self.lineCost + key.text.length * Self.characterCost
        slots[key] = Slot(lines: lines, cost: added, used: clock)
        cost += added
        guard cost > limit else { return }
        // Down to three quarters of the limit at once, so a full cache sorts its paragraphs seldom.
        let target = limit / 4 * 3
        for (key, slot) in slots.sorted(by: { $0.value.used < $1.value.used }) {
            guard cost > target else { break }
            slots[key] = nil
            cost -= slot.cost
        }
    }

    private func takeApartPending() {
        guard !pending.isEmpty else { return }
        let columns = pending
        pending = []
        for column in columns {
            let metrics = column.typography.metrics
            for (number, segment) in column.segments.enumerated() {
                guard case .text(let stretch) = segment, column.lines.indices.contains(number) else { continue }
                let lines = column.lines[number]
                guard !lines.isEmpty else { continue }
                let kerned = Typesetter.Shaper.isKerned(stretch.text)
                let length = stretch.text.length
                var next = 0
                for shape in stretch.paragraphs {
                    let start = shape.range.location, end = min(start + shape.range.length, length)
                    guard start < end else { continue }
                    while next < lines.count, lines[next].range.location < start { next += 1 }
                    var last = next
                    while last < lines.count, lines[last].range.location < end { last += 1 }
                    guard last > next else { continue }
                    if let key = Key(stretch: stretch, paragraph: shape, end: end, width: column.width, metrics: metrics, kerned: kerned),
                       slots[key] == nil { put(lines[next..<last].map { Line($0, paragraphStart: start) }, for: key) }
                    next = last
                }
            }
        }
    }
}
