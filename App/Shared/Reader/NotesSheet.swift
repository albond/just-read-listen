import ReaderCore
import ReaderLayout
import SwiftUI
import UniformTypeIdentifiers

/// "Bookmarks and notes": every bookmark of the book, and every highlight with its note, in the order of the
/// book. A row takes the reader there; the highlights go out as one Markdown file.
struct NotesSheet: View {
    let model: ReaderModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("reader.notesTab") private var tab = Tab.bookmarks
    @State private var editing: Highlight?
    /// The note's editor grows out of the highlight's row.
    @Namespace private var rows
    #if os(macOS)
    @State private var exporting = false
    #endif

    enum Tab: String { case bookmarks, highlights }

    private var bookmarks: [Bookmark] {
        (model.book?.bookmarks ?? []).sorted { $0.position.precedes($1.position) }
    }

    private var highlights: [Highlight] {
        model.highlights.sorted { $0.position.precedes($1.position) }
    }

    var body: some View {
        NavigationStack {
            // A grouped form, as every sheet is on iPhone, iPad and the Mac (a Mac list would be one plain column).
            Form {
                Section {
                    Picker("Show", selection: $tab) {
                        Text("Bookmarks").tag(Tab.bookmarks)
                        Text("Highlights and notes").tag(Tab.highlights)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }
                if tab == .bookmarks { bookmarkRows } else { highlightRows }
            }
            .formStyle(.grouped)
            .sheetWidth()
            .sheetTitle("Bookmarks and notes")
            #if os(iOS) || os(visionOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.sheetBarButton(confirms: true) } }
            .safeAreaInset(edge: .bottom) { action.padding(.horizontal).padding(.bottom, 8) }
        }
        .sheet(item: $editing) { mark in
            NoteEditor(note: mark.note) { text in model.update(mark.id) { $0.note = text } }
                .zoomed(from: mark.id, in: rows)
        }
        #if os(macOS)
        .fileExporter(isPresented: $exporting, document: MarkdownDocument(text: exportText), contentType: MarkdownDocument.type,
                      defaultFilename: exportName) { _ in }
        .frame(minWidth: 420, minHeight: 520)
        #endif
        .presentationDetents([.medium, .large])
    }

    // MARK: Bookmarks

    @ViewBuilder
    private var bookmarkRows: some View {
        if bookmarks.isEmpty {
            ContentUnavailableView("No bookmarks yet", systemImage: "bookmark",
                                   description: Text("The bookmark button at the top marks the page you are on."))
                .listRowBackground(Color.clear)
        } else {
            Section {
                ForEach(bookmarks) { mark in
                    Button { go(to: mark.position) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(mark.text.isEmpty ? String(localized: "Bookmark") : mark.text).lineLimit(3)
                            Text(caption(mark.position, mark.created)).font(.footnote).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressable)
                    .swipeActions { Button("Delete", systemImage: "trash", role: .destructive) { model.removeBookmark(mark.id) } }
                    .contextMenu { Button("Delete", systemImage: "trash", role: .destructive) { model.removeBookmark(mark.id) } }
                }
            }
        }
    }

    // MARK: Highlights

    @ViewBuilder
    private var highlightRows: some View {
        if highlights.isEmpty {
            ContentUnavailableView("Nothing highlighted yet", systemImage: "highlighter", description: Text(Self.hint))
                .listRowBackground(Color.clear)
        } else {
            Section {
                ForEach(highlights) { mark in
                    Button { go(to: mark.position) } label: {
                        HStack(alignment: .top, spacing: 10) {
                            RoundedRectangle(cornerRadius: 2).fill(HighlightColour.color(mark.colour)).frame(width: 4)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(mark.shownText).lineLimit(5)
                                if mark.hasNote {
                                    Label(mark.note, systemImage: "note.text").font(.callout).italic().lineLimit(4)
                                }
                                Text(caption(mark.position, mark.created)).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressable)
                    .zoomSource(mark.id, in: rows)
                    .swipeActions { Button("Delete", systemImage: "trash", role: .destructive) { model.removeHighlight(mark.id) } }
                    .contextMenu {
                        Button(mark.hasNote ? "Edit note" : "Add note", systemImage: "note.text") { editing = mark }
                        Picker("Colour", selection: Binding(get: { mark.colour }, set: { colour in model.update(mark.id) { $0.colour = colour } })) {
                            ForEach(0..<Highlight.colourCount, id: \.self) { Text(HighlightColour.names[$0]).tag($0) }
                        }
                        #if !os(tvOS)
                        // Apple TV has no clipboard.
                        Button("Copy", systemImage: "doc.on.doc") { Clipboard.copy(mark.shownText) }
                        #endif
                        Button("Delete", systemImage: "trash", role: .destructive) { model.removeHighlight(mark.id) }
                    }
                }
            } footer: {
                Text(Self.hint)
            }
        }
    }

    static var hint: String {
        #if os(macOS)
        String(localized: "Press and hold on a sentence to highlight it. Click a highlight to change its colour or add a note.")
        #else
        String(localized: "Touch and hold a sentence to highlight it. Tap a highlight to change its colour or add a note.")
        #endif
    }

    // MARK: Actions

    /// The action under the list: mark the page on screen, or send the highlights out.
    @ViewBuilder
    private var action: some View {
        if tab == .bookmarks {
            let marked = model.markHere != nil
            Button { model.toggleBookmark() } label: {
                Label(marked ? "Remove bookmark here" : "Add bookmark here", systemImage: marked ? "bookmark.slash" : "bookmark")
                    .frame(maxWidth: .infinity)
            }
            .primaryActionStyle()
        } else {
            #if os(macOS)
            Button { exporting = true } label: {
                Label("Export highlights and notes", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
            }
            .primaryActionStyle()
            .disabled(highlights.isEmpty)
            #elseif !os(tvOS)
            // Apple TV has no way to send a file on: no export there.
            ShareLink(item: MarkdownExport(name: exportName, text: exportText), preview: SharePreview(exportName)) {
                Label("Export highlights and notes", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
            }
            .primaryActionStyle()
            .disabled(highlights.isEmpty)
            #endif
        }
    }

    private var exportName: String { NotesExport.fileName(title: model.book?.title ?? "") }

    private var exportText: String {
        NotesExport.markdown(title: model.book?.title ?? "", author: model.book?.author ?? "", highlights: model.highlights.map { mark in
            var mark = mark
            if let book = model.book { mark.position.chapterTitle = book.shownChapterTitle(of: mark.position) }
            return mark
        })
    }

    private func go(to position: ReadingPosition) {
        dismiss()
        Task { await model.go(to: position) }
    }

    private func caption(_ position: ReadingPosition, _ date: Date) -> String {
        return "\(ReaderView.chapterName(position, in: model.book)), \(date.formatted(date: .abbreviated, time: .omitted))"
    }
}

/// The strip shown while a highlight is picked out: its four colours, its note, and the way to remove it.
struct HighlightStrip: View {
    let model: ReaderModel
    let mark: Highlight
    let editNote: () -> Void
    @Environment(AppSettings.self) private var settings
    /// In the column on the right edge of a shut foldable the strip stands upright, without the note's text.
    @Environment(\.readerControls) private var controls
    /// The reader's sheets, the note's editor among them, grow out of the button that opened them.
    @Environment(\.zoomNamespace) private var zoom

    var body: some View {
        VStack(spacing: 8) {
            if mark.hasNote, controls == .bottom {
                Button(action: editNote) {
                    Text(mark.note).font(.callout).multilineTextAlignment(.leading).lineLimit(4)
                        .frame(maxWidth: 420, alignment: .leading)
                        .padding(.horizontal, 4).padding(.vertical, 2)
                }
                // A glass button: the whole note takes the touch and shows the press.
                .buttonStyle(.glass)
                .buttonBorderShape(.roundedRectangle(radius: 18))
                .controlSize(.large)
                .accessibilityLabel("Note")
                .accessibilityValue(mark.note)
                .accessibilityHint("Edits the note")
            }
            GlassControls {
                ForEach(0..<Highlight.colourCount, id: \.self) { colour in
                    Button {
                        settings.highlightColour = colour
                        model.changeSelected { $0.colour = colour }
                    } label: {
                        Circle().fill(HighlightColour.color(colour)).frame(width: 24, height: 24)
                            .overlay { Circle().strokeBorder(.primary.opacity(0.25), lineWidth: 1) }
                            .padding(3)
                            .overlay { if mark.colour == colour { Circle().strokeBorder(.primary, lineWidth: 2) } }
                    }
                    .accessibilityLabel(HighlightColour.names[colour])
                    .accessibilityAddTraits(mark.colour == colour ? .isSelected : [])
                }
                Divider()
                    .frame(width: controls == .side ? 24 : nil, height: controls == .side ? nil : 24)
                    .padding(controls == .side ? .vertical : .horizontal, 4)
                    .modifier(GlassBar())
                Button(mark.hasNote ? "Edit note" : "Add note", systemImage: "note.text", action: editNote)
                    .zoomSource(ReaderSheetSource.note, in: zoom)
                Button("Remove highlight", systemImage: "trash") { model.removeHighlight(mark.id) }
                Button("Done", systemImage: "xmark") { model.select(nil) }
            }
        }
        .padding(.horizontal, controls == .side ? 0 : 12)
        .padding(.bottom, 8)
    }
}

/// Writing a note for a highlight.
struct NoteEditor: View {
    let save: (String) -> Void
    @State private var text: String
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    init(note: String, save: @escaping (String) -> Void) {
        self.save = save
        _text = State(initialValue: note)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Your note", text: $text, axis: .vertical)
                    .lineLimit(3...12)
                    .focused($focused)
            }
            // The field across the whole row; the Mac's default form would put its name in a column of its own.
            .formStyle(.grouped)
            .sheetWidth()
            .sheetTitle("Note")
            #if os(iOS) || os(visionOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.sheetBarButton() }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save note") {
                        save(text.trimmingCharacters(in: .whitespacesAndNewlines))
                        dismiss()
                    }
                    .sheetBarButton(confirms: true)
                }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.medium])
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 220)
        #endif
    }
}

#if !os(tvOS)
/// The highlights of a book as a Markdown file to share. The system writes the file off the main thread, so it is
/// nonisolated.
nonisolated struct MarkdownExport: Transferable {
    let name: String
    let text: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: MarkdownDocument.type) { item in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(item.name)
            try item.text.write(to: url, atomically: true, encoding: .utf8)
            return SentTransferredFile(url)
        }
    }
}

/// The same file for the save panel.
nonisolated struct MarkdownDocument: FileDocument {
    static let type = UTType(filenameExtension: "md", conformingTo: .plainText) ?? .plainText
    static var readableContentTypes: [UTType] { [type] }
    var text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        text = configuration.file.regularFileContents.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
#endif

enum Clipboard {
    static func copy(_ text: String) {
        #if os(iOS) || os(visionOS)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}
