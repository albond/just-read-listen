import Foundation

/// Decides whether a line of a plain text file goes on into the next one, so both go to the translator as one
/// paragraph. `index` is the line; the next block is `index + 1`.
public typealias TranslationLineJoin = @Sendable (_ blocks: [Block], _ index: Int) -> Bool

/// One stretch of a block's runs between two cell breaks (most blocks are one stretch): the runs whose words are
/// translated, and the runs kept as they are (a list marker, a note number, hidden text). Offsets are UTF-16 units
/// from the start of the stretch.
///
/// This, `BlockLayout` and `TranslationText` are the only places that read the payloads of `Block` and `TextRun`.
struct BlockParts: Sendable {
    /// Kept runs before the words.
    var lead: [TextRun] = []
    /// Runs whose words are translated, in order; the breaks of hard-wrapped lines among them.
    var body: [TextRun] = []
    /// Kept runs among the words; the translation is followed by them.
    var inner: [TextRun] = []
    /// Kept runs after the words.
    var trail: [TextRun] = []
    var leadLength = 0
    var innerLength = 0
    var trailLength = 0
    /// Where the region of the words ends: the trailing kept runs start there.
    var bodyEnd = 0
    /// The stretch's length in the block's plain text.
    var length = 0
    /// What the translator reads of the body runs, one after another: their words, a space for a line break of a
    /// hard-wrapped line, nothing for the hyphen before it.
    var joined = ""
    /// Each body run: where it starts in the stretch and in `joined`, and how long it is in each.
    var pieces: [(original: Int, joined: Int, originalLength: Int, joinedLength: Int)] = []
    /// Spaces at the start and the end of `joined`, which are not translated but kept.
    var pre = 0
    var post = 0

    /// `joined` without its outer spaces: what the translator reads.
    var core: String {
        let units = joined as NSString
        return units.substring(with: NSRange(location: pre, length: max(units.length - pre - post, 0)))
    }

    var coreLength: Int { max((joined as NSString).length - pre - post, 0) }

    /// The place in the stretch of a place in `joined`.
    func originalOffset(joined offset: Int) -> Int {
        guard let first = pieces.first else { return leadLength }
        var found = first.original
        for piece in pieces {
            if offset < piece.joined { break }
            found = piece.original + min(offset - piece.joined, piece.originalLength)
        }
        return found
    }
}

/// A block cut at its cell breaks (the " | " between the cells of a table row of FB2, DOCX, ODT or RTF): each cell is
/// translated apart, and the breaks stay where they are.
struct BlockLayout: Sendable {
    var segments: [BlockParts]
    /// The cell breaks, one fewer than the segments.
    var breaks: [TextRun]
    /// Where each segment starts in the block.
    var starts: [Int]
    var length: Int

    var hasWords: Bool { segments.contains { $0.coreLength > 0 } }
}

/// What of a block the translator reads, how a translation is put back into the block, and the map between them.
public enum TranslationText {
    /// Stands between the translations of the cells of one block in `BlockTranslation.text`.
    static let cellSeparator = "\u{1F}"

    // MARK: Runs

    enum RunKind {
        /// Words to translate.
        case words
        /// Kept as it is, where it is: a list marker, a note number, text neither drawn nor spoken.
        case kept
        /// The break between two cells: the cells on both sides are translated apart.
        case cellBreak
    }

    static func kind(_ run: TextRun) -> RunKind {
        switch run.role {
        case .marker?, .noteRef?, .hidden?: .kept
        case .cellBreak?: .cellBreak
        case nil, .generated?, .wrap?, .wrapHyphen?: .words
        }
    }

    /// What the translator reads of a run of words: the line break of a hard-wrapped line is a space, the hyphen
    /// before it is nothing and so is the break after that hyphen, so the word it cut is whole again.
    static func input(of run: TextRun, after previous: TextRun?) -> String {
        switch run.role {
        case .wrap?: previous?.role == .wrapHyphen ? "" : " "
        case .wrapHyphen?: ""
        default: run.text
        }
    }

    /// The runs of a block with words; nil for pictures, separators, blank lines and code, which is never translated.
    static func runs(of block: Block) -> [TextRun]? {
        switch block {
        case .heading(let runs, _, let style), .paragraph(let runs, let style):
            if case .code? = style.role { return nil }
            return runs
        case .image, .separator, .blank:
            return nil
        }
    }

