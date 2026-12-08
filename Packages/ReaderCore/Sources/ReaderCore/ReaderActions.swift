import Foundation

/// What the open book's content can do, whatever its file format: the reader offers an action only where it
/// applies (`ReaderAction.applies(to:)`). A book of text has text that flows; a book of pages has pictures of pages,
/// and text as well when its pages carry a text layer (a PDF with text, not a scan).
public struct ReaderCapabilities: OptionSet, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// There is text to search, read aloud and translate.
    public static let text = ReaderCapabilities(rawValue: 1 << 0)
    /// The reader lays the text out itself: it can scroll by itself and have its words replaced.
    public static let flowingText = ReaderCapabilities(rawValue: 1 << 1)
    /// The pages are pictures: they can be cut to their content, read either way and seen all at once.
    public static let pictures = ReaderCapabilities(rawValue: 1 << 2)
    /// Some pages are wider than tall and can be split into halves.
    public static let widePages = ReaderCapabilities(rawValue: 1 << 3)
    /// The pages are printed paper that can take the theme's colours (a comic's drawings keep their own).
    public static let themedPages = ReaderCapabilities(rawValue: 1 << 4)
    /// The pages can be translated where they are.
    public static let translatable = ReaderCapabilities(rawValue: 1 << 5)
    /// The book is one of a series, with books before or after it.
    public static let series = ReaderCapabilities(rawValue: 1 << 6)
    /// A book of pages whose text layer can be set by the reader (Adapted) as well as shown as printed (Original).
    public static let adaptable = ReaderCapabilities(rawValue: 1 << 7)

    /// A book of text.
    public static let flowingBook: ReaderCapabilities = [.text, .flowingText]
}

/// Everything the reader's row of pinned buttons and its More can offer, one list for every kind of book and every
/// device: up to `maxPins` are pinned to the row (`PinnedActions`), the rest wait in More. Each action says which
/// content it applies to (`applies(to:)`); one that does not apply to the open book is left out of the row, More and
/// the toolbar editor, and takes no place in the row. The app gives each its name and symbol, and leaves out the
/// ones a device cannot carry out (`isAvailable` in the app).
public enum ReaderAction: String, CaseIterable, Identifiable, Codable, Sendable {
    case contents, bookmark, theme, listen, search, text, bookmarks, autoScroll, twoPages, lockRotation, replace, mode
    case allPages, direction, cropMargins, splitPages, matchTheme, translate, series
    /// Original or Adapted: a book of pages shown as printed, or its text set by the reader.
    case pageLayout
    public var id: String { rawValue }

    public static let maxPins = 5
    public static let defaultPins: [ReaderAction] = [.theme, .listen, .search, .text, .mode]

    /// Whether the action has anything to do for a book whose content can do `content`.
    public func applies(to content: ReaderCapabilities) -> Bool {
        switch self {
        case .contents, .bookmark, .theme, .text, .bookmarks, .twoPages, .lockRotation, .mode: true
        case .listen, .search: content.contains(.text)
        case .autoScroll, .replace: content.contains(.flowingText)
        case .allPages, .direction, .cropMargins: content.contains(.pictures)
        case .splitPages: content.contains([.pictures, .widePages])
        case .matchTheme: content.contains([.pictures, .themedPages])
        case .translate: content.contains(.translatable)
        case .series: content.contains(.series)
        case .pageLayout: content.contains(.adaptable)
        }
    }

    /// Whether the action can be pinned to the row: every one, for every kind of book. The actions added for books of
    /// pages travel in a synced list of their own (`reader.pinsV2`), which builds that do not know them pass by, so
    /// those builds cannot drop them from the row (`PinnedActions.taken(older:all:every:)`).
    public var pinnable: Bool { true }

    /// Presentation settings share one group in More; book actions share the other.
    public var adjustsPage: Bool {
        switch self {
        case .theme, .text, .twoPages, .lockRotation, .mode, .direction, .cropMargins, .splitPages, .matchTheme, .pageLayout: true
        case .contents, .bookmark, .listen, .search, .bookmarks, .autoScroll, .replace, .allPages, .translate,
             .series: false
        }
    }

    /// Actions that are switched on or off, and so show a check in More.
    public var isToggle: Bool {
        switch self {
        case .twoPages, .lockRotation, .autoScroll, .cropMargins, .splitPages, .matchTheme, .pageLayout: true
        default: false
        }
    }
}

/// The pinned actions as they are kept: their raw values in the order they show.
public enum PinnedActions {
    /// The pinned actions from what was kept. A value this build does not know (one a newer build kept, or synced)
    /// is skipped and the rest load in their order; nothing kept at all gives the default row.
    public static func decode(_ stored: [String]?) -> [ReaderAction] {
        guard let stored else { return ReaderAction.defaultPins }
        var seen = Set<ReaderAction>()
        return stored.compactMap(ReaderAction.init(rawValue:)).filter { seen.insert($0).inserted }
    }

    public static func encode(_ pins: [ReaderAction]) -> [String] {
        pins.map(\.rawValue)
    }

    /// Pins `action`, or takes it off the row; nil when the row already holds `ReaderAction.maxPins` that work
    /// here (`shown`), or the action cannot be pinned yet. Pinned actions keep the order of the full list, so the row
    /// does not depend on the order of ticking.
    public static func toggled(_ action: ReaderAction, in pins: [ReaderAction], shown: (ReaderAction) -> Bool = { _ in true }) -> [ReaderAction]? {
        if pins.contains(action) { return pins.filter { $0 != action } }
        guard action.pinnable, pins.filter({ $0.pinnable && shown($0) }).count < ReaderAction.maxPins else { return nil }
        return ReaderAction.allCases.filter { pins.contains($0) || $0 == action }
    }

