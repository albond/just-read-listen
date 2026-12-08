import Foundation
import Library
import ReaderCore

/// Fills an empty shelf with generated books when the app is launched with `-seedDemo`.
/// Debug builds only: used to check the design and the speed on a 2000-chapter book.
enum DemoLibrary {
    static func seedIfAsked(into store: LibraryStore) async {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("-seedDemo"), store.books.isEmpty else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("demo-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let shelf: [(String, [ClosedRange<Int>], ReadingStatus, Int?)] = [
            ("Mira Okonkwo - Lanterns of the Ninth Gate", [1...1200, 1201...2000], .reading, 1287),
            ("Tomas Hale - The Salt Road", [1...42], .reading, 17),
            ("Ines Varga - Glass Harbor", [1...28], .toRead, nil),
            ("Jun Sato - A Quiet Orbit", [1...64], .paused, 20),
            ("Ada Lindqvist - Winter Arithmetic", [1...18], .finished, 17),
            ("Pavel Dorn - The Clockmaker's Debt", [1...36], .dropped, 4),
            ("Noor Rahimi - Letters to a Lighthouse", [1...22], .toRead, nil),
            ("Eli Marsh - Northbound, Slowly", [1...51], .reading, 44),
            ("Sofia Brandt - The Cartographer of Small Rooms", [1...12], .toRead, nil),
            ("Kwame Asante - Rivers Remember", [1...9], .toRead, nil),
            ("Lena Fischer - Paper Moons", [1...14], .reading, 3),
            ("Hiro Tanaka - Thirteen Winters", [1...13], .toRead, nil),
            ("Marta Kowal - Honey and Iron", [1...10], .paused, 4),
            ("Oscar Nilsen - The Last Ferry North", [1...11], .toRead, nil),
            ("Amara Diallo - Salt, Smoke, Starlight", [1...8], .finished, 7),
            ("Viktor Havel - A Field Guide to Silence", [1...16], .toRead, nil),
            ("Yuki Mori - Blue Hour", [1...7], .reading, 2),
            ("Clara Voss - Orchard of Clocks", [1...12], .toRead, nil),
            ("Олена Коваль - Зимова річка", [1...9], .toRead, nil),
            ("Greta Lang - Der Berg im Nebel", [1...7], .toRead, nil),
            ("Camille Roux - Le feu et la guerre", [1...6], .toRead, nil),
            ("佐藤 遥 - 月の庭", [1...6], .toRead, nil),
            ("Тарас Мельник - Листи з міста", [1...7], .toRead, nil),
        ]
        var urls: [URL] = []
        for (name, ranges, _, _) in shelf {
            for range in ranges {
                let suffix = ranges.count > 1 ? " \(range.lowerBound)-\(range.upperBound)" : ""
                let url = folder.appendingPathComponent(name + suffix + ".txt")
                try? text(chapters: range, seed: name.count).write(to: url, atomically: true, encoding: .utf8)
                urls.append(url)
            }
        }
        await store.importFiles(urls, grouping: true)
        for (name, _, status, chapter) in shelf {
            let title = name.components(separatedBy: " - ")[1]
            guard let book = store.books.first(where: { $0.title == title }) else { continue }
            if let chapter {
                store.savePosition(ReadingPosition(chapter: chapter, block: 3, fractionInChapter: 0.3), for: book.id)
            }
            store.setStatus(status, for: [book.id])
        }
        try? FileManager.default.removeItem(at: folder)
        #endif
    }

