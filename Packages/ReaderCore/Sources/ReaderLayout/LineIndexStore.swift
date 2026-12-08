import Foundation

/// The line index on disk: line tables of books' chapters per layout key, cached in `Caches/LineIndex`.
public actor LineIndexStore {
    /// The settings of the store.
    public struct Limits: Sendable {
        public var widthsKept = 4
        public var pinsPerBook = 8
        public var pinLapse: TimeInterval = 30 * 86_400
        public var globalCap = 64 << 20
        public var flushGap: TimeInterval = 2
        public var resumeFreeSpace: Int64 = 256 << 20

        public init(widthsKept: Int = 4, pinsPerBook: Int = 8, pinLapse: TimeInterval = 30 * 86_400, globalCap: Int = 64 << 20,
                    flushGap: TimeInterval = 2, resumeFreeSpace: Int64 = 256 << 20) {
            self.widthsKept = widthsKept
            self.pinsPerBook = pinsPerBook
            self.pinLapse = pinLapse
            self.globalCap = globalCap
            self.flushGap = flushGap
            self.resumeFreeSpace = resumeFreeSpace
        }
    }

    /// A stored file: a book's content at one layout key.
    public struct FileID: Hashable, Sendable {
        /// `ContentDigest.book`.
        public let content: Data
        public let key: LayoutFingerprint

        public init(content: Data, key: LayoutFingerprint) {
            self.content = content
            self.key = key
        }

        public var name: String { "\(content.prefix(8).hex)-\(key.name).jrli" }
    }

    /// One chapter of a stored file, by the hash of the blocks it is set from.
    public struct ChapterRef: Hashable, Sendable {
        public let file: FileID
        public let chapterCount: Int
        public let chapter: Int
        public let hash: Data

        public init(file: FileID, chapterCount: Int, chapter: Int, hash: Data) {
            self.file = file
            self.chapterCount = chapterCount
            self.chapter = chapter
            self.hash = hash
        }
    }

    /// Why a table was not stored.
    public enum Refusal: Error, Equatable, Sendable {
        case notFinal, incomplete, unsound, wrongChapter
    }

    /// What the store keeps about each file: for keeping widths, evicting and salvaging.
    struct Entry: Codable, Sendable {
        var content: String
        var look: String
        var width: Int
        var lastUse: Double
        var chapters: Int
    }

    /// A situation's last final width.
    struct Pin: Codable, Sendable {
        var width: Int
        var lastUse: Double
    }

    struct Catalog: Codable, Sendable {
        var files: [String: Entry] = [:]
        /// "<content hex>|<look hex>" → situation → pin.
        var pins: [String: [String: Pin]] = [:]
        /// Book → its last content digest, for salvaging records when the book's files change.
        var books: [String: String] = [:]
        /// Content → reading priority, 0 (reading) first; evicted from the highest down.
        var ranks: [String: Int] = [:]
    }

    /// Tables waiting to be written, per file.
    struct Pending {
        var id: FileID
        var chapterCount: Int
        var records: [Int: (hash: Data, record: Data)] = [:]
    }

    public typealias Writer = @Sendable (Data, URL) throws -> Void

    public let root: URL
    public let limits: Limits
    private let writer: Writer
    private let freeSpace: @Sendable () -> Int64?
    private let now: @Sendable () -> Date
    private var catalog = Catalog()
    private var pending: [String: Pending] = [:]
    private var opened: [String: LineIndexFile] = [:]
    private var decoded: [ChapterRef: LineTable] = [:]
    private var lastWrite: [String: Date] = [:]
    private var inUse: Set<String> = []
    private var flights: [ChapterRef: Task<LineTable?, Never>] = [:]
    /// A write failed and none has succeeded since.
    public private(set) var writeFailed = false
    /// Counts, for tests and the measurement tool.
    public private(set) var stats = Stats()

    public struct Stats: Sendable, Equatable {
        public var hits = 0
        public var misses = 0
        public var stored = 0
        public var refused = 0
        public var writes = 0
        public var writeFailures = 0
        public var evicted = 0
        public var badFiles = 0
        public var salvaged = 0
    }

    public init(root: URL, limits: Limits = Limits(), writer: Writer? = nil, freeSpace: (@Sendable () -> Int64?)? = nil,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.root = root
        self.limits = limits
        self.writer = writer ?? { data, url in try data.write(to: url, options: .atomic) }
        self.freeSpace = freeSpace ?? {
            #if os(tvOS)
            // Apple TV has no figure for space given to optional files: the plain free space.
            return (try? root.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity.map(Int64.init)
            #else
            let values = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForOpportunisticUsageKey])
            return values?.volumeAvailableCapacityForOpportunisticUsage
            #endif
        }
        self.now = now
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: root.appending(path: "catalog.json")),
           let read = try? JSONDecoder().decode(Catalog.self, from: data) {
            catalog = read
        }
    }

    /// The default place: the app's Caches folder.
    public static var defaultRoot: URL {
        URL.cachesDirectory.appending(path: "LineIndex", directoryHint: .isDirectory)
    }

    private func url(_ name: String) -> URL { root.appending(path: name) }

    // MARK: Reading

    /// The stored table of a chapter set from blocks with this hash, or nil. With `book`, a chapter whose text is
    /// unchanged since the book's files changed is taken from the book's previous file (salvage).
    public func table(_ ref: ChapterRef, book: String? = nil) -> LineTable? {
        let name = ref.file.name
        if let table = decoded[ref] {
            stats.hits += 1
            touch(name)
            return table
        }
        if let waiting = pending[name]?.records[ref.chapter], waiting.hash == ref.hash, let table = try? LineTable(decoding: waiting.record) {
            stats.hits += 1
            remember(table, for: ref)
            return table
        }
        guard let file = file(named: name, key: ref.file.key), file.chapterCount == ref.chapterCount,
              let table = file.table(chapter: ref.chapter, hash: ref.hash) else {
            if let book, let table = salvaged(ref, book: book) {
                stats.hits += 1
                stats.salvaged += 1
                return table
            }
            stats.misses += 1
            return nil
        }
        stats.hits += 1
        remember(table, for: ref)
        touch(name)
        return table
    }

    /// The chapters a file already holds, by their hash: a pass skips them.
    public func built(_ id: FileID, chapterCount: Int) -> [Int: Data] {
        var found: [Int: Data] = [:]
        if let file = file(named: id.name, key: id.key), file.chapterCount == chapterCount {
            for (chapter, slot) in file.slots.enumerated() { if let slot { found[chapter] = slot.hash } }
        }
        for (chapter, record) in pending[id.name]?.records ?? [:] { found[chapter] = record.hash }
        return found
    }

    /// Every chapter of the book is stored at this key: a pass skips the book without opening it.
    public func isComplete(_ id: FileID) -> Bool {
        guard let file = file(named: id.name, key: id.key) else { return false }
        return file.isComplete
    }

    private func file(named name: String, key: LayoutFingerprint) -> LineIndexFile? {
        if let file = opened[name] { return file }
        let location = url(name)
        guard let data = try? Data(contentsOf: location, options: .alwaysMapped) else { return nil }
        guard let file = try? LineIndexFile(data), file.key == key.bytes else {
            // A file that does not read as what its name says goes; it is built again.
            stats.badFiles += 1
            try? FileManager.default.removeItem(at: location)
            catalog.files[name] = nil
            return nil
        }
        opened[name] = file
        return file
    }

    // MARK: Storing

    /// Keeps a chapter's table: in memory at once, on disk at the next flush. Refused (and kept nowhere) unless
    /// the layout key is final, the column was complete, and the table passes the pre-store check.
    @discardableResult
    public func store(_ ref: ChapterRef, table: LineTable, segmentCount: Int, complete: Bool, final: Bool, book: String? = nil) -> Refusal? {
        let refusal: Refusal? = !final ? .notFinal
            : !complete ? .incomplete
            : !(0..<ref.chapterCount).contains(ref.chapter) || ref.hash.count != 16 ? .wrongChapter
            : !table.isSound(segmentCount: segmentCount) ? .unsound
            : nil
        if let refusal {
            stats.refused += 1
            return refusal
        }
        let name = ref.file.name
        var waiting = pending[name] ?? Pending(id: ref.file, chapterCount: ref.chapterCount)
        if waiting.chapterCount != ref.chapterCount { waiting = Pending(id: ref.file, chapterCount: ref.chapterCount) }
        waiting.records[ref.chapter] = (ref.hash, table.encoded())
        pending[name] = waiting
        decoded[ref] = nil
        stats.stored += 1
        let stamp = now().timeIntervalSinceReferenceDate
        var entry = catalog.files[name] ?? Entry(content: ref.file.content.hex, look: ref.file.key.typographyDigest.hex,
                                                 width: ref.file.key.width, lastUse: stamp, chapters: ref.chapterCount)
        entry.lastUse = stamp
        entry.chapters = ref.chapterCount
        catalog.files[name] = entry
        if let book { noteContent(ref.file.content, of: book) }
        return nil
    }

    /// Writes the files with tables waiting: each at most once per `flushGap` unless `force`. False when a write
    /// failed; the tables stay in memory.
    @discardableResult
    public func flush(force: Bool = false) -> Bool {
        var ok = true
        for name in pending.keys.sorted() {
            guard let waiting = pending[name], !waiting.records.isEmpty else { continue }
            if !force, let last = lastWrite[name], now().timeIntervalSince(last) < limits.flushGap { continue }
            var records = waiting.records
            if let file = file(named: name, key: waiting.id.key), file.chapterCount == waiting.chapterCount {
                for (chapter, record) in file.records() where records[chapter] == nil { records[chapter] = record }
            }
            let data = LineIndexFile.encode(key: waiting.id.key, chapterCount: waiting.chapterCount, records: records)
            do {
                try writer(data, url(name))
                pending[name] = nil
                opened[name] = nil
                lastWrite[name] = now()
                writeFailed = false
                stats.writes += 1
            } catch {
                writeFailed = true
                stats.writeFailures += 1
                ok = false
            }
        }
        if ok { evict() }
        saveCatalog()
        return ok
    }

    /// The background pass waits: a write failed and there is not yet room again.
    public var isPaused: Bool {
        guard writeFailed else { return false }
        if let free = freeSpace(), free >= limits.resumeFreeSpace { return false }
        return true
    }

    // MARK: Single flight

    /// Builds a chapter's table once however many ask at the same time: the second caller waits for the first. A
    /// caller at a higher priority raises the priority of the build it waits for. Builds of other text (another hash)
    /// never share.
    public func build(_ ref: ChapterRef, _ work: @escaping @Sendable () async -> LineTable?) async -> LineTable? {
        if let running = flights[ref] { return await running.value }
        if let stored = table(ref) { return stored }
        let task = Task { await work() }
        flights[ref] = task
        let result = await task.value
        flights[ref] = nil
        return result
    }

    /// Cancels the builds of a book's chapters whose text is not one of `keep` (a replacement rule changed).
    public func cancelBuilds(content: Data, keeping keep: Set<Data> = []) {
        for (ref, task) in flights where ref.file.content == content && !keep.contains(ref.hash) {
            task.cancel()
            flights[ref] = nil
        }
    }

    // MARK: Keeping and dropping

    /// The files on screen or being built: never evicted.
    public func setInUse(_ ids: Set<FileID>) {
        inUse = Set(ids.map(\.name))
        for id in ids { touch(id.name) }
    }

    /// A book's reading priority, 0 (reading) to 4 (dropped): over the global cap the highest goes first.
    public func setRank(content: Data, rank: Int) {
        catalog.ranks[content.hex] = rank
    }

    /// Whether a book of this reading priority (0 reading … 4 dropped) may be set and stored now: the files together are under the cap, or a file of a lower priority that is not in use could
    /// make room. Without this, books past the cap would be set again every launch only to be evicted again.
    public func hasRoom(forRank rank: Int) -> Bool {
        if totalBytes() < limits.globalCap { return true }
        return catalog.files.contains { name, entry in !inUse.contains(name) && (catalog.ranks[entry.content] ?? 5) > rank }
    }

    /// Remembers a situation's last final width (fold, columns and window kind told apart), at most
    /// `pinsPerBook` per book and look of the text; a pin unused for `pinLapse` goes.
    public func pin(_ id: FileID, situation: String) {
        let group = "\(id.content.hex)|\(id.key.typographyDigest.hex)"
        let stamp = now().timeIntervalSinceReferenceDate
        var pins = catalog.pins[group] ?? [:]
        pins[situation] = Pin(width: id.key.width, lastUse: stamp)
        pins = pins.filter { stamp - $0.value.lastUse <= limits.pinLapse }
        if pins.count > limits.pinsPerBook {
            let kept = pins.sorted { $0.value.lastUse > $1.value.lastUse }.prefix(limits.pinsPerBook)
            pins = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        catalog.pins[group] = pins
    }

    /// The widths pinned for a book in a look of the text.
    public func pinnedWidths(content: Data, look: Data) -> Set<Int> {
        let stamp = now().timeIntervalSinceReferenceDate
        return Set((catalog.pins["\(content.hex)|\(look.hex)"] ?? [:]).values.filter { stamp - $0.lastUse <= limits.pinLapse }.map(\.width))
    }

    /// A stored file that showed other lines than the reader set (the canary): it goes, and is built again.
    public func drop(_ id: FileID) {
        let name = id.name
        pending[name] = nil
        opened[name] = nil
        decoded = decoded.filter { $0.key.file != id }
        catalog.files[name] = nil
        try? FileManager.default.removeItem(at: url(name))
        saveCatalog()
    }

    /// Memory runs short: everything read back from disk goes (it reads again in well under a millisecond); tables
    /// not yet written stay only for `keeping`, the open book.
    public func memoryWarning(keeping content: Data?) {
        decoded.removeAll()
        opened.removeAll()
        pending = pending.filter { $0.value.id.content == content }
    }

    /// Per book and look of the text keeps the `widthsKept` most recent widths plus the pinned ones; then, while
    /// all files together are over the cap, drops whole files, the lowest reading priority first, then the least
    /// recently used. Files in use stay; pins do not protect from the cap.
    public func evict() {
        let fm = FileManager.default
        let present = Set((try? fm.contentsOfDirectory(atPath: root.path(percentEncoded: false))) ?? []).filter { $0.hasSuffix(".jrli") }
        // A file the catalog does not know (the catalog was lost) is used least of all and has no reading priority.
        for name in present where catalog.files[name] == nil {
            catalog.files[name] = Entry(content: "?" + name, look: "", width: 0, lastUse: 0, chapters: 0)
        }
        catalog.files = catalog.files.filter { present.contains($0.key) || pending[$0.key] != nil }
        var drop: Set<String> = []
        let groups = Dictionary(grouping: catalog.files, by: { "\($0.value.content)|\($0.value.look)" })
        for (group, files) in groups {
            let pinned = Set((catalog.pins[group] ?? [:]).values.map(\.width))
            let recent = files.sorted { $0.value.lastUse > $1.value.lastUse }
            var kept = 0
            for (name, entry) in recent {
                if inUse.contains(name) || pinned.contains(entry.width) { continue }
                kept += 1
                if kept > limits.widthsKept { drop.insert(name) }
            }
        }
        func size(_ name: String) -> Int {
            ((try? url(name).resourceValues(forKeys: [.fileSizeKey]))?.fileSize) ?? 0
        }
        var total = present.subtracting(drop).reduce(0) { $0 + size($1) }
        if total > limits.globalCap {
            let candidates = catalog.files.filter { !drop.contains($0.key) && !inUse.contains($0.key) && present.contains($0.key) }
                .sorted {
                    let a = catalog.ranks[$0.value.content] ?? 5, b = catalog.ranks[$1.value.content] ?? 5
                    return a != b ? a > b : $0.value.lastUse < $1.value.lastUse
                }
            for (name, _) in candidates where total > limits.globalCap {
                total -= size(name)
                drop.insert(name)
            }
        }
        for name in drop {
            try? fm.removeItem(at: url(name))
            catalog.files[name] = nil
            opened[name] = nil
            stats.evicted += 1
        }
        if !drop.isEmpty { decoded = decoded.filter { !drop.contains($0.key.file.name) } }
    }

    /// Keeps a table read or stored for reading again, a bounded number of them.
    private func remember(_ table: LineTable, for ref: ChapterRef) {
        if decoded.count >= Self.decodedLimit { decoded.removeAll(keepingCapacity: true) }
        decoded[ref] = table
    }

    static let decodedLimit = 256

    private func touch(_ name: String) {
        catalog.files[name]?.lastUse = now().timeIntervalSinceReferenceDate
    }

    // MARK: Salvage

    /// Remembers the book's content digests, the newest first, at most three: where its unchanged chapters are found
    /// when its files change. The book is a hint only; every copied record still carries its own chapter hash.
    private func noteContent(_ content: Data, of book: String) {
        let hex = content.hex
        var list = (catalog.books[book] ?? "").split(separator: ",").map(String.init).filter { $0 != hex && !$0.isEmpty }
        list.insert(hex, at: 0)
        catalog.books[book] = list.prefix(3).joined(separator: ",")
    }

    /// A chapter with the same text in one of the book's previous files at this width and look: its record is copied
    /// into this file (written with the next flush) and its table returned.
    private func salvaged(_ ref: ChapterRef, book: String) -> LineTable? {
        let current = ref.file.content.hex
        let previous = (catalog.books[book] ?? "").split(separator: ",").map(String.init).filter { $0 != current }
        for content in previous {
            guard let old = catalog.files.first(where: { $0.value.content == content && $0.value.width == ref.file.key.width
                      && $0.value.look == ref.file.key.typographyDigest.hex })?.key,
                  let file = file(named: old, key: ref.file.key),
                  let chapter = file.slots.firstIndex(where: { $0?.hash == ref.hash }),
                  let record = file.record(chapter: chapter, hash: ref.hash),
                  let table = try? LineTable(decoding: record) else { continue }
            let name = ref.file.name
            var waiting = pending[name] ?? Pending(id: ref.file, chapterCount: ref.chapterCount)
            if waiting.chapterCount != ref.chapterCount { waiting = Pending(id: ref.file, chapterCount: ref.chapterCount) }
            waiting.records[ref.chapter] = (ref.hash, record)
            pending[name] = waiting
            if catalog.files[name] == nil {
                catalog.files[name] = Entry(content: current, look: ref.file.key.typographyDigest.hex, width: ref.file.key.width,
                                            lastUse: now().timeIntervalSinceReferenceDate, chapters: ref.chapterCount)
            }
            noteContent(ref.file.content, of: book)
            remember(table, for: ref)
            return table
        }
        return nil
    }

    private func saveCatalog() {
        guard let data = try? JSONEncoder().encode(catalog) else { return }
        try? data.write(to: url("catalog.json"), options: .atomic)
    }

    /// Bytes of every stored file.
    public func totalBytes() -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path(percentEncoded: false))) ?? []
        return names.filter { $0.hasSuffix(".jrli") }.reduce(0) {
            $0 + (((try? url($1).resourceValues(forKeys: [.fileSizeKey]))?.fileSize) ?? 0)
        }
    }
}
