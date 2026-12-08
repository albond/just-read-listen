import ReaderCore
import SwiftUI

/// The chapters of a book of text, by their titles. The current one carries the accent and is scrolled into the
/// middle when the panel opens; the chapters already read are quieter. With several files the list is split by file.
struct PanelChapters: View {
    let model: ReaderModel
    let order: PanelOrder
    let picked: () -> Void

    @Environment(AppSettings.self) private var settings
    /// The chapter being given a new title, and the title as it is typed.
    @State private var renaming: ChapterInfo?
    @State private var newTitle = ""
    @AccessibilityFocusState private var focused: Int?
    /// The row picked out from the keyboard, as its place in the list shown.
    @State private var keyed: Int?

    private struct Part: Identifiable {
        let id: Int
        let name: String?
        let chapters: [ChapterInfo]
    }

    private var parts: [Part] {
        let all = model.chapters
        guard let files = model.book?.files, files.count > 1, files.reduce(0, { $0 + $1.visibleCount }) == all.count else {
            return [Part(id: 0, name: nil, chapters: order.apply(all))]
        }
        var start = 0
        let parts = files.enumerated().map { index, file in
            defer { start += file.visibleCount }
            return Part(id: index, name: file.originalName, chapters: order.apply(Array(all[start..<(start + file.visibleCount)])))
        }
        return order.apply(parts.filter { !$0.chapters.isEmpty })
    }

    var body: some View {
        let parts = parts
        let shown = parts.flatMap(\.chapters)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    // Said once, not on every row: the chapters are the app's own finding.
                    // A book with contents of its own may still have parts the app cut (`automatic`), so only a
                    // book whose every chapter is the app's is said to have no contents of its own.
                    if !model.chapters.isEmpty, model.chapters.allSatisfy(\.automatic) {
                        Text("This book has no contents of its own. The app found these chapters in the text.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 4)
                    } else if model.chapters.contains(where: \.automatic) {
                        Text("The app found some of these chapters in the text.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 4)
                    }
                    ForEach(parts) { part in
                        if let name = part.name {
                            Text(name).font(.caption.weight(.semibold)).lineLimit(1)
                                .padding(.horizontal, 10).padding(.top, 12).padding(.bottom, 4)
                        }
                        ForEach(part.chapters) { chapter in
                            row(chapter, keyed: keyed.map { shown.indices.contains($0) && shown[$0].index == chapter.index } ?? false)
                                .id(chapter.index)
                        }
                    }
                }
                .padding(.horizontal, 6).padding(.bottom, 10)
            }
            #if !os(visionOS)
            .scrollEdgeEffectStyle(.soft, for: .vertical)
            #endif
            .modifier(PanelKeys(count: shown.count, start: shown.firstIndex { $0.index == model.chapter }, selection: $keyed) { at in
                open(shown[at])
            })
            .onChange(of: keyed) { _, at in
                if let at, shown.indices.contains(at) { withAnimation(.smooth(duration: 0.2)) { proxy.scrollTo(shown[at].index) } }
            }
            .onAppear {
                proxy.scrollTo(model.chapter, anchor: .center)
                focused = model.chapter
            }
            .onChange(of: order) { _, _ in
                keyed = nil
                proxy.scrollTo(model.chapter, anchor: .center)
            }
        }
        .alert("Rename chapter", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { chapter in
            TextField("Title", text: $newTitle)
            Button("Rename") { model.rename(chapter: chapter.index, to: newTitle) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Leave it empty to use the title from the book.")
        }
    }

    /// The title to show: a part the app cut without a title of its own is named by its number.
    private func title(_ chapter: ChapterInfo) -> String {
        chapter.title.isEmpty ? String(localized: "Part \(chapter.index + 1)") : chapter.title
    }

    private func open(_ chapter: ChapterInfo) {
        picked()
        Task {
            await model.jump(toChapter: chapter.index)
            await model.listenHere()
        }
    }

    private func row(_ chapter: ChapterInfo, keyed: Bool) -> some View {
        let current = chapter.index == model.chapter
        let read = chapter.index < model.chapter
        let on = settings.accent.onColor
        return PanelRow(current: current, keyed: keyed) {
            open(chapter)
        } label: {
            // The position "#N" first, then the book's own title: the book's numbers stay in its titles, where they
            // may skip or repeat; the position never does. A title the app made up of a number alone is left out.
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("#\(chapter.index + 1)").monospacedDigit()
                    .foregroundStyle(current ? AnyShapeStyle(on.opacity(0.8)) : AnyShapeStyle(.primary.opacity(0.45)))
                if let shown = chapter.shownTitle {
                    Text(shown).lineLimit(2)
                        .foregroundStyle(current ? AnyShapeStyle(on) : read ? AnyShapeStyle(.primary.opacity(0.62)) : AnyShapeStyle(.primary))
                }
                Spacer(minLength: 0)
            }
            .font(.subheadline.weight(current ? .semibold : .regular))
        }
        .contextMenu {
            Button("Rename", systemImage: "pencil") {
                newTitle = chapter.title
                renaming = chapter
            }
        }
        .accessibilityLabel("\(chapter.index + 1), \(title(chapter))")
        .accessibilityFocused($focused, equals: chapter.index)
        .accessibilityAction(named: "Rename") {
            newTitle = chapter.title
            renaming = chapter
        }
    }
}

/// The outline of a book of pages; the entry the reader is in carries the accent.
struct PanelOutline: View {
    let pager: PageReaderModel
    let order: PanelOrder
    let picked: () -> Void

    @Environment(AppSettings.self) private var settings

    var body: some View {
        let entries = Array(pager.outline.enumerated())
        // The entry the reader is in: the last one starting at or before the page.
        let here = pager.outline.lastIndex { $0.page <= pager.page }
        let on = settings.accent.onColor
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(order.apply(entries), id: \.offset) { index, entry in
                        let current = index == here
                        PanelRow(current: current) {
                            pager.goFromPanel(to: entry.page)
                            picked()
                        } label: {
                            HStack(spacing: 10) {
                                Text(entry.title).lineLimit(2)
                                    .foregroundStyle(current ? AnyShapeStyle(on) : AnyShapeStyle(.primary))
                                Spacer(minLength: 8)
                                Text(pager.name(of: entry.page)).monospacedDigit()
                                    .foregroundStyle(current ? AnyShapeStyle(on.opacity(0.8)) : AnyShapeStyle(.primary.opacity(0.5)))
                            }
                            .font(.subheadline.weight(current ? .semibold : (entry.level == 0 ? .medium : .regular)))
                            .padding(.leading, CGFloat(min(entry.level, 5)) * 14)
                        }
                        .id(index)
                    }
                }
                .padding(.horizontal, 6).padding(.bottom, 10)
            }
            #if !os(visionOS)
            .scrollEdgeEffectStyle(.soft, for: .vertical)
            #endif
            .onAppear { if let here { proxy.scrollTo(here, anchor: .center) } }
        }
    }
}

extension PageReaderModel {
    /// A jump from the panel: the sync is told it was the reader's own, and the voice goes on from the new page.
    func goFromPanel(to page: Int, within: Double = 0) {
        reader.readerJumped()
        jump(to: page, within: within)
        liftPage(page)
        Task {
            await settle()
            await reader.listenHere()
        }
    }
}
