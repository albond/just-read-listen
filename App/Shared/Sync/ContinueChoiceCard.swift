import Library
import ReaderCore
import SwiftUI

/// The choice after switching devices, like a merge conflict: a row per place another device has (its name whole,
/// how long ago, the chapter, the share of the book and the first words there), newest first, and "Stay here"
/// always. A row taken opens that place with its paragraph lifted; nothing moves without a choice. A wrong place
/// can be forgotten on every device: one row at a time (the other rows stay), or all but this device's at once.
struct ContinueChoiceCard: View {
    let choice: ContinueChoice
    let store: LibraryStore
    /// Whether a book's files still have to come to this device: its row says how much it downloads.
    let needsFiles: (Book) -> Bool
    let take: (ContinueOption) -> Void
    let stay: () -> Void
    /// "Forget" on a row: that device's place in the row's book goes on every device.
    var forget: (ContinueOption) -> Void = { _ in }
    /// "Forget others": every other device's place in the card's book goes; this device's stays.
    var forgetOthers: (() -> Void)?

    @ScaledMetric(relativeTo: .body) private var coverWidth: CGFloat = 34
    #if os(tvOS)
    /// The remote's focus: the card takes it when it comes, over the shelf or the open book, so the choice is one
    /// click away and the moves of the remote no longer turn the page under it.
    @FocusState private var focusedRow: ContinueOption.ID?
    @FocusState private var stayFocused: Bool
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: Self.spacing) {
            Text("Where to continue?")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            ForEach(choice.options) { option in
                HStack(alignment: .center, spacing: Self.forgetSpacing) {
                    row(option)
                    if Self.forgettable(option) { forgetButton(option) }
                }
            }
            HStack {
                if let forgetOthers, choice.options.contains(where: { $0.book == choice.book && Self.forgettable($0) }) {
                    Button("Forget others", action: forgetOthers)
                        .buttonStyle(.glass)
                        .accessibilityIdentifier("continue.forgetOthers")
                }
                Spacer(minLength: 0)
                Button("Stay here", action: stay)
                    .buttonStyle(.glass)
                    #if os(tvOS)
                    .focused($stayFocused)
                    #endif
                    .accessibilityIdentifier("continue.stay")
            }
        }
        .padding(16)
        .frame(maxWidth: Self.maxWidth, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        // It lights in and out as glass does, rather than sliding up as a flat block.
        .glassEffectTransition(.materialize)
        .padding(.horizontal, 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("continue.choice")
        #if os(tvOS)
        .focusSection()
        // Back is Stay here: the choice goes, the book stays open where it is.
        .onExitCommand(perform: stay)
        .onAppear {
            if let first = choice.options.first(where: { Self.action(for: $0, store: store) != nil }) {
                focusedRow = first.id
            } else {
                stayFocused = true
            }
        }
        #endif
    }

    /// Between the title and the rows. Apple TV's focused row lifts toward the viewer and needs the room.
    #if os(tvOS)
    private static let spacing: CGFloat = 28
    #else
    private static let spacing: CGFloat = 10
    #endif

    @ViewBuilder
    private func row(_ option: ContinueOption) -> some View {
        let book = store.book(option.book)
        let action = Self.action(for: option, store: store)
        let otherBook = option.book != choice.book
        let quiet = if case .brief = option.kind { true } else { false }
        let ago = option.at.formatted(.relative(presentation: .named))
        let content = HStack(alignment: .top, spacing: 12) {
            if otherBook, let book {
                CoverView(book: book, showsText: false, showsRibbon: false, showsCloud: false)
                    .frame(width: coverWidth)
            } else {
                Image(systemName: SyncCenter.kindImage(option.deviceKind))
                    .font(.title3)
                    .frame(width: coverWidth)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 3) {
                if option.kind == .otherBook, let book {
                    // Another book: said in words of its own, so it never reads as a place in the book open here.
                    Text("On \(Self.deviceName(option)) you were reading “\(book.title)”")
                        .font(.subheadline.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: ago)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    // The device's name whole, and how long ago.
                    Text(verbatim: "\(Self.deviceName(option)) · \(ago)")
                        .font(.subheadline.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    if otherBook, let book {
                        Text(verbatim: book.title)
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if quiet {
                    // Under the reading rule's time or pages there: told, never taken by itself.
                    Text("A short reading there")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // Its file is not here yet: taking the row downloads it first, with the reader's progress.
                if let book, needsFiles(book) {
                    Text("Downloads, \(Int64(book.files.reduce(0) { $0 + $1.byteCount }).formatted(.byteCount(style: .file)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(verbatim: "\(ReaderView.chapterName(option.position)) · \(ReadPercent.text(option.fraction))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !option.words.isEmpty {
                    Text(verbatim: "“\(option.words)”")
                        .font(.caption)
                        .italic()
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if let action {
                    Text(action)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.tint)
                        .padding(.top, 2)
                } else {
                    Text("Finished on \(Self.deviceName(option))")
                        .font(.subheadline.weight(.semibold))
                        .padding(.top, 2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        // A short reading is a quiet row: no fill, so the places to continue from stand out.
        .background(quiet ? AnyShapeStyle(.clear) : AnyShapeStyle(.fill.quaternary), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay { if quiet { RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.quaternary) } }
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

        if action == nil {
            // Finished on another device, and no next book of the series here: said, nothing to take.
            content
                .accessibilityElement(children: .combine)
        } else {
            Button { take(option) } label: { content }
                .buttonStyle(.plain)
                #if os(tvOS)
                .focused($focusedRow, equals: option.id)
                #endif
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("continue.row")
        }
    }

    /// The card's widest: Apple TV's type is far larger, and its rows keep a line or two less at this width.
    #if os(tvOS)
    private static let maxWidth: CGFloat = 820
    #else
    private static let maxWidth: CGFloat = 520
    #endif

    /// Between a row and its Forget button.
    #if os(tvOS)
    private static let forgetSpacing: CGFloat = 20
    #else
    private static let forgetSpacing: CGFloat = 8
    #endif

    /// A row of a place another device keeps, which can be forgotten; a voice reading there right now is not a place
    /// to forget.
    static func forgettable(_ option: ContinueOption) -> Bool { option.kind != .listening }

    /// A round glass button beside the row: that device's place in the row's book goes on every device.
    private func forgetButton(_ option: ContinueOption) -> some View {
        Button { forget(option) } label: {
            Label("Forget", systemImage: "xmark")
                .labelStyle(.iconOnly)
                .font(.footnote.weight(.semibold))
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .foregroundStyle(.secondary)
        .accessibilityLabel(Text("Forget the place on \(Self.deviceName(option))"))
        .accessibilityIdentifier("continue.forget")
    }

    /// The device as the row names it: its own name whole, or its kind when it has none.
    static func deviceName(_ option: ContinueOption) -> String {
        option.deviceName.isEmpty ? SyncCenter.kindName(option.deviceKind) : option.deviceName
    }

    /// What taking the row does, in a few words; nil for a row that only tells (finished, no next book here).
    static func action(for option: ContinueOption, store: LibraryStore) -> String? {
        switch option.kind {
        case .behind, .brief(ahead: false): String(localized: "Go back")
        case .ahead, .brief(ahead: true): String(localized: "Go forward")
        case .otherBook: String(localized: "Open")
        case .listening: String(localized: "Listen here")
        case .finished(let next):
            if let next, let book = store.book(next) {
                String(localized: "Next in the series: \(book.title)")
            } else {
                nil
            }
        }
    }
}
