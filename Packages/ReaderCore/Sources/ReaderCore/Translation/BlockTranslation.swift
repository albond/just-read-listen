import Foundation

/// A place that is the same in a block's original and in its translation, both in UTF-16 units of the block's
/// plain text.
public struct OffsetPair: Hashable, Sendable {
    public var original: Int
    public var translated: Int

    public init(original: Int, translated: Int) {
        self.original = original
        self.translated = translated
    }
}

/// The translation of one block and the map between its two texts.
///
/// The block keeps its number: a chapter of the translated book has the same blocks as the original, so block starts
/// match exactly. Inside a block the map is exact at its anchors (the start of the translated words, the start of each
/// piece a long paragraph was cut into, their end) and proportional between them.
public struct BlockTranslation: Hashable, Sendable {
    /// Digest of the original block's plain text: the translation belongs to that text only.
    public var digest: UInt64
    /// What stands in for the block's translatable words (`BlockParts.joined`), their outer spaces kept.
    public var text: String
    /// Matching places from `(0, 0)` to `(original length, translated length)`, neither side ever going back.
    public var anchors: [OffsetPair]
    /// The translator gave nothing for it: the original is shown and the map is the identity.
    public var failed: Bool

    public init(digest: UInt64, text: String, anchors: [OffsetPair], failed: Bool = false) {
        self.digest = digest
        self.text = text
        self.anchors = anchors
        self.failed = failed
    }

    /// The block could not be translated: it keeps its original.
    public static func failure(digest: UInt64, length: Int) -> BlockTranslation {
        BlockTranslation(digest: digest, text: "", anchors: [OffsetPair(original: 0, translated: 0), OffsetPair(original: length, translated: length)],
                         failed: true)
    }

    public var originalLength: Int { anchors.last?.original ?? 0 }
    public var translatedLength: Int { anchors.last?.translated ?? 0 }

    /// The offset in the translation of an offset in the original.
    public func translatedOffset(_ original: Int) -> Int {
        Self.map(original, anchors.map { ($0.original, $0.translated) })
    }

    /// The offset in the original of an offset in the translation.
    public func originalOffset(_ translated: Int) -> Int {
        Self.map(translated, anchors.map { ($0.translated, $0.original) })
    }

    /// Piecewise-linear map through anchors increasing on both sides. At an anchor shared by several pairs (a span of
    /// one side that is empty on the other) the last pair wins.
    static func map(_ value: Int, _ pairs: [(from: Int, to: Int)]) -> Int {
        guard let last = pairs.last else { return value }
        let at = min(max(value, 0), last.from)
        var index = 0
        while index + 1 < pairs.count, pairs[index + 1].from <= at { index += 1 }
        let low = pairs[index]
        guard index + 1 < pairs.count else { return low.to }
        let high = pairs[index + 1]
        let span = high.from - low.from
        guard span > 0 else { return low.to }
        return low.to + Int((Double(at - low.from) * Double(high.to - low.to) / Double(span)).rounded())
    }

    /// Roughly the bytes it holds in memory.
    var cost: Int { 48 + text.utf8.count * 2 + anchors.count * 16 }
}

/// A chapter title in the translation, for the contents.
public struct TitleTranslation: Hashable, Sendable {
    public var digest: UInt64
    public var text: String

    public init(digest: UInt64, text: String) {
        self.digest = digest
        self.text = text
    }
}

/// What is known of one chapter's translation: every block translated or given up so far.
public struct ChapterTranslation: Sendable, Hashable {
    public var blocks: [Int: BlockTranslation] = [:]

    public init(blocks: [Int: BlockTranslation] = [:]) {
        self.blocks = blocks
    }

    var cost: Int { 64 + blocks.values.reduce(0) { $0 + $1.cost } }
}

/// A 64-bit FNV-1a digest of text by its UTF-16 units: stable across launches and builds, unlike `hashValue`.
public enum TextDigest {
    public static func of(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for unit in text.utf16 {
            hash ^= UInt64(unit & 0xFF)
            hash = hash &* 0x0000_0100_0000_01B3
            hash ^= UInt64(unit >> 8)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return hash
    }
}
