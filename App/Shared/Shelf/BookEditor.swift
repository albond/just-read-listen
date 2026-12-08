import Library
import ReaderCore
import SwiftUI

/// Which books the editor window arranges. The first one stays; the others are joined to it on Save.
struct BookEditorRequest: Codable, Hashable {
    static let windowID = "book-editor"
    var books: [UUID]

    /// For Join: the book read most recently stays, else the first one, so its place and title are kept.
    static func joining(_ chosen: [Book]) -> BookEditorRequest {
        let recent = chosen.filter { $0.lastRead != nil }.max { $0.lastRead! < $1.lastRead! } ?? chosen.first
        guard let recent else { return BookEditorRequest(books: []) }
        return BookEditorRequest(books: [recent.id] + chosen.map(\.id).filter { $0 != recent.id })
    }
}

#if os(macOS)
/// One file of the book being arranged, with the chapters it hides at either end. Nothing is kept until Save.
struct EditorRow: Identifiable, Hashable {
    var id: UUID
    var name: String
    /// The book the file came from, when several are joined.
    var book: String
    var chapters: [ChapterInfo]
    /// Each chapter's number and title key, worked out once when the file is read.
    var marks: [ChapterMark]
    /// False when the file could not be read; its chapters are then only counted.
    var readable: Bool
    /// The file reads into another number of chapters than the library keeps for it, so it is only counted.
    var changed = false
    var added: Date
    var hiddenLeading: Int
    var hiddenTrailing: Int

    static let empty = EditorRow(id: UUID(), name: "", book: "", chapters: [], marks: [], readable: true, added: .distantPast,
                                 hiddenLeading: 0, hiddenTrailing: 0)

    var count: Int { chapters.count }
    var layout: FileLayout { FileLayout(file: id, hiddenLeading: hiddenLeading, hiddenTrailing: hiddenTrailing) }
    var shownCount: Int { layout.shown(of: count).count }
    var hiddenWhole: Bool { count > 0 && shownCount == 0 }

    /// The numbers of the first and last numbered chapters, skipping front and back matter.
    var numbers: (first: Int, last: Int)? {
        guard let first = marks.lazy.compactMap(\.number).first,
              let last = marks.reversed().lazy.compactMap(\.number).first else { return nil }
        return (first, last)
    }
}

/// The Mac window for putting a book's files in order by hand and choosing what each one shows: for files
/// that do not overlap, or overlap in a way the app cannot see. The joints between files are checked as the
/// draft changes.
struct BookEditor: View {
    let request: BookEditorRequest

    @Environment(LibraryStore.self) private var store
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var rows: [EditorRow] = []
    @State private var original: [EditorRow] = []
    @State private var loaded = false
    @State private var saving = false
    @State private var selected: EditorRow.ID?
    @State private var showChapters = true
    @State private var refused = false

    private var missing: Bool { request.books.isEmpty || request.books.contains { store.book($0) == nil } }
    private var joining: Bool { request.books.count > 1 }
    private var target: Book? { request.books.first.flatMap(store.book) }

