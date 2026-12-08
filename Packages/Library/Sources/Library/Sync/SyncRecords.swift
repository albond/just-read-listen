import Foundation
import ReaderCore

// The files of the sync folder. Everything is plain JSON with ISO 8601 dates, read the same by every device.

/// `library.json`: marks the folder as a library and tells one library from another made in its place.
/// It also says where the book files are kept, for every device to read; an older library has no `files`.
struct LibraryHeader: Codable, Hashable {
    var format: Int
    var created: Date
    var files: FilesLocation?
}

/// `current/<device>.json`: the books one device is reading now, whose files the sync folder keeps in `current/`
/// while the book files live elsewhere. A list not renewed for a while counts as gone.
struct CurrentList: Codable, Hashable {
    var device: String
    var updated: Date
    var books: [UUID]
}

/// A part of a record, with when and where it last changed.
struct Stamped<Value: Codable & Hashable & Sendable>: Codable, Hashable, Sendable {
    var value: Value
    var changed: Date
    var device: String
}

/// Marks a reader can add and remove (bookmarks, highlights): merged by id, a removed one remembered for a while
/// so a device that still has it does not bring it back.
struct Marks<Item: Codable & Hashable & Sendable>: Codable, Hashable, Sendable {
    var items: [Item]
    /// Removed ids (as text) and when they were removed.
    var removed: [String: Date]
}

/// What the shelf shows of a book.
struct BookMeta: Codable, Hashable, Sendable {
    var title: String
    var author: String
    var series: String?
    var seriesIndex: Double?
    var untitled: Bool
    var apart: Bool
    var identifiers: [String]
    var coverName: String?
    var coverPrint: UInt64?
    var coverSeed: UInt64
    var added: Date
}

struct BookStatusPart: Codable, Hashable, Sendable {
    var status: ReadingStatus
    var finished: Date?
}

/// The files of a book and how they are put together: which file holds which chapters, and how its pages are
/// shown when they are fixed pages.
struct BookLayoutPart: Codable, Hashable, Sendable {
    var files: [BookFile]
    var manualLayout: Bool
    var pageSettings: PageSettings?

    init(files: [BookFile], manualLayout: Bool, pageSettings: PageSettings? = nil) {
        self.files = files
        self.manualLayout = manualLayout
        self.pageSettings = pageSettings
    }

    private enum CodingKeys: String, CodingKey { case files, manualLayout, pageSettings }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        files = try c.decode([BookFile].self, forKey: .files)
        manualLayout = try c.decode(Bool.self, forKey: .manualLayout)
        // A setting a newer version knows and this one does not leaves the pages as they are here.
        // Read field by field; nothing readable chosen is no settings, as format 2 reads them.
        pageSettings = ((try? c.decodeIfPresent(PageSettings.self, forKey: .pageSettings)) ?? nil).flatMap { $0.isEmpty ? nil : $0 }
    }
}

struct BookPlace: Codable, Hashable, Sendable {
    var position: ReadingPosition?
    var lastRead: Date?
}

/// `books/<id>.json`: the book map. Small, read whenever it changed; a removed book leaves only `removed`.
struct BookRecord: Codable, Hashable, Sendable {
    var format = 1
    var id: UUID
    var removed: Date?
    var meta: Stamped<BookMeta>?
    var status: Stamped<BookStatusPart>?
    var layout: Stamped<BookLayoutPart>?
    var position: Stamped<BookPlace>?
    var bookmarks: Stamped<Marks<Bookmark>>?
    var highlights: Stamped<Marks<Highlight>>?
    var replacements: Stamped<[TextReplacement]>?
}

/// `settings.json`: the app's own settings, which the engine only carries.
struct SettingsRecord: Codable, Hashable, Sendable {
    var settings: Stamped<Data>
}

/// The sections of a book map, each merged on its own.
enum BookPart: String, Codable, CaseIterable, Sendable {
    case meta, status, layout, position, bookmarks, highlights, replacements
}

/// A bookmark or a highlight: something with an id and a creation date.
protocol SyncMark: Codable, Hashable, Sendable, Identifiable where ID == UUID {
    var created: Date { get }
}

extension Bookmark: SyncMark {}
extension Highlight: SyncMark {}

