import SwiftUI
import WatchLink

/// The chapter list from the concept: a header with the chapter being read, the chapters around it as rows
/// (those already read dimmed, the current one in the key colour), scrolled by the crown. It opens from the
/// player's controls; the back button at the top leaves it at once, however long it is, and the button right of it
/// opens the books read lately. A tap reads the chapter aloud from its start and goes back to the player.
struct ChapterView: View {
    let reading: NowReading
    let palette: WatchPalette
    var showBooks: () -> Void = {}
    var close: () -> Void = {}

    @Environment(WatchSession.self) private var session
    @Environment(\.isLuminanceReduced) private var dimmed

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) { rows }
                        .padding(.horizontal, 2)
                }
                .onAppear { proxy.scrollTo(reading.chapter, anchor: .center) }
                .onChange(of: reading.chapter) { _, chapter in
                    withAnimation { proxy.scrollTo(chapter, anchor: .center) }
                }
            }
        }
        .background(alignment: .top) { Aura(cover: reading.cover, palette: palette, strength: dimmed ? 0.15 : 0.55) }
        .containerBackground(for: .navigation) { FaceBackground(palette: palette) }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: showBooks) {
                    Image(systemName: "books.vertical")
                }
                .accessibilityLabel("Library")
            }
        }
    }

    @ViewBuilder private var rows: some View {
        if let chapters = reading.chapters, !chapters.isEmpty {
            ForEach(chapters) { entry in
                Button {
                    session.send(.goToChapter(entry.index))
                    close()
                } label: {
                    ChapterRow(entry: entry, current: reading.chapter, palette: palette, widest: reading.chapterCount)
                }
                .buttonStyle(.plain)
                .id(entry.index)
                .accessibilityLabel(ChapterSpoken.position(entry.index, title: entry.title))
                .accessibilityAddTraits(entry.index == reading.chapter ? .isSelected : [])
                .accessibilityHint("Reads it aloud on iPhone")
            }
        } else {
            ChapterRow(entry: ChapterEntry(index: reading.chapter, title: reading.chapterTitle.isEmpty ? reading.title : reading.chapterTitle),
                       current: reading.chapter, palette: palette)
        }
    }

    private var header: some View {
        HStack {
            Text("Chapters")
                .font(.footnote.weight(.semibold))
            Spacer()
            Text("#\(ChapterPosition.number(reading.chapter)) of \(reading.chapterCount)")
                .font(.caption2.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(palette.key)
        }
        .padding(.horizontal, 5)
        .padding(.bottom, 5)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Chapters")
        .accessibilityValue(Text("Position \(ChapterPosition.number(reading.chapter)) of \(reading.chapterCount)"))
        .accessibilityAddTraits(.isHeader)
    }
}

/// A chapter as a row: its position ("#78") at the right of a narrow column, then its own title.
struct ChapterRow: View {
    let entry: ChapterEntry
    let current: Int
    let palette: WatchPalette
    /// The highest position in the list, which sets the width of the positions' column.
    var widest = 0

    private var isCurrent: Bool { entry.index == current }

    var body: some View {
        HStack(spacing: 7) {
            // As wide as the highest number, so the titles start in line.
            Text("#\(max(widest, ChapterPosition.number(entry.index)))")
                .monospacedDigit()
                .hidden()
                .overlay(alignment: .trailing) {
                    Text("#\(ChapterPosition.number(entry.index))")
                        .monospacedDigit()
                        .opacity(isCurrent ? 1 : 0.7)
                }
            // The position alone when the part has no title of its own, as in the player.
            if !entry.title.isEmpty {
                Text(entry.title)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
        }
        .font(.footnote.weight(isCurrent ? .semibold : .medium))
        .foregroundStyle(isCurrent ? palette.background : palette.foreground)
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(isCurrent ? palette.key : .clear, in: RoundedRectangle(cornerRadius: 11))
        .opacity(entry.index < current ? 0.55 : 1)
        .contentShape(RoundedRectangle(cornerRadius: 11))
    }
}

/// The books read lately, from the phone; it opens from the chapter list's top bar, with a back button at the top.
/// A tap on another book reads it aloud there in place of the one reading, and goes back to the player; the book
/// already being read just goes back.
struct RecentBooksView: View {
    let palette: WatchPalette
    /// The book being read on the phone.
    var current: UUID?
    var chosen: () -> Void = {}

    @Environment(WatchSession.self) private var session

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                Text("Library")
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 5)
                    .padding(.bottom, 3)
                if session.recent.isEmpty {
                    Text("Books you read on iPhone show here.")
                        .font(.caption2)
                        .foregroundStyle(palette.foreground.opacity(0.6))
                        .padding(.horizontal, 5)
                }
                ForEach(session.recent) { book in
                    Button {
                        if book.id != current { session.send(.listen(book.id)) }
                        chosen()
                    } label: {
                        BookRow(book: book, palette: palette)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("\(book.title), \(book.progress.formatted(.percent.precision(.fractionLength(0)))) read"))
                    .accessibilityHint("Reads it aloud on iPhone")
                }
            }
        }
        .containerBackground(for: .navigation) { FaceBackground(palette: palette) }
    }
}

/// A book as a row: a small cover, the title and the chapter of its place, in its own key colour.
struct BookRow: View {
    let book: RecentBook
    let palette: WatchPalette

    @ScaledMetric(relativeTo: .footnote) private var coverHeight = 39

    private var key: Color {
        let own = palette.isLight ? book.keyLight : book.keyDark
        return own.map { Color(rgb: $0) } ?? palette.key
    }

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if let image = CoverImages.image(book.cover) {
                    image.resizable().scaledToFill()
                } else {
                    key.opacity(0.35)
                }
            }
            .frame(width: coverHeight * 2 / 3, height: coverHeight)
            .clipShape(RoundedRectangle(cornerRadius: 3))
            VStack(alignment: .leading, spacing: 1) {
                Text(book.title)
                    .font(.system(.footnote, design: .serif, weight: .medium))
                    .lineLimit(1)
                Group {
                    if let chapter = book.chapter {
                        Text("Chapter \(chapter + 1)")
                    } else {
                        Text(book.progress, format: .percent.precision(.fractionLength(0)))
                    }
                }
                .font(.caption2.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(key)
            }
            Spacer(minLength: 0)
        }
        .padding(EdgeInsets(top: 5, leading: 5, bottom: 5, trailing: 8))
        .background(palette.dim, in: RoundedRectangle(cornerRadius: 13))
    }
}

/// Nothing is open on the phone: a hint, and the books read lately to start one from here.
struct EmptyStateView: View {
    let palette: WatchPalette

    @Environment(WatchSession.self) private var session

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                Image(systemName: "book.closed.fill")
                    .font(.title2)
                    .foregroundStyle(palette.key)
                    .accessibilityHidden(true)
                Text("Open the book on iPhone")
                    .font(.system(.headline, design: .serif, weight: .medium))
                    .multilineTextAlignment(.center)
                Text(session.state == nil ? "Just Read on iPhone shows here what it reads aloud." : "Or pick one to listen to:")
                    .font(.caption2)
                    .foregroundStyle(palette.foreground.opacity(0.6))
                    .multilineTextAlignment(.center)
                ForEach(session.recent) { book in
                    Button { session.send(.listen(book.id)) } label: {
                        BookRow(book: book, palette: palette)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(book.title))
                    .accessibilityHint("Reads it aloud on iPhone")
                }
            }
            .padding(.top, 4)
        }
        .containerBackground(for: .navigation) { FaceBackground(palette: palette) }
    }
}
