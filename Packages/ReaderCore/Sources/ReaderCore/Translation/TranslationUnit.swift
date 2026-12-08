import Foundation

/// What one piece of work is about: a group of blocks of a chapter, named by its first block, or a chapter title.
enum UnitKey: Hashable, Sendable {
    case group(chapter: Int, first: Int)
    case title(chapter: Int)

    var chapter: Int {
        switch self {
        case .group(let chapter, _), .title(let chapter): chapter
        }
    }
}

/// One piece of work for the translator: the words of a block (each cell of a table row apart), the words of lines
/// of a plain text file that make one paragraph, or a chapter title; cut into texts the translator handles well; and
/// how the translations are put back.
struct TranslationUnit: Sendable {
    struct Member: Sendable {
        var block: Int
        var layout: BlockLayout
        var digest: UInt64
    }

    /// One text of the words the translator reads: a segment of a member, or the joined lines of a group.
    struct Source: Sendable {
        /// The member's segment, or nil for the joined words of a group.
        var segment: Int?
        var input: String
        /// Where each member's words start in `input`, for a group.
        var memberStarts: [Int]
        var chunks: [Range<Int>]
    }

    let key: UnitKey
    let members: [Member]
    /// For a title: its digest.
    let titleDigest: UInt64?
    let sources: [Source]
    /// Every chunk of every source, in order: what goes to the translator.
    let texts: [String]

    var characters: Int { sources.reduce(0) { $0 + ($1.input as NSString).length } }

    private static func source(_ input: String, segment: Int?, memberStarts: [Int], limit: Int) -> (Source, [String]) {
        let chunks = TranslationText.chunks(input, limit: limit)
        let units = input as NSString
        return (Source(segment: segment, input: input, memberStarts: memberStarts, chunks: chunks),
                chunks.map { units.substring(with: NSRange(location: $0.lowerBound, length: $0.count)) })
    }

    /// The group of blocks, or nil when none of its blocks has words. Lines are joined only when each is one cell.
    init?(chapter: Int, group: Range<Int>, source: SourceChapter, chunkLimit: Int) {
        var members: [Member] = []
        for block in group {
            guard source.blocks.indices.contains(block), let digest = source.digests[block],
                  let layout = TranslationText.layout(of: source.blocks[block]), layout.hasWords
            else { continue }
            members.append(Member(block: block, layout: layout, digest: digest))
        }
        guard let first = members.first else { return nil }
        var sources: [Source] = []
        var texts: [String] = []
        if members.count == 1 {
            for (index, segment) in first.layout.segments.enumerated() where segment.coreLength > 0 {
                let made = Self.source(segment.core, segment: index, memberStarts: [0], limit: chunkLimit)
                sources.append(made.0)
                texts += made.1
            }
        } else {
            var input = ""
            var starts: [Int] = []
            for member in members {
                let core = member.layout.segments[0].core
                if !input.isEmpty { input += TranslationText.joiner(after: input, before: core) }
                starts.append((input as NSString).length)
                input += core
            }
            let made = Self.source(input, segment: nil, memberStarts: starts, limit: chunkLimit)
            sources.append(made.0)
            texts += made.1
        }
        key = .group(chapter: chapter, first: first.block)
        self.members = members
        titleDigest = nil
        self.sources = sources
        self.texts = texts
    }

    /// A chapter title, or nil when it has no words.
    init?(chapter: Int, title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        key = .title(chapter: chapter)
        members = []
        titleDigest = TextDigest.of(title)
        sources = [Source(segment: nil, input: trimmed, memberStarts: [0], chunks: [0..<(trimmed as NSString).length])]
        texts = [trimmed]
    }

    /// The translations of the members, from the translations of `texts` in order. A text with no translation, or
    /// a unit whose translations have no words at all, makes the whole unit keep its original.
    func finish(_ results: [String?]) -> (blocks: [Int: BlockTranslation], title: TitleTranslation?) {
        let translated = results.map { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard translated.count == texts.count, translated.allSatisfy({ $0 != nil }), translated.contains(where: { !($0?.isEmpty ?? true) }) else {
            var failed: [Int: BlockTranslation] = [:]
            for member in members { failed[member.block] = .failure(digest: member.digest, length: member.layout.length) }
            return (failed, nil)
        }
        // Each source's pieces put together, and where each piece starts in the whole.
        var wholes: [(text: String, starts: [Int])] = []
        var next = 0
        for source in sources {
            var whole = ""
            var starts: [Int] = []
            for text in translated[next..<(next + source.chunks.count)] {
                let text = text ?? ""
                if !whole.isEmpty, !text.isEmpty { whole += TranslationText.joiner(after: whole, before: text) }
                starts.append((whole as NSString).length)
                whole += text
            }
            next += source.chunks.count
            wholes.append((whole, starts))
        }
        if let titleDigest { return ([:], TitleTranslation(digest: titleDigest, text: wholes.first?.text ?? "")) }
        var made: [Int: BlockTranslation] = [:]
        if members.count == 1, let member = members.first {
            var pieces = [String?](repeating: nil, count: member.layout.segments.count)
            var anchors = [[(core: Int, piece: Int)]](repeating: [], count: member.layout.segments.count)
            for (source, whole) in zip(sources, wholes) {
                guard let segment = source.segment, !whole.text.isEmpty else { continue }
                pieces[segment] = whole.text
                anchors[segment] = zip(source.chunks, whole.starts).dropFirst().map { (core: $0.lowerBound, piece: $1) }
            }
            made[member.block] = TranslationText.translation(of: member.layout, digest: member.digest, pieces: pieces, chunkAnchors: anchors)
        } else if let whole = wholes.first {
            let pieces = TranslationText.distribute(whole.text, over: members.map(\.layout.segments[0].coreLength))
            for (member, piece) in zip(members, pieces) {
                made[member.block] = TranslationText.translation(of: member.layout, digest: member.digest, pieces: [piece])
            }
        }
        return (made, nil)
    }
}
