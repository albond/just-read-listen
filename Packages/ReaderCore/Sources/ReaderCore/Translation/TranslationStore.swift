import Foundation

/// Where one book's translations are kept on disk: a folder of its own in the app's caches. Never in the library
/// file and never synced; the system may empty it, and the translations are then made again.
public struct TranslationCacheLocation: Sendable, Hashable {
    public var folder: URL

    public init(folder: URL) {
        self.folder = folder
    }
}

/// The translations of one book into one language: in memory for the chapters near the reader and on disk, one file per chapter.
final class TranslationStore: @unchecked Sendable {
    static let formatVersion: UInt16 = 2
    static let magic = Data("JRLT".utf8)
    /// The chapter number the titles file is written under.
    static let titlesChapter = UInt32.max
    /// The chapter number the file of notes outside the text is written under.
    static let notesChapter = UInt32.max - 1

    let folder: URL?
    let identity: String
    let source: String
    let target: String

    private let memory: CostCache<Int, ChapterTranslation>
    private let lock = NSLock()
    /// Translations made since the last write, by chapter.
    private var pending: [Int: ChapterTranslation] = [:]
    private var pendingTitles: [Int: TitleTranslation] = [:]
    private var writeScheduled = false
    private let writer = DispatchQueue(label: "ReaderCore.TranslationStore", qos: .utility)
    /// Blocks the translator gave up on in this session, by chapter (-1 for the title): not asked for again.
    private var givenUp: [Int: Set<Int>] = [:]
    /// Chapter titles, read from their file once.
    private var titles: [Int: TitleTranslation]?
    private var _titleVersion = 0
    /// Bodies of notes outside the text, by the digest of each block's words, read from their file once.
    private var notes: [UInt64: BlockTranslation]?
    private var pendingNotes: [UInt64: BlockTranslation] = [:]
    /// Note blocks the translator gave up on in this session, by digest.
    private var notesGivenUp: Set<UInt64> = []
    /// Changes whenever a title comes in.
    var titleVersion: Int { lock.withLock { _titleVersion } }

    init(location: TranslationCacheLocation?, identity: String, source: String, target: String, memoryLimit: Int) {
        self.identity = identity
        self.source = source
        self.target = target
        folder = location.map { $0.folder.appendingPathComponent("\(Self.safe(source))-\(Self.safe(target))", isDirectory: true) }
        memory = CostCache(limit: memoryLimit)
    }

