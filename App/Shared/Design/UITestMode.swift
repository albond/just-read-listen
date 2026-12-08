import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Library
import ReaderCore
import ReaderLayout
import SwiftUI
#if os(macOS)
import AppKit
#endif
import UniformTypeIdentifiers

/// The app as the UI tests launch it (`-uiTesting`, debug builds only): a library of its own in a temporary
/// folder, settings of its own that start from fixed values, no sync, no Handoff, no watch and no watched
/// folders, so a test run never touches the reader's own books, settings or other devices. It opens a long book
/// in several languages, with headings and pictures, at a place in the middle of a chapter, and the reader marks
/// every line it draws for the tests (`ReaderTestLines`).
///
/// Launch arguments, all optional after `-uiTesting`:
/// - `-uiTestMode pages|scroll|combo` — how the text moves (default scroll);
/// - `-uiTestColumns 1|2` — the columns of every situation (default 1);
/// - `-uiTestFontSize <points>` — the size of the text (default 19);
/// - `-uiTestChapter <n>` and `-uiTestBlock <n>` — where the book opens (default chapter 2, block 9);
/// - `-uiTestShelf` — stay on the shelf instead of opening the book;
/// - `-uiTestLibrary iCloud|smb|webDAV` — Settings › Sync shows the library set up there (default off); nothing syncs;
/// - `-uiTestPanelSide leading|trailing` — the edge the side panel slides in from (default: the app's default);
/// - `-uiTestText <JSON>` — the text settings (`TextStyle`), for example `{"joinLines":"never","justify":true}`;
/// - `-uiTestPins contents,bookmark,…` — the actions pinned to the reader's row (default: the app's default);
/// - `-uiTestDownloadFails <n>` — the first n downloads of the book's files fail, as with the storage out of reach;
/// - `-uiTestDuplicate YES` — a second copy of the book, its keeper (`keeperID`), is on the shelf too, read earlier;
/// - `-uiTestMergeAfter <seconds>` — after that pause another device merges the open book into its keeper.
/// - `-uiTestPlayAfter <seconds>` — after that pause Play reaches the reader from outside it, as from headphones.
/// - `-uiTestAskMode YES` — the book of text opens with the question of pages or scroll, as for a new reader;
/// - `-uiTestRuleQuestionAfter <seconds>` — after that pause the question about the rule for book files comes, over a
///   book opened meanwhile;
/// - `-uiTestTranslateTo <language>` — the language the text of comics is translated into (default: the app's);
/// - `-uiTestTranslation fixed` — fixed translations instead of Apple's translator, for a simulator without languages.
/// - `-uiTestTranslationPace <milliseconds>` — each translated block of a comic page comes that long after the one
///   before, to picture the veils clearing one by one;
/// - `-uiTestFogStyle 1|2|3` — the look of the veil over blocks being translated (debug builds, with or without
///   `-uiTesting`): 1 violet mist (the app's), 2 frosted glass, 3 paper haze;
/// - `-uiTestFlip <seconds>,<screens>[,<milliseconds>]` — after that pause the pages turn that many screens forward fast
///   (one every 200 ms, or that many) and back;
/// - `-uiTestStillFog YES` — the veil as Reduce Motion draws it, still, whatever the system's setting;
/// - `-uiTestNightPages YES` — the Night theme, every book of pages but comics drawn in its colours ("Match theme").
/// - `-uiTestComic tall|wide|mixed|rtl|arabic` — a comic made for the run opens instead of the test book (`TestComic`);
/// - `-uiTestPageSettings <JSON>` — the opened book's own page settings as saved (`PageSettings`), for example
///   `{"mode":"pages","split":false}` or an older build's `{"direction":"vertical"}`;
/// - `-uiTestWithin <share>` — with a book of pages, how far into the page the place stands (the half of a wide page).
/// - `-uiTestGeneration <n>` — the book is read with that parser generation, as a release that writes it would
///   (`LibraryStore.writesGeneration`; this release writes 0).
nonisolated enum UITestMode {
    #if DEBUG
    static let isOn = ProcessInfo.processInfo.arguments.contains("-uiTesting")
    #else
    static let isOn = false
    #endif

    /// A store-screenshot run (`-storeDemo <folder>`): the demo shelf in the isolated library, still with no sync,
    /// but with the watch link, so the watch app can be shot too.
    static var storeDemo: Bool { isOn && CommandLine.value(after: "-storeDemo") != nil }

    /// `-uiTestNightPages`: pages of PDF and DjVu books, scans too, are drawn in the theme's colours, for this run only.
    static let nightPages = isOn && ProcessInfo.processInfo.arguments.contains("-uiTestNightPages")

    /// Whether the reader marks its lines as elements; `-uiTestNoLines` turns that off.
    static let marksLines = isOn && !ProcessInfo.processInfo.arguments.contains("-uiTestNoLines")

    /// A test mark's label. On the Mac the UI tests can't read an element's value, so the value also travels in
    /// the label, before the text and a unit separator.
    static func carried(_ value: String, in label: String) -> String {
        #if os(macOS)
        "\(value)\u{1F}\(label)"
        #else
        label
        #endif
    }

    /// The copy of the test book that `-uiTestDuplicate` adds, and the one `-uiTestMergeAfter` merges the open book
    /// into.
    static let keeperID = UUID(uuidString: "00000000-0000-0000-0000-00000000C0DE")!

    /// The title of the book the tests read.
    static let bookTitle = "The Long Test of Many Tongues"

    private static let arguments = ProcessInfo.processInfo.arguments

    /// The settings store: the real one, the stand's (`StandMode`), or for a test run a fresh one that starts from
    /// the test's values.
    /// UserDefaults is safe to use from any thread.
    nonisolated(unsafe) static let defaults: UserDefaults = {
        guard isOn, let suite = UserDefaults(suiteName: "ui-tests") else { return StandMode.defaults ?? .standard }
        suite.removePersistentDomain(forName: "ui-tests")
        // "-uiTestLibrary iCloud|smb|webDAV" shows Settings › Sync as set up so; nothing syncs in a test run all the same.
        suite.set(CommandLine.value(after: "-uiTestLibrary").flatMap(LibrarySync.init(rawValue:))?.rawValue ?? LibrarySync.off.rawValue,
                  forKey: "sync.library")
        suite.set(CommandLine.value(after: "-uiTestMode") ?? ReaderMode.scroll.rawValue, forKey: "reader.mode")
        suite.set(Double(CommandLine.value(after: "-uiTestFontSize") ?? "") ?? 19, forKey: "reader.fontSize")
        suite.set(false, forKey: "reader.turnHaptics")
        suite.set(true, forKey: "library.grouping")
        if let side = CommandLine.value(after: "-uiTestPanelSide") { suite.set(side, forKey: "reader.panelSide") }
        // "-uiTestText <JSON>": the text settings as saved (`TextStyle`), fields left out keep their defaults.
        if let text = CommandLine.value(after: "-uiTestText") { suite.set(Data(text.utf8), forKey: "reader.text") }
        if let pins = CommandLine.value(after: "-uiTestPins") {
            suite.set(pins.split(separator: ",").map(String.init), forKey: "reader.pins")
        }
        // A fresh install of this build: the row is the pins given, never one folded from an older switch.
        suite.set(true, forKey: "reader.modeButtonFolded")
        // Store screenshots: no clock in the status line, so every picture tells the same time.
        if CommandLine.value(after: "-storeDemo") != nil {
            suite.set(["chapter", "percent"], forKey: "reader.statusLine")
            // One look on every device, whatever the system's own: light app, day pages.
            suite.set("light", forKey: "app.look")
            suite.set("day", forKey: "reader.theme")
        }
        // "-uiTestTranslateTo <language>" translates the text of comics into that language (default: the app's).
        if let language = CommandLine.value(after: "-uiTestTranslateTo") {
            suite.set(language, forKey: "reader.translateTo")
        }
        // "-uiTestNightPages YES": the Night theme, with pages of PDF and DjVu books drawn in it (`nightPages`).
        if nightPages { suite.set(ReaderTheme.night.rawValue, forKey: "reader.theme") }
        // "-uiTestVoice <voice id>" reads aloud with that voice, for example a model already on the device.
        if let voice = CommandLine.value(after: "-uiTestVoice") {
            suite.set(voice, forKey: "speech.voice")
        }
        // Statistics stay off, unless a store screenshot asks for made-up ones ("-seedStats").
        suite.set(ProcessInfo.processInfo.arguments.contains("-seedStats"), forKey: "stats.keep")
        suite.set(false, forKey: "lock.enabled")
        let columns = Int(CommandLine.value(after: "-uiTestColumns") ?? "") == 2 ? 2 : 1
        var layouts: [String: LayoutProfile] = [:]
        for device in [DeviceClass.phone, .pad, .mac, .duo] {
            for key in LayoutKey.all(for: device) {
                var profile = LayoutProfile.standard(for: key)
                profile.columns = columns
                layouts[key.storageKey] = profile
            }
        }
        suite.set(try? JSONEncoder().encode(layouts), forKey: "reader.layouts.v1")
        return suite
    }()

    /// Where the test library lives: emptied on every launch, so each test starts from the same shelf.
    static let libraryRoot: URL? = {
        guard isOn else { return nil }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ui-tests-library", isDirectory: true)
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.appendingPathComponent("Library", isDirectory: true)
    }()

    /// The book to open at launch, once the library has it; nil when the test stays on the shelf.
    static var opensBook: Bool { isOn && !arguments.contains("-uiTestShelf") }
    /// That book has been opened in this launch: going back to the shelf leaves it there.
    @MainActor static var bookOpened = false

    /// Puts the test book into the empty test library and sets the place it opens at.
    @MainActor static func seed(into store: LibraryStore) async {
        #if DEBUG
        #if os(iOS)
        FrameMeter.startIfAsked()
        #endif
        guard isOn, store.books.isEmpty, let root = libraryRoot else { return }
        // App Store screenshots: the demo shelf instead of the test book, in the same isolated library.
        if CommandLine.value(after: "-storeDemo") != nil {
            await DemoLibrary.seedStoreDemoIfAsked(into: store)
            return
        }
        // "-uiTestBook <path>" opens that file instead of the test book, to check something in a reader's own book.
        // The path must be one the app may read: inside its container when it is sandboxed.
        let url: URL
        if let path = CommandLine.value(after: "-uiTestBook") {
            url = URL(fileURLWithPath: path)
        } else if let kind = CommandLine.value(after: "-uiTestComic"), let comic = TestComic.data(kind: kind) {
            url = root.deletingLastPathComponent().appendingPathComponent("test-\(kind).cbz")
            try? comic.write(to: url)
        } else {
            url = root.deletingLastPathComponent().appendingPathComponent("many-tongues.fb2")
            try? TestBook.fb2().write(to: url)
        }
        if let generation = CommandLine.value(after: "-uiTestGeneration").flatMap(Int.init) { store.writesGeneration = generation }
        await store.importFiles([url], grouping: false)
        // "-uiTestUnread YES": the book has no saved place, as one never opened.
        guard let book = store.books.first, CommandLine.value(after: "-uiTestUnread") != "YES" else { return }
        let chapter = Int(CommandLine.value(after: "-uiTestChapter") ?? "") ?? 2
        let block = Int(CommandLine.value(after: "-uiTestBlock") ?? "") ?? 9
        if let within = Double(CommandLine.value(after: "-uiTestWithin") ?? "") {
            store.savePosition(ReadingPosition.page(chapter, within: within), for: book.id)
        } else {
            store.savePosition(ReadingPosition(chapter: chapter, block: block, fractionInChapter: 0.3, offset: 0), for: book.id)
        }
        if let json = CommandLine.value(after: "-uiTestPageSettings"),
           let settings = try? JSONDecoder().decode(PageSettings.self, from: Data(json.utf8)) {
            store.setPageSettings(settings, for: book.id)
        }
        if CommandLine.value(after: "-uiTestDuplicate") == "YES" { seedKeeper(of: book.id, into: store) }
        #endif
    }

    #if DEBUG
    /// "-uiTestDuplicate YES": a second copy of the book, as another device imported it before the two synced. It has
    /// files of its own with the same bytes, a place in chapter 6, one bookmark ("keeper mark") and was read a day
    /// earlier. The book itself gets a bookmark at its place ("merged mark") and stays first on the shelf, so it is
    /// the one that opens.
    @MainActor private static func seedKeeper(of id: Book.ID, into store: LibraryStore) {
        guard var keeper = store.book(id), let place = keeper.position else { return }
        store.setBookmarks([Bookmark(position: place, text: "merged mark")], for: id)
        var files: [BookFile] = []
        for file in keeper.files {
            var copy = file
            copy.id = UUID()
            copy.storedName = "\(copy.id.uuidString).\((file.storedName as NSString).pathExtension)"
            try? FileManager.default.copyItem(at: store.fileURL(file), to: store.fileURL(copy))
            files.append(copy)
        }
        let dayEarlier = (keeper.lastRead ?? .now).addingTimeInterval(-24 * 3600)
        let keeperPlace = ReadingPosition(chapter: 5, block: 3, fractionInChapter: 0, offset: 0)
        keeper.id = keeperID
        keeper.files = files
        keeper.position = keeperPlace
        keeper.lastRead = dayEarlier
        keeper.bookmarks = [Bookmark(position: keeperPlace, text: "keeper mark", created: dayEarlier)]
        keeper.highlights = []
        store.applyRemote(keeper)
    }
    #endif
}

