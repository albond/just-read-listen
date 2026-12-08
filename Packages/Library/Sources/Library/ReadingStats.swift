import Foundation
import Observation
import ReaderCore

/// Time spent with books on one day.
public struct DayStats: Codable, Hashable, Sendable {
    /// All time spent with a book, read or listened.
    public var seconds: Int
    /// The part of it the voice read.
    public var listened: Int
    /// Seconds per book.
    public var books: [UUID: Int]

    public init(seconds: Int = 0, listened: Int = 0, books: [UUID: Int] = [:]) {
        self.seconds = seconds
        self.listened = listened
        self.books = books
    }
}

/// Reading statistics counted on this device. Kept as `stats.json` next to the library index,
/// so they travel with the library folder.
@MainActor
@Observable
public final class ReadingStats {
    /// Days by "yyyy-MM-dd" in the calendar and time zone of the moment they were counted. Only this
    /// device's own time: it is what gets saved and synced.
    public private(set) var days: [String: DayStats] = [:] { didSet { combine() } }
    /// Days counted on other devices, as the last sync found them. Every query adds them on top.
    public private(set) var others: [String: DayStats] = [:] { didSet { combine() } }
    /// Days this device came with from another one (a backup restored here, the app moved to a new device), kept
    /// apart from its own. A day counts from here only while no other device's record of it has arrived, so the
    /// device they were counted on is not counted twice and nothing is lost when its record never arrives.
    public private(set) var carried: [String: DayStats] = [:] { didSet { combine() } }
    /// This device's days and the others' together, which the queries read.
    public private(set) var allDays: [String: DayStats] = [:]
    public let root: URL
    /// The calendar new time is filed under: the user's current one at the moment of counting,
    /// so a change of time zone or first weekday while the app runs is followed, unless one was set.
    public var calendar: Calendar {
        get { fixedCalendar ?? .current }
        set { fixedCalendar = newValue }
    }
    @ObservationIgnored private var fixedCalendar: Calendar?

    /// The most one call to `add` counts, in case a session was left running unnoticed.
    public static let maxAdd = 15 * 60
    /// A day counts towards the streak with at least this much.
    public static let streakMinimum = 60
    /// How long changes wait before they are written.
    static let saveDelay: Duration = .seconds(5)

    private var fileURL: URL { root.appendingPathComponent("stats.json") }
    private var othersURL: URL { root.appendingPathComponent("stats-others.json") }
    private var carriedURL: URL { root.appendingPathComponent("stats-carried.json") }
    @ObservationIgnored private var pendingSave: Task<Void, Never>?

