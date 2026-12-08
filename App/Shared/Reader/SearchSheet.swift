import Observation
import ReaderCore
import ReaderLayout
import SwiftUI

/// A search through the book: the words, where to look, what was found and which find the reader is on.
@Observable
final class SearchModel {
    enum Scope: String, CaseIterable, Identifiable {
        case whole, unread, read
        var id: String { rawValue }
        var label: String {
            switch self {
            case .whole: String(localized: "Whole book")
            case .unread: String(localized: "Unread")
            case .read: String(localized: "Read")
            }
        }
    }

    /// More finds than this are not listed; the list says so.
    static let limit = 2000

    /// The words of the last search, offered again the next time; kept with the settings (a test run's are its own).
    var query = UITestMode.defaults.string(forKey: "reader.lastSearch") ?? ""
    var options = SearchOptions()
    var scope = Scope.whole
    private(set) var hits: [SearchHit] = []
    /// The finds as passages to mark in the text, one for each find, in the same order.
    private(set) var marks: [Highlight] = []
    private(set) var searching = false
    private(set) var searched = 0
    private(set) var total = 0
    private(set) var truncated = false
    /// The words and settings the finds are for.
    private(set) var searchedFor: String = ""
    /// Where read and unread parted for the finds.
    @ObservationIgnored private var searchedPlace: (Int, Int, Int)?
    /// The find the reader went to; while it is set, the finds are marked and the strip steps through them.
    var current: Int?
    /// The position before the first result, for the search strip’s return button.
    var returnPlace: ReadingPosition?
    @ObservationIgnored private var task: Task<Void, Never>?

    var stepping: Bool { current != nil && !hits.isEmpty }

    /// Looks for the words again, a moment after the last change, so typing does not start a search per letter.
    /// With `landing`, the reader already stands at a find (opened from a find of the shelf's search): that find
    /// becomes the current one as soon as it is found, without moving the text, and the strip steps on from it.
    func run(in model: ReaderModel, landing: (chapter: Int, block: Int, offset: Int)? = nil) {
        task?.cancel()
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // The text as shown: a book read in translation is searched in its translation where it has one.
        guard let content = model.textContent, !words.isEmpty else {
            reset()
            return
        }
        UITestMode.defaults.set(words, forKey: "reader.lastSearch")
        let options = options, scope = scope, rules = model.pageRules
        // A book of pages: words that go on over a page break are found too.
        let pages = model.content?.parts.allSatisfy(\.chaptersArePages) == true
        // Read and unread part where the reader is now, not where the place was last saved.
        let place = (model.chapter, model.currentBlock, model.currentOffset)
        searchedPlace = place
        let count = content.chapters.count
        let chapters: [Int] = switch scope {
        case .whole: Array(0..<count)
        case .unread: Array(min(place.0, count)..<count)
        case .read: Array(0..<min(place.0 + 1, count))
        }
        task = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            hits = []
            marks = []
            current = nil
            truncated = false
            searched = 0
            total = chapters.count
            searching = true
            searchedFor = words
            defer { if !Task.isCancelled { searching = false } }
            // The next page read for the page before it, kept for its own turn.
            var ahead: (chapter: Int, blocks: [Block])?
            for chapter in chapters {
                let known = ahead?.chapter == chapter ? ahead?.blocks : nil
                let (found, next) = await Task.detached(priority: .userInitiated) { () -> ([SearchHit], [Block]?) in
                    // The words as the page shows them, with the book's rules applied.
                    let blocks = known ?? ((try? content.blocks(inChapter: chapter)) ?? []).map { $0.applying(rules) }
                    let next = !pages ? nil : chapter + 1 < count ? ((try? content.blocks(inChapter: chapter + 1)) ?? []).map { $0.applying(rules) } : []
                    return (BookSearch.hits(in: blocks, chapter: chapter, query: words, options: options, next: next), next)
                }.value
                ahead = next.map { (chapter + 1, $0) }
                guard !Task.isCancelled else { return }
                let kept = found.filter { hit in
                    switch scope {
                    case .whole: true
                    case .unread: (hit.chapter, hit.block, hit.offset) >= place
                    case .read: (hit.chapter, hit.block, hit.offset) < place
                    }
                }
                let room = Self.limit - hits.count
                let taken = kept.prefix(room)
                hits.append(contentsOf: taken)
                marks.append(contentsOf: taken.map { Self.mark(for: $0, in: model) })
                searched += 1
                if let landing, current == nil,
                   taken.contains(where: { ($0.chapter, $0.block, $0.offset) == landing }) {
                    current = BookSearch.index(of: landing, in: hits)
                }
                if kept.count > room {
                    truncated = true
                    break
                }
            }
            // The book's text and the shelf's differ a little (a rule of the book changed a word): the find nearest
            // after the place.
            if let landing, current == nil { current = BookSearch.index(of: landing, in: hits) }
        }
    }

    /// True when the reader has moved since the finds were made and they depend on where the reader is.
    func isStale(for model: ReaderModel) -> Bool {
        guard scope != .whole, let searchedPlace else { return false }
        return searchedPlace != (model.chapter, model.currentBlock, model.currentOffset)
    }

    func reset() {
        task?.cancel()
        hits = []
        marks = []
        current = nil
        searching = false
        truncated = false
        searchedFor = ""
    }

    /// Puts the finds away: the text is no longer marked and the strip goes, but the list stays for next time.
    func end() { current = nil }

    func step(_ direction: Int) -> SearchHit? {
        guard !hits.isEmpty else { return nil }
        let next = ((current ?? -1) + direction + hits.count) % hits.count
        current = next
        return hits[next]
    }

    /// What the text shows of the finds: all of them, the current one picked out.
    var paint: (marks: [Highlight], current: UUID?) {
        guard let current, marks.indices.contains(current) else { return ([], nil) }
        return (marks, marks[current].id)
    }

    private static func mark(for hit: SearchHit, in model: ReaderModel) -> Highlight {
        let title = model.chapters.indices.contains(hit.chapter) ? model.chapters[hit.chapter].title : ""
        return Highlight(position: ReadingPosition(chapter: hit.chapter, block: hit.block, fractionInChapter: 0, chapterTitle: title,
                                                   offset: hit.offset),
                         length: hit.length, text: hit.match)
    }
}

