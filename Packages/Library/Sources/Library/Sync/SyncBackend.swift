import Foundation

/// One entry of a remote folder.
public struct RemoteItem: Sendable, Hashable {
    public var name: String
    public var size: Int
    public var modified: Date?
    /// What the server says changes with the content, such as an ETag; nil when it has none.
    public var tag: String?
    public var isFolder: Bool
    /// False for a file the provider keeps only in the cloud for now (an iCloud Drive placeholder).
    public var downloaded: Bool
    /// False for a file the provider has on this device but has not uploaded yet (iCloud Drive): it is no copy
    /// anywhere else until it is. True where a write lands where the file is kept (a share, a server).
    public var uploaded: Bool
    /// Why the provider has not uploaded the file, when it says: `.full` for a full iCloud.
    public var uploadError: SyncError?

    public init(name: String, size: Int, modified: Date?, tag: String?, isFolder: Bool = false, downloaded: Bool = true,
                uploaded: Bool = true, uploadError: SyncError? = nil) {
        self.name = name
        self.size = size
        self.modified = modified
        self.tag = tag
        self.isFolder = isFolder
        self.downloaded = downloaded
        self.uploaded = uploaded
        self.uploadError = uploadError
    }

    /// What tells one version of the item from another: the tag, or the size and time of change.
    public var signature: String {
        tag ?? "\(size)|\(modified.map { String($0.timeIntervalSince1970) } ?? "-")"
    }
}

/// Why a sync step failed.
public enum SyncError: Error, Sendable, Hashable, LocalizedError {
    case unreachable
    case unauthorized
    case notFound(String)
    case conflict
    case full
    case busy
    case other(String)

    public var errorDescription: String? {
        switch self {
        case .unreachable: "The sync folder or server cannot be reached."
        case .unauthorized: "The sync folder or server refused access. Check the permission or the user name and password."
        case .notFound(let path): "\(path) is missing from the sync folder."
        case .conflict: "The sync folder changed while it was being written. Try again."
        case .full: "There is no space left in the sync folder."
        case .busy: "A sync is already running."
        case .other(let message): message
        }
    }
}

/// Where the library is synced: a folder of plain files, addressed by paths relative to its root
/// ("books/<id>.json"; "" is the root itself).
public protocol SyncBackend: Sendable {
    /// The entries of a folder. A folder that does not exist yet has none.
    func list(_ folder: String) async throws -> [RemoteItem]
    func read(_ path: String) async throws -> Data
    /// Writes a whole file at once, so a reader never sees half of it.
    func write(_ data: Data, to path: String) async throws
    func download(_ path: String, to local: URL, progress: (@Sendable (Double) -> Void)?) async throws
    func upload(_ local: URL, to path: String) async throws
    /// Deletes a file; one already gone is not an error.
    func remove(_ path: String) async throws
    /// Makes a folder and those above it, if they are missing.
    func ensureFolder(_ path: String) async throws
    /// What tells this place from another, so two backends that are one place are known as one; nil when it
    /// cannot be told. Never carries a password.
    var address: String? { get }
    /// A plain name of the place for people to read, such as a server and its folder; never carries a password.
    var summary: String { get }

    // Sync format 2. The defaults in Sync/V2/BackendV2.swift fall back to the methods above.

    /// What the backend can do beyond the basics.
    var caps: BackendCaps { get }
    /// Reads a file unless its version is still `tag`, a tag an earlier read returned.
    func read(_ path: String, ifNot tag: String?) async throws -> ReadResult
    /// The entry of one file; nil when there is none.
    func stat(_ path: String) async throws -> RemoteItem?
    /// Writes a whole file. With `.createOnly` an existing file is left as it is and the result is false.
    @discardableResult
    func write(_ data: Data, to path: String, mode: WriteMode) async throws -> Bool
    /// Moves a file, replacing one already at `to`.
    func move(_ from: String, to: String) async throws
    /// Downloads a file, going on from `offset` bytes already in `local` when the backend can.
    func download(_ path: String, to local: URL, from offset: Int64, progress: (@Sendable (Double) -> Void)?) async throws
    /// Paths that changed, as the provider reports them, for a backend that pushes changes (iCloud); nil otherwise.
    var changes: AsyncStream<Set<String>>? { get }
    /// The contents of the versions of a file the provider keeps as unresolved conflicts.
    func conflictVersions(_ path: String) async throws -> [Data]
    /// Marks the conflicting versions of a file resolved and drops them.
    func resolveConflicts(_ path: String) async throws
    /// `length` bytes of a file from `offset`, fewer at its end.
    func read(_ path: String, offset: Int64, length: Int) async throws -> Data
    /// Lets the provider drop its own local copy of a file the app has taken in (iCloud keeps the file in the
    /// cloud); nothing elsewhere.
    func evictCachedCopy(_ path: String) async
    /// Whether a `library.json` that reads as missing is missing for good: a definite answer. False while one may
    /// still arrive (iCloud has not listed everything it holds yet), so no second library is made meanwhile. A server
    /// or a share shows what it holds at once: true.
    func libraryAbsenceIsDefinite() async -> Bool
    /// Whether a copy of a book file kept here is one the user cannot delete by browsing: a CloudKit asset or a
    /// server. A folder in iCloud Drive or one the user picked is not, so a device never lets its own copy go for one
    /// there.
    var browseSafe: Bool { get }
    /// The library reaches only CloudKit here (iCloud Drive off for the app): a file relayed to this device must be
    /// a CloudKit asset (the Drive-off bridge).
    var reachesOnlyCloud: Bool { get }
    /// The same store, writing book files as CloudKit assets too, so a device that reaches only CloudKit gets them;
    /// nil where that is not how the store works.
    func withFileAssets() -> (any SyncBackend)?
}

extension SyncBackend {
    public var address: String? { nil }
    public var summary: String { "" }
}

/// Where the files of the books are kept, as the library records it for every device.
public enum FilesPlace: String, Codable, Sendable, Hashable {
    /// In the library's own sync folder, next to the book maps.
    case library
    /// Only on the devices that have them; the sync folder holds just the books being read.
    case devices
    case smb
    case webdav
}

/// Where the book files are kept, as one device set it, read by every device from `library.json`.
public struct FilesLocation: Codable, Sendable, Hashable {
    public var place: FilesPlace
    /// The server and folder, such as "nas.local/books"; empty for `library` and `devices`. No credentials.
    public var summary: String
    /// When the place was set, and on which device.
    public var changed: Date
    public var device: String

    public init(place: FilesPlace, summary: String, changed: Date, device: String) {
        self.place = place
        self.summary = summary
        self.changed = changed
        self.device = device
    }

    /// Whether `other` names the same place, whenever and wherever it was set.
    public func isSamePlace(as other: FilesLocation) -> Bool { place == other.place && summary == other.summary }
}

/// Why the files of a book could not be fetched to this device.
public enum BookFilesError: Error, Sendable, Equatable, LocalizedError {
    /// The file is kept on a server this device is not set up for; `location` is that server and folder.
    case onServerNotSetUp(file: String, location: String)
    /// The file is only on another device: it is not in the sync folder and no server holds it.
    case onlyOnAnotherDevice(file: String)

    public var errorDescription: String? {
        switch self {
        case .onServerNotSetUp(_, let location):
            location.isEmpty ? "This book's files are kept on a server this device isn't set up for."
                             : "This book's files are kept on \(location), which this device isn't set up for."
        case .onlyOnAnotherDevice:
            "This book's files are only on another device. Open it there, or keep book files on a server."
        }
    }
}