    /// `calendar` fixes the calendar new time is filed under; without it the current one is read each time.
    public init(root: URL, calendar: Calendar? = nil) {
        self.root = root
        self.fixedCalendar = calendar
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: othersURL), let read = try? JSONDecoder().decode([String: DayStats].self, from: data) {
            others = read
        }
        if let data = try? Data(contentsOf: carriedURL), let read = try? JSONDecoder().decode([String: DayStats].self, from: data) {
            carried = read
        }
        defer { combine() }
        guard let data = try? Data(contentsOf: fileURL) else { return }
        if let read = try? JSONDecoder().decode([String: DayStats].self, from: data) {
            days = read
        } else {
            // The file could not be read: it is kept as it was, and counting starts again.
            let kept = root.appendingPathComponent("stats-unreadable-\(Int(Date.now.timeIntervalSince1970)).json")
            try? data.write(to: kept, options: .atomic)
        }
    }

    // MARK: Counting

    /// Counts time spent with a book. Nothing for zero or less; at most `maxAdd` at once.
    public func add(seconds: Int, listened: Bool, book: Book.ID, at date: Date = .now) {
        guard seconds > 0 else { return }
        let amount = min(seconds, Self.maxAdd)
        let key = Self.key(date, calendar: calendar)
        var day = days[key] ?? DayStats()
        day.seconds += amount
        if listened { day.listened += amount }
        day.books[book, default: 0] += amount
        days[key] = day
        scheduleSave()
    }

    /// Sets the days other devices counted, summed over those devices, and keeps them for the next launch.
    public func setOthers(_ days: [String: DayStats]) {
        guard days != others else { return }
        others = days
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(days) { try? data.write(to: othersURL, options: .atomic) }
    }

    /// Adds `day` into `total[key]` in place without allocating intermediate dictionaries.
    public nonisolated static func add(_ day: DayStats, forDay key: String, into total: inout [String: DayStats]) {
        if total[key] != nil {
            total[key]!.seconds += day.seconds
            total[key]!.listened += day.listened
            for (book, seconds) in day.books {
                total[key]!.books[book, default: 0] += seconds
            }
        } else {
            total[key] = day
        }
    }

    /// Two sets of days added together, day by day and book by book.
    public nonisolated static func sum(_ a: [String: DayStats], _ b: [String: DayStats]) -> [String: DayStats] {
        var total = a
        for (key, day) in b {
            add(day, forDay: key, into: &total)
        }
        return total
    }

    private func combine() {
        let total = others.isEmpty ? days : Self.sum(days, others)
        let unmatched = carried.filter { others[$0.key] == nil }
        allDays = unmatched.isEmpty ? total : Self.sum(total, unmatched)
    }

    // MARK: Imports

    /// Takes in days counted elsewhere with this app (a copy of a sync folder), as far as they are not counted here
    /// yet: each day and book gets what it holds beyond what this device already knows, its own days and the other
    /// devices' together. Repeating it adds nothing. Returns the days that changed.
    @discardableResult
    public func absorb(_ incoming: [String: DayStats]) -> Int {
        var next = days
        var changed = 0
        for (key, theirs) in incoming {
            let known = allDays[key] ?? DayStats()
            var day = next[key] ?? DayStats()
            var grew = false
            for (book, seconds) in theirs.books {
                let extra = seconds - (known.books[book] ?? 0)
                guard extra > 0 else { continue }
                day.books[book, default: 0] += extra
                day.seconds += extra
                grew = true
            }
            // Time counted for no book in particular.
            let loose = (theirs.seconds - theirs.books.values.reduce(0, +)) - (known.seconds - known.books.values.reduce(0, +))
            if loose > 0 {
                day.seconds += loose
                grew = true
            }
            let listened = min(theirs.listened - known.listened, day.seconds - day.listened)
            if grew, listened > 0 { day.listened += listened }
            if grew {
                next[key] = day
                changed += 1
            }
        }
        guard changed > 0 else { return 0 }
        days = next
        saveNow()
        return changed
    }

    /// The days counted so far were counted on another device whose record has its own origin (this device took a
    /// new id after a backup was restored onto it): they are kept apart (`carried`), never cleared, and this device
    /// counts its own from now on.
    public func carryOver() {
        guard !days.isEmpty else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let next = Self.sum(carried, days)
        guard let data = try? encoder.encode(next), (try? data.write(to: carriedURL, options: .atomic)) != nil else { return }
        carried = next
        days = [:]
        saveNow()
    }

    /// Forgets the statistics counted on this device, and the days it came with, at the reader's request.
    public func clear() {
        days = [:]
        carried = [:]
        try? FileManager.default.removeItem(at: carriedURL)
        saveNow()
    }

    /// Writes pending changes at once.
    public func saveNow() {
        pendingSave?.cancel()
        pendingSave = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(days) { try? data.write(to: fileURL, options: .atomic) }
    }

    private func scheduleSave() {
        guard pendingSave == nil else { return }
        pendingSave = Task { [weak self] in
            try? await Task.sleep(for: Self.saveDelay)
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    // MARK: Queries

    /// "yyyy-MM-dd" of the day `date` falls on in `calendar`.
    public static func key(_ date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    public func seconds(on day: Date, calendar: Calendar = .current) -> Int {
        allDays[Self.key(day, calendar: calendar)]?.seconds ?? 0
    }

    /// The seven days of the week holding `date`, the calendar's first weekday first.
    public func week(containing date: Date, calendar: Calendar = .current) -> [(day: Date, seconds: Int)] {
        let start = calendar.dateInterval(of: .weekOfYear, for: date)?.start ?? calendar.startOfDay(for: date)
        return series(from: start, count: 7, calendar: calendar)
    }

    /// Every day of the month holding `date`.
    public func month(containing date: Date, calendar: Calendar = .current) -> [(day: Date, seconds: Int)] {
        guard let interval = calendar.dateInterval(of: .month, for: date),
              let count = calendar.range(of: .day, in: .month, for: date)?.count else { return [] }
        return series(from: interval.start, count: count, calendar: calendar)
    }

    private func series(from start: Date, count: Int, calendar: Calendar) -> [(day: Date, seconds: Int)] {
        (0..<count).compactMap { offset in
            calendar.date(byAdding: .day, value: offset, to: start).map { ($0, seconds(on: $0, calendar: calendar)) }
        }
    }

    /// Days in a row with at least `streakMinimum`, ending today, or yesterday while today has too little yet.
    public func streak(now: Date = .now, calendar: Calendar = .current) -> Int {
        var day = calendar.startOfDay(for: now)
        if seconds(on: day, calendar: calendar) < Self.streakMinimum {
            guard let yesterday = calendar.date(byAdding: .day, value: -1, to: day) else { return 0 }
            day = yesterday
        }
        var count = 0
        while seconds(on: day, calendar: calendar) >= Self.streakMinimum {
            count += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: day) else { break }
            day = previous
        }
        return count
    }

    /// Time and finished books per year, newest year first. A book counts in the year it was finished.
    public func years(finished books: [Book], calendar: Calendar = .current) -> [(year: Int, seconds: Int, books: Int)] {
        var time: [Int: Int] = [:]
        for (key, day) in allDays {
            guard let year = Int(key.prefix(4)) else { continue }
            time[year, default: 0] += day.seconds
        }
        var finished: [Int: Int] = [:]
        for book in books {
            guard let date = book.finished else { continue }
            finished[calendar.component(.year, from: date), default: 0] += 1
        }
        return Set(time.keys).union(finished.keys).sorted(by: >).map { ($0, time[$0] ?? 0, finished[$0] ?? 0) }
    }

    /// The day of the month holding `date` with the most time; the earliest on a tie, nil when there is none.
    public func bestDay(inMonthContaining date: Date, calendar: Calendar = .current) -> (day: Date, seconds: Int)? {
        var best: (day: Date, seconds: Int)?
        for entry in month(containing: date, calendar: calendar) where entry.seconds > (best?.seconds ?? 0) { best = entry }
        return best
    }

    /// All time spent with one book.
    public func seconds(of book: Book.ID) -> Int {
        allDays.values.reduce(0) { $0 + ($1.books[book] ?? 0) }
    }
}
