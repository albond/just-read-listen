import Foundation

/// How the reader reads a book of text in translation: where Translate is offered, and how the text is
/// laid out while a translation is shown.
public enum ReadingTranslation {
    /// Whether the reader offers to translate the text of the open book: text the reader lays out itself (a book of
    /// pictures is translated on its pages), on a device with Apple's translator on it (iPhone, iPad, Mac), while
    /// Settings › Features has it on.
    public static func offered(content: ReaderCapabilities, hasTranslator: Bool, featureOn: Bool) -> Bool {
        hasTranslator && featureOn && content.contains(.flowingText) && !content.contains(.pictures)
    }

    /// What a book of text can do here: `ReaderCapabilities.flowingBook`, translatable where `offered` says so.
    public static func capabilities(hasTranslator: Bool, featureOn: Bool) -> ReaderCapabilities {
        var content = ReaderCapabilities.flowingBook
        if offered(content: content, hasTranslator: hasTranslator, featureOn: featureOn) { content.insert(.translatable) }
        return content
    }

    /// How the text is shown: a translation is read in one scrolling column, whatever reading mode and columns are
    /// chosen, since the place is kept by paragraph and a column keeps it best. The choices themselves stay as they
    /// are, so they are back the moment the translation is off.
    public static func layout(chosenPages: Bool, twoColumns: Bool, translating: Bool) -> (pages: Bool, columns: Int) {
        guard !translating else { return (false, 1) }
        return (chosenPages || twoColumns, twoColumns ? 2 : 1)
    }
}

extension TranslatedContent {
    /// Whether a block's translation is still to come: its original is shown meanwhile, and the voice waits for it.
    public func isWaiting(chapter: Int, block: Int) -> Bool {
        state(chapter: chapter, block: block) == .waiting
    }

    /// A place kept in the original's terms (a bookmark), as a place in the shown text: the same block, its offset
    /// mapped. Nothing is looked for, so it is cheap enough for every move of the screen.
    public func shownPlace(_ position: ReadingPosition) -> ReadingPosition {
        guard let offset = position.offset else { return position }
        var made = position
        made.offset = shownOffset(chapter: position.chapter, block: position.block, offset: offset)
        return made
    }

    /// A highlight kept in the original, as it is drawn over the shown text: its start and length mapped, and its
    /// words the shown ones, so the page finds it where it is drawn. `shown` is its block as shown; a highlight in a
    /// block not translated yet is drawn as it is.
    public func shown(_ mark: Highlight, block shown: Block?) -> Highlight {
        guard let shown, translation(chapter: mark.chapter, block: mark.block) != nil else { return mark }
        let range = shownRange(chapter: mark.chapter, block: mark.block, range: mark.start..<max(mark.end, mark.start))
        let text = shown.plainText as NSString
        let low = min(range.lowerBound, text.length), high = min(range.upperBound, text.length)
        var made = mark
        made.position.offset = low
        made.position.char = nil
        made.length = high - low
        made.text = text.substring(with: NSRange(location: low, length: high - low))
        return made
    }

    /// A highlight made on the shown text, as it is kept: in the original's terms, with the original's words. The
    /// start and the end are mapped through the paragraph's map, exact at sentence starts and proportional inside.
    public func original(_ mark: Highlight) -> Highlight {
        guard let source = sources.chapterIfAny(mark.chapter), source.blocks.indices.contains(mark.block),
              translation(chapter: mark.chapter, block: mark.block) != nil else { return mark }
        let range = originalRange(chapter: mark.chapter, block: mark.block, range: mark.start..<max(mark.end, mark.start))
        let text = source.blocks[mark.block].plainText as NSString
        let low = min(range.lowerBound, text.length), high = min(range.upperBound, text.length)
        var made = mark
        made.position = original(mark.position)
        made.position.offset = low
        if made.position.char != nil { made.position.char = source.starts[mark.block] + low }
        made.length = high - low
        made.text = text.substring(with: NSRange(location: low, length: high - low))
        return made
    }
}
