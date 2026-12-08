import Foundation
import ReaderCore

/// The order and the manners of the background index pass.
public enum IndexOrder {
    /// The open book's chapters: the current one, its neighbours, then the rest from the start.
    public static func chapters(current: Int, count: Int) -> [Int] {
        guard count > 0 else { return [] }
        let current = min(max(current, 0), count - 1)
        var order = [current]
        for near in [current + 1, current - 1] where (0..<count).contains(near) { order.append(near) }
        order += (0..<count).filter { abs($0 - current) > 1 }
        return order
    }

    /// Reading priority of a status: Reading → To read → Paused → Finished → Dropped. The pass goes in this order;
    /// over the cap files go in the opposite one.
    public static func rank(_ status: ReadingStatus) -> Int {
        switch status {
        case .reading: 0
        case .toRead: 1
        case .paused: 2
        case .finished: 3
        case .dropped: 4
        }
    }

    /// Books in the order the pass takes them: by reading priority, the most recently opened first within one.
    public static func books<ID>(_ books: [(id: ID, status: ReadingStatus, opened: Date?)]) -> [ID] {
        books.enumerated().sorted { a, b in
            let ra = rank(a.element.status), rb = rank(b.element.status)
            if ra != rb { return ra < rb }
            let oa = a.element.opened ?? .distantPast, ob = b.element.opened ?? .distantPast
            if oa != ob { return oa > ob }
            return a.offset < b.offset
        }.map(\.element.id)
    }
}

/// Whether the background pass may work now: it yields to the open book's own layout, and stops in Low
/// Power Mode, from serious thermal pressure on, while the app is not active, after a write failed, or when it is
/// switched off.
public struct IndexGate: Sendable, Equatable {
    public enum Reason: String, Sendable, Equatable {
        case off, lowPower, heat, inactive, openBookBusy, writeFailed
    }

    public var enabled = true
    public var lowPower = false
    /// `ProcessInfo.ThermalState.rawValue`: 0 nominal, 1 fair, 2 serious, 3 critical.
    public var thermal = 0
    public var active = true
    public var openBookBusy = false
    public var writeFailed = false

    public init(enabled: Bool = true, lowPower: Bool = false, thermal: Int = 0, active: Bool = true, openBookBusy: Bool = false,
                writeFailed: Bool = false) {
        self.enabled = enabled
        self.lowPower = lowPower
        self.thermal = thermal
        self.active = active
        self.openBookBusy = openBookBusy
        self.writeFailed = writeFailed
    }

    /// Why the pass waits; nil when it may work.
    public var pause: Reason? {
        if !enabled { return .off }
        if lowPower { return .lowPower }
        if thermal >= 2 { return .heat }
        if !active { return .inactive }
        if writeFailed { return .writeFailed }
        if openBookBusy { return .openBookBusy }
        return nil
    }

    /// How many chapters are set at the same time: every core when cool, half from fair thermal pressure on.
    public func width(cores: Int) -> Int {
        max(1, thermal >= 1 ? cores / 2 : cores)
    }
}

/// Sets chapters' lines on several cores at once (the user's note on acceleration: chapters are independent, so the
/// line breaking of a book spreads over every core). Each chapter is one child task at the given priority; at most
/// `width` run at a time; before each one starts the pass asks `wait` whether to hold (it returns false to stop).
public enum ParallelIndex {
    public static func run<Result: Sendable>(_ chapters: [Int], width: @escaping @Sendable () async -> Int,
                                             priority: TaskPriority = .background,
                                             wait: @escaping @Sendable () async -> Bool,
                                             build: @escaping @Sendable (Int) async -> Result?,
                                             done: @escaping @Sendable (Int, Result) async -> Void) async {
        await withTaskGroup(of: (Int, Result?).self) { group in
            var next = 0, running = 0
            func admit() async -> Bool {
                guard next < chapters.count, !Task.isCancelled, await wait() else { return false }
                let chapter = chapters[next]
                next += 1
                running += 1
                group.addTask(priority: priority) { (chapter, Task.isCancelled ? nil : await build(chapter)) }
                return true
            }
            let first = max(1, await width())
            for _ in 0..<first { guard await admit() else { break } }
            while running > 0, let (chapter, result) = await group.next() {
                running -= 1
                if let result { await done(chapter, result) }
                // The width is asked again as each chapter ends: it narrows with heat at once.
                let allowed = max(1, await width())
                while running < allowed { guard await admit() else { break } }
            }
        }
    }
}

/// A chapter's lines made for the index: the table with what the store checks it by.
public struct IndexedChapter: Sendable {
    public let chapter: Int
    public let hash: Data
    public let table: LineTable
    public let segmentCount: Int
    public let complete: Bool
    public let column: ChapterLines

    /// Sets a chapter's blocks (after the replacement rules) at a width; the hash is taken from the very blocks set.
    public static func make(chapter: Int, blocks: [Block], width: CGFloat, typography: Typography, fonts: FontBook) -> IndexedChapter {
        let segments = Paginator.segments(blocks: blocks, typography: typography, fonts: fonts)
        let column = ChapterLines(segments: segments, width: width, typography: typography)
        return IndexedChapter(chapter: chapter, hash: ChapterHash.of(blocks), table: column.table, segmentCount: segments.count,
                              complete: column.isComplete, column: column)
    }

    public init(chapter: Int, hash: Data, table: LineTable, segmentCount: Int, complete: Bool, column: ChapterLines) {
        self.chapter = chapter
        self.hash = hash
        self.table = table
        self.segmentCount = segmentCount
        self.complete = complete
        self.column = column
    }
}
