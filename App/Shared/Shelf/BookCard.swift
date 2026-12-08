import Formats
import Library
import ReaderCore
import SwiftUI

/// Everything about one book: the cover, where the reader is in it, its status, and the files it is made of.
/// A tap on the cover shows it full size.
struct BookCard: View {
    let bookID: Book.ID
    /// Called after the book is removed from the library, so the caller can leave the reader.
    var removed: () -> Void = {}

    @Environment(LibraryStore.self) private var store
    @Environment(AppSettings.self) private var settings
    /// Nil where nothing is synced (previews).
    @Environment(SyncCenter.self) private var sync: SyncCenter?
    @Environment(\.dismiss) private var dismiss
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    @State private var showCover = false
    /// The full cover grows out of the card's cover and goes back into it.
    @Namespace private var zoom
    @State private var confirmRemove = false
    /// The removal the reader confirmed, being checked for devices on an older build (`RemoveCheck`).
    @State private var removeChecked: Set<Book.ID>?
    @State private var coverPlayground = CoverPlaygroundPhase.idle
    /// The cover pictures the book's own files carry, read when the card opens.
    @State private var fileCovers: [FileCover] = []
    /// A file being read again with other options, while that runs.
    @State private var rebuilding = false
    /// The encoding the text file was read with when none was chosen.
    @State private var detected: TextEncoding?
    @State private var notice: String?
    /// Title, author and series while they are being changed; nil when they are only shown.
    @State private var draft: DetailsDraft?
    /// Why the last download of the book's files failed.
    @State private var downloadProblem: String?
    /// Where the book's files live across stores and peers, updated asynchronously per card.
    @State private var lookedUp: BookWhereabouts?
    /// Each device's place in the book, newest first; read again after each sync.
    @State private var devicePlaces: [DevicePlace] = []
    /// The size the card is laid out at, which the cover is sized from.
    @State private var cardSize: CGSize = .zero