/// "Search": the words, where to look, and every find with the text around it. Choosing one goes there and
/// leaves the strip that steps through the rest.
struct SearchSheet: View {
    let model: ReaderModel
    @Bindable var search: SearchModel
    let choose: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(AppSettings.self) private var settings
    @Environment(\.panelTallest) private var tallest
    @FocusState private var focused: Bool

    var body: some View {
        // Apple TV shows it as a sheet too, with the title and Close of Listen.
        #if os(iOS) || os(visionOS) || os(tvOS)
        NavigationStack {
            panel.panelSheetBar("Search") { dismiss() }
        }
        .presentationDetents([.medium, .large])
        #else
        // A popover hanging from the Search button, in the look of Text and layout: it has no bar, so the title is on
        // the panel, and a click beside it or Escape closes it.
        panel
        #endif
    }

    /// The field, where to look and the finds on quiet cards, the same panel as Text and layout on every device.
    private var panel: some View {
        #if os(macOS)
        let fit = PanelFit(cap: tallest)
        #else
        let fit = PanelFit(cap: PanelSize.tallest, fills: true)
        #endif
        return fit {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    #if os(macOS)
                    PanelTitle(Text("Search"))
                    #endif
                    PanelCard {
                        field
                        Divider()
                        lookIn
                    }
                    results
                }
                .padding(16)
            }
            #if os(macOS)
            // No standing scroller on the glass (a Mac with a mouse draws one for `.automatic`).
            .scrollIndicators(.never)
            #endif
            #if !os(visionOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
        }
        // A popover is as tall as the content until it has to scroll (`PanelFit`); the width numbers are only clamps.
        .frame(minWidth: 300, idealWidth: 420, maxWidth: .infinity)
        .sheetWidth()
        .onAppear {
            // The finds are looked for again when they were never looked for, or when read and unread may have moved.
            if search.query.isEmpty { focused = true } else if search.searchedFor.isEmpty || search.isStale(for: model) { search.run(in: model) }
        }
        .onChange(of: search.query) { search.run(in: model) }
        .onChange(of: search.options) { search.run(in: model) }
        .onChange(of: search.scope) { search.run(in: model) }
    }

    private var field: some View {
        TextField("Search the book", text: $search.query, prompt: Text("Word or phrase"))
            .labelsHidden()
            .textFieldStyle(.plain)
            .focused($focused)
            .submitLabel(.search)
            .onSubmit { search.run(in: model) }
            .autocorrectionDisabled()
            #if os(iOS) || os(visionOS)
            .textInputAutocapitalization(.never)
            #endif
            .accessibilityLabel("Search the book")
            .frame(minHeight: PanelSize.row)
    }

    private var lookIn: some View {
        DisclosureGroup {
            Picker("Look in", selection: $search.scope) {
                ForEach(SearchModel.Scope.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Toggle("Match case", isOn: $search.options.matchCase)
            Toggle("Whole word", isOn: $search.options.wholeWord)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text("Look in").foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Text(search.scope.label).foregroundStyle(.secondary)
                }
                if search.options.matchCase || search.options.wholeWord {
                    Text([search.options.matchCase ? String(localized: "Match case") : nil,
                          search.options.wholeWord ? String(localized: "Whole word") : nil]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(minHeight: PanelSize.row)
        }
        #if !os(tvOS)
        .toggleStyle(.switch)
        // The chevron at the end of the row, the same on every device.
        .disclosureGroupStyle(TrailingDisclosureStyle())
        #endif
    }

    @ViewBuilder
    private var results: some View {
        let words = search.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let searched = search.searchedFor
        if words.isEmpty {
            PanelCard { note(Text("Type a word or phrase to find it in the book.")) }
        } else if search.hits.isEmpty, search.searching {
            PanelCard {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Searching chapter \(search.searched + 1) of \(search.total)").monospacedDigit().foregroundStyle(.secondary)
                }
                .frame(minHeight: PanelSize.row)
            }
        } else if search.hits.isEmpty, !searched.isEmpty {
            PanelCard {
                note(Text(search.scope == .whole ? "Nothing found for “\(searched)”. Check the spelling."
                          : "Nothing found for “\(searched)”. Check the spelling or widen the search to the whole book."))
            }
        } else if !search.hits.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                header
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                PanelCard {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(search.hits.enumerated()), id: \.element.id) { index, hit in
                            if index > 0 { Divider() }
                            Button {
                                dismiss()
                                choose(index)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(chapterName(hit.chapter)).font(.caption).foregroundStyle(.secondary)
                                    Text(snippet(hit)).lineLimit(3).foregroundStyle(.primary)
                                }
                                .frame(maxWidth: .infinity, minHeight: PanelSize.row, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.pressable)
                        }
                    }
                }
            }
        }
    }

    /// A line of the panel that only tells something.
    private func note(_ text: Text) -> some View {
        text.foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: PanelSize.row, alignment: .leading)
    }

    private var header: some View {
        HStack(spacing: 8) {
            if search.truncated {
                Text("The first \(SearchModel.limit) finds")
            } else {
                Text("^[\(search.hits.count) find](inflect: true)")
            }
            if search.searching {
                Spacer()
                ProgressView().controlSize(.small)
                Text("Chapter \(search.searched) of \(search.total)").monospacedDigit()
            }
        }
    }

    private func chapterName(_ index: Int) -> String {
        let title = model.chapters.indices.contains(index) ? model.chapters[index].title : ""
        return title.isEmpty ? String(localized: "Chapter \(index + 1)") : title
    }

    private func snippet(_ hit: SearchHit) -> AttributedString {
        var found = AttributedString(hit.match)
        found.inlinePresentationIntent = .stronglyEmphasized
        // The app's accent, not the system's blue the Mac gives `accentColor`.
        found.foregroundColor = settings.accent.tint
        return AttributedString(hit.before) + found + AttributedString(hit.after)
    }
}

