import Foundation

/// A book read in another language: a `BookContent` over any other, whose blocks carry their translation where it
/// has been made and their original elsewhere.
public final class TranslatedContent: BookContent, @unchecked Sendable {
    public let base: any BookContent
    public let source: String
    public let target: String
    public let scheduler: TranslationScheduler
    let sources: TranslationSources
    let store: TranslationStore
    private let broadcaster: TranslationUpdates
    /// The book's own language is written right to left, so its "left" is its end.
    private let sourceRightToLeft: Bool

    /// The contents with the titles translated so far, made again when a title comes in.
    private let lock = NSLock()
    private var titled: (version: Int, chapters: [ChapterInfo])?

    /// Creates a translated view of `base` from `source` to `target` (BCP 47 codes) using `translator`.
    /// `cache` is the book's folder in the caches (nil: in memory only); `joinsLine` decides which lines of a plain text file form one paragraph.
    public init(base: any BookContent, source: String, target: String, translator: any ParagraphTranslator,
                cache: TranslationCacheLocation?, tuning: TranslationTuning = TranslationTuning(),
                joinsLine: @escaping TranslationLineJoin = TranslationText.joinsLine) {
        self.base = base
        self.source = source
        self.target = target
        sourceRightToLeft = TranslationText.isRightToLeft(source)
        sources = TranslationSources(base: base, lines: tuning.groupLines, joins: joinsLine, limit: tuning.sourceLimit)
        store = TranslationStore(location: cache, identity: translator.identity, source: source, target: target, memoryLimit: tuning.memoryLimit)
        broadcaster = TranslationUpdates()
        scheduler = TranslationScheduler(sources: sources, store: store, updates: broadcaster, translator: translator, tuning: tuning)
    }

    deinit {
        let scheduler = scheduler
        Task { await scheduler.stop() }
        broadcaster.finish()
        store.flush()
    }

    // MARK: BookContent

    /// The book's facts, in the language it is read in now, so the voice picks a voice of that language.
    public var metadata: BookMetadata {
        var made = base.metadata
        made.language = target
        return made
    }

    /// The original's chapters, titled in translation where the title has been translated.
    public var chapters: [ChapterInfo] {
        let version = store.titleVersion
        if let titled = lock.withLock({ titled }), titled.version == version { return titled.chapters }
        let made = sources.chapters.map { chapter in
            var copy = chapter
            if let title = store.title(chapter.index, digest: TextDigest.of(chapter.title)) { copy.title = title }
            return copy
        }
        lock.withLock { titled = (version, made) }
        return made
    }

    /// The chapter's blocks: translated where the translation has come in, the original elsewhere. Same count and
    /// order as the original's.
    public func blocks(inChapter index: Int) throws -> [Block] {
        let source = try sources.chapter(index)
        let known = store.chapter(index) { source.digests }
        guard !known.blocks.isEmpty else { return source.blocks }
        var blocks = source.blocks
        var memo = TranslationText.StyleMemo(language: target, sourceRightToLeft: sourceRightToLeft)
        for (block, translation) in known.blocks where !translation.failed && blocks.indices.contains(block) {
            blocks[block] = TranslationText.apply(translation, to: blocks[block], memo: &memo)
        }
        return blocks
    }

    /// The original's blocks of a chapter: what is kept in the library (a bookmark's words) is taken from these,
    /// never from the translation.
    public func originalBlocks(inChapter index: Int) -> [Block]? {
        sources.chapterIfAny(index)?.blocks
    }

    public func resource(at path: String) -> Data? { base.resource(at: path) }
    public var fonts: [BookFont] { base.fonts }
    public var chaptersArePages: Bool { base.chaptersArePages }

    /// Chapter and block numbers are the original's, so files, links and anchors lead where they lead there.
    public func chapter(forPath path: String) -> Int? { base.chapter(forPath: path) }

    public func locate(_ reference: String) -> (chapter: Int, block: Int)? { base.locate(reference) }

    /// The note's body as the book has it, translated where its translation has come in. A body not translated yet
    /// is asked for at once, ahead of the window; `updates()` tells when it comes in. A body the text does not hold
    /// (a file outside an EPUB's spine) is translated on its own and shown translated once it is in.
    public func note(_ id: String) -> [Block]? {
        guard let body = base.note(id) else { return nil }
        guard let place = base.locate(id) else { return looseNote(body) }
        guard let source = sources.chapterIfAny(place.chapter) else { return body }
        // Where each block of the body stands in its chapter.
        var indices: [Int] = []
        var index = place.block
        for block in body {
            while index < source.blocks.count, source.blocks[index] != block { index += 1 }
            guard index < source.blocks.count else { return body }
            indices.append(index)
            index += 1
        }
        let refs = indices.map { BlockRef(chapter: place.chapter, block: $0) }
        if refs.contains(where: { state(chapter: $0.chapter, block: $0.block) == .waiting }) {
            let scheduler = scheduler
            Task { await scheduler.request(refs) }
        }
        guard let shown = try? blocks(inChapter: place.chapter) else { return body }
        return indices.map { shown[$0] }
    }