    /// The cover's width at the top of the card: a share of the card's width, and short enough in a low window
    /// to leave room for the rest. Nil until the card is measured, so the cover fits the row meanwhile.
    private var coverWidth: CGFloat? {
        guard cardSize.width > 0, cardSize.height > 0 else { return nil }
        return min(cardSize.width * 0.3, cardSize.height * 0.4 * 2 / 3)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let book = store.book(bookID) {
                    content(book)
                        // Where the files are: the stores, the other devices. Read again after each sync.
                        .task(id: sync?.syncCount) {
                            guard let sync else { return }
                            lookedUp = await sync.lookUp(book)
                            devicePlaces = Self.onePerDevice(await sync.places(of: book))
                        }
                } else {
                    ContentUnavailableView("This book is no longer in the library", systemImage: "book.closed")
                }
            }
            // In the middle of the bar, as on a phone, on the Mac too.
            .sheetTitle("Book details")
            #if os(iOS) || os(visionOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if let draft {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { self.draft = nil }.sheetBarButton() }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") { save(draft) }.disabled(draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .sheetBarButton(confirms: true)
                    }
                } else {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.sheetBarButton(confirms: true) }
                }
            }
        }
        .tint(settings.accent.tint)
        .overlay(alignment: .bottom) { noticeView }
        #if os(macOS)
        // The system's size for a form sheet, never smaller than the card can be read at.
        .frame(minWidth: 480, minHeight: 520)
        .presentationSizing(.form)
        // Over the whole sheet, its bottom bar too, so the cover is not cut off by the bar.
        .overlay { if showCover, let book = store.book(bookID) { CoverViewer(book: book, close: { showCover = false }) } }
        #endif
    }

    private func content(_ book: Book) -> some View {
        let accent = settings.accent.color
        return Form {
            Section {
                HStack(alignment: .top, spacing: 18) {
                    Button { showCover = true } label: {
                        CoverView(book: book).frame(width: coverWidth)
                    }
                    .buttonStyle(.pressableTile)
                    // The full cover grows out of this one.
                    .zoomSource("cover", in: zoom)
                    .accessibilityLabel("Cover of \(book.title)")
                    .accessibilityHint("Shows the cover full size")
                    VStack(alignment: .leading, spacing: 6) {
                        Text(book.title).font(.system(.title2, design: book.titleDesign).weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                        if !book.author.isEmpty { Text(book.author).font(.body).foregroundStyle(.secondary) }
                        // The book's number in its series, or for a look-alike its size, under the title as on the
                        // shelf: two volumes of one title never look the same.
                        if let detail = book.seriesNumber != nil ? book.seriesLine
                            : Book.lookAlikes(store.books).contains(book.id) ? book.sizeLine : nil {
                            Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        let progress = sync?.progress(of: book) ?? book.progress
                        ProgressView(value: progress).progressViewStyle(.tracked).tint(book.status.color(accent: accent))
                        HStack {
                            Text(place(book))
                            Spacer()
                            Text(book.shelfPercent(furthest: progress)).monospacedDigit()
                        }
                        .font(.footnote).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 6)
                Picker("Status", selection: Binding(get: { book.status }, set: { store.setStatus($0, for: [book.id]) })) {
                    ForEach(ReadingStatus.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
                }
            }
            Section {
                if draft != nil { detailFields }
                // The series on a line of its own, named: under the title it read as the book's subtitle. A collection
                // the file names as its series ("The BBC's 100 Greatest Novels", number 11) is kept as a collection:
                // its number is no volume of the book.
                if draft == nil, let series = book.seriesLine { LabeledContent("Series", value: series) }
                if draft == nil, let collection = book.collection {
                    LabeledContent("Collection", value: collection.number.map { "\(collection.name), #\($0)" } ?? collection.name)
                }
                LabeledContent(book.isPaged ? "Pages" : "Chapters", value: book.chapterCount.formatted())
                LabeledContent("Size", value: Int64(book.files.reduce(0) { $0 + $1.byteCount }).formatted(.byteCount(style: .file)))
                LabeledContent("Format", value: Set(book.files.map(\.format.label)).sorted().joined(separator: ", "))
                LabeledContent("Added", value: book.added.formatted(date: .abbreviated, time: .omitted))
                LabeledContent("Last read", value: book.lastRead.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? String(localized: "Not opened yet"))
            } header: {
                HStack {
                    Text("Details")
                    Spacer()
                    if draft == nil {
                        // Plain text in the accent, as a header's button is everywhere (no bezel on the Mac).
                        Button("Edit") { draft = DetailsDraft(book) }
                            .buttonStyle(.pressable)
                            .foregroundStyle(.tint)
                            .font(.subheadline)
                            .textCase(nil)
                            .accessibilityLabel("Edit title, author and series")
                    }
                }
            } footer: {
                if draft != nil { Text("Leave the series empty for a book that is not part of one. The number can be a fraction, like 2.5.") }
            }
            Section {
                DisclosureGroup {
                    ForEach(ranges(book), id: \.file.id) { item in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Group {
                                    if book.isPaged {
                                        Text(item.first == item.last ? "Page \(item.first)" : "Pages \(item.first)–\(item.last)")
                                    } else {
                                        Text(item.first == item.last ? "Chapter \(item.first)" : "Chapters \(item.first)–\(item.last)")
                                    }
                                }
                                .monospacedDigit()
                                Text("\(item.file.originalName), added \(item.file.added.formatted(date: .abbreviated, time: .omitted))")
                                    .font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                                let hidden = item.file.hiddenLeading + item.file.hiddenTrailing
                                if hidden > 0 {
                                    Text(hidden == 1 ? "1 chapter also in a newer file" : "\(hidden) chapters also in a newer file")
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 0)
                            if book.files.count > 1 {
                                Button("Split off") { splitOff(item, of: book) }
                                    .buttonStyle(.bordered)
                                    .accessibilityLabel("Split off chapters \(item.first)–\(item.last)")
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    #if os(macOS)
                    if book.files.count > 1 {
                        Button("Arrange Files…", systemImage: "list.number") {
                            openWindow(id: BookEditorRequest.windowID, value: BookEditorRequest(books: [book.id]))
                            dismiss()
                        }
                    }
                    #endif
                    if book.files.count > 1 {
                        Button("Split into \(book.files.count) books", systemImage: "square.split.2x1") {
                            store.split(book.id)
                            dismiss()
                        }
                    }
                } label: {
                    Text(book.files.count > 1 ? "\(book.files.count) files, read as one book" : "File")
                }
            }
            // A book of pages has no chapters to cut or text to decode; how its pages are shown is set instead.
            if book.isPaged {
                PageSettingsForm(book: book, store: store)
            } else {
                contents(book)
            }
            if let sync {
                placesSection(book, sync)
                downloadSection(book, sync)
                keepSection(book, sync)
            }
            Section {
                CoverPlaygroundButton(phase: $coverPlayground)
                fileCoverButtons(book)
                if book.coverName != nil {
                    Button("Use the drawn cover", systemImage: "paintpalette") { useCover(nil, of: book) }
                }
            } header: {
                Text("Cover")
            } footer: {
                Text(book.coverName == nil
                     ? "This book came without a cover picture, so one is drawn for it from its title."
                     : "The drawn cover is made from the book's title and is always the same.")
            }
            Section {
                Button("Remove from library", systemImage: "trash", role: .destructive) { confirmRemove = true }
                    // The question comes out of the button that asked it.
                    .confirmationDialog("Remove “\(book.title)” from the library?", isPresented: $confirmRemove, titleVisibility: .visible) {
                        Button("Remove", role: .destructive) { removeChecked = [book.id] }
                    } message: {
                        Text("It goes to Recently Deleted on every device and can be restored from there. The file you imported from stays where it is.")
                    }
            }
        }
        .formStyle(.grouped)
        // Groups open with their chevron at the end of the row, as on a phone.
        .trailingDisclosures()
        .onGeometryChange(for: CGSize.self) { $0.size } action: { cardSize = $0 }
        .task(id: book.files.map(\.id)) { fileCovers = await store.fileCovers(for: book.id) }
        .modifier(CoverPlayground(phase: $coverPlayground, title: book.title, author: book.author) { data in
            store.setCover(data, for: book.id, source: .playground)
        })
        .modifier(RemoveCheck(confirmed: $removeChecked) { ids, offersUndo in
            store.remove(ids, offersUndo: offersUndo)
            dismiss()
            removed()
        })
        #if os(iOS) || os(visionOS)
        .fullScreenCover(isPresented: $showCover) { CoverViewer(book: book).zoomed(from: "cover", in: zoom) }
        #endif
    }

    /// "Keep in Storage": the book's files stay in storage for every device whatever its status,
    /// until "Stop Keeping" lets the files rule decide again.
    @ViewBuilder
    private func keepSection(_ book: Book, _ sync: SyncCenter) -> some View {
        if sync.offersKeeping {
            Section {
                if sync.isKept(book.id) {
                    Button("Stop Keeping", systemImage: "pin.slash") { sync.stopKeeping([book.id]) }
                        .accessibilityIdentifier("card.stopKeeping")
                } else {
                    Button("Keep in Storage", systemImage: "pin") { sync.keepInLibrary([book.id]) }
                        .accessibilityIdentifier("card.keepInStorage")
                }
            } footer: {
                Text("Pinned books stay in storage for all devices.")
            }
        }
    }

    /// Each device's place in the book, with Forget on the other devices' places: a wrong one (a test, a stray
    /// reading) goes on every device and comes back only if that device reads the book again. Shown while another
    /// device has a place.
    @ViewBuilder
    private func placesSection(_ book: Book, _ sync: SyncCenter) -> some View {
        if devicePlaces.contains(where: { !$0.isThisDevice }) {
            Section {
                ForEach(devicePlaces, id: \.device) { place in
                    HStack(spacing: 12) {
                        Label {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: place.isThisDevice
                                     ? "\(Self.deviceName(place)) · \(String(localized: "This device"))"
                                     : Self.deviceName(place))
                                Text(verbatim: "\(ReaderView.chapterName(place.position, in: book)) · \(ReadPercent.text(place.fraction)) · \(place.at.formatted(.relative(presentation: .named)))")
                                    .font(.footnote).foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        } icon: {
                            Image(systemName: SyncCenter.kindImage(place.kind))
                        }
                        Spacer(minLength: 0)
                        if !place.isThisDevice {
                            Button("Forget", role: .destructive) {
                                devicePlaces.removeAll { $0.device == place.device }
                                Task { await sync.forgetPlace(of: place.device, in: book.id) }
                            }
                            #if !os(tvOS)
                            .buttonStyle(.borderless)
                            #endif
                            .accessibilityLabel(Text("Forget the place on \(Self.deviceName(place))"))
                            .accessibilityIdentifier("details.forgetPlace")
                        }
                    }
                }
            } header: {
                Text("Reading places")
            } footer: {
                Text("A forgotten place is gone on every device. It comes back if that device reads this book again.")
            }
        }
    }

    /// A device's current place, one per device, newest first.
    static func onePerDevice(_ places: [DevicePlace]) -> [DevicePlace] {
        var seen: Set<String> = []
        return places.filter(\.isCurrent).sorted { $0.at > $1.at }.filter { seen.insert($0.device).inserted }
    }

    /// A device as a place names it: its own name, or its kind when it has none.
    static func deviceName(_ place: DevicePlace) -> String {
        place.name.isEmpty ? SyncCenter.kindName(place.kind) : place.name
    }

    /// Whether the book's files are on this device, where else they are (the stores, other devices), and a way to
    /// download them, ask another device for them, or free the space again.
    @ViewBuilder
    private func downloadSection(_ book: Book, _ sync: SyncCenter) -> some View {
        let missing = sync.notDownloaded.contains(book.id)
        let currentWhereabouts = lookedUp ?? sync.whereabouts[book.id]
        let lines = currentWhereabouts.map(sync.placeLines) ?? []
        let reachable = currentWhereabouts?.isReachable ?? true
        let device = lines.first { $0.device != nil }
        let waiting = sync.isRequested(book.id)
        if missing || sync.canRemoveDownload(book) || !lines.isEmpty {
            Section {
                ForEach(lines) { line in
                    LabeledContent {
                        if let seen = line.lastSeen, line.device != nil, Date.now.timeIntervalSince(seen) > 600 {
                            Text("seen \(seen.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)))")
                        } else if line.device == nil, !line.reachable {
                            Text("not reachable here")
                        }
                    } label: {
                        Label(line.text, systemImage: line.systemImage)
                    }
                }
                if let download = sync.downloads[book.id] {
                    ProgressView(value: download.fraction) {
                        Text("Downloading")
                    } currentValueLabel: {
                        Text(download.line).monospacedDigit()
                    }
                } else if missing, reachable {
                    LabeledContent {
                        Button("Download", systemImage: "icloud.and.arrow.down") {
                            downloadProblem = nil
                            Task {
                                do { try await sync.download(book) } catch { downloadProblem = sync.describe(error) }
                            }
                        }
                        .disabled(!sync.isOn)
                    } label: {
                        Text("Not downloaded")
                        Text(sync.filesHint())
                    }
                } else if missing, let device, let name = device.deviceName {
                    if waiting {
                        LabeledContent {
                            Button("Stop Waiting") {
                                Task {
                                    await sync.cancelRequest(book)
                                    lookedUp = sync.whereabouts[book.id]
                                }
                            }
                        } label: {
                            Label("Waiting for \(name)…", systemImage: "hourglass")
                            Text("\(name) sends it the next time Just Read is open there. If \(name) is asleep, open the app on it. The book opens when it arrives.")
                        }
                    } else {
                        Button("Get It from \(name)", systemImage: "arrow.down.circle") {
                            downloadProblem = nil
                            Task {
                                do {
                                    try await sync.request(book, open: true)
                                    lookedUp = sync.whereabouts[book.id]
                                } catch {
                                    downloadProblem = sync.describe(error)
                                }
                            }
                        }
                    }
                } else if missing {
                    LabeledContent("Not downloaded") { Text("Nowhere this device reaches") }
                } else if sync.canRemoveDownload(book) {
                    Button("Remove download", systemImage: "icloud.slash") {
                        Task {
                            if await sync.removeDownload(book) == 0 {
                                show(String(localized: "The files are not in the sync folder yet, so they stay."))
                            }
                        }
                    }
                }
                if let downloadProblem { Text(downloadProblem).font(.footnote).foregroundStyle(.red) }
            } header: {
                Text(missing ? "Where it is" : "On this device and elsewhere")
            } footer: {
                if !missing, sync.canRemoveDownload(book) {
                    Text("The book stays on the shelf with your place in it. Its files are downloaded again when you open it.")
                }
            }
        }
    }

    /// The fields for title, author, series and the number in the series.
    @ViewBuilder
    private var detailFields: some View {
        if let binding = Binding($draft) {
            field("Title", text: binding.title)
            field("Author", text: binding.author)
            field("Series", text: binding.series)
            LabeledContent("Number in series") {
                TextField("Number in series", text: binding.number, prompt: Text("None"))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    #if os(iOS) || os(visionOS)
                    .keyboardType(.decimalPad)
                    #endif
                    .disabled(binding.wrappedValue.series.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func field(_ label: LocalizedStringKey, text: Binding<String>) -> some View {
        LabeledContent(label) {
            TextField(label, text: text, prompt: Text("None"))
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .onSubmit { if let draft { save(draft) } }
        }
    }

    private func save(_ draft: DetailsDraft) {
        store.setDetails(title: draft.title, author: draft.author, series: draft.series,
                         seriesIndex: BookMetadata.seriesIndex(draft.number), for: bookID)
        self.draft = nil
    }

    /// How the chapters were found, a way to cut them again, and for a text file the encoding it is read in.
    @ViewBuilder
    private func contents(_ book: Book) -> some View {
        let built = book.files.contains { $0.automatic }
        let texts = book.files.filter { $0.format == .txt }
        Section {
            LabeledContent {
                if rebuilding {
                    ProgressView().controlSize(.small)
                } else {
                    Menu("Rebuild contents") { rebuildMenu(book) }
                        .fixedSize()
                }
            } label: {
                Text("Contents")
                Text(built ? "\(book.chapterCount) chapters, built automatically" : "\(book.chapterCount) chapters")
            }
            if !texts.isEmpty {
                Picker(selection: Binding(get: { texts[0].options.encoding }, set: { encoding in
                    var change: [(UUID, OpenOptions)] = []
                    for file in texts where file.options.encoding != encoding {
                        var options = file.options
                        options.encoding = encoding
                        // Read again, the file is cut the current way; its places are carried over.
                        options.joinsHeadingLines = true
                        options.mendsMarkup = true
                        options.findsHeadingsByLanguage = true
                        change.append((file.id, options))
                    }
                    apply(change, to: book, done: String(localized: "Text read again. Your reading position is kept."))
                })) {
                    Text("Detected automatically").tag(TextEncoding?.none)
                    ForEach(Self.scripts, id: \.self) { script in
                        Section(Self.scriptTitle(script)) {
                            ForEach(TextEncoding.allCases.filter { $0.script == script }, id: \.self) { encoding in
                                Text(encoding.label).tag(TextEncoding?.some(encoding))
                            }
                        }
                    }
                } label: {
                    Text("Text encoding")
                    if texts[0].options.encoding == nil, let detected { Text("Read as \(detected.label)") }
                }
                .pickerStyle(.menu)
                .disabled(rebuilding)
                .task(id: texts[0].options) { await detect(texts[0]) }
            }
        } footer: {
            if !texts.isEmpty {
                Text("If the text shows wrong letters, choose the encoding it was saved in.")
            }
        }
    }

    @ViewBuilder
    private func rebuildMenu(_ book: Book) -> some View {
        let first = book.files.first
        let current = Self.cut(first?.options.split, format: first?.format)
        // Plain text has no chapters of its own: there the book's own chapters are the automatic ones, and the
        // choice would only repeat "Automatically".
        if book.files.contains(where: \.format.hasOwnChapters) {
            choice("As the book has them", rule: .original, current: current, book: book)
        }
        choice("Automatically", rule: .automatic, current: current, book: book)
        choice("Find chapter headings", rule: .headings, current: current, book: book)
        Section("Equal parts") {
            ForEach(SplitRule.sizes, id: \.self) { size in
                choice("About \((size * 1000).formatted()) characters", rule: .size(size), current: current, book: book)
            }
        }
    }

    /// One way of cutting the text, ticked when the book's first file is cut that way now.
    private func choice(_ title: LocalizedStringKey, rule: SplitRule, current: SplitRule, book: Book) -> some View {
        let format = book.files.first?.format
        return Button { rebuild(book, rule: rule) } label: {
            if Self.cut(rule, format: format) == current { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
    }

    /// The way a file of this format is really cut under a rule. A plain text file or a document is read with
    /// `automatic` when no rule is set and when the rule is `original`, so those three are one and the same for it.
    static func cut(_ rule: SplitRule?, format: BookFormat?) -> SplitRule {
        let rule = rule ?? .automatic
        return format?.hasOwnChapters == false && rule == .original ? .automatic : rule
    }

    /// The groups the encodings are listed in, in the order they first appear.
    private static let scripts: [String] = TextEncoding.allCases.reduce(into: []) { list, encoding in
        if !list.contains(encoding.script) { list.append(encoding.script) }
    }

    private static func scriptTitle(_ script: String) -> String {
        switch script {
        case "Cyrillic": String(localized: "Cyrillic")
        case "Ukrainian": String(localized: "Ukrainian")
        case "Russian": String(localized: "Russian")
        case "Western European": String(localized: "Western European")
        case "Central European": String(localized: "Central European")
        case "Greek": String(localized: "Greek")
        case "Turkish": String(localized: "Turkish")
        case "Japanese": String(localized: "Japanese")
        case "Chinese, Simplified": String(localized: "Chinese, Simplified")
        case "Chinese, Traditional": String(localized: "Chinese, Traditional")
        case "Korean": String(localized: "Korean")
        default: script
        }
    }

    private func rebuild(_ book: Book, rule: SplitRule) {
        // Files already cut this way, by today's rules, are left alone, so the titles the reader gave their chapters
        // stay. A file cut before headings were found by language is cut again, so "Rebuild" brings the new rules.
        let change = book.files.compactMap { file -> (UUID, OpenOptions)? in
            var options = file.options
            options.split = rule
            options.findsHeadingsByLanguage = true
            guard Self.cut(file.options.split, format: file.format) != Self.cut(rule, format: file.format)
                || file.options.headingsByLanguage != options.headingsByLanguage else { return nil }
            options.joinsHeadingLines = true
            options.mendsMarkup = true
            return (file.id, options)
        }
        guard !change.isEmpty else {
            show(String(localized: "The contents are already built this way"))
            return
        }
        apply(change, to: book, done: String(localized: "Contents rebuilt. Your reading position is kept."))
    }

    /// Reads files of the book again with new options, one after another, then says how it went.
    private func apply(_ change: [(file: UUID, options: OpenOptions)], to book: Book, done: String) {
        guard !change.isEmpty, !rebuilding else { return }
        rebuilding = true
        Task {
            var failed = 0
            for item in change where !(await store.setOptions(item.options, forFile: item.file, in: book.id)) { failed += 1 }
            rebuilding = false
            show(failed == 0 ? done : String(localized: "This file could not be read that way"))
        }
    }

    /// Finds the encoding a text file is read in when none was chosen, to show it under the picker.
    private func detect(_ file: BookFile) async {
        guard file.options.encoding == nil else { detected = nil; return }
        let url = store.fileURL(file)
        detected = await Task.detached(priority: .utility) { try? TXTBook(url: url).detectedEncoding }.value ?? nil
    }

    private func splitOff(_ item: (file: BookFile, first: Int, last: Int), of book: Book) {
        Task {
            guard await store.splitOff(fileID: item.file.id) != nil else { return }
            show(item.first == item.last ? String(localized: "Chapter \(item.first) is now a separate book")
                                         : String(localized: "Chapters \(item.first)–\(item.last) are now a separate book"))
        }
    }

    @ViewBuilder
    private var noticeView: some View {
        if let notice {
            Text(notice).font(.subheadline).padding(.horizontal, 16).padding(.vertical, 10)
                .floatingGlass()
                .glassEffectTransition(.materialize)
                .padding(.horizontal, 16).padding(.bottom, 16)
                .task(id: notice) {
                    try? await Task.sleep(for: .seconds(3))
                    withAnimation { self.notice = nil }
                }
        }
    }

    private func show(_ text: String) { withAnimation { notice = text } }

    /// Puts a cover on the book, or the drawn one for nil: the cover above changes in a short fade and a note says so,
    /// so the press is seen to have done something.
    func useCover(_ image: Data?, of book: Book) {
        withAnimation(.easeInOut(duration: 0.3)) { store.setCover(image, for: book.id, source: .file) }
        show(image == nil ? String(localized: "The drawn cover is on the book.") : String(localized: "The book's own cover is back."))
    }

    private func place(_ book: Book) -> String {
        guard let position = book.position else { return String(localized: "Not started") }
        if book.isPaged { return String(localized: "Page \(position.chapter + 1) of \(book.chapterCount)") }
        // A title that only repeats the number ("Chapter 22") adds nothing.
        let shown = book.shownChapterTitle(of: position)
        let plain = shown.isEmpty || shown.contains(String(position.chapter + 1))
        let title = plain ? "" : " · \(shown)"
        return String(localized: "Chapter \(position.chapter + 1) of \(book.chapterCount)") + title
    }

    /// Which chapters of the book each file holds.
    private func ranges(_ book: Book) -> [(file: BookFile, first: Int, last: Int)] {
        var start = 0
        return book.files.map { file in
            defer { start += file.visibleCount }
            return (file, start + 1, start + max(file.visibleCount, 1))
        }
    }
}

/// Title, author and series as typed, before they are saved.
struct DetailsDraft {
    var title: String
    var author: String
    var series: String
    var number: String

    init(_ book: Book) {
        title = book.title
        author = book.author
        series = book.series ?? ""
        number = book.seriesIndex.map { $0 == $0.rounded() && abs($0) < 1e15 ? String(Int64($0)) : String($0) } ?? ""
    }
}

extension BookCard {
    /// "Use the book's own cover": the cover picture inside the book's file, after another was chosen. A book of
    /// several files with covers offers each of them; the plain button takes the last file's.
    @ViewBuilder
    func fileCoverButtons(_ book: Book) -> some View {
        if let last = fileCovers.last {
            Button("Use the book's own cover", systemImage: "book.closed") { useCover(last.image, of: book) }
            if fileCovers.count > 1 {
                Menu("Use the cover of a file", systemImage: "doc.on.doc") {
                    ForEach(fileCovers) { cover in
                        Button(cover.fileName) { useCover(cover.image, of: book) }
                    }
                }
            }
        }
    }
}

/// The cover alone, as large as the window allows. Pinch or double-tap to look closer; tap to close.
struct CoverViewer: View {
    let book: Book
    var close: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var zoom: CGFloat = 1
    @State private var pinch: CGFloat = 1
    /// The close button with its margins, measured so the cover keeps clear of it above and below.
    @State private var closeButtonHeight: CGFloat = 0

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            // Room above and below for the close button, so it never sits on the cover in a tall window.
            CoverView(book: book, showsRibbon: false)
                .padding(.horizontal, 24).padding(.vertical, closeButtonHeight)
                .scaleEffect(zoom * pinch)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                #if os(tvOS)
                // The remote's select closes the cover; there are no fingers to zoom it.
                .onTapGesture { leave() }
                #else
                .gesture(MagnifyGesture()
                    .onChanged { pinch = $0.magnification }
                    .onEnded { _ in
                        zoom = min(max(zoom * pinch, 1), 4)
                        pinch = 1
                    })
                .onTapGesture(count: 2) { withAnimation(.snappy) { zoom = zoom > 1 ? 1 : 2 } }
                .onTapGesture { leave() }
                #endif
            Group {
                #if os(tvOS) || os(visionOS)
                // Apple TV keeps its still glass, as there the remote's focus is the interaction; visionOS has its own.
                Button("Close", systemImage: "xmark", action: leave)
                    .labelStyle(.iconOnly)
                    .font(.headline)
                    .padding(12)
                    .frame(minWidth: 44, minHeight: 44)
                    .floatingGlass(in: Circle())
                #else
                // The system's round glass button, at least the 44 pt touch target (its own margin around the 30 pt
                // label): a press swells and lights its glass.
                Button(action: leave) {
                    Label("Close", systemImage: "xmark")
                        .labelStyle(.iconOnly)
                        .font(.headline)
                        .frame(minWidth: 30, minHeight: 30)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                #endif
            }
            .padding(16)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { closeButtonHeight = $0 }
            .keyboardShortcut(.cancelAction)
        }
        // Dark only here: a preferred scheme would carry over to the card under it and stay after closing.
        .environment(\.colorScheme, .dark)
        #if os(iOS) || os(visionOS)
        .statusBarHidden()
        #endif
        .accessibilityAddTraits(.isModal)
    }

    private func leave() {
        if let close { close() } else { dismiss() }
    }
}