/// The strip shown after going to a find: which find it is, the way to the others, the way back to where the
/// reader was before the search, and the way out.
///
/// Two ways out, never the same: "Return to where I was" ends the search and goes back to the place before it
/// (its chapter and first words are on the button). “End search” keeps the current result on screen.
struct SearchStrip: View {
    /// The place before the search, as the button names it: the chapter and the first words.
    struct Back {
        var chapter: String
        var words: String
        /// "Chapter 3 · It was a bright cold day…", or the chapter alone.
        var line: String { words.isEmpty ? chapter : chapter + " · " + words }
    }

    let search: SearchModel
    /// Nil when there is nowhere to go back to (the place before the search is on screen).
    var back: Back?
    let go: (SearchHit) -> Void
    let list: () -> Void
    var goBack: () -> Void = {}
    /// Upright in the column of a shut foldable the count is short: "3/12".
    @Environment(\.readerControls) private var controls
    #if os(tvOS)
    /// Apple TV: the strip has the remote while it is shown, its focus starting on Next (`ReaderView.textBare`).
    @Environment(\.remote) private var remote
    @FocusState private var nextFocused: Bool
    #endif

    var body: some View {
        VStack(spacing: 8) {
            // Along the bottom the way back names its place above the strip; upright on a shut foldable there is
            // no room across, so it is a button of the strip there.
            if let back, controls != .side { backButton(back) }
            strip
        }
        .padding(.bottom, 8)
        #if os(tvOS)
        // Back ends the search, as End search does; up out of the strip brings up the controls.
        .takesRemote($nextFocused, back: { search.end() }, up: remote.select)
        #endif
    }

