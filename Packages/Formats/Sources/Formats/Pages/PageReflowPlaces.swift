import Foundation
import ReaderCore

public extension CombinedContent {
    /// The book's files of pages with a text layer: Adapted can set their text. False for a book of text, a comic and a
    /// scan without text.
    var adaptable: Bool {
        let pages = parts.compactMap { ($0 as? PageBookContent)?.pages ?? ($0 as? PageReflowContent)?.pages }
        return pages.count == parts.count && pages.contains { $0.hasText }
    }

    /// The book is shown Adapted: its files of pages are read through `PageReflowContent`.
    var isAdapted: Bool { parts.contains { $0 is PageReflowContent } }

    /// The book as `mode` shows it: Adapted reads each file of pages through `PageReflowContent`, Original
    /// through `PageBookContent`; the same chapters either way (chapter = page), with the files' hidden pages and
    /// renamed titles. A book that cannot be adapted is returned as it is.
    func laidOut(_ mode: PageLayoutMode, files: [BookFile], scatteredText: Bool = false) -> CombinedContent {
        guard adaptable else { return self }
        let originals = parts.map { ($0 as? PageReflowContent)?.base ?? $0 }
        switch mode {
        case .original:
            guard isAdapted else { return self }
            return CombinedContent(parts: originals, files: files)
        case .adapted:
            if isAdapted, parts.allSatisfy({ ($0 as? PageReflowContent)?.scatteredText ?? true == scatteredText }) { return self }
            let adapted: [any BookContent] = originals.map { part in
                (part as? PageBookContent).map { PageReflowContent($0, scatteredText: scatteredText) } ?? part
            }
            return CombinedContent(parts: adapted, files: files)
        }
    }
}

/// Places in a book of pages shown Adapted, and the Original places the library keeps for it.
public struct PageReflowPlaces: Sendable {
    public let content: CombinedContent
    /// The book's rules for the page, as the blocks shown were read with.
    public let rules: [TextReplacement]

    /// Nil unless the content is shown Adapted.
    public init?(_ content: CombinedContent, rules: [TextReplacement] = []) {
        guard content.isAdapted else { return nil }
        self.content = content
        self.rules = rules
    }

    private func reflow(_ chapter: Int) -> (content: PageReflowContent, page: Int)? {
        guard let place = content.locate(chapter), let reflow = content.parts[place.part] as? PageReflowContent else { return nil }
        return (reflow, place.local)
    }

    /// Where the places of a block as shown, its words replaced by the rules, are in the block's own words.
    private func words(of adapted: PageReflowPage, block: Int) -> ReplacementMap {
        guard !rules.isEmpty, adapted.blocks.indices.contains(block) else { return .identity }
        return rules.replacementMap(of: adapted.blocks[block].plainText, scopes: [.book])
    }

    /// A place as the adapted view shows it. A kept place (block 0) is found by its offset in the page string; one kept
    /// by Original without an offset, by how far down its page it is (`withinPage`), or at the page's first word past
    /// its running head. A place already in the adapted view's terms (a block after the first) stays as it is, and so
    /// does a place in block 0 at the same offset: both views agree there, so the map can be applied twice.
    public func shown(_ place: ReadingPosition) -> ReadingPosition {
        guard place.block == 0, let (reflow, page) = reflow(place.chapter), let adapted = try? reflow.page(page) else { return place }
        var out = place
        out.snippet = ""
        let offset = place.offset ?? 0
        if offset == .max {
            // Past the page's text (the closing page of the book): the end of its last block.
            out.block = max(adapted.blocks.count - 1, 0)
            out.char = nil
            return out
        }
        // A place this map already showed in block 0 keeps its character in the page string and its offset in the
        // block's replaced words; with a rule before it the two differ, and it stays as it is, so the map can still be
        // applied twice.
        if !rules.isEmpty, let char = place.char, char != offset, adapted.starts.first == 0,
           words(of: adapted, block: 0).result(of: char) == offset {
            return place
        }
        let found: (block: Int, offset: Int)?
        if offset > 0 {
            found = adapted.adapted(offset: offset)
        } else if place.withinPage > 0, let below = reflow.offset(page: page, within: place.withinPage) {
            found = adapted.adapted(offset: below)
        } else {
            found = adapted.firstVisible ?? adapted.adapted(offset: 0)
        }
        guard let found else { return place }
        out.block = found.block
        out.offset = words(of: adapted, block: found.block).result(of: found.offset)
        out.char = adapted.original(block: found.block, offset: found.offset)
        return out
    }

    /// A place of the adapted view as the library keeps it: block 0 at its offset in the page string, the page's first
    /// words as its snippet, and how far down the page it is as its share of the chapter, which Original scrolls to.
    public func stored(_ place: ReadingPosition) -> ReadingPosition {
        guard let (reflow, page) = reflow(place.chapter), let adapted = try? reflow.page(page) else { return place }
        var out = place
        out.block = 0
        out.snippet = String(adapted.blocks.map(\.plainText).joined().prefix(48))
        if place.offset == .max {
            out.char = nil
            return out
        }
        let own = words(of: adapted, block: place.block).source(of: place.offset ?? 0)
        let offset = adapted.original(block: place.block, offset: own)
        out.offset = offset
        out.char = offset
        out.fractionInChapter = reflow.within(page: page, offset: offset)
        return out
    }

