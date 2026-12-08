import Foundation
import ReaderCore

/// Where an open book shows its place again when its files change under it: a file
/// added, taken away, put in another order, or chapters hidden or shown again.
public enum FileChapterMap {
    /// The place to show once the book's files are `files`, for a reader whose content was opened from `opened`.
    public static func place(saved: ReadingPosition?, live: ReadingPosition?, opened: [BookFile],
                             files: [BookFile]) -> ReadingPosition? {
        let mapped = live.flatMap { live in
            LibraryStore.owner(of: live.chapter, in: opened).flatMap { owner -> Int? in
                guard let before = opened.first(where: { $0.id == owner.file }),
                      let after = files.first(where: { $0.id == owner.file }),
                      before.options == after.options, before.chapterCount == after.chapterCount else { return nil }
                return LibraryStore.chapter(of: owner, in: files)
            }
        }
        guard let saved else {
            guard var live, let mapped else { return nil }
            live.chapter = mapped
            live.bookFraction = nil
            return live
        }
        guard var live, mapped == saved.chapter else { return saved }
        live.chapter = saved.chapter
        // The share of the book was counted over the old files.
        live.bookFraction = nil
        return live
    }
}