    /// How many cells a block has words in, at a glance: nil when it has nothing to translate, else its number of cells
    /// (1 for all but table rows).
    static func cells(of block: Block) -> Int? {
        guard let runs = runs(of: block) else { return nil }
        var cells = 1
        var words = false
        for run in runs {
            switch kind(run) {
            case .cellBreak: cells += 1
            case .kept: break
            case .words:
                if !words, run.role != .wrap, run.role != .wrapHyphen, run.text.utf16.contains(where: { !isReaderSpace($0) }) { words = true }
            }
        }
        return words ? cells : nil
    }

    /// The block cut into cells, each in its parts; nil when it is not text to translate.
    static func layout(of block: Block) -> BlockLayout? {
        guard let runs = runs(of: block) else { return nil }
        var segments: [BlockParts] = []
        var breaks: [TextRun] = []
        var starts: [Int] = []
        var current: [TextRun] = []
        var offset = 0
        var start = 0
        for run in runs {
            let length = (run.text as NSString).length
            if kind(run) == .cellBreak {
                starts.append(start)
                segments.append(parts(of: current))
                breaks.append(run)
                current = []
                offset += length
                start = offset
            } else {
                current.append(run)
                offset += length
            }
        }
        starts.append(start)
        segments.append(parts(of: current))
        return BlockLayout(segments: segments, breaks: breaks, starts: starts, length: offset)
    }

    static func parts(of runs: [TextRun]) -> BlockParts {
        var parts = BlockParts()
        let first = runs.firstIndex { kind($0) == .words }
        guard let first, let last = runs.lastIndex(where: { kind($0) == .words }) else {
            parts.lead = runs
            parts.leadLength = runs.reduce(0) { $0 + ($1.text as NSString).length }
            parts.length = parts.leadLength
            parts.bodyEnd = parts.length
            return parts
        }
        var offset = 0
        var joined = ""
        var joinedLength = 0
        for (index, run) in runs.enumerated() {
            let length = (run.text as NSString).length
            if index < first {
                parts.lead.append(run)
                parts.leadLength += length
            } else if index > last {
                parts.trail.append(run)
                parts.trailLength += length
            } else if kind(run) != .words {
                parts.inner.append(run)
                parts.innerLength += length
            } else {
                let read = input(of: run, after: index > 0 ? runs[index - 1] : nil)
                let readLength = (read as NSString).length
                parts.body.append(run)
                parts.pieces.append((offset, joinedLength, length, readLength))
                joined += read
                joinedLength += readLength
            }
            offset += length
            if index == last { parts.bodyEnd = offset }
        }
        parts.length = offset
        parts.joined = joined
        let units = joined as NSString
        var pre = 0
        while pre < units.length, isReaderSpace(units.character(at: pre)) { pre += 1 }
        var post = 0
        while post < units.length - pre, isReaderSpace(units.character(at: units.length - 1 - post)) { post += 1 }
        parts.pre = pre
        parts.post = post
        return parts
    }

    // MARK: Putting a translation in

    private static let rightToLeftLanguages: Set<String> = ["ar", "he", "iw", "fa", "ur", "yi", "ps", "sd", "ug", "dv", "ckb", "syr", "nqo"]

    /// Whether a language (BCP 47) is written right to left.
    public static func isRightToLeft(_ language: String) -> Bool {
        let code = language.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        return rightToLeftLanguages.contains(code)
    }

    /// Left and right in a book of one direction, as the start and end sides, so they stay right in the other.
    static func logical(_ align: TextAlign?, rightToLeft: Bool) -> TextAlign? {
        switch align {
        case .left?: rightToLeft ? .end : .start
        case .right?: rightToLeft ? .start : .end
        default: align
        }
    }

    /// The block's style in the translation: in the target language, its direction found from the translated text,
    /// its sides named as start and end.
    static func style(_ style: BlockStyle, language: String, sourceRightToLeft: Bool) -> BlockStyle {
        var made = style
        let rightToLeft = style.direction.map { $0 == .rtl } ?? sourceRightToLeft
        made.language = language
        made.direction = nil
        made.align = logical(style.align, rightToLeft: rightToLeft)
        if var cell = style.table {
            cell.align = logical(cell.align, rightToLeft: rightToLeft)
            made.table = cell
        }
        return made
    }

