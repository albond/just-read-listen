/// How the text of a reflowing book moves, as settings store it: the raw value is what this build writes, and
/// `init(stored:)` reads what any build ever wrote, so a stored or synced value is never lost or an error.
public enum StoredReadingMode: String, Sendable, CaseIterable {
    /// Whole pages that turn.
    case pages
    /// One column that scrolls on from chapter to chapter.
    case scroll

    /// The raw value of the removed mode that scrolled and turned the page at any moment. Older builds still store
    /// and sync it; it reads as `scroll`, so whoever had it keeps reading in a column, at the same place.
    public static let removedCombined = "combo"

    /// The mode a stored raw value stands for now: the value of an older build is mapped, nil only for a value no
    /// build ever wrote (the caller keeps its default and every other setting as it is).
    public init?(stored raw: String?) {
        guard let raw else { return nil }
        if raw == Self.removedCombined {
            self = .scroll
            return
        }
        self.init(rawValue: raw)
    }
}

extension StoredReadingMode {
    /// The raw value to store and sync for `mode`, given the raw value stored before: an older build's value that
    /// still reads as `mode` is kept as it is, so an update alone never looks like a choice made on this device
    /// (the sync would send it as a new edit and it could beat a newer choice made elsewhere). A real choice of
    /// another mode writes the new raw value.
    public static func raw(for mode: StoredReadingMode, keeping stored: String?) -> String {
        if let stored, StoredReadingMode(stored: stored) == mode { return stored }
        return mode.rawValue
    }

    /// Whether the book being opened asks "Pages" or "Scroll": only the first book of a new reader, while no mode
    /// was ever chosen here or taken from another device (nothing stored, or a value no build wrote). A reader who
    /// chose one, on any build and on any device, keeps it; so does one who already read here (a book with a
    /// place) in the mode they never changed, and is not asked.
    public static func asksOnFirstOpen(stored: String?, readBefore: Bool) -> Bool {
        !readBefore && StoredReadingMode(stored: stored) == nil
    }

    /// The answer the question starts with: most readers expect a book's pages to turn.
    public static let preselected = StoredReadingMode.pages
}