/// A test stand for usability runs (`-standLibrary <folder> -standWebDAV <env file>`, debug builds only, never with
/// `-uiTesting`): the app as a reader meets it, but with a library and settings of its own that are kept between
/// launches, synced only with a test WebDAV server. The library and its files go to `WEBDAV_FOLDER/<subfolder>`
/// on the server named by the env file's `WEBDAV_URL`, `WEBDAV_FOLDER`, `WEBDAV_USER` and `WEBDAV_PASSWORD`;
/// iCloud, CloudKit, the key-value store, the Keychain and Handoff are never used. Only such a stand may sync in a
/// build made with `SYNC_DISABLED_LOCALLY`.
///
/// - `-standLibrary <folder>` — the stand's folder (the library is its `Library` folder); a relative path is
///   inside Application Support;
/// - `-standWebDAV <env file>` — the test server, read at launch and never shown; relative paths as above;
/// - `-standSubfolder <name>` — the stand's folder under `WEBDAV_FOLDER` (default `focus-group`);
/// - `-standTimeScale <factor>` — the clock override: the place-publishing waits (the page rested, a long stretch of
///   reading) run that many times faster, so a persona's "pause" or "half an hour of reading" fits a session. Default 1;
///   nothing else (sync polling, sleep timer, statistics, the lock) is scaled.
nonisolated enum StandMode {
    #if DEBUG
    static let isOn = !UITestMode.isOn && CommandLine.value(after: "-standLibrary") != nil
        && CommandLine.value(after: "-standWebDAV") != nil
    #else
    static let isOn = false
    #endif

    /// The stand's folder, made if missing.
    static let folder: URL? = {
        guard isOn, let path = CommandLine.value(after: "-standLibrary") else { return nil }
        let url = resolved(path, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static var libraryRoot: URL? { folder?.appendingPathComponent("Library", isDirectory: true) }

    /// How many times faster the place-publishing waits run on the stand (`-standTimeScale`); 1 everywhere else.
    static let timeScale: Double = {
        guard isOn, let value = CommandLine.value(after: "-standTimeScale"), let scale = Double(value) else { return 1 }
        return ReadingStops.compressed(1, by: scale) == 1 ? 1 : scale
    }()

    /// A place-publishing wait of `seconds` as it runs here: compressed on a stand with a time scale.
    static func placeWait(_ seconds: Int) -> TimeInterval {
        ReadingStops.compressed(TimeInterval(seconds), by: timeScale)
    }

    /// The test server from the env file; nil when the file can't be read or lacks a key.
    static let webDAV: (address: String, folder: String, user: String, password: String)? = {
        guard isOn, let path = CommandLine.value(after: "-standWebDAV"),
              let text = try? String(contentsOf: resolved(path, isDirectory: false), encoding: .utf8) else { return nil }
        var values: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2, !parts[0].hasPrefix("#") else { continue }
            values[parts[0].trimmingCharacters(in: .whitespaces)] = parts[1].trimmingCharacters(in: .whitespaces)
        }
        guard let address = values["WEBDAV_URL"], let base = values["WEBDAV_FOLDER"], let user = values["WEBDAV_USER"],
              let password = values["WEBDAV_PASSWORD"] else { return nil }
        let sub = CommandLine.value(after: "-standSubfolder") ?? "focus-group"
        return (address, base + "/" + sub, user, password)
    }()

    /// The stand's settings, kept between launches apart from the app's own; the sync setup is put back from the env
    /// file on every launch: the library and all book files on the test server.
    nonisolated(unsafe) static let defaults: UserDefaults? = {
        guard isOn, let suite = UserDefaults(suiteName: "stand") else { return nil }
        suite.set(LibrarySync.webDAV.rawValue, forKey: "sync.library")
        suite.set(BookFiles.library.rawValue, forKey: "sync.bookFiles")
        suite.set(webDAV?.address ?? "", forKey: "sync.webDAV.address")
        suite.set(webDAV?.folder ?? "", forKey: "sync.webDAV.folder")
        suite.set(webDAV?.user ?? "", forKey: "sync.webDAV.user")
        return suite
    }()

    private static func resolved(_ path: String, isDirectory: Bool) -> URL {
        path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: isDirectory)
            : StorageFolder.base.appendingPathComponent(path, isDirectory: isDirectory)
    }
}

