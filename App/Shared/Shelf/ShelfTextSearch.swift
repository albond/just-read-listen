import Library
import Observation
import ReaderCore
import ReaderLayout
import SwiftUI

/// The shelf's search through the text of every book: the words typed in the shelf's search field are
/// looked for in the books' texts too, a moment after the last change, and each book that holds them is listed with
/// its first finds.
@Observable
final class ShelfTextSearch {
    /// Books listed with their finds, in the order of the shelf.
    private(set) var results: [TextIndex.Found] = []
    private(set) var searching = false
    private(set) var searched = 0
    private(set) var total = 0
    /// The words the results are for; empty when there is no search through the texts.
    private(set) var words = ""
    @ObservationIgnored private var task: Task<Void, Never>?

    /// True while the words are being looked for or something was found.
    var isShowing: Bool { !words.isEmpty && (searching || !results.isEmpty) }

    /// Fewer characters than this find too much to be of use, except a single ideograph.
    static func isLongEnough(_ query: String) -> Bool {
        let wanted = LibraryTextSearch.words(query)
        return wanted.count >= 2 || wanted.unicodeScalars.contains { $0.properties.isIdeographic }
    }

    /// Looks for the words in these books, a moment after the last change, so typing does not start a search per letter.
    func run(_ query: String, in books: [Book]) {
        task?.cancel()
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard TextIndex.shared.enabled, Self.isLongEnough(query) else {
            reset()
            return
        }
        task = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            results = []
            searched = 0
            total = books.filter(TextIndex.searchable).count
            searching = true
            words = query
            await TextIndex.shared.search(query, in: books, found: { found in
                guard !Task.isCancelled, self.words == query else { return }
                let at = self.results.firstIndex { $0.order > found.order } ?? self.results.count
                self.results.insert(found, at: at)
            }, searched: { count in
                guard !Task.isCancelled, self.words == query else { return }
                self.searched = count
            })
            guard !Task.isCancelled else { return }
            searching = false
        }
    }

    func reset() {
        task?.cancel()
        results = []
        searching = false
        searched = 0
        total = 0
        words = ""
    }
}

/// The books whose text holds the words of the shelf's search, under the books the search found by title: each with
/// its cover, title and number of finds, and its first finds with the text around them. A tap on a find opens the
/// book there.
struct ShelfTextResults: View {
    let search: ShelfTextSearch
    /// Opens a book at a find.
    let open: (Book, ReadingPosition) -> Void
    /// Where a book's cover stands, for the opening film.
    let coverFrame: (Book.ID, CGRect) -> Void
    @Environment(LibraryStore.self) private var store
    @Environment(AppSettings.self) private var settings

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            ForEach(search.results) { found in
                if let book = store.book(found.book) { card(book, found.finds) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("shelf.textResults")
    }

    private var header: some View {
        // Centred: the spinner has no text baseline to line up on.
        HStack(alignment: .center, spacing: 6) {
            Text("In the text").font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if !search.searching {
                Text("\(search.results.count)").font(.subheadline).monospacedDigit()
            }
            Spacer(minLength: 8)
            if search.searching {
                ProgressView().controlSize(.small)
                Text("Book \(search.searched) of \(search.total)").font(.caption).monospacedDigit()
            }
        }
        .foregroundStyle(Palette.ink2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func card(_ book: Book, _ finds: LibraryTextSearch.BookFinds) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { go(book, to: finds.hits[0]) } label: {
                HStack(spacing: 14) {
                    CoverView(book: book, showsText: false, showsRibbon: false).frame(width: 34)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                            coverFrame(book.id, CGRect(x: frame.minX, y: frame.midY - 25.5, width: 34, height: 51))
                        }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(book.title).font(.system(.body, design: book.titleDesign).weight(.medium)).lineLimit(1)
                        Group {
                            if finds.count >= 10_000 {
                                Text("The first \(finds.count) finds")
                            } else {
                                Text("^[\(finds.count) find](inflect: true)")
                            }
                        }
                        .font(.caption).foregroundStyle(Palette.ink2).monospacedDigit()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 14).padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityIdentifier("shelf.textBook")
            ForEach(finds.hits) { hit in
                Divider().padding(.leading, 62)
                // For a test run the find's place, "chapter:block:offset" (on the Mac carried in the label).
                let hitPlace = "\(hit.chapter):\(hit.block):\(hit.offset)"
                Button { go(book, to: hit) } label: {
                    Text(snippet(hit)).font(.subheadline).foregroundStyle(Palette.ink).lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 62).padding(.trailing, 14).padding(.vertical, 8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .accessibilityIdentifier("shelf.textHit")
                .accessibilityLabel(UITestMode.isOn ? UITestMode.carried(hitPlace, in: hit.before + hit.match + hit.after)
                                    : hit.before + hit.match + hit.after)
                .accessibilityValue(UITestMode.isOn ? hitPlace : "")
            }
        }
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 14))
    }

    /// The find with the words picked out, as the search inside the book shows it.
    private func snippet(_ hit: SearchHit) -> AttributedString {
        var found = AttributedString(hit.match)
        found.inlinePresentationIntent = .stronglyEmphasized
        found.foregroundColor = settings.accent.tint
        return AttributedString(hit.before) + found + AttributedString(hit.after)
    }

    private func go(_ book: Book, to hit: SearchHit) {
        open(book, ReadingPosition(chapter: hit.chapter, block: hit.block, fractionInChapter: 0, offset: hit.offset))
    }
}