    var body: some View {
        // Worked out once for the whole view: the joints and the summary both use them.
        let seams = loaded && !missing ? self.seams : []
        Group {
            if missing && !saving {
                ContentUnavailableView("This book is no longer in the library", systemImage: "book.closed",
                                       description: Text("Close this window and open the editor again from the shelf."))
            } else if !loaded {
                ProgressView("Reading the files…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                editor(seams)
            }
        }
        .navigationTitle(title)
        .navigationSubtitle(loaded && !missing ? summary(seams) : "")
        .frame(minWidth: 760, minHeight: 480)
        .task(id: request) { await load() }
        .alert("The books changed", isPresented: $refused) {
            Button("Read Again") { Task { await load() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Files were added to or taken from these books while they were arranged. Read them again and check the order.")
        }
    }

    private var title: String {
        guard let target else { return String(localized: "Arrange Book") }
        return joining ? String(localized: "Join into “\(target.title)”") : String(localized: "Arrange “\(target.title)”")
    }

    // MARK: Layout

    /// The map of the whole book over the list of files, and the chosen file's chapters beside them.
    private func editor(_ seams: [Seam]) -> some View {
        let joints = Dictionary(seams.map { ($0.later, $0) }, uniquingKeysWith: { first, _ in first })
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return VStack(spacing: 0) {
            ChapterMap(rows: rows, selected: $selected, tint: settings.accent.tint)
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            Divider()
            List(selection: $selected) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    let joint = joints[row.id]
                    FileRow(row: binding(row.id), place: index + 1, joint: joint, previous: joint.flatMap { byID[$0.earlier] },
                            showBook: joining, tint: settings.accent.tint, apply: apply)
                        .tag(row.id)
                        .contextMenu { moveMenu(row.id) }
                }
                .onMove { rows.move(fromOffsets: $0, toOffset: $1) }
            }
            .listStyle(.inset)
            .alternatingRowBackgrounds(.disabled)
        }
        .inspector(isPresented: $showChapters) {
            Group {
                if let id = selected, rows.contains(where: { $0.id == id }) {
                    // One view per file, so the list starts where the chosen file does.
                    FileChapters(row: binding(id), tint: settings.accent.tint)
                        .id(id)
                } else {
                    ContentUnavailableView("Choose a file", systemImage: "doc.text",
                                           description: Text("Its chapters show here, and you can choose where it starts and ends."))
                }
            }
            .inspectorColumnWidth(min: 280, ideal: 340, max: 480)
        }
        .toolbar { toolbar }
        .disabled(saving)
        .onAppear { if selected == nil { selected = rows.first?.id } }
    }

    private func binding(_ id: EditorRow.ID) -> Binding<EditorRow> {
        Binding(get: { rows.first { $0.id == id } ?? EditorRow.empty },
                set: { value in if let index = rows.firstIndex(where: { $0.id == id }) { rows[index] = value } })
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") { close() }.keyboardShortcut(.cancelAction).sheetBarButton()
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button("Arrange Automatically", systemImage: "wand.and.sparkles") { arrangeDraft() }
                .labelStyle(.titleAndIcon)
                .barTint()
                .help("Put the files in the order of their chapter numbers and skip the chapters they repeat")
            Menu("More", systemImage: "ellipsis") {
                Button("Move Up") { move(selected, by: -1) }
                    .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                    .disabled(!canMove(selected, by: -1))
                Button("Move Down") { move(selected, by: 1) }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                    .disabled(!canMove(selected, by: 1))
                Divider()
                Button("Undo All Changes") { rows = original }.disabled(rows == original)
                if !joining, target?.manualLayout == true {
                    Divider()
                    Button("Use Automatic Arrangement") {
                        Task {
                            guard let id = request.books.first else { return }
                            await store.arrangeAutomatically(id)
                            await load()
                        }
                    }
                }
            }
            .menuIndicator(.hidden)
            .barTint()
            Button("Chapters", systemImage: "sidebar.trailing") { showChapters.toggle() }
                .barTint()
                .help(showChapters ? "Hide the chapters of the chosen file" : "Show the chapters of the chosen file")
            Button(joining ? "Join" : "Save") { Task { await save() } }
                .keyboardShortcut(.defaultAction)
                // The confirming button of every sheet and editor: the same glass capsule as Save in Book details.
                .sheetBarButton(confirms: true)
                .disabled(saving || (!joining && rows == original))
        }
    }

    @ViewBuilder
    private func moveMenu(_ id: EditorRow.ID) -> some View {
        Button("Move Up", systemImage: "arrow.up") { move(id, by: -1) }.disabled(!canMove(id, by: -1))
        Button("Move Down", systemImage: "arrow.down") { move(id, by: 1) }.disabled(!canMove(id, by: 1))
        Divider()
        Button("Move to Start") { if let from = rows.firstIndex(where: { $0.id == id }) { rows.move(fromOffsets: [from], toOffset: 0) } }
            .disabled(rows.first?.id == id)
        Button("Move to End") { if let from = rows.firstIndex(where: { $0.id == id }) { rows.move(fromOffsets: [from], toOffset: rows.count) } }
            .disabled(rows.last?.id == id)
    }