    /// Fills an empty shelf from `-storeDemo <folder>`: the books in the folder, described by its `demo.json`.
    /// Debug builds with `-uiTesting` only; works on the isolated test library.
    /// Every `demo.json` key but `file` is optional.
    static func seedStoreDemoIfAsked(into store: LibraryStore) async {
        #if DEBUG
        guard UITestMode.isOn, let path = CommandLine.value(after: "-storeDemo"), store.books.isEmpty else { return }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("demo.json")),
              let manifest = try? JSONDecoder().decode(StoreDemo.self, from: data) else { return }
        await store.importFiles(manifest.books.map { folder.appendingPathComponent($0.file) }, grouping: false)
        // Oldest first, so the first book of the list is the one read last.
        for entry in manifest.books.reversed() {
            guard let book = store.books.first(where: { $0.files.contains { $0.originalName == entry.file } }) else { continue }
            if entry.title != nil || entry.author != nil {
                store.setDetails(title: entry.title ?? book.title, author: entry.author ?? book.author,
                                 series: book.series, seriesIndex: book.seriesIndex, for: book.id)
            }
            if let cover = entry.cover, let image = try? Data(contentsOf: folder.appendingPathComponent(cover)) {
                store.setCover(image, for: book.id, source: .file)
            }
            if let chapter = entry.chapter {
                store.savePosition(ReadingPosition(chapter: chapter, block: 0, fractionInChapter: entry.fraction ?? 0),
                                   for: book.id)
            }
            if let status = entry.status.flatMap(ReadingStatus.init(rawValue:)) {
                store.setStatus(status, for: [book.id])
            }
        }
        #endif
    }

    #if DEBUG
    private struct StoreDemo: Decodable {
        struct Entry: Decodable {
            let file: String
            let cover: String?
            let title: String?
            let author: String?
            let status: String?
            let chapter: Int?
            let fraction: Double?
        }
        let books: [Entry]
    }
    #endif

    /// Imports the files named by `-importBook <absolute path>` launch arguments (may repeat).
    /// Files whose name is already on the shelf are skipped, so relaunching adds nothing twice.
    static func importBooksIfAsked(into store: LibraryStore) async {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        var urls: [URL] = []
        for (index, argument) in arguments.enumerated() where argument == "-importBook" && index + 1 < arguments.count {
            urls.append(URL(fileURLWithPath: arguments[index + 1]))
        }
        let known = Set(store.books.flatMap { $0.files.map(\.originalName) })
        let fresh = urls.filter { !known.contains($0.lastPathComponent) }
        guard !fresh.isEmpty else { return }
        await store.importFiles(fresh, grouping: false)
        #endif
    }

    /// Files named after "-shelfImport" on the command line, for trying the shelf's own import and its notices in
    /// a debug build. Each launch takes them once: the shelf asks on every appearance, and only the first gets them.
    @MainActor static func shelfImports() -> [URL] {
        #if DEBUG
        guard !shelfImportsTaken else { return [] }
        shelfImportsTaken = true
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.indices.filter { arguments[$0] == "-shelfImport" && $0 + 1 < arguments.count }
            .map { URL(fileURLWithPath: arguments[$0 + 1]) }
        #else
        return []
        #endif
    }

    #if DEBUG
    /// Whether this launch already took the "-shelfImport" files.
    @MainActor private static var shelfImportsTaken = false

    private static let words = ["the", "river", "light", "kept", "its", "slow", "promise", "and", "nobody", "asked", "why", "morning",
                                "came", "over", "harbor", "with", "a", "sound", "like", "paper", "turning", "she", "walked", "past",
                                "old", "gate", "counting", "lanterns", "until", "road", "bent", "north", "he", "said", "nothing", "for",
                                "while", "then", "laughed", "rain", "found", "them", "again", "by", "evening", "in", "quiet", "house"]

    private static func text(chapters: ClosedRange<Int>, seed: Int) -> String {
        var state = UInt64(seed &* 7919 &+ chapters.lowerBound)
        func next() -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(state >> 33)
        }
        var out = ""
        for chapter in chapters {
            out += "Chapter \(chapter)\n"
            for _ in 0..<(8 + next() % 6) {
                var sentences: [String] = []
                for _ in 0..<(3 + next() % 4) {
                    var parts: [String] = []
                    for _ in 0..<(7 + next() % 9) { parts.append(words[next() % words.count]) }
                    let sentence = parts.joined(separator: " ")
                    sentences.append(sentence.prefix(1).uppercased() + sentence.dropFirst() + ".")
                }
                out += sentences.joined(separator: " ") + "\n"
            }
        }
        return out
    }
    #endif
}