    /// A note body outside the text: each block translated where its translation is in, the rest asked for.
    private func looseNote(_ body: [Block]) -> [Block] {
        var memo = TranslationText.StyleMemo(language: target, sourceRightToLeft: sourceRightToLeft)
        var waiting = false
        let shown = body.map { block -> Block in
            guard TranslationText.cells(of: block) != nil else { return block }
            let digest = TextDigest.of(block.plainText)
            if let found = store.note(digest) { return TranslationText.apply(found, to: block, memo: &memo) }
            if !store.noteGaveUp(digest) { waiting = true }
            return block
        }
        if waiting {
            let scheduler = scheduler
            Task { await scheduler.requestNote(body) }
        }
        return shown
    }

    // MARK: Work

    /// Where the reader and the voice are: the window around them is translated first.
    public func focus(_ focus: TranslationFocus) {
        let scheduler = scheduler
        Task { await scheduler.focus(focus) }
    }

    /// Announcements of blocks (and titles) that are done, translated or kept in the original for good, for the reader
    /// to set them again and the voice to read them.
    public func updates() -> AsyncStream<TranslationUpdate> {
        broadcaster.stream()
    }

    /// Where a block stands.
    public enum BlockState: Sendable, Hashable {
        /// Nothing to translate: a picture, a line, an empty block.
        case none
        /// Not translated yet: the original is shown.
        case waiting
        case translated
        /// The translator gave nothing: the original is shown for good.
        case original
    }

    public func state(chapter: Int, block: Int) -> BlockState {
        guard let source = sources.chapterIfAny(chapter), source.blocks.indices.contains(block), source.digests[block] != nil else { return .none }
        if let found = store.chapter(chapter, digests: { source.digests }).blocks[block] { return found.failed ? .original : .translated }
        return store.gaveUp(chapter: chapter, block: block) ? .original : .waiting
    }

    /// Lets go of what can be read again: translations and original chapters held for chapters away from the reader.
    public func purge() {
        store.purge()
    }

    /// Writes the translations made so far to the cache now.
    public func flush() {
        store.flush()
    }

    // MARK: Coordinates

    /// The translator's name and version, as the cache is keyed by it.
    public var translatorIdentity: String { store.identity }

    /// The translation shown for a block and its map, when there is one.
    public func translation(chapter: Int, block: Int) -> BlockTranslation? {
        translation(chapter, block)
    }

    private func translation(_ chapter: Int, _ block: Int) -> BlockTranslation? {
        guard let source = sources.chapterIfAny(chapter), source.blocks.indices.contains(block) else { return nil }
        guard let found = store.chapter(chapter, digests: { source.digests }).blocks[block], !found.failed else { return nil }
        return found
    }

    /// The offset in the shown (translated) block of an offset in the original block, on a boundary between whole
    /// characters of the shown text.
    public func shownOffset(chapter: Int, block: Int, offset: Int) -> Int {
        guard offset != Int.max, let found = translation(chapter, block) else { return offset }
        return Self.whole(found.translatedOffset(offset), in: shownText(chapter, block, found))
    }

    /// The offset in the original block of an offset in the shown (translated) block, on a boundary between whole
    /// characters of the original.
    public func originalOffset(chapter: Int, block: Int, offset: Int) -> Int {
        guard offset != Int.max, let found = translation(chapter, block) else { return offset }
        return Self.whole(found.originalOffset(offset), in: originalText(chapter, block))
    }

    /// A range of a block, from the shown text to the original. Never empty when the shown range is not.
    public func originalRange(chapter: Int, block: Int, range: Range<Int>) -> Range<Int> {
        let low = originalOffset(chapter: chapter, block: block, offset: range.lowerBound)
        var high = originalOffset(chapter: chapter, block: block, offset: range.upperBound)
        if !range.isEmpty, high <= low { high = low + Self.characterLength(at: low, in: originalText(chapter, block)) }
        return low..<max(high, low)
    }

    /// A range of a block, from the original to the shown text, as a highlight is drawn over the translation.
    public func shownRange(chapter: Int, block: Int, range: Range<Int>) -> Range<Int> {
        let low = shownOffset(chapter: chapter, block: block, offset: range.lowerBound)
        var high = shownOffset(chapter: chapter, block: block, offset: range.upperBound)
        if !range.isEmpty, high <= low {
            let text = translation(chapter, block).flatMap { shownText(chapter, block, $0) }
            high = low + Self.characterLength(at: low, in: text)
        }
        return low..<max(high, low)
    }

    // The map between the two texts is proportional between its anchors, so a mapped offset may fall inside a
    // character of several UTF-16 units (an emoji, a letter with its marks); it is moved to the nearer boundary.
    // A text whose every character is one unit has no such places and is not looked at again.