    // MARK: Draft

    /// The joints between the files that are read, each with the file read before it.
    private var seams: [Seam] { BookLayout.seams(rows.map { ($0.id, $0.chapters, $0.marks, $0.layout) }) }

    private func summary(_ seams: [Seam]) -> String {
        let shown = rows.reduce(0) { $0 + $1.shownCount }
        let warnings = seams.filter { $0.kind != .continues }.count
        let chapters = shown == 1 ? String(localized: "1 chapter shown") : String(localized: "\(shown) chapters shown")
        switch warnings {
        case 0: return chapters
        case 1: return String(localized: "\(chapters), 1 joint to check")
        default: return String(localized: "\(chapters), \(warnings) joints to check")
        }
    }

    private func load() async {
        loaded = false
        let books = request.books.compactMap(store.book)
        guard books.count == request.books.count, !books.isEmpty else { return }
        let contents = await store.contents(of: request.books)
        var draft: [EditorRow] = []
        for book in books {
            for file in book.files {
                // Read chapters count only when there are as many as the library keeps: the hidden counts are saved
                // against that number.
                let found = contents[file.id]
                let read = found.flatMap { $0.count == file.chapterCount ? $0 : nil }
                // A file that cannot be read now keeps its count, with titles the joints ignore.
                let chapters = read ?? (0..<file.chapterCount).map { ChapterInfo(index: $0, title: "\($0 + 1)", automatic: true) }
                draft.append(EditorRow(id: file.id, name: file.originalName, book: book.title, chapters: chapters,
                                       marks: BookLayout.marks(chapters), readable: read != nil, changed: found != nil && read == nil,
                                       added: file.added,
                                       hiddenLeading: min(file.hiddenLeading, chapters.count),
                                       hiddenTrailing: min(file.hiddenTrailing, max(chapters.count - file.hiddenLeading, 0))))
            }
        }
        original = draft
        rows = draft
        // Books joined here have never stood together, so they start in the order the chapters suggest.
        if joining { arrangeDraft() }
        loaded = true
    }

    private func arrangeDraft() {
        let suggested = BookLayout.suggest(rows.map { ($0.id, $0.name, $0.chapters, $0.added) })
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let arranged = suggested.compactMap { layout -> EditorRow? in
            guard var row = byID[layout.file] else { return nil }
            row.hiddenLeading = layout.hiddenLeading
            row.hiddenTrailing = layout.hiddenTrailing
            return row
        }
        guard arranged.count == rows.count else { return }
        withAnimation { rows = arranged }
    }

    private func apply(_ change: JointChange) {
        switch change {
        case .skipStart(let id, let count):
            guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
            rows[index].hiddenLeading = min(rows[index].hiddenLeading + count, rows[index].count - rows[index].hiddenTrailing)
        case .leaveOut(let id):
            guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
            rows[index].hiddenLeading = rows[index].count
            rows[index].hiddenTrailing = 0
        case .skipEnd(let id, let count):
            guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
            rows[index].hiddenTrailing = min(rows[index].hiddenTrailing + count, rows[index].count - rows[index].hiddenLeading)
        }
    }

    private func canMove(_ id: EditorRow.ID?, by step: Int) -> Bool {
        guard let id, let index = rows.firstIndex(where: { $0.id == id }) else { return false }
        return rows.indices.contains(index + step)
    }

    private func move(_ id: EditorRow.ID?, by step: Int) {
        guard canMove(id, by: step), let index = rows.firstIndex(where: { $0.id == id }) else { return }
        withAnimation { rows.swapAt(index, index + step) }
    }

    private func save() async {
        guard let id = request.books.first else { return }
        saving = true
        let done = await store.applyLayout(rows.map(\.layout), joining: Array(request.books.dropFirst()), to: id)
        guard done else {
            saving = false
            refused = true
            return
        }
        close()
    }

    private func close() { dismissWindow(id: BookEditorRequest.windowID, value: request) }
}

/// A change a joint card offers.
enum JointChange {
    case skipStart(UUID, Int)
    case skipEnd(UUID, Int)
    case leaveOut(UUID)
}

#endif