extension Book {
    var syncMeta: BookMeta {
        get {
            BookMeta(title: title, author: author, series: series, seriesIndex: seriesIndex, untitled: untitled, apart: apart,
                     identifiers: identifiers, coverName: coverName, coverPrint: coverPrint, coverSeed: coverSeed, added: added)
        }
        set {
            title = newValue.title
            author = newValue.author
            series = newValue.series
            seriesIndex = newValue.seriesIndex
            untitled = newValue.untitled
            apart = newValue.apart
            identifiers = newValue.identifiers
            coverName = newValue.coverName
            coverPrint = newValue.coverPrint
            coverSeed = newValue.coverSeed
            added = newValue.added
        }
    }

    var syncStatus: BookStatusPart {
        get { BookStatusPart(status: status, finished: finished) }
        set {
            status = newValue.status
            finished = newValue.finished
        }
    }

    var syncLayout: BookLayoutPart {
        get { BookLayoutPart(files: files, manualLayout: manualLayout, pageSettings: pageSettings) }
        set {
            files = newValue.files
            manualLayout = newValue.manualLayout
            pageSettings = newValue.pageSettings
        }
    }

    /// When a part was last edited, as the library dated it.
    func editTime(_ part: BookPart) -> Date? { edited[part.rawValue] }

    var syncPlace: BookPlace {
        get { BookPlace(position: position, lastRead: lastRead) }
        set {
            position = newValue.position
            lastRead = newValue.lastRead
        }
    }
}

enum SyncCoding {
    static func encoder() -> JSONEncoder { ISO8601JSON.sortedEncoder }

    static func decoder() -> JSONDecoder { ISO8601JSON.decoder }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        do { return try ISO8601JSON.sortedEncoder.encode(value) } catch { throw SyncError.other("Could not encode \(T.self): \(error.localizedDescription)") }
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do { return try ISO8601JSON.decoder.decode(type, from: data) } catch { throw SyncError.other("Could not read \(T.self): \(error.localizedDescription)") }
    }

    /// A digest of a value as it is written, so dates count to the second, as they are stored.
    static func hash<T: Encodable>(_ value: T) -> String {
        guard let data = try? ISO8601JSON.sortedEncoder.encode(value) else { return "" }
        return SHA256Hex.of(data)
    }

    /// A moment as it is stored: to the whole second.
    static func second(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }
}

// MARK: Local state

/// What this device knew of the sync folder after its last sync. Kept next to the library, never in the folder.
struct SyncState: Codable {
    struct Section: Codable, Hashable {
        /// Digest of the value both sides held.
        var hash: String
        var changed: Date
    }

    struct BookSync: Codable {
        /// The record's signature as last read; nil after this device wrote it, so the next sync reads it once.
        var signature: String?
        var sections: [BookPart: Section]
        var bookmarks: [UUID]
        var highlights: [UUID]
        /// Stored names of the files and the cover the record lists, so nothing it needs is cleaned away.
        var files: [String]
        var cover: String?
    }

    struct DeviceStats: Codable {
        var signature: String
        var days: [String: DayStats]
    }

    /// When the sync folder's library was created; another value means another folder or a fresh one.
    var library: Date?
    var librarySignature: String?
    var books: [UUID: BookSync] = [:]
    /// Books removed for good, with the signature of their removal record as last read ("" before it was read).
    var gone: [UUID: String] = [:]
    /// When the books in `gone` were removed, so their removal records are cleared once they expire.
    /// Optional, as are the fields below, so a state saved by an older build still reads.
    var removedAt: [UUID: Date]?
    /// Files and covers in the folder that no map listed ("files/name"), with when this device first saw them so.
    var orphans: [String: Date]?
    var settings: Section?
    var settingsSignature: String?
    /// Digest of this device's statistics as last written.
    var ownStats: String?
    /// Other devices' statistics by file name.
    var others: [String: DeviceStats] = [:]
    var lastSync: Date?
    /// Where the library says the book files are kept, as last read from `library.json`.
    var filesLocation: FilesLocation?
    /// Where this device kept the book files at its last sync ("place|summary"), so a change made here is told
    /// from a place another device set.
    var ownFiles: String?
    /// The books this device last listed as current, and when it wrote that list.
    var ownCurrent: [UUID]?
    var ownCurrentWritten: Date?
    /// Other devices' current lists by file name, with the signature they were read at.
    var currentLists: [String: CurrentListState]?

    struct CurrentListState: Codable {
        var signature: String
        var list: CurrentList
    }
}