    /// The original block's plain text, when it has characters of more than one unit.
    private func originalText(_ chapter: Int, _ block: Int) -> NSString? {
        guard let source = sources.chapterIfAny(chapter), source.blocks.indices.contains(block) else { return nil }
        let text = source.blocks[block].plainText
        return text.utf16.count == text.count ? nil : text as NSString
    }

    /// The shown block's plain text, when its translated words have characters of more than one unit (the rest of
    /// the block is the original's and is mapped exactly).
    private func shownText(_ chapter: Int, _ block: Int, _ found: BlockTranslation) -> NSString? {
        guard found.text.utf16.count != found.text.count, let source = sources.chapterIfAny(chapter),
              source.blocks.indices.contains(block) else { return nil }
        return TranslationText.apply(found, to: source.blocks[block], language: target, sourceRightToLeft: sourceRightToLeft).plainText as NSString
    }

    /// `offset` moved to the nearer boundary between whole characters of `text` (the earlier one on a tie).
    static func whole(_ offset: Int, in text: NSString?) -> Int {
        guard let text, offset > 0, offset < text.length else { return offset }
        let character = text.rangeOfComposedCharacterSequence(at: offset)
        guard character.location != offset else { return offset }
        return offset - character.location <= NSMaxRange(character) - offset ? character.location : NSMaxRange(character)
    }

    /// The length of the whole character that starts at `offset`; 1 where every character is one unit.
    private static func characterLength(at offset: Int, in text: NSString?) -> Int {
        guard let text, offset >= 0, offset < text.length else { return 1 }
        return text.rangeOfComposedCharacterSequence(at: offset).length
    }

    /// An exact place in the shown chapter, as a place in the original chapter.
    public func original(_ anchor: TextAnchor) -> TextAnchor {
        guard let source = sources.chapterIfAny(anchor.chapter), !source.blocks.isEmpty else { return anchor }
        let offset = originalOffset(chapter: anchor.chapter, block: anchor.block, offset: anchor.offset)
        return ChapterText.anchor(chapter: anchor.chapter, block: anchor.block, offset: offset, in: source.blocks, starts: source.starts)
    }

    /// An exact place in the original chapter, as a place in the shown chapter.
    public func shown(_ anchor: TextAnchor) -> TextAnchor {
        guard let blocks = try? blocks(inChapter: anchor.chapter), !blocks.isEmpty else { return anchor }
        let offset = shownOffset(chapter: anchor.chapter, block: anchor.block, offset: anchor.offset)
        return ChapterText.anchor(chapter: anchor.chapter, block: anchor.block, offset: offset, in: blocks)
    }

    /// The first characters of a block that a place keeps to find it again, as the reader takes them.
    public static let snippetLength = 48

    /// A place the reader made on the shown text, in the original's terms, ready to be stored: its offset and
    /// character mapped, its snippet and chapter title the original's, and its share of the chapter counted in the
    /// original.
    public func original(_ position: ReadingPosition) -> ReadingPosition {
        guard let source = sources.chapterIfAny(position.chapter), source.blocks.indices.contains(position.block) else { return position }
        var made = position
        let block = position.block
        if let offset = position.offset, offset != Int.max {
            let mapped = min(originalOffset(chapter: position.chapter, block: block, offset: offset), source.length(block))
            made.offset = mapped
            made.char = position.char.map { _ in source.starts[block] + mapped }
            if source.total > 0 { made.fractionInChapter = Double(source.starts[block] + mapped) / Double(source.total) }
        } else if position.char != nil {
            made.char = source.starts[block]
        }
        if !position.snippet.isEmpty { made.snippet = String(source.blocks[block].plainText.prefix(Self.snippetLength)) }
        if !position.chapterTitle.isEmpty, sources.chapters.indices.contains(position.chapter) {
            made.chapterTitle = sources.chapters[position.chapter].title
        }
        return made
    }

    /// A stored place (in the original's terms) as an exact place in the shown chapter: found in the original
    /// first, as the reader always finds places, then mapped.
    public func shownAnchor(for position: ReadingPosition) -> TextAnchor {
        let chapter = position.resolvedChapter(in: sources.chapters)
        guard let source = sources.chapterIfAny(chapter) else { return TextAnchor(chapter: chapter, char: 0, block: 0, offset: 0) }
        return shown(position.resolvedAnchor(in: source.blocks, chapter: chapter))
    }

    /// A search hit found in the shown text, in the original's terms.
    public func original(_ hit: SearchHit) -> SearchHit {
        var made = hit
        let range = originalRange(chapter: hit.chapter, block: hit.block, range: hit.offset..<(hit.offset + hit.length))
        made.offset = range.lowerBound
        made.length = range.count
        return made
    }

    /// A search hit found in the original, where it is shown.
    public func shown(_ hit: SearchHit) -> SearchHit {
        var made = hit
        let range = shownRange(chapter: hit.chapter, block: hit.block, range: hit.offset..<(hit.offset + hit.length))
        made.offset = range.lowerBound
        made.length = range.count
        return made
    }
}
