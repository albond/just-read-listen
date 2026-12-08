import Foundation
import Library
import Observation
import ReaderCore
import ReaderLayout

/// The books' texts kept on this device for the shelf's search through every book: one cache file per book.
/// Nothing here is synced.
@MainActor
final class TextIndex {
    static let shared = TextIndex()

    let store = TextIndexStore(root: TextIndex.root)

    /// "-uiTestIndex cold": a test run starts with no kept texts either.
    private static let root: URL = {
        #if DEBUG
        if UITestMode.isOn, CommandLine.value(after: "-uiTestIndex") == "cold" {
            try? FileManager.default.removeItem(at: TextIndexStore.defaultRoot)
        }
        #endif
        return TextIndexStore.defaultRoot
    }()

    /// How many books a search reads at the same time.
    nonisolated static let searchWidth = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))

    private weak var library: LibraryStore?
    private var wakers: [CheckedContinuation<Void, Never>] = []
    private var pass: Task<Void, Never>?
    /// Each book's key, with the files and rules it was taken for.
    private var keys: [UUID: (files: [BookFile], rules: [TextReplacement], key: String)] = [:]
    /// Keys the pass is done with this launch: written, too big for the cap, or a book that could not be read.
    private var done: Set<String> = []
    /// Keys of books that could not be read this launch: a search does not try them again.
    private var unreadable: Set<String> = []
    /// Files a search is making now, by key, so two searches never read one book twice.
    private var making: [String: Task<TextIndexFile?, Never>] = [:]
    private var searches = 0

    private init() {}

    var enabled: Bool {
        #if DEBUG
        if UITestMode.isOn, CommandLine.value(after: "-uiTestTextIndex") == "off" { return false }
        #endif
        return Features.shared.isOn(.textSearch)
    }

    /// Starts the pass: called once at launch.
    func configure(library: LibraryStore) {
        guard self.library == nil else { return }
        self.library = library
        watchLibrary()
        pass = Task.detached(priority: .background) { await TextIndex.shared.loop() }
    }

    /// Books added, removed or changed wake the pass.
    private func watchLibrary() {
        guard let library else { return }
        withObservationTracking {
            _ = library.books
        } onChange: {
            Task { @MainActor in
                TextIndex.shared.poke()
                TextIndex.shared.watchLibrary()
            }
        }
    }

    /// A condition, a setting or the library changed: the pass looks again.
    func poke() {
        let waiting = wakers
        wakers = []
        waiting.forEach { $0.resume() }
    }

    /// Settings › Features turned the search through the books on or off. Off lets go of the kept texts.
    func featureChanged(on: Bool) {
        if !on {
            making.values.forEach { $0.cancel() }
            making = [:]
            done = []
            let store = store
            Task { await store.removeAll() }
        }
        poke()
    }

    /// Books whose text can be searched: of text or of pages, not pictures.
    static func searchable(_ book: Book) -> Bool {
        !book.files.isEmpty && book.files.allSatisfy { $0.format.kind != .pictures }
    }

    /// The newest parser generation a book's files are read with (`OpenOptions.model`).
    nonisolated static func generation(of files: [BookFile]) -> Int { files.map(\.options.generation).max() ?? 0 }

    static func rules(of book: Book) -> [TextReplacement] {
        book.replacements.filter { $0.enabled && $0.scope == .book && !$0.find.isEmpty }
    }

    /// The key of a book's kept text; nil while its files cannot be read.
    private func key(of book: Book) async -> String? {
        let rules = Self.rules(of: book)
        if let known = keys[book.id], known.files == book.files, known.rules == rules { return known.key }
        guard let digest = await LineIndex.shared.contentDigest(of: book) else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let key = TextIndexStore.key(content: digest, rules: (try? encoder.encode(rules)) ?? Data(), model: Self.generation(of: book.files))
        keys[book.id] = (book.files, rules, key)
        return key
    }

    // MARK: Making a book's file

    private enum Made: Sendable {
        case file(Data)
        case unreadable
        case stopped
    }

    /// Reads a book's text chapter by chapter, its replacement rules applied, into a file. `wait` is asked before
    /// each chapter and stops the reading when it says no.
    @concurrent
    nonisolated private static func make(_ sources: [FileSource], rules: [TextReplacement],
                                         wait: (@Sendable () async -> Bool)?) async -> Made {
        guard let content = try? LibraryStore.open(sources) else { return .unreadable }
        var builder = TextIndexFile.Builder()
        builder.generation = generation(of: sources.map(\.file))
        for chapter in content.chapters.indices {
            if Task.isCancelled { return .stopped }
            if let wait, !(await wait()) { return .stopped }
            let blocks = ((try? content.blocks(inChapter: chapter)) ?? []).applying(rules)
            builder.add(chapter: blocks.map(\.plainText))
        }
        guard let data = builder.finish() else { return .unreadable }
        return .file(data)
    }

    /// A book's kept text for a search: the stored file, or the book read now (and kept, when it fits).
    private func file(for book: Book) async -> TextIndexFile? {
        guard enabled, let library, let key = await key(of: book), !unreadable.contains(key) else { return nil }
        if let file = await store.file(key) { return file }
        if let running = making[key] { return await running.value }
        let sources = library.fileSources(for: book), rules = Self.rules(of: book), store = store
        let task = Task.detached(priority: .userInitiated) { () -> TextIndexFile? in
            switch await TextIndex.make(sources, rules: rules, wait: nil) {
            case .file(let data):
                // Switched off while the book was read: the search goes on with it, nothing is kept.
                if await TextIndex.shared.enabled { await store.write(data, key: key) }
                return try? TextIndexFile(data)
            case .unreadable:
                await TextIndex.shared.markUnreadable(key)
                return nil
            case .stopped:
                return nil
            }
        }
        making[key] = task
        let made = await task.value
        if making[key] == task { making[key] = nil }
        return made
    }

    private func markUnreadable(_ key: String) {
        unreadable.insert(key)
        done.insert(key)
    }

    // MARK: Searching

    /// One book's finds.
    struct Found: Identifiable, Sendable {
        var book: UUID
        /// The book's place in the list searched.
        var order: Int
        var finds: LibraryTextSearch.BookFinds
        var id: UUID { book }
    }

    /// Searches the text of these books, a few at a time, and hands over each book's finds as they come, then the
    /// number of books looked at so far. The pass waits meanwhile.
    func search(_ query: String, in books: [Book], hitLimit: Int = 3, found: @escaping @MainActor (Found) -> Void,
                searched: @escaping @MainActor (Int) -> Void) async {
        searches += 1
        defer {
            searches -= 1
            poke()
        }
        let books = books.filter(Self.searchable)
        var next = 0, looked = 0
        await withTaskGroup(of: Found?.self) { group in
            func start() {
                guard next < books.count, !Task.isCancelled else { return }
                let book = books[next], order = next
                next += 1
                group.addTask(priority: .userInitiated) {
                    guard let file = await TextIndex.shared.file(for: book) else { return nil }
                    guard let finds = await Self.find(query, in: file, hitLimit: hitLimit) else { return nil }
                    return Found(book: book.id, order: order, finds: finds)
                }
            }
            for _ in 0..<Self.searchWidth { start() }
            for await result in group {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    break
                }
                looked += 1
                if let result { found(result) }
                searched(looked)
                start()
            }
        }
    }

    @concurrent
    nonisolated private static func find(_ query: String, in file: TextIndexFile, hitLimit: Int) async -> LibraryTextSearch.BookFinds? {
        LibraryTextSearch.search(file, query: query, hitLimit: hitLimit)
    }

    // MARK: The pass

    /// Waits until the pass may read a chapter; false when it is to stop.
    private func admitted() async -> Bool {
        while !Task.isCancelled {
            var conditions = LineIndex.shared.conditions
            conditions.enabled = enabled
            let lineIndexBusy = LineIndex.shared.isWorking
            if conditions.pause == nil, !lineIndexBusy, searches == 0 { return true }
            // The page index does not say when it is done: look again a little later.
            await sleep(retry: lineIndexBusy ? .seconds(5) : nil)
        }
        return false
    }

    private func sleep(retry: Duration? = nil) async {
        let timer = retry.map { delay in
            Task {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                self.poke()
            }
        }
        await withCheckedContinuation { wakers.append($0) }
        timer?.cancel()
    }

    private func loop() async {
        while !Task.isCancelled {
            guard await admitted() else { return }
            if let (book, key) = await nextBook() {
                await index(book, key: key)
            } else {
                await sleep()
            }
        }
    }

    /// The next book with no kept text, in reading priority. Once every book has one (or cannot have one), the files
    /// of books no longer in the library go.
    private func nextBook() async -> (Book, String)? {
        guard let library else { return nil }
        let books = library.books.filter(Self.searchable)
        let order = IndexOrder.books(books.map { (id: $0.id, status: $0.status, opened: $0.lastRead) })
        let byID = Dictionary(uniqueKeysWithValues: books.map { ($0.id, $0) })
        var all: Set<String> = []
        var everyKey = true
        for id in order {
            guard let book = byID[id] else { continue }
            guard let key = await key(of: book) else {
                everyKey = false
                continue
            }
            all.insert(key)
            if done.contains(key) { continue }
            if await store.has(key) {
                done.insert(key)
                continue
            }
            return (book, key)
        }
        if everyKey { await store.keepOnly(all) }
        return nil
    }

    private func index(_ book: Book, key: String) async {
        guard let library else { return }
        let sources = library.fileSources(for: book), rules = Self.rules(of: book), store = store
        #if DEBUG
        let started = ContinuousClock.now
        #endif
        let made = await Task.detached(priority: .background) {
            await TextIndex.make(sources, rules: rules, wait: { await TextIndex.shared.admitted() })
        }.value
        switch made {
        case .file(let data):
            // Switched off while the book was read: nothing is kept.
            guard enabled else { return }
            // A file too big for the cap is not written: the book is read for each search instead.
            await store.write(data, key: key)
            done.insert(key)
            #if DEBUG
            if UITestMode.isOn { NSLog("[textindex] kept %@: %ld B in %@", book.title, data.count, "\(started.duration(to: .now))") }
            #endif
        case .unreadable:
            markUnreadable(key)
        case .stopped:
            break
        }
    }
}