    private func backButton(_ back: Back) -> some View {
        Button(action: goBack) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.uturn.backward").foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Return to where I was").font(.subheadline.weight(.semibold))
                    Text(verbatim: back.line)
                        .font(.caption).foregroundStyle(.secondary)
                }
                .lineLimit(1)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .controlTarget()
            .contentShape(Capsule())
        }
        .buttonStyle(.pressable)
        .glassEffect(.regular.interactive(), in: Capsule())
        #if os(tvOS)
        // Alone on its row: down goes back to the strip, and up brings up the controls, as up out of the strip does
        // (the focus engine finds no way up from here).
        .onMoveCommand { direction in
            if direction == .up { remote.select() } else if direction == .down { nextFocused = true }
        }
        #endif
        .padding(.horizontal, 16)
        .accessibilityIdentifier("search.return")
    }

    private var strip: some View {
        GlassControls {
            Button(action: list) {
                Text(controls == .side ? "\((search.current ?? 0) + 1)/\(search.hits.count)" : "\((search.current ?? 0) + 1) of \(search.hits.count)")
                    .font(controls == .side ? .caption.weight(.semibold) : nil)
                    .lineLimit(1).minimumScaleFactor(0.6)
                    .monospacedDigit().padding(.horizontal, controls == .side ? 4 : 12)
                    .controlTarget()
                    .contentShape(Rectangle())
            }
            // The count is a word, not an icon: a capsule of glass.
            .buttonBorderShape(.capsule)
            .accessibilityLabel("Find \((search.current ?? 0) + 1) of \(search.hits.count)")
            .accessibilityHint("Shows the list of finds")
            // ⌘G and ⇧⌘G are the menu's Find Next and Find Previous (`ReaderMenu`), there while the strip is hidden too.
            Button("Previous", systemImage: "chevron.backward") { if let hit = search.step(-1) { go(hit) } }
            Button("Next", systemImage: "chevron.forward") { if let hit = search.step(1) { go(hit) } }
                #if os(tvOS)
                .focused($nextFocused)
                #endif
            if let back, controls == .side {
                Button("Return to where I was", systemImage: "arrow.uturn.backward", action: goBack)
                    .accessibilityValue(Text(verbatim: back.line))
                    .accessibilityIdentifier("search.return")
            }
            // Ends the search and stays at the find (see the type's note).
            Button("End search", systemImage: "xmark") { search.end() }
        }
    }
}