    /// A kept highlight as the adapted view shows it: its start in its block, and its length within that block (a
    /// highlight made in Original over a paragraph break shows its first paragraph's part). Its text is the text the
    /// adapted view sets there ("beautiful" for a kept "beau-\ntiful"), so the passage is found in the set text; what
    /// the library keeps is not changed.
    public func shown(_ mark: Highlight) -> Highlight {
        guard mark.position.block == 0, let (reflow, page) = reflow(mark.chapter), let adapted = try? reflow.page(page),
              let first = adapted.adapted(range: mark.start..<(mark.start + max(mark.length, 0))).first else { return mark }
        var out = mark
        out.position = shown(mark.position)
        let map = words(of: adapted, block: first.block)
        let start = map.result(of: first.range.lowerBound)
        out.position.block = first.block
        out.position.offset = start
        out.position.char = mark.start
        out.length = map.result(of: first.range.upperBound, end: true) - start
        out.text = Self.shownText(adapted.blocks[first.block].runs, first.range)
        return out
    }

    /// The text the reader sets for a span of a block's runs, by the stand-ins of the setter (`Paginator.segments`):
    /// hidden runs and split-word hyphens left out, a wrap one space unless a space or a split-word hyphen comes just
    /// before it. Spaces are kept as they are; passages are matched with spaces squeezed.
    static func shownText(_ runs: [TextRun], _ range: Range<Int>) -> String {
        var out = ""
        var offset = 0
        var lastWasSpace = false
        for run in runs {
            let units = run.text.utf16
            let start = offset
            offset += units.count
            switch run.role {
            case .hidden?:
                continue
            case .wrapHyphen?:
                lastWasSpace = true
            case .wrap?:
                guard !lastWasSpace else { continue }
                lastWasSpace = true
                if start < range.upperBound, offset > range.lowerBound { out += " " }
            default:
                guard let last = run.text.unicodeScalars.last else { continue }
                lastWasSpace = last == " " || last == "\t" || last == "\u{A0}" || last == "\u{3000}"
                let from = max(range.lowerBound - start, 0), to = min(range.upperBound - start, units.count)
                guard from < to else { continue }
                let slice = Array(units)[from..<to]
                out += String(decoding: slice, as: UTF16.self)
            }
        }
        return out
    }

    /// A highlight made in the adapted view as the library keeps it.
    public func stored(_ mark: Highlight) -> Highlight {
        guard let (reflow, page) = reflow(mark.chapter), let adapted = try? reflow.page(page) else { return mark }
        var out = mark
        out.position = stored(mark.position)
        let map = words(of: adapted, block: mark.block)
        let start = adapted.original(block: mark.block, offset: map.source(of: mark.start))
        out.length = adapted.original(block: mark.block, offset: map.source(of: mark.start + mark.length, end: true)) - start
        return out
    }

    /// A kept bookmark as the adapted view shows it.
    public func shown(_ mark: Bookmark) -> Bookmark {
        var out = mark
        out.position = shown(mark.position)
        return out
    }

    /// A bookmark made in the adapted view as the library keeps it.
    public func stored(_ mark: Bookmark) -> Bookmark {
        var out = mark
        out.position = stored(mark.position)
        return out
    }
}

public extension PageReflowPlaces {
    /// The voice's place in one view of a book of pages (`old`), as the other view (`new`) shows it: Original and
    /// Adapted switched while the voice reads. Adapted places go through the views' maps. Original reads its page
    /// with the book's rules for the page applied too (`Block.applying`), while the places it keeps are in the page
    /// string as the file has it, so an Original place is mapped through the rules on its way in and out. Without
    /// rules no page is read.
    static func voicePlace(_ place: ReadingPosition, from old: CombinedContent, to new: CombinedContent,
                           rules: [TextReplacement]) -> ReadingPosition {
        let before = PageReflowPlaces(old, rules: rules), after = PageReflowPlaces(new, rules: rules)
        var kept = place
        if let before {
            kept = before.stored(place)
        } else if let offset = place.offset, offset != .max {
            kept.offset = pageWords(of: old, chapter: place.chapter, rules: rules).source(of: offset)
        }
        if let after { return after.shown(kept) }
        var shown = kept
        if let offset = kept.offset, offset != .max {
            shown.offset = pageWords(of: new, chapter: kept.chapter, rules: rules).result(of: offset)
        }
        return shown
    }

    /// Where the places of an Original page's text, the rules applied, are in its page string.
    private static func pageWords(of content: CombinedContent, chapter: Int, rules: [TextReplacement]) -> ReplacementMap {
        guard rules.contains(where: { $0.enabled && $0.scope == .book && !$0.find.isEmpty }),
              let text = (try? content.blocks(inChapter: chapter))?.first?.plainText else { return .identity }
        return rules.replacementMap(of: text, scopes: [.book])
    }
}
