import Foundation
import ReaderCore

/// Before book files stop being kept in a storage (Book files → Only on my devices, or the SMB or WebDAV feature
/// turned off), the switch is refused while some book has no file on this device: its only copy the reader can reach
/// may be the one in that storage. The reader is offered to download them first; the switch itself never deletes
/// anything.
public enum FileSwitchGuard {
    /// The books that have a file to read and miss it on this device.
    @MainActor
    public static func booksNotHere(in store: LibraryStore) -> [Book] {
        booksNotHere(store.books, hasLocalFile: store.hasLocalFile)
    }

    public static func booksNotHere(_ books: [Book], hasLocalFile: (BookFile) -> Bool) -> [Book] {
        books.filter { book in book.files.contains { $0.visibleCount > 0 && !hasLocalFile($0) } }
    }

    /// Whether leaving `from` for the devices only may go ahead now: always from the devices themselves, else only
    /// when every book has its files here.
    public static func mayKeepFilesOnlyOnDevices(from place: FilesPlace, booksNotHere: Int) -> Bool {
        place == .devices || booksNotHere == 0
    }
}
