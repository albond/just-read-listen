/// Which chapters a reader keeps loaded: those nearest the one being read, up to a number. The chapter just
/// loaded always stays, since a far jump enters it while the current chapter is still the old one.
public enum ChapterCache {
    /// The loaded chapters to let go, of `loaded`, to keep `limit` of them around `current`.
    public static func dropped(_ loaded: some Collection<Int>, keeping kept: Int, around current: Int, limit: Int = 8) -> [Int] {
        guard loaded.count > limit else { return [] }
        let far = loaded.filter { $0 != kept }.sorted { abs($0 - current) > abs($1 - current) }
        return Array(far.prefix(loaded.count - limit))
    }

    /// The chapters always kept: the one being read and its neighbours on both sides.
    public static func window(around current: Int, count: Int) -> Set<Int> {
        Set([current - 1, current, current + 1].filter { $0 >= 0 && $0 < count })
    }

    /// Roughly how many bytes the blocks of a chapter hold in memory: their text in UTF-16 and a little for each
    /// block and run. Only for weighing chapters against each other in a cache.
    public static func cost(of blocks: [Block]) -> Int {
        var total = blocks.count * 64
        for block in blocks {
            switch block {
            case .heading(let runs, _, let style), .paragraph(let runs, let style):
                total += runs.count * 56
                for run in runs {
                    total += run.text.utf8.count * 2
                    // The rare fields live in a box of their own.
                    if run.link != nil || run.language != nil || run.ruby != nil || run.anchor != nil {
                        total += 64 + (run.ruby?.utf8.count ?? 0) * 2
                    }
                }
                if style.role != nil || style.table != nil || style.language != nil || !style.anchors.isEmpty { total += 96 }
            case .image(let picture): total += picture.path.utf8.count + picture.alt.utf8.count + 48
            case .separator, .blank: break
            }
        }
        return total
    }
}

/// The chapters of an open book as read from its file: the one being read and its neighbours stay; others are
/// kept while they fit in a byte budget and dropped first when memory runs short.
public final class ChapterWindow<Value>: @unchecked Sendable {
    private let store: CostCache<Int, Value>

    public init(limit: Int = ProcessMemory.budget(share: 160, lower: 4 << 20, upper: 48 << 20)) {
        store = CostCache(limit: limit)
    }

    public subscript(chapter: Int) -> Value? { store[chapter] }

    public func contains(_ chapter: Int) -> Bool { store.contains(chapter) }

    public func set(_ value: Value, for chapter: Int, cost: Int) { store.set(value, for: chapter, cost: cost) }

    /// Moves the window: these chapters stay whatever happens, the others fall into the budget.
    public func keep(_ chapters: Set<Int>) { store.pin(chapters) }

    public func removeAll() { store.removeAll() }

    /// Lets one chapter go: it is read again the next time it is asked for.
    public func remove(_ chapter: Int) { store.remove(chapter) }

    public func purge() { store.purge() }

    public var chapters: [Int] { store.keys.sorted() }

    /// Bytes held by the chapters outside the window.
    public var cost: Int { store.cost }
    public var limit: Int { store.limit }
}
