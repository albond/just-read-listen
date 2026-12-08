import Foundation
import ReaderCore

// What the Sync button and its status popover say: which books the user added are still on their
// way to the storage, and which device changed what, when. Read from what this device already knows; no network.

/// One change another device made to the library, as its last edits name it.
public struct DeviceChange: Sendable, Equatable, Identifiable {
    public enum What: String, Sendable, Equatable {
        /// Its place in a book (read on, a jump).
        case place
        case status
        /// A book added, or restored from Recently Deleted.
        case added
        /// A book removed (to Recently Deleted, or merged into another).
        case removed
        case cover
        /// Title, author, series or the book's options.
        case details
        /// A bookmark, highlight or note.
        case note
        case settings
        /// A book's files: their order, titles, hidden chapters.
        case files
        /// A book file put in the storage.
        case uploaded
    }

    public var device: String
    /// The name the device goes by, empty when it gave none.
    public var name: String
    /// "iphone", "ipad", "mac" or another kind.
    public var kind: String
    public var what: What
    /// The book it changed, when the change is about one.
    public var book: Book.ID?
    public var at: Date

    public var id: String { "\(device)|\(what.rawValue)|\(book?.uuidString ?? "")" }

    public init(device: String, name: String, kind: String, what: What, book: Book.ID?, at: Date) {
        self.device = device
        self.name = name
        self.kind = kind
        self.what = what
        self.book = book
        self.at = at
    }
}

extension SyncEngine {
    /// The books on the shelf, of those whose files go up (`goesUp`), that have a file here not yet recorded in any
    /// store: not hashed yet, not uploaded yet, or written to a provider (iCloud Drive) that has not uploaded it.
    /// Nil before this device's first sync read the library, when nothing can be said. "1 book still uploading".
    public func booksStillGoingUp(goesUp: (Book) -> Bool) async -> [Book.ID]? {
        guard let session = v2 else { return nil }
        let replica = session.replica
        let state = await replica.state
        var out: [Book.ID] = []
        for book in store.books where goesUp(book) {
            var pending = false
            for file in book.files where file.visibleCount > 0 && store.hasLocalFile(file) {
                let h = state.value(SyncKey.blob(file.id))?["h"]?.string
                guard let sha = h.flatMap({ BlobName.isSHA($0) ? $0 : nil }) ?? session.memory.hashes[file.id] else {
                    pending = true
                    break
                }
                if await replica.storedCopies(sha).isEmpty {
                    pending = true
                    break
                }
            }
            if pending { out.append(book.id) }
        }
        return out
    }

    /// The latest changes of each other device whose head this device has read, newest first: up to `perDevice`
    /// of them each, one per kind of change and book. Reading statistics are left out (every day of reading writes
    /// them), as are keys this build does not know.
    public func deviceChanges(perDevice: Int = 3) async -> [DeviceChange] {
        guard let session = v2, perDevice > 0 else { return [] }
        let replica = session.replica
        let state = await replica.state
        let devices = await replica.devices
        let me = await replica.me
        var newest: [Dev: [String: DeviceChange]] = [:]
        for (key, reg) in state.regs where reg.d != me {
            guard let head = devices[reg.d], let (what, book) = Self.change(key, reg) else { continue }
            let change = DeviceChange(device: reg.d.text, name: head.shownName, kind: head.kind, what: what, book: book,
                                      at: Date(timeIntervalSince1970: Double(reg.t.ms) / 1000))
            if let known = newest[reg.d]?[change.id], known.at >= change.at { continue }
            newest[reg.d, default: [:]][change.id] = change
        }
        return newest.values.flatMap { list in
            list.values.sorted { $0.at != $1.at ? $0.at > $1.at : $0.id < $1.id }.prefix(perDevice)
        }
        .sorted { $0.at != $1.at ? $0.at > $1.at : $0.id < $1.id }
    }

    /// What a register names, as a change; nil for those not told (statistics, unknown keys).
    static func change(_ key: String, _ reg: Reg) -> (DeviceChange.What, Book.ID?)? {
        switch SyncKey.parse(key) {
        case .position(let b, _), .furthest(let b, _):
            return (.place, b)
        case .book(let b, let field):
            switch field {
            case "st": return (.status, b)
            case "cov": return (.cover, b)
            case "life": return (BookLife(json: reg.v)?.s == .live ? .added : .removed, b)
            default: return (.details, b)
            }
        case .replacement(let b, _):
            return (.details, b)
        case .mark(let b, _):
            return (.note, b)
        case .setting:
            return (.settings, nil)
        case .file:
            return (.files, nil)
        case .stored:
            return (.uploaded, nil)
        case .filesLocation, .fileRule:
            return (.settings, nil)
        case .pin(let b):
            return (.details, b)
        case .history, .stats, .release, .unknown, nil:
            return nil
        }
    }
}