    /// The run that carries a cell's translation: the look of most of its words (inline emphasis inside a
    /// translated paragraph is not carried over), without what belonged to the original words.
    static func body(_ runs: [TextRun], text: String) -> [TextRun] {
        guard !text.isEmpty else { return [] }
        var found: TextRun?
        var longest = -1
        for run in runs where run.role == nil || run.role == .generated {
            let count = run.text.utf8.count
            if count > longest { found = run; longest = count }
        }
        var run = found ?? runs.max { $0.text.utf8.count < $1.text.utf8.count } ?? TextRun("")
        run.text = text
        run.role = nil
        run.direction = nil
        // Most runs have none of these: each change rebuilds the run's extras.
        if run.link != nil { run.link = nil }
        if run.anchor != nil { run.anchor = nil }
        if run.ruby != nil { run.ruby = nil }
        if run.language != nil { run.language = nil }
        return [run]
    }

    /// The block with its translation in place of its words, in `language`. The plain text of the result is
    /// `translation.translatedLength` long.
    public static func apply(_ translation: BlockTranslation, to block: Block, language: String, sourceRightToLeft: Bool = false) -> Block {
        var memo = StyleMemo(language: language, sourceRightToLeft: sourceRightToLeft)
        return apply(translation, to: block, memo: &memo)
    }

    /// The translated styles of the blocks of one chapter: neighbouring blocks mostly share one style, so its
    /// translated form is made once and shared.
    struct StyleMemo {
        let language: String
        let sourceRightToLeft: Bool
        private var last: (style: BlockStyle, made: BlockStyle)?

        init(language: String, sourceRightToLeft: Bool) {
            self.language = language
            self.sourceRightToLeft = sourceRightToLeft
        }

        mutating func style(_ kept: BlockStyle) -> BlockStyle {
            if let last, last.style == kept { return last.made }
            let made = TranslationText.style(kept, language: language, sourceRightToLeft: sourceRightToLeft)
            last = (kept, made)
            return made
        }
    }

    /// Whether a translation holds more than one cell; a byte search, as this runs for every block shown.
    static func hasCellSeparator(_ text: String) -> Bool {
        var text = text
        return text.withUTF8 { bytes in
            guard let base = bytes.baseAddress, !bytes.isEmpty else { return false }
            return memchr(base, 0x1F, bytes.count) != nil
        }
    }

    static func apply(_ translation: BlockTranslation, to block: Block, memo: inout StyleMemo) -> Block {
        guard !translation.failed, let blockRuns = runs(of: block) else { return block }
        let runs: [TextRun]
        var wordsOnly = true
        for run in blockRuns where run.role != nil && run.role != .generated {
            wordsOnly = false
            break
        }
        if wordsOnly, !hasCellSeparator(translation.text) {
            // Words only, one cell: the common block needs no layout.
            runs = body(blockRuns, text: translation.text)
        } else {
            guard let layout = layout(of: block) else { return block }
            let texts = translation.text.components(separatedBy: cellSeparator)
            guard texts.count == layout.segments.count else { return block }
            var made: [TextRun] = []
            for (index, segment) in layout.segments.enumerated() {
                made += segment.lead + body(segment.body, text: texts[index]) + segment.inner + segment.trail
                if index < layout.breaks.count { made.append(layout.breaks[index]) }
            }
            runs = made
        }
        switch block {
        case .heading(_, let level, let kept):
            return .heading(runs, level: level, style: memo.style(kept))
        case .paragraph(_, let kept):
            return .paragraph(runs, style: memo.style(kept))
        case .image, .separator, .blank:
            return block
        }
    }

    // MARK: Lines of plain text

    private static let sentenceEnds: Set<Character> = [".", "!", "?", "…", "。", "！", "？", "：", ":", ";", "；"]
    private static let closers: Set<Character> = ["\"", "'", "»", "”", "’", ")", "）", "」", "』"]

    /// The usual rule: a line of a plain text file goes on into the next line unless it ends a sentence, a line of a
    /// poem never does, and nothing goes on into an empty line or a line that starts with a space.
    public static let joinsLine: TranslationLineJoin = { blocks, index in
        guard index >= 0, index + 1 < blocks.count,
              case .paragraph(let runs, let style) = blocks[index], style.hardLine, !style.verse,
              case .paragraph(let next, let nextStyle) = blocks[index + 1], nextStyle.hardLine, !nextStyle.verse,
              let first = next.first(where: { !$0.text.isEmpty })?.text.first, !first.isWhitespace
        else { return false }
        let text = runs.map(\.text).joined()
        var tail = text.reversed().drop { $0.isWhitespace }
        guard var last = tail.first else { return false }
        if closers.contains(last) {
            tail = tail.dropFirst()
            guard let before = tail.first else { return false }
            last = before
        }
        return !sentenceEnds.contains(last)
    }

