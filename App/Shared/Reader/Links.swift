import ReaderCore
import SwiftUI

/// A note of the book opened from its mark: its blocks, read from wherever the book keeps them.
struct ShownNote: Identifiable {
    let id = UUID()
    /// The reference the mark pointed at.
    let reference: String
    let blocks: [Block]
}

extension ReaderModel {
    /// The link under a place of the text, if a run there carries one.
    func link(at spot: TextSpot) -> ReaderCore.Link? {
        let known = spot.chapter == chapter ? blocks : (cachedBlocks(of: spot.chapter) ?? [])
        guard known.indices.contains(spot.block) else { return nil }
        let offset = spot.offset
        var start = 0
        for run in known[spot.block].runs {
            let length = (run.text as NSString).length
            if offset >= start, offset < start + length { return run.link }
            start += length
        }
        return nil
    }

    /// Follows the link under a tap: a note opens over the page, a place in the book is jumped to, an address outside
    /// the book waits for the reader to say it may open. False when there is no link there or it leads nowhere.
    func followLink(at spot: TextSpot) -> Bool {
        guard let link = link(at: spot) else { return false }
        return follow(link)
    }

    func follow(_ link: ReaderCore.Link) -> Bool {
        guard let content else { return false }
        switch link {
        case .external(let address):
            guard let url = URL(string: address), url.scheme != nil else { return false }
            pendingLink = url
            return true
        case .note(let id):
            if let body = content.note(id), !body.isEmpty {
                shownNote = ShownNote(reference: id, blocks: body)
                return true
            }
            return jump(to: id)
        case .inside(let path, let fragment):
            if let fragment, jump(to: "\(path)#\(fragment)") { return true }
            if let target = content.chapter(forPath: path) {
                Task { await jump(toChapter: target) }
                return true
            }
            return false
        }
    }

    /// Jumps to the place a reference names, to the word an anchor in the middle of a paragraph stands at; false when
    /// the book has no such place.
    private func jump(to reference: String) -> Bool {
        guard let place = content?.locate(reference) else { return false }
        let fragment = BookReference.split(reference).fragment
        Task {
            let loaded = await blocks(of: place.chapter)
            let offset = fragment.flatMap { anchor in
                loaded.indices.contains(place.block) ? BookReference.offset(of: anchor, in: loaded[place.block]) : nil
            } ?? 0
            await go(to: ReadingPosition(chapter: place.chapter, block: place.block, fractionInChapter: 0, offset: offset))
        }
        return true
    }
}

/// A note of the book over the page: its text in the reader's ink and paper, scrolled when long.
struct NoteSheet: View {
    let note: ShownNote
    let model: ReaderModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(note.blocks.enumerated()), id: \.offset) { _, block in
                        if !block.plainText.isEmpty {
                            Text(Self.attributed(block)).font(.system(.body, design: .serif))
                                #if os(tvOS)
                                // The remote moves the focus from paragraph to paragraph, which scrolls a long note.
                                .focusable()
                                #else
                                .textSelection(.enabled)
                                #endif
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("Note")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #endif
    }

    /// The text of a block with its bold, italic and struck runs; hidden runs left out.
    static func attributed(_ block: Block) -> AttributedString {
        var made = AttributedString()
        for run in block.runs where run.role != .hidden && run.role != .wrapHyphen {
            var piece = AttributedString(run.role == .wrap ? " " : run.text)
            if run.bold { piece.inlinePresentationIntent = (piece.inlinePresentationIntent ?? []).union(.stronglyEmphasized) }
            if run.italic { piece.inlinePresentationIntent = (piece.inlinePresentationIntent ?? []).union(.emphasized) }
            if run.strike { piece.strikethroughStyle = .single }
            if run.raised > 0 { piece.baselineOffset = 4 }
            made += piece
        }
        return made
    }
}