    private static func safe(_ code: String) -> String {
        String(code.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" })
    }

    func url(of chapter: Int) -> URL? {
        folder?.appendingPathComponent("c\(chapter).jrlt")
    }

    var titlesURL: URL? { folder?.appendingPathComponent("titles.jrlt") }

    var notesURL: URL? { folder?.appendingPathComponent("notes.jrlt") }

    // MARK: Reading

    /// The chapter's translations held in memory, if they are.
    func loaded(_ chapter: Int) -> ChapterTranslation? {
        memory.value(for: chapter)
    }

    /// The chapter's translations: from memory, else from its file, keeping only those whose original is still the
    /// same. `digests` gives the digest of each block's text, nil for a block with no words.
    func chapter(_ chapter: Int, digests: () -> [UInt64?]) -> ChapterTranslation {
        if let held = memory.value(for: chapter) { return held }
        let read = url(of: chapter).flatMap { try? Data(contentsOf: $0) }.flatMap { decode($0, chapter: UInt32(clamping: chapter)) }
        var made = ChapterTranslation()
        if let read {
            let wanted = digests()
            for (index, entry) in read.blocks where wanted.indices.contains(index) && wanted[index] == entry.digest {
                made.blocks[index] = entry
            }
        }
        return lock.withLock {
            // What was made meanwhile, and what waits to be written, is newer than the file.
            if let held = memory.value(for: chapter) { return held }
            if let waiting = pending[chapter] { made.blocks.merge(waiting.blocks) { _, new in new } }
            memory.set(made, for: chapter, cost: made.cost)
            return made
        }
    }

    /// The translated title of a chapter whose original title has this digest.
    func title(_ chapter: Int, digest: UInt64) -> String? {
        lock.withLock {
            loadTitles()
            guard let found = titles?[chapter], found.digest == digest else { return nil }
            return found.text
        }
    }

    /// Reads the titles file once; called under the lock.
    private func loadTitles() {
        guard titles == nil else { return }
        let read = titlesURL.flatMap { try? Data(contentsOf: $0) }.flatMap { decode($0, chapter: Self.titlesChapter) }
        // Titles travel in a chapter record: block number = chapter.
        titles = read.map { $0.blocks.mapValues { TitleTranslation(digest: $0.digest, text: $0.text) } } ?? [:]
    }

    /// The translation of a block of a note outside the text whose words have this digest.
    func note(_ digest: UInt64) -> BlockTranslation? {
        lock.withLock {
            loadNotes()
            return notes?[digest]
        }
    }

    func noteGaveUp(_ digest: UInt64) -> Bool {
        lock.withLock { notesGivenUp.contains(digest) }
    }

    /// Reads the notes file once; called under the lock. Its blocks are numbered in turn and found by digest.
    private func loadNotes() {
        guard notes == nil else { return }
        let read = notesURL.flatMap { try? Data(contentsOf: $0) }.flatMap { decode($0, chapter: Self.notesChapter) }
        notes = Self.byDigest(read)
    }

    private static func byDigest(_ read: ChapterTranslation?) -> [UInt64: BlockTranslation] {
        var made: [UInt64: BlockTranslation] = [:]
        for entry in (read?.blocks ?? [:]).values { made[entry.digest] = entry }
        return made
    }

    // MARK: Writing

    /// Keeps the translation of a block of a note outside the text, and writes it soon.
    func putNote(_ translation: BlockTranslation) {
        lock.withLock {
            guard !translation.failed else {
                notesGivenUp.insert(translation.digest)
                return
            }
            loadNotes()
            notesGivenUp.remove(translation.digest)
            notes?[translation.digest] = translation
            guard folder != nil else { return }
            pendingNotes[translation.digest] = translation
            scheduleWrite()
        }
    }

    /// Keeps new translations of a chapter, and writes them to its file soon.
    func put(chapter: Int, blocks: [Int: BlockTranslation]) {
        guard !blocks.isEmpty else { return }
        lock.withLock {
            for (index, entry) in blocks {
                if entry.failed { givenUp[chapter, default: []].insert(index) } else { givenUp[chapter]?.remove(index) }
            }
            if var held = memory.value(for: chapter) {
                held.blocks.merge(blocks) { _, new in new }
                memory.set(held, for: chapter, cost: held.cost)
            }
            let lasting = blocks.filter { !$0.value.failed }
            guard folder != nil, !lasting.isEmpty else { return }
            var waiting = pending[chapter] ?? ChapterTranslation()
            waiting.blocks.merge(lasting) { _, new in new }
            pending[chapter] = waiting
            scheduleWrite()
        }
    }

    /// Keeps the translated title of a chapter.
    func putTitle(_ title: TitleTranslation, chapter: Int) {
        lock.withLock {
            loadTitles()
            givenUp[chapter]?.remove(-1)
            titles?[chapter] = title
            _titleVersion += 1
            guard folder != nil else { return }
            pendingTitles[chapter] = title
            scheduleWrite()
        }
    }

    /// Called under the lock. The store is held until the write is done, so translations that come in after the
    /// layer has let it go (its last flush) still reach the disk.
    private func scheduleWrite() {
        guard !writeScheduled else { return }
        writeScheduled = true
        writer.asyncAfter(deadline: .now() + 0.25) { self.write() }
    }

    /// The translator gave up on the block (or the title, -1) in this session.
    func gaveUp(chapter: Int, block: Int) -> Bool {
        lock.withLock { givenUp[chapter]?.contains(block) ?? false }
    }

    func giveUp(chapter: Int, block: Int) {
        lock.withLock { _ = givenUp[chapter, default: []].insert(block) }
    }

    /// Keeps the chapters near the reader in memory whatever the budget says.
    func pin(_ chapters: Set<Int>) {
        memory.pin(chapters)
    }

    /// Lets go of every translation in memory but the pinned; the files keep them.
    func purge() {
        memory.purge()
    }

    /// Bytes held in memory by chapters that are not pinned.
    var memoryCost: Int { memory.cost }

    /// Writes what waits now and returns when it is written.
    func flush() {
        writer.sync { write() }
    }

    private func write() {
        let (batch, newTitles, newNotes): ([Int: ChapterTranslation], [Int: TitleTranslation], [UInt64: BlockTranslation]) = lock.withLock {
            let taken = (pending, pendingTitles, pendingNotes)
            pending = [:]
            pendingTitles = [:]
            pendingNotes = [:]
            writeScheduled = false
            return taken
        }
        guard let folder, !batch.isEmpty || !newTitles.isEmpty || !newNotes.isEmpty else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (chapter, waiting) in batch {
            guard let url = url(of: chapter) else { continue }
            // The file may hold translations of blocks not in memory now; the newer ones win.
            var merged = (try? Data(contentsOf: url)).flatMap { decode($0, chapter: UInt32(clamping: chapter)) } ?? ChapterTranslation()
            merged.blocks.merge(waiting.blocks) { _, new in new }
            try? encode(merged, chapter: UInt32(clamping: chapter)).write(to: url, options: .atomic)
        }
        if !newTitles.isEmpty, let url = titlesURL {
            var merged = (try? Data(contentsOf: url)).flatMap { decode($0, chapter: Self.titlesChapter) } ?? ChapterTranslation()
            for (chapter, title) in newTitles {
                let length = (title.text as NSString).length
                merged.blocks[chapter] = BlockTranslation(digest: title.digest, text: title.text,
                                                          anchors: [OffsetPair(original: 0, translated: 0), OffsetPair(original: length, translated: length)])
            }
            try? encode(merged, chapter: Self.titlesChapter).write(to: url, options: .atomic)
        }
        if !newNotes.isEmpty, let url = notesURL {
            var merged = Self.byDigest((try? Data(contentsOf: url)).flatMap { decode($0, chapter: Self.notesChapter) })
            merged.merge(newNotes) { _, new in new }
            let numbered = merged.values.sorted { $0.digest < $1.digest }.enumerated().map { ($0.offset, $0.element) }
            try? encode(ChapterTranslation(blocks: Dictionary(uniqueKeysWithValues: numbered)), chapter: Self.notesChapter)
                .write(to: url, options: .atomic)
        }
    }

    // MARK: File format

    /// "JRLT", the format version, the translator, both languages, the chapter, then each block: its number, the
    /// digest of its original, its translation and its anchors. Little-endian; lengths before strings.
    func encode(_ translation: ChapterTranslation, chapter: UInt32) -> Data {
        var out = BinaryOut()
        out.data.append(Self.magic)
        out.u16(Self.formatVersion)
        out.string(identity)
        out.string(source)
        out.string(target)
        out.u32(chapter)
        let kept = translation.blocks.filter { !$0.value.failed }.sorted { $0.key < $1.key }
        out.u32(UInt32(kept.count))
        for (index, entry) in kept {
            out.u32(UInt32(clamping: index))
            out.u64(entry.digest)
            out.string(entry.text)
            out.u32(UInt32(entry.anchors.count))
            for anchor in entry.anchors {
                out.u32(UInt32(clamping: anchor.original))
                out.u32(UInt32(clamping: anchor.translated))
            }
        }
        return out.data
    }

    /// The translations in a file, or nil when it is not one this store wrote for this chapter: another format,
    /// translator or language pair, or a file cut short.
    func decode(_ data: Data, chapter: UInt32) -> ChapterTranslation? {
        var input = BinaryIn(data: data)
        guard input.bytes(Self.magic.count) == Self.magic, input.u16() == Self.formatVersion,
              input.string() == identity, input.string() == source, input.string() == target, input.u32() == chapter,
              let count = input.u32()
        else { return nil }
        var made = ChapterTranslation()
        for _ in 0..<count {
            guard let index = input.u32(), let digest = input.u64(), let text = input.string(), let anchorCount = input.u32(),
                  anchorCount >= 1, anchorCount <= 1 << 16
            else { return nil }
            var anchors: [OffsetPair] = []
            anchors.reserveCapacity(Int(anchorCount))
            for _ in 0..<anchorCount {
                guard let original = input.u32(), let translated = input.u32() else { return nil }
                anchors.append(OffsetPair(original: Int(original), translated: Int(translated)))
            }
            made.blocks[Int(index)] = BlockTranslation(digest: digest, text: text, anchors: anchors)
        }
        return made
    }
}

private struct BinaryOut {
    var data = Data()

    mutating func u16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    mutating func u32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    mutating func u64(_ value: UInt64) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    mutating func string(_ value: String) {
        let bytes = Data(value.utf8)
        u32(UInt32(bytes.count))
        data.append(bytes)
    }
}

private struct BinaryIn {
    let data: Data
    var at: Int

    init(data: Data) {
        self.data = data
        at = data.startIndex
    }

    mutating func bytes(_ count: Int) -> Data? {
        guard count >= 0, count <= data.endIndex - at else { return nil }
        defer { at += count }
        return data.subdata(in: at..<(at + count))
    }

    private mutating func integer<T: FixedWidthInteger>(_: T.Type) -> T? {
        let size = MemoryLayout<T>.size
        guard size <= data.endIndex - at else { return nil }
        var value: T = 0
        for index in 0..<size { value |= T(data[at + index]) << (8 * index) }
        at += size
        return value
    }

    mutating func u16() -> UInt16? { integer(UInt16.self) }
    mutating func u32() -> UInt32? { integer(UInt32.self) }
    mutating func u64() -> UInt64? { integer(UInt64.self) }

    mutating func string() -> String? {
        guard let count = u32(), let bytes = bytes(Int(count)) else { return nil }
        return String(data: bytes, encoding: .utf8)
    }
}