nonisolated extension CommandLine {
    /// Returns the argument immediately following `flag` in the process launch arguments, if present.
    static func value(after flag: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }
}

#if DEBUG
/// A long book in several languages: chapters with headings, paragraphs of English, Ukrainian, German, French,
/// Greek and Japanese, long words that hyphenate, and a picture now and then. The same every time.
nonisolated enum TestBook {
    static let chapters = 24

    private static let english = [
        "The ferry left the harbour before dawn, and the lanterns along the pier went out one by one as the light came over the water.",
        "She kept a notebook of every road she had walked, with the weather, the names of the inns, and what the bread had cost.",
        "Nobody in the village could remember who had planted the orchard, but everyone agreed that its apples were the best for miles.",
        "He counted the steps up to the observatory twice, once going up and once coming down, and the numbers never matched.",
        "Rain had followed them since the border; it drummed on the roof of the carriage and filled the ruts of the road with silver.",
    ]
    private static let ukrainian = [
        "Над річкою стояв туман, і старий млин здавався кораблем, що повільно пливе крізь сіре ранкове світло.",
        "Бабуся розповідала, що колись тут проходив шлях чумаків, і на кожному перехресті стояла криниця з холодною водою.",
        "Ми довго йшли полем, поки не побачили вогні містечка, де на нас чекали гарячий чай і тепла піч.",
    ]
    private static let german = [
        "Die Donaudampfschifffahrtsgesellschaft hatte ihre Fahrpläne geändert, und so warteten die Reisenden geduldig am Ufer.",
        "Im Herbst färbten sich die Wälder rot und golden, und der Wind trug den Geruch von Rauch und feuchtem Laub über die Hügel.",
    ]
    private static let french = [
        "La bibliothèque de la ville gardait des cartes anciennes où les rivières changeaient de cours d'une édition à l'autre.",
        "Le soir, les pêcheurs réparaient leurs filets sur le quai en parlant du temps qu'il ferait demain.",
    ]
    private static let greek = [
        "Το καράβι έφτασε στο λιμάνι με τον πρώτο αέρα της αυγής, και οι γλάροι κύκλωναν πάνω από τα κατάρτια.",
    ]
    private static let japanese = [
        "朝の港には静かな霧がかかり、遠くの灯台がゆっくりと光を回していた。旅人たちは黙って船を待っていた。",
        "古い図書館の窓から見える庭には、季節ごとに違う花が咲き、学生たちはその前で本を読んでいた。",
    ]

    /// The book as an FB2 file.
    static func fb2() -> Data {
        var state: UInt64 = 0x5EED_0F_B00C
        func next() -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(state >> 33)
        }
        func pick(_ list: [String]) -> String { list[next() % list.count] }
        var body = ""
        var binaries = ""
        for chapter in 1...chapters {
            body += "<section><title><p>Chapter \(chapter)</p></title>\n"
            let paragraphs = 26 + next() % 10
            for paragraph in 1...paragraphs {
                if paragraph == 14, chapter % 3 == 0 {
                    let id = "picture\(chapter).png"
                    body += "<image l:href=\"#\(id)\"/>\n"
                    binaries += "<binary id=\"\(id)\" content-type=\"image/png\">\(picture(seed: chapter).base64EncodedString())</binary>\n"
                    continue
                }
                if paragraph == 20, chapter % 2 == 0 {
                    body += "<subtitle>Part \(chapter).\(paragraph)</subtitle>\n"
                }
                var sentences: [String] = []
                for _ in 0..<(2 + next() % 3) {
                    switch next() % 10 {
                    case 0, 1: sentences.append(pick(ukrainian))
                    case 2: sentences.append(pick(german))
                    case 3: sentences.append(pick(french))
                    case 4: sentences.append(pick(greek))
                    case 5: sentences.append(pick(japanese))
                    default: sentences.append(pick(english))
                    }
                }
                // A number of its own in every paragraph, so no two lines read the same.
                body += "<p>\(chapter).\(paragraph). " + sentences.joined(separator: " ") + "</p>\n"
            }
            body += "</section>\n"
        }
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0" xmlns:l="http://www.w3.org/1999/xlink">
        <description><title-info><author><first-name>Test</first-name><last-name>Writer</last-name></author>
        <book-title>\(UITestMode.bookTitle)</book-title><lang>en</lang></title-info></description>
        <body>
        \(body)</body>
        \(binaries)</FictionBook>
        """
        return Data(xml.utf8)
    }

    /// A small landscape picture with a few bands of colour.
    private static func picture(seed: Int) -> Data {
        let width = 480, height = 300
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return Data() }
        for band in 0..<6 {
            let hue = CGFloat((seed * 37 + band * 23) % 100) / 100
            context.setFillColor(CGColor(red: hue, green: 0.5 + hue / 3, blue: 1 - hue, alpha: 1))
            context.fill(CGRect(x: 0, y: band * height / 6, width: width, height: height / 6 + 1))
        }
        guard let image = context.makeImage() else { return Data() }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return Data() }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }
}
#endif

/// For a test run, marks each line of text a view draws as an accessibility element of its own: the line's
/// text as its label, `chapter:block:offset:length` of its first character as its value, and its frame from the
/// top of the line to the lowest point it draws. Elsewhere it changes nothing.
struct ReaderTestLines: ViewModifier {
    nonisolated struct Mark: Identifiable, Sendable {
        let id: Int
        /// From the top left of the view: the top of the line to the lowest point it draws.
        let frame: CGRect
        let text: String
        let place: String
    }

    let marks: () -> [Mark]

    func body(content: Content) -> some View {
        if UITestMode.marksLines {
            content.overlay(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    ForEach(marks()) { mark in
                        Color.black.opacity(0.001)
                            .frame(width: max(mark.frame.width, 1), height: max(mark.frame.height, 1))
                            .offset(x: mark.frame.minX, y: mark.frame.minY)
                            .accessibilityElement()
                            .accessibilityIdentifier("reader.line")
                            .accessibilityLabel(UITestMode.carried(mark.place, in: mark.text))
                            .accessibilityValue(mark.place)
                    }
                }
                .allowsHitTesting(false)
            }
        } else {
            content
        }
    }
}

/// The scrolling column read aloud as one element; for a test run its lines are elements of their own instead.
struct ColumnAccessibility: ViewModifier {
    /// The chapter's text, made once per chapter by the model (`ReaderModel.chapterText`), never in a body pass.
    let text: String

    func body(content: Content) -> some View {
        if UITestMode.isOn {
            content.accessibilityElement(children: .contain)
        } else {
            content.accessibilityElement().accessibilityLabel(text)
        }
    }
}

extension View {
    /// The area the text is read in, for a test run: lines wholly inside it are the ones in sight. Its value says
    /// whether the text has settled ("settled 4") or a layout, a turn or a scroll is still moving it ("moving 4"),
    /// with the number of layouts so far, so a test waits for a relayout to land instead of guessing.
    @ViewBuilder
    func readerTestArea(settled: Bool, generation: Int) -> some View {
        if UITestMode.isOn {
            overlay {
                Color.black.opacity(0.001)
                    .allowsHitTesting(false)
                    .accessibilityElement()
                    .accessibilityIdentifier("reader.textArea")
                    .accessibilityLabel(UITestMode.carried("\(settled ? "settled" : "moving") \(generation)", in: "Text area"))
                    .accessibilityValue("\(settled ? "settled" : "moving") \(generation)")
            }
        } else {
            self
        }
    }
}

/// For a test run: the text area of the scrolling column, between the band at the top (`band`, from the top of
/// the scrolling view) and the one at the foot.
struct FlowTestArea: ViewModifier {
    let band: CGFloat
    let bottom: CGFloat
    let settled: Bool
    let generation: Int

    func body(content: Content) -> some View {
        if UITestMode.isOn {
            content.overlay {
                VStack(spacing: 0) {
                    Color.clear.frame(height: band)
                    Color.clear.readerTestArea(settled: settled, generation: generation)
                    Color.clear.frame(height: bottom)
                }
                #if os(iOS) || os(visionOS)
                .ignoresSafeArea(edges: .top)
                #endif
                .allowsHitTesting(false)
            }
        } else {
            content
        }
    }
}

nonisolated extension LineSource {
    /// The text of the line and where it starts, for `ReaderTestLines`.
    func testMark(id: Int, chapter: Int, frame: CGRect) -> ReaderTestLines.Mark {
        let text = string.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
        let place = place(of: range.location)
        return ReaderTestLines.Mark(id: id, frame: frame, text: text, place: "\(chapter):\(place.block):\(place.offset):\(range.length)")
    }
}

nonisolated extension FlowColumn {
    /// The lines that start in a band of the column, placed from the band's top, for `ReaderTestLines`.
    func testMarks(top: CGFloat, height: CGFloat) -> [ReaderTestLines.Mark] {
        guard UITestMode.isOn else { return [] }
        var marks: [ReaderTestLines.Mark] = []
        for section in sections where section.top < top + height && section.top + section.layout.height > top {
            for line in section.layout.lines(from: top - section.top, to: top + height - section.top) {
                let y = section.top + line.top
                let width = CGFloat(CTLineGetTypographicBounds(line.line, nil, nil, nil))
                let foot = section.top + line.baseline + line.source.descent
                marks.append(line.source.testMark(id: marks.count, chapter: section.chapter,
                                                  frame: CGRect(x: line.x, y: y - top, width: width, height: foot - y)))
            }
        }
        return marks
    }
}

#if DEBUG && os(macOS)
extension UITestMode {
    /// "-uiTestWindowShots <name>": every two seconds the app draws each of its visible windows into a PNG in the folder
    /// of that name in its temporary folder (`<seconds since launch>-<window number>.png`), so a run can be looked at
    /// when no screen can be captured (a locked screen, no UI automation).
    @MainActor static func shootWindowsIfAsked() {
        guard isOn, let name = CommandLine.value(after: "-uiTestWindowShots") else { return }
        let folder = FileManager.default.temporaryDirectory.appending(path: name, directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let start = Date.now
        Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                let seconds = Int(Date.now.timeIntervalSince(start))
                for window in NSApplication.shared.windows where window.isVisible {
                    guard let view = window.contentView?.superview ?? window.contentView, view.bounds.width > 0,
                          let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                    view.cacheDisplay(in: view.bounds, to: image)
                    let name = String(format: "%03d-%d.png", seconds, window.windowNumber)
                    try? image.representation(using: .png, properties: [:])?.write(to: folder.appending(path: name))
                }
            }
        }
    }
}
#endif

#if DEBUG
/// How many narrators are reading aloud in the whole app, for the UI tests: unlike the reader's own controls it
/// outlives the reader that started the voice, so a test can see the voice stop when that reader goes away.
@Observable
final class UITestVoices {
    static let shared = UITestVoices()
    var speaking = 0
}
#endif

#if DEBUG && os(visionOS)
extension UITestMode {
    /// "-uiTestResizeTo <width>x<height>[,<width>x<height>…]": the window asks for each size in turn, every
    /// "-uiTestResizeAfter <seconds>" (8 by default), as a hand resizing it would, so a test can see the reader keep
    /// its place across the relayout. XCUITest cannot resize a window on visionOS.
    @MainActor static func resizeIfAsked() {
        guard isOn, let asked = CommandLine.value(after: "-uiTestResizeTo") else { return }
        let wait = Double(CommandLine.value(after: "-uiTestResizeAfter") ?? "") ?? 8
        let sizes = asked.split(separator: ",").compactMap { item -> CGSize? in
            let sides = item.split(separator: "x").compactMap { Double($0) }
            return sides.count == 2 ? CGSize(width: sides[0], height: sides[1]) : nil
        }
        Task { @MainActor in
            for size in sizes {
                try? await Task.sleep(for: .seconds(wait))
                let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
                scene?.requestGeometryUpdate(.Vision(size: size)) { error in print("[resize] \(error)") }
            }
        }
    }
}
#endif