    /// The blocks of a chapter in the groups that go to the translator together: one block each, or lines of a plain
    /// text file that make one paragraph, at most `lines` of them.
    static func groups(_ blocks: [Block], lines: Int, joins: TranslationLineJoin) -> [Range<Int>] {
        var groups: [Range<Int>] = []
        var start = 0
        while start < blocks.count {
            var end = start + 1
            while end < blocks.count, end - start < lines, joins(blocks, end - 1) { end += 1 }
            groups.append(start..<end)
            start = end
        }
        return groups
    }

    // MARK: Pieces

    private static let stops: Set<UInt16> = Set(".!?…。！？".utf16)
    private static let fullStops: Set<UInt16> = Set("。！？".utf16)
    private static let closing: Set<UInt16> = Set("\"'»”’)）」』".utf16)

    /// Cuts a text into pieces of at most `limit` UTF-16 units, at sentence ends where it can, else at spaces, else
    /// between characters. The pieces follow one another; the spaces between them belong to neither.
    static func chunks(_ text: String, limit: Int) -> [Range<Int>] {
        let units = text as NSString
        let length = units.length
        guard length > limit else { return [0..<length] }
        var ranges: [Range<Int>] = []
        var start = 0
        while length - start > limit {
            let end = start + limit
            let floor = start + limit / 3
            var cut: Int?
            // The last sentence end in the window: a stop, closing marks after it, then a space (or a full-width stop).
            var index = end - 1
            while index > floor {
                let unit = units.character(at: index)
                if isReaderSpace(unit) {
                    var mark = index - 1
                    while mark > start, closing.contains(units.character(at: mark)) { mark -= 1 }
                    if stops.contains(units.character(at: mark)) { cut = index; break }
                } else if fullStops.contains(unit) {
                    cut = index + 1
                    break
                }
                index -= 1
            }
            if cut == nil {
                index = end - 1
                while index > floor {
                    if isReaderSpace(units.character(at: index)) { cut = index; break }
                    index -= 1
                }
            }
            var at = cut ?? end
            if cut == nil, at < length {
                let sequence = units.rangeOfComposedCharacterSequence(at: at)
                if sequence.location > start { at = sequence.location }
            }
            ranges.append(start..<at)
            start = at
            // The spaces between two pieces belong to neither.
            while start < length, isReaderSpace(units.character(at: start)) { start += 1 }
        }
        ranges.append(start..<length)
        return ranges
    }

    /// Spreads a translation over the lines it was made from, in the share of their lengths, cutting at spaces (or
    /// anywhere between characters in a script without spaces). One piece per line; a piece may be empty.
    static func distribute(_ text: String, over lengths: [Int]) -> [String] {
        guard lengths.count > 1 else { return [text] }
        let units = text as NSString
        let length = units.length
        let total = lengths.reduce(0, +)
        guard total > 0 else { return [text] + Array(repeating: "", count: lengths.count - 1) }
        var cuts: [Int] = []
        var running = 0
        var previous = 0
        for share in lengths.dropLast() {
            running += share
            let ideal = Int((Double(running) / Double(total) * Double(length)).rounded())
            cuts.append(max(cut(units, near: ideal), previous))
            previous = cuts[cuts.count - 1]
        }
        var pieces: [String] = []
        var start = 0
        for end in cuts + [length] {
            let piece = units.substring(with: NSRange(location: start, length: max(end - start, 0)))
            pieces.append(piece.trimmingCharacters(in: .whitespacesAndNewlines))
            start = max(end, start)
        }
        return pieces
    }

    /// The nearest place to `ideal` to cut a translation at: after a space, or between characters in a script
    /// without spaces.
    private static func cut(_ units: NSString, near ideal: Int) -> Int {
        let length = units.length
        guard ideal > 0, ideal < length else { return min(max(ideal, 0), length) }
        let reach = max(24, length / 8)
        for distance in 0...reach {
            for at in [ideal - distance, ideal + distance] where at > 0 && at < length {
                let unit = units.character(at: at - 1)
                if isReaderSpace(unit) { return at }
                if Script.isUnspaced(unit: unit) || Script.isUnspaced(unit: units.character(at: at)),
                   units.rangeOfComposedCharacterSequence(at: at).location == at { return at }
            }
        }
        return units.rangeOfComposedCharacterSequence(at: ideal).location
    }