    /// The pinned actions the row shows: those that work here and apply to the open book, in order, at most
    /// `ReaderAction.maxPins`. One that does not apply takes no place, so the next pin shows in its stead. The kept
    /// list stays whole: pins that do not show wait in More, and an action that cannot be pinned yet stays kept.
    public static func shown(_ pins: [ReaderAction], available: (ReaderAction) -> Bool) -> [ReaderAction] {
        Array(pins.filter { $0.pinnable && available($0) }.prefix(ReaderAction.maxPins))
    }

    /// The row when the reading mode stopped having a switch of its own and became a pin like the others. Builds
    /// before showed its button after the pins while that switch was on (`shown`, on by default) and the row had
    /// room, so a kept row with room gets it pinned last, and the row looks as it did. The room is counted the same
    /// on every device, whatever works here: the row syncs, and a device must not push another's pin out of its row.
    /// A row never kept gives the default, without the mode when the switch was off.
    public static func foldingModeButton(stored: [String]?, shown: Bool) -> [ReaderAction] {
        guard let stored else { return shown ? ReaderAction.defaultPins : ReaderAction.defaultPins.filter { $0 != .mode } }
        let pins = decode(stored)
        guard shown, !pins.contains(.mode), pins.count < ReaderAction.maxPins else { return pins }
        return pins + [.mode]
    }

    /// What More offers: every action that works here and is not on the row, the pins beyond the limit included.
    public static func unpinned(_ pins: [ReaderAction], available: (ReaderAction) -> Bool) -> [ReaderAction] {
        let row = shown(pins, available: available)
        return ReaderAction.allCases.filter { available($0) && !row.contains($0) }
    }
}

/// A synced list of names that newer builds extended with values older builds cannot hold (the pinned actions,
/// the items of the status line). Older builds drop what they do not know and send the shorter list back as a new
/// edit, so the list travels twice: the older setting holds only the values older builds know, which they take
/// whole and so have nothing to send back, and a newer setting holds the whole list, which older builds pass back
/// as it came.
public enum OlderBuildList {
    /// What goes in the older setting: `all` without the values older builds do not know, in its order.
    public static func forOlderBuilds(_ all: [String], known: Set<String>) -> [String] {
        all.filter(known.contains)
    }

    /// The list to take from the two settings. The whole list, while the older one is still what it gives older
    /// builds; once an older build changed the older list, that list, with the newer values it could not see kept
    /// while there is room (`limit`). An older list holding a value older builds do not know was written by a newer
    /// build that did not know the whole list yet: it is the list.
    public static func taken(older: [String], all: [String]?, known: Set<String>, limit: Int = .max) -> [String] {
        guard let all, older.allSatisfy(known.contains) else { return older }
        if forOlderBuilds(all, known: known) == older { return all }
        var out = older
        for name in all where !known.contains(name) && !out.contains(name) && out.count < limit { out.append(name) }
        return out
    }
}

extension PinnedActions {
    /// The actions builds before Contents, Bookmark this page and Reading mode could be pinned know.
    public static let olderBuilds: Set<ReaderAction> = [
        .theme, .listen, .search, .text, .bookmarks, .autoScroll, .twoPages, .lockRotation, .replace,
    ]

    /// The row as older builds are sent it (`reader.pins`).
    public static func forOlderBuilds(_ pins: [ReaderAction]) -> [String] {
        OlderBuildList.forOlderBuilds(encode(pins), known: Set(olderBuilds.map(\.rawValue)))
    }

    /// The row from the older setting and the whole one (`reader.pinsAll`, missing from older builds). A row an
    /// older build changed keeps the newer actions it could not see, in the order of the full list.
    public static func taken(older: [String], all: [String]?) -> [ReaderAction] {
        let older = older.filter { $0 != "whereIWas" }
        let all = all?.filter { $0 != "whereIWas" }
        let names = OlderBuildList.taken(older: older, all: all, known: Set(olderBuilds.map(\.rawValue)), limit: ReaderAction.maxPins)
        let pins = decode(names)
        guard names != older, names != all else { return pins }
        return ReaderAction.allCases.filter(pins.contains)
    }

    /// The actions builds that keep `reader.pinsAll` but not `reader.pinsV2` know (build 5ed301a0): they drop any
    /// other name from `pinsAll` and send the shorter row back.
    public static let wholeRowBuilds: Set<ReaderAction> = [
        .contents, .bookmark, .theme, .listen, .search, .text, .bookmarks, .autoScroll, .twoPages, .lockRotation, .replace,
        .mode,
    ]

    /// The row as `reader.pinsAll` carries it: only the actions `wholeRowBuilds` know.
    public static func forWholeRowBuilds(_ pins: [ReaderAction]) -> [String] {
        OlderBuildList.forOlderBuilds(encode(pins), known: Set(wholeRowBuilds.map(\.rawValue)))
    }

    /// The row from the three settings: `reader.pins` (the oldest builds), `reader.pinsAll` and `reader.pinsV2` (every
    /// action, missing from builds before it). `pinsAll` changed by a build that does not know every action keeps the
    /// actions it could not see, as `pins` does (`OlderBuildList.taken`).
    public static func taken(older: [String], all: [String]?, every: [String]?) -> [ReaderAction] {
        guard let every = every?.filter({ $0 != "whereIWas" }) else { return taken(older: older, all: all) }
        guard let all = all?.filter({ $0 != "whereIWas" }) else { return taken(older: older, all: every) }
        let names = OlderBuildList.taken(older: all, all: every, known: Set(wholeRowBuilds.map(\.rawValue)), limit: ReaderAction.maxPins)
        let whole = names == all || names == every ? names : encode(ReaderAction.allCases.filter(decode(names).contains))
        return taken(older: older, all: whole)
    }
}
