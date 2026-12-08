import Foundation

/// An exact place in a chapter: one character of its text.
/// `char` is a UTF-16 index into the chapter's plain text; `block` and `offset` give the same place within one block.
public struct TextAnchor: Hashable, Sendable, Codable {
    public var chapter: Int
    public var char: Int
    public var block: Int
    public var offset: Int

    public init(chapter: Int, char: Int, block: Int, offset: Int) {
        self.chapter = chapter
        self.char = char
        self.block = block
        self.offset = offset
    }

    /// The anchor in the terms of the block, for comparing places within one chapter.
    public var place: (block: Int, offset: Int) { (block, offset) }

    /// Whether the anchor stands past the last character of the chapter's text: no character on screen opens it, as
    /// on the closing page of a book. `total` is the length of the chapter text (the last of `ChapterText.starts`).
    public func isPastText(total: Int) -> Bool { total > 0 && char >= total }
}

/// Canonical coordinates of a chapter's text.
public enum ChapterText {
    /// Where each block starts in the chapter text, with the chapter's length last: `blocks.count + 1` values.
    public static func starts(of blocks: [Block]) -> [Int] {
        var starts = [0]
        starts.reserveCapacity(blocks.count + 1)
        for block in blocks { starts.append(starts[starts.count - 1] + (block.plainText as NSString).length) }
        return starts
    }

    /// The anchor at a character of a block. The block is kept within the chapter, the offset within the block,
    /// and a character inside a composed sequence (an accented letter, an emoji, a surrogate pair) moves to the
    /// start of the sequence.
    public static func anchor(chapter: Int, block: Int, offset: Int, in blocks: [Block], starts known: [Int]? = nil) -> TextAnchor {
        guard !blocks.isEmpty else { return TextAnchor(chapter: chapter, char: 0, block: 0, offset: 0) }
        let starts = known ?? self.starts(of: blocks)
        let index = min(max(block, 0), blocks.count - 1)
        let length = starts[index + 1] - starts[index]
        var at = min(max(offset, 0), length)
        if at > 0, at < length {
            at = (blocks[index].plainText as NSString).rangeOfComposedCharacterSequence(at: at).location
        }
        return TextAnchor(chapter: chapter, char: starts[index] + at, block: index, offset: at)
    }

    /// The anchor at a character of the chapter text. A character belongs to the block whose text holds it; the
    /// end of the chapter is the end of its last block with text.
    public static func anchor(chapter: Int, char: Int, in blocks: [Block], starts known: [Int]? = nil) -> TextAnchor {
        guard !blocks.isEmpty else { return TextAnchor(chapter: chapter, char: 0, block: 0, offset: 0) }
        let starts = known ?? self.starts(of: blocks)
        let total = starts[blocks.count]
        let target = min(max(char, 0), total)
        // The first start past the character; the block before it holds the character.
        var low = 0, high = blocks.count + 1
        while low < high {
            let middle = (low + high) / 2
            if starts[middle] > target { high = middle } else { low = middle + 1 }
        }
        var block = min(max(low - 1, 0), blocks.count - 1)
        if target == total {
            // At the very end: the last block that has any text.
            while block > 0, starts[block + 1] - starts[block] == 0 { block -= 1 }
        }
        return anchor(chapter: chapter, block: block, offset: target - starts[block], in: blocks, starts: starts)
    }
}

public extension ReadingPosition {
    /// The exact place this position names in a chapter's blocks.
    func resolvedAnchor(in blocks: [Block], chapter index: Int) -> TextAnchor {
        guard !blocks.isEmpty else { return TextAnchor(chapter: index, char: 0, block: 0, offset: 0) }
        let starts = ChapterText.starts(of: blocks)
        let total = starts[blocks.count]
        // The closing page of a book is saved at the end of the last block, as an offset of `Int.max`.
        let saved = min(max(offset ?? 0, 0), total)
        func anchor(_ block: Int, _ offset: Int) -> TextAnchor {
            ChapterText.anchor(chapter: index, block: block, offset: offset, in: blocks, starts: starts)
        }
        let blockMatches = blocks.indices.contains(block) && (snippet.isEmpty || blocks[block].plainText.hasPrefix(snippet))
        if let char, blockMatches, starts[block] + saved == char, saved <= starts[block + 1] - starts[block] {
            return anchor(block, saved)
        }
        if !snippet.isEmpty {
            if blockMatches { return anchor(block, saved) }
            // Nearest by characters when the place knows its character, which also holds when blocks were added
            // or removed above it; by block number otherwise.
            func distance(_ candidate: Int) -> Int {
                if let char { return abs(starts[candidate] + saved - char) }
                return abs(candidate - block)
            }
            var best: Int?
            for (candidate, item) in blocks.enumerated() where item.plainText.hasPrefix(snippet) {
                if best == nil || distance(candidate) < distance(best!) { best = candidate }
            }
            if let best { return anchor(best, saved) }
            // The paragraph may have been joined to a neighbour, or split, by a newer reading of the file: its words
            // are looked for inside the blocks around the saved one, the nearest first (the safety net).
            for distance in 0...8 {
                for candidate in Set([block - distance, block + distance]).sorted() where blocks.indices.contains(candidate) {
                    let text = blocks[candidate].plainText
                    guard let found = text.range(of: snippet) else { continue }
                    return anchor(candidate, text.utf16.distance(from: text.startIndex, to: found.lowerBound) + saved)
                }
            }
        } else if blocks.indices.contains(block) {
            return anchor(block, saved)
        }
        if let char, char >= 0, char <= total {
            return ChapterText.anchor(chapter: index, char: char, in: blocks, starts: starts)
        }
        let share = fractionInChapter.unitClamped
        return ChapterText.anchor(chapter: index, char: Int(share * Double(total)), in: blocks, starts: starts)
    }

    /// This position with its place set to an anchor: block, offset and character together.
    func placed(at anchor: TextAnchor) -> ReadingPosition {
        var copy = self
        copy.block = anchor.block
        copy.offset = anchor.offset
        copy.char = anchor.char
        return copy
    }
}