    /// What goes between two pieces of text put together: nothing in a script without spaces, a space otherwise.
    static func joiner(after left: String, before right: String) -> String {
        guard let last = left.utf16.last, let first = right.utf16.first else { return "" }
        return Script.isUnspaced(unit: last) || Script.isUnspaced(unit: first) ? "" : " "
    }

    // MARK: The map

    /// The translation of one block, with its anchors.
    /// `pieces` holds each segment's translation (nil keeps the segment's own); `chunkAnchors` holds each segment's exact matching offsets.
    static func translation(of layout: BlockLayout, digest: UInt64, pieces: [String?],
                            chunkAnchors: [[(core: Int, piece: Int)]] = []) -> BlockTranslation {
        var texts: [String] = []
        var anchors: [OffsetPair] = []
        var translatedStart = 0
        for (index, parts) in layout.segments.enumerated() {
            let originalStart = layout.starts[index]
            let made = segment(parts, piece: index < pieces.count ? pieces[index] : nil,
                               chunkAnchors: index < chunkAnchors.count ? chunkAnchors[index] : [])
            texts.append(made.text)
            anchors += made.anchors.map { OffsetPair(original: originalStart + $0.original, translated: translatedStart + $0.translated) }
            translatedStart += made.length
            if index < layout.breaks.count {
                let length = (layout.breaks[index].text as NSString).length
                anchors.append(OffsetPair(original: originalStart + parts.length, translated: translatedStart))
                anchors.append(OffsetPair(original: originalStart + parts.length + length, translated: translatedStart + length))
                translatedStart += length
            }
        }
        return BlockTranslation(digest: digest, text: texts.joined(separator: cellSeparator), anchors: normalised(anchors))
    }

    /// One segment: what stands in for its words, its anchors from its start, and its length in the translation.
    private static func segment(_ parts: BlockParts, piece: String?, chunkAnchors: [(core: Int, piece: Int)])
        -> (text: String, anchors: [OffsetPair], length: Int) {
        let units = parts.joined as NSString
        let start = parts.leadLength
        guard let piece, parts.coreLength > 0 else {
            // Kept as the translator would have read it.
            let length = start + units.length + parts.innerLength + parts.trailLength
            return (parts.joined, [OffsetPair(original: 0, translated: 0), OffsetPair(original: start, translated: start),
                                   OffsetPair(original: parts.bodyEnd, translated: start + units.length),
                                   OffsetPair(original: parts.length, translated: length)], length)
        }
        let clean = piece.replacingOccurrences(of: cellSeparator, with: " ")
        let text = units.substring(to: parts.pre) + clean + units.substring(from: units.length - parts.post)
        let textLength = (text as NSString).length
        let pieceLength = (clean as NSString).length
        var anchors = [OffsetPair(original: 0, translated: 0), OffsetPair(original: start, translated: start),
                       OffsetPair(original: parts.originalOffset(joined: parts.pre), translated: start + parts.pre)]
        for anchor in chunkAnchors {
            anchors.append(OffsetPair(original: parts.originalOffset(joined: parts.pre + anchor.core), translated: start + parts.pre + anchor.piece))
        }
        anchors.append(OffsetPair(original: parts.originalOffset(joined: parts.pre + parts.coreLength), translated: start + parts.pre + pieceLength))
        anchors.append(OffsetPair(original: parts.bodyEnd, translated: start + textLength))
        if parts.innerLength > 0 { anchors.append(OffsetPair(original: parts.bodyEnd, translated: start + textLength + parts.innerLength)) }
        let length = start + textLength + parts.innerLength + parts.trailLength
        anchors.append(OffsetPair(original: parts.length, translated: length))
        return (text, anchors, length)
    }

    /// Anchors that never go back on either side, without repeats.
    static func normalised(_ anchors: [OffsetPair]) -> [OffsetPair] {
        var out: [OffsetPair] = []
        for anchor in anchors {
            var made = anchor
            if let last = out.last {
                made.original = max(made.original, last.original)
                made.translated = max(made.translated, last.translated)
                if made == last { continue }
            }
            out.append(made)
        }
        return out
    }
}
