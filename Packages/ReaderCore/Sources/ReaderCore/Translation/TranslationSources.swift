import Foundation

/// A chapter of the original book as the translated layer reads it: its blocks, where each starts, the digest of
/// each block's words and the groups they go to the translator in.
struct SourceChapter: Sendable {
    let blocks: [Block]
    /// `ChapterText.starts`: `blocks.count + 1` values, the chapter's length last.
    let starts: [Int]
    /// Digest of each block's plain text; nil for a block with no words to translate.
    let digests: [UInt64?]
    /// The groups of blocks translated together, in order, covering every block.
    let groups: [Range<Int>]
    /// The group of each block.
    let groupOf: [Int]

    init(blocks: [Block], lines: Int, joins: TranslationLineJoin) {
        self.blocks = blocks
        starts = ChapterText.starts(of: blocks)
        var cells = [Int](repeating: 1, count: blocks.count)
        digests = blocks.enumerated().map { index, block in
            guard let count = TranslationText.cells(of: block) else { return nil }
            cells[index] = count
            return TextDigest.of(block.plainText)
        }
        // Only lines of one cell each are joined into one paragraph.
        let counts = cells
        groups = TranslationText.groups(blocks, lines: lines) { blocks, index in
            counts[index] == 1 && counts[index + 1] == 1 && joins(blocks, index)
        }
        var groupOf = [Int](repeating: 0, count: blocks.count)
        for (index, group) in groups.enumerated() {
            for block in group { groupOf[block] = index }
        }
        self.groupOf = groupOf
    }

    func length(_ block: Int) -> Int {
        guard block >= 0, block + 1 < starts.count else { return 0 }
        return starts[block + 1] - starts[block]
    }

    var total: Int { starts.last ?? 0 }

    var cost: Int { ChapterCache.cost(of: blocks) + blocks.count * 40 }
}

/// The original book's chapters for the translated layer, read once and kept within a byte budget; the chapters near
/// the reader stay.
final class TranslationSources: @unchecked Sendable {
    let base: any BookContent
    let lines: Int
    let joins: TranslationLineJoin
    private let cache: CostCache<Int, SourceChapter>

    /// The original's contents, read once: an opened book's chapters never change.
    let chapters: [ChapterInfo]

    init(base: any BookContent, lines: Int, joins: @escaping TranslationLineJoin, limit: Int) {
        self.base = base
        self.lines = lines
        self.joins = joins
        chapters = base.chapters
        cache = CostCache(limit: limit)
    }

    var chapterCount: Int { chapters.count }

    func chapter(_ index: Int) throws -> SourceChapter {
        if let held = cache.value(for: index) { return held }
        let made = SourceChapter(blocks: try base.blocks(inChapter: index), lines: lines, joins: joins)
        cache.set(made, for: index, cost: made.cost)
        return made
    }

    /// The chapter, or nil when the book can't give it.
    func chapterIfAny(_ index: Int) -> SourceChapter? {
        guard index >= 0, index < chapterCount else { return nil }
        return try? chapter(index)
    }

    func pin(_ chapters: Set<Int>) {
        cache.pin(chapters)
    }

    var cost: Int { cache.cost }
}
