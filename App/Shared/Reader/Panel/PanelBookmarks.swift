import ReaderCore
import SwiftUI

/// The bookmarks and highlights of the book, in its order or the newest first. A row takes the reader there.
struct PanelBookmarks: View {
    let model: ReaderModel
    /// The pages on screen, for a book of fixed pages, whose bookmarks mark pages.
    let pager: PageReaderModel?
    let order: PanelOrder
    let picked: () -> Void

    @Environment(AppSettings.self) private var settings
    /// The row picked out from the keyboard.
    @State private var keyed: Int?

    private var marks: [PanelMark] {
        // Shown Adapted, the bookmarks are placed in the text on screen as the highlights are, so the marks of a page keep
        // their order on it; the pages of a book shown Original list their highlights too.
        PanelMark.list(bookmarks: model.shownBookmarks, highlights: model.highlights, order: order)
    }

    var body: some View {
        let marks = marks
        if marks.isEmpty {
            PanelEmpty(title: "No bookmarks yet", systemImage: "bookmark",
                       detail: "The bookmark button at the top marks the page you are on.")
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(marks.enumerated()), id: \.element.id) { at, mark in row(mark, keyed: at == keyed).id(mark.id) }
                    }
                    .padding(.horizontal, 6).padding(.bottom, 10)
                }
                #if !os(visionOS)
                .scrollEdgeEffectStyle(.soft, for: .vertical)
                #endif
                .modifier(PanelKeys(count: marks.count, start: nil, selection: $keyed) { at in go(to: marks[at]) })
                .onChange(of: keyed) { _, at in
                    if let at, marks.indices.contains(at) { withAnimation(.smooth(duration: 0.2)) { proxy.scrollTo(marks[at].id) } }
                }
            }
        }
    }

    private func row(_ mark: PanelMark, keyed: Bool) -> some View {
        let here = mark.position.chapter == (pager?.page ?? model.chapter)
        return PanelRow(keyed: keyed) {
            go(to: mark)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                switch mark.kind {
                case .bookmark:
                    Image(systemName: "bookmark.fill").font(.footnote).foregroundStyle(settings.accent.tint)
                        .frame(width: 14).padding(.top, 2)
                case .highlight(let colour, _):
                    RoundedRectangle(cornerRadius: 2).fill(HighlightColour.color(colour)).frame(width: 4)
                        .padding(.horizontal, 5)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(text(of: mark)).font(.subheadline).lineLimit(3)
                    if case .highlight(_, let note) = mark.kind, !note.isEmpty {
                        Label(note, systemImage: "note.text").font(.footnote).italic().lineLimit(2)
                    }
                    Text(caption(mark)).font(.caption)
                        .foregroundStyle(here ? AnyShapeStyle(settings.accent.tint) : AnyShapeStyle(.primary.opacity(0.62)))
                }
            }
        }
        .contextMenu {
            if case .bookmark = mark.kind {
                Button("Delete", systemImage: "trash", role: .destructive) { model.removeBookmark(mark.id) }
            } else {
                Button("Delete", systemImage: "trash", role: .destructive) { model.removeHighlight(mark.id) }
            }
        }
    }

    private func text(of mark: PanelMark) -> String {
        if !mark.text.isEmpty { return mark.text }
        if let pager { return String(localized: "Page \(pager.name(of: mark.position.chapter))") }
        return String(localized: "Bookmark")
    }

    private func caption(_ mark: PanelMark) -> String {
        let date = mark.created.formatted(date: .abbreviated, time: .omitted)
        if let pager { return "\(String(localized: "Page \(pager.name(of: mark.position.chapter))")), \(date)" }
        let position = mark.position
        return "\(ReaderView.chapterName(position, in: model.book)), \(date)"
    }

    private func go(to mark: PanelMark) {
        picked()
        // A bookmark is listed where the text on screen shows it; the jump takes the place the library keeps, as before.
        var position = mark.position
        if case .bookmark = mark.kind, let kept = model.book?.bookmarks.first(where: { $0.id == mark.id }) { position = kept.position }
        if let pager {
            // A bookmark keeps how far down its page it was made: the half of a wide page, the column's height.
            pager.goFromPanel(to: position.chapter, within: position.withinPage)
            return
        }
        Task {
            await model.go(to: position)
            await model.listenHere()
        }
    }
}
