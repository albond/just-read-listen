import Foundation
import ReaderCore

// The book files and covers of format 2 in `SyncEngine`: their hashes, worked out in the
// background or read from the library; uploads to where the files are kept, with files of format 1 moved into
// place instead of uploaded again; the books being read pinned in the library while the files live elsewhere;
// requests between devices; presence; eviction; and what the app asks about: where a book is, where each device
// is in it, and the other device's last reading.

/// The stores of one sync of format 2.
struct BlobPlaces: Sendable {
    let library: any SyncBackend
    /// Where every book file is kept for good: the library itself, or the files backend; nil when the files stay
    /// on the devices.
    let durable: (store: any SyncBackend, place: String)?
    /// Where the files live, as this device is set up.
    let mode: FilesPlace
    /// The files backend and its `x` place, when the files live on one apart from the library.
    let files: (any SyncBackend)?
    let filesPlace: String?

    /// The stores this device reaches, as its head tells them; with `ck` when the library is CloudKit alone here, so
    /// a file relayed to this device is put where it can take it (the Drive-off bridge).
    var reach: [String] {
        [BlobName.library] + (filesPlace.map { [$0] } ?? []) + (library.reachesOnlyCloud ? [BlobName.cloudOnly] : [])
    }

    var janitorStores: JanitorStores { JanitorStores(mode: mode, files: files, filesPlace: filesPlace) }

    /// Where a file can be fetched by its hash, the files backend first.
    var sources: [(store: any SyncBackend, place: String)] {
        var out: [(store: any SyncBackend, place: String)] = []
        if let files, let filesPlace { out.append((files, filesPlace)) }
        out.append((library, BlobName.library))
        return out
    }
}

/// Where the files of a book are: on this device, in the stores, on other devices.
public struct BookWhereabouts: Sendable, Equatable {
    public struct StoreCopy: Sendable, Equatable {
        /// "lib" for the library's own folder (iCloud, or the one sync folder), "files:<addr>" for a files server.
        public var place: String
        public var isLibrary: Bool
        /// Whether this device reaches it as it is set up.
        public var reachable: Bool
        /// How many of the book's files it holds.
        public var files: Int
    }

    public struct DeviceCopy: Sendable, Equatable {
        public var device: String
        public var name: String
        /// "ipad", "iphone" or "mac".
        public var kind: String
        /// When this device last saw that device's head change.
        public var lastSeen: Date?
        public var files: Int
        /// It serves requests while its app is not open (a Mac helper).
        public var serves: Bool
        /// The reader level its head announces (`Head.readerLevel`); 0 for builds that do not say.
        public var level: Int = 0

        /// It runs a build that deletes a removed book's files at once, with no Recently Deleted.
        public var deletesAtOnce: Bool { level < TrashRetention.level }
    }

    /// The book's files, and how many of them are on this device.
    public var files: Int
    public var onThisDevice: Int
    public var stores: [StoreCopy]
    public var devices: [DeviceCopy]
    /// This device asked for the book and is waiting for it.
    public var requested: Bool
    /// Whether the stores were looked up at all: false before this device's first sync read the library, or while
    /// a file held here is not hashed yet. A copy missing from `stores` then says nothing about the storage.
    public var known = true

    /// Every file is on this device.
    public var isHere: Bool { onThisDevice >= files }
    /// Every file is in a store this device reaches.
    public var isReachable: Bool { stores.contains { $0.reachable && $0.files >= files } }
}

/// Another device's last real reading, newer than this device's own: the offer to continue there.
public struct ReadingHandoff: Sendable, Equatable {
    public var book: Book.ID
    /// The place, over the book's files as this device has them.
    public var position: ReadingPosition
    public var fraction: Double
    public var at: Date
    public var device: String
    public var deviceName: String
}

/// Another device of the library, as its head names it.
public struct SyncPeer: Sendable, Equatable {
    public var device: String
    public var name: String
    /// "ipad", "iphone" or "mac".
    public var kind: String
    /// When this device last saw that device's head change.
    public var lastSeen: Date
    /// The app version its head names, such as "1.2 (40)"; empty when it does not say.
    public var app: String = ""
    /// The reader level its head announces (`Head.readerLevel`); 0 for builds that do not say.
    public var level: Int = 0
    /// How many of its published ops this device has not taken in yet; 0 when the library here holds all of them.
    public var notTakenIn: UInt64 = 0

    public init(device: String, name: String, kind: String, lastSeen: Date, app: String = "", level: Int = 0, notTakenIn: UInt64 = 0) {
        self.device = device
        self.name = name
        self.kind = kind
        self.lastSeen = lastSeen
        self.app = app
        self.level = level
        self.notTakenIn = notTakenIn
    }
}

extension SyncPeer {
    /// The order of the device list: by the name it shows (its kind when it has none), then by its id, which never
    /// changes. When it was last seen plays no part, so rows do not move under the finger.
    public static func stableOrder(_ a: SyncPeer, _ b: SyncPeer) -> Bool {
        let x = a.name.isEmpty ? a.kind : a.name, y = b.name.isEmpty ? b.kind : b.name
        let order = x.localizedStandardCompare(y)
        if order != .orderedSame { return order == .orderedAscending }
        return a.device < b.device
    }

    /// The device heard from last, for "X changed the library … ago".
    public static func lastHeard(_ peers: [SyncPeer]) -> SyncPeer? {
        peers.max { $0.lastSeen < $1.lastSeen }
    }
}

/// One device's place in a book: its current place, or one it left by a jump.
public struct DevicePlace: Sendable, Equatable {
    public var device: String
    public var name: String
    public var isThisDevice: Bool
    public var position: ReadingPosition
    public var fraction: Double
    public var at: Date
    public var move: PlaceMove
    /// False for a tentative position.
    public var isCurrent: Bool
    /// "ipad", "iphone", "mac", …; empty when that device's head is not known here.
    public var kind: String = ""

    public init(device: String, name: String, isThisDevice: Bool, position: ReadingPosition, fraction: Double, at: Date,
                move: PlaceMove, isCurrent: Bool, kind: String = "") {
        self.device = device
        self.name = name
        self.isThisDevice = isThisDevice
        self.position = position
        self.fraction = fraction
        self.at = at
        self.move = move
        self.isCurrent = isCurrent
        self.kind = kind
    }
}

extension SyncEngine {
    /// How long a request of this device stands.
    nonisolated static let requestLifetime: TimeInterval = 14 * 24 * 3600

    func blobPlaces(_ library: any SyncBackend, _ mode: FilesMode) -> BlobPlaces {
        switch mode {
        case .library:
            BlobPlaces(library: library, durable: (library, BlobName.library), mode: .library, files: nil, filesPlace: nil)
        case .devices:
            BlobPlaces(library: library, durable: nil, mode: .devices, files: nil, filesPlace: nil)
        case .separate(let files, let place, _):
            BlobPlaces(library: library, durable: (files, BlobName.files(mode.key)), mode: place, files: files, filesPlace: BlobName.files(mode.key))
        }
    }

    /// The names of the book files this device holds, from one listing of their folder.
    func localFileNames() -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: store.filesFolder.path)) ?? [])
    }

    // MARK: Hashes

    /// Takes in the hashes the library names for files. A register this device last sent under the file's old
    /// name is remembered as sent under its hash, so it is not sent again.
    func learnHashes(_ state: ReplicaState, session: EngineSession, onlyKeys: Set<String>? = nil) {
        var learned: [UUID: String] = [:]
        if let onlyKeys {
            for k in onlyKeys where k.hasPrefix("f.") && k.hasSuffix(".blob") {
                guard let r = state.regs[k], case .file(let f, _)? = SyncKey.parse(k),
                      let h = r.v["h"]?.string, BlobName.isSHA(h), session.memory.hashes[f] == nil else { continue }
                learned[f] = h
            }
        } else {
            for (k, r) in state.regs where k.hasPrefix("f.") && k.hasSuffix(".blob") {
                guard case .file(let f, _)? = SyncKey.parse(k), let h = r.v["h"]?.string, BlobName.isSHA(h), session.memory.hashes[f] == nil
                else { continue }
                learned[f] = h
            }
        }
        guard !learned.isEmpty else { return }
        let before = session.hashes
        session.memory.hashes.merge(learned) { _, new in new }
        let after = session.hashes
        for book in store.books where book.files.contains(where: { learned[$0.id] != nil }) {
            guard var memory = session.memory.books[book.id] else { continue }
            let old = Projection.registers(of: book, parts: .layout, hashes: before)
            let new = Projection.registers(of: book, parts: .layout, hashes: after)
            for file in book.files where learned[file.id] != nil {
                let key = SyncKey.blob(file.id)
                if let o = old[key], memory.regs[key] == Projection.digest(o), let n = new[key] { memory.regs[key] = Projection.digest(n) }
            }
            session.memory.books[book.id] = memory
        }
    }

    /// Works out the hashes of local covers, small and needed by the core pass: a book names its cover by them. A
    /// book whose hashes changed is compared with the library again.
    func hashLocalCovers(_ session: EngineSession) async {
        var touched: Set<UUID> = []
        var coverBooksByName: [String: Set<UUID>] = [:]
        for book in store.books {
            guard let name = book.coverName, session.hashes.cover(name) == nil else { continue }
            coverBooksByName[name, default: []].insert(book.id)
        }
        if !coverBooksByName.isEmpty {
            let coversFolder = store.coversFolder
            let coverNames = coverBooksByName.keys.sorted()
            let coverResults = (try? await Self.concurrently(coverNames, limit: 6) { name -> (String, String?) in
                guard let data = LibraryStore.syncedCoverData(named: name, in: coversFolder) else { return (name, nil) }
                return (name, BlobHash.of(data))
            }) ?? []
            for (name, sha) in coverResults {
                guard let sha else { continue }
                session.memory.coverHashes[name] = sha
                if let ids = coverBooksByName[name] { touched.formUnion(ids) }
            }
        }
        session.memory.rehashed.formUnion(touched)
    }

    /// Works out the hashes of local book files up to the budget, in the queue order (`SyncPriority`). Returns how
    /// many files were hashed. A book whose hashes changed is compared with the library again.
    func hashLocal(_ session: EngineSession, current: Set<Book.ID>) async -> Int {
        var touched: Set<UUID> = []
        struct Job: Sendable {
            var book: UUID
            var file: UUID
            var url: URL
            var size: Int64
        }
        var jobs: [Job] = []
        // The queue order (`SyncPriority`); the books read now are open here, so they come first.
        let order = SyncPriority(opening: syncPriority().opening.union(current), visible: visibleBooks).sorted(store.books)
        var budget = blobHashBudget
        var known = 0
        for book in order {
            for file in book.files where session.memory.hashes[file.id] == nil && session.localFiles.contains(file.storedName) {
                // Hashed already by the import that stored it (a stored file never changes): not read again.
                if let sha = LibraryStore.storedHashes.withLock({ $0[store.fileURL(file).path] }) {
                    session.memory.hashes[file.id] = sha
                    touched.insert(book.id)
                    known += 1
                    continue
                }
                guard budget > 0 else { break }
                jobs.append(Job(book: book.id, file: file.id, url: store.fileURL(file), size: Int64(max(1, file.byteCount))))
                budget -= Int64(max(1, file.byteCount))
            }
        }
        let results = (try? await Self.concurrently(jobs, limit: 2) { job in (job, try? BlobHash.of(fileAt: job.url)) }) ?? []
        var hashed = known
        for (job, result) in results {
            guard let result else { continue }
            session.memory.hashes[job.file] = result.sha
            touched.insert(job.book)
            hashed += 1
        }
        session.memory.rehashed.formUnion(touched)
        store.noteImportedHashes(session.memory.hashes)
        return hashed
    }

    /// The hashes of the book files this device holds.
    func heldHashes(_ session: EngineSession) -> Set<String> {
        var out: Set<String> = []
        for book in store.books {
            for file in book.files {
                if let sha = session.memory.hashes[file.id], session.localFiles.contains(file.storedName) { out.insert(sha) }
            }
        }
        return out
    }

    /// The stores the janitor looks after, with every book read here now and a check of this device's own copy of
    /// a file by hashing it, the only copy on the devices that lets a pin in the library go.
    func janitorStores(_ places: BlobPlaces, session: EngineSession) -> JanitorStores {
        var local: [String: [URL]] = [:]
        for book in store.books {
            for file in book.files where session.localFiles.contains(file.storedName) {
                if let sha = session.memory.hashes[file.id] { local[sha, default: []].append(store.fileURL(file)) }
            }
        }
        let held = local
        var stores = places.janitorStores
        stores.current = Set(session.cur)
        stores.legacySweep = libraryFromFormat1
        stores.holdsHere = { sha in await Self.holdsBytes(sha, at: held[sha] ?? []) }
        return stores
    }

    /// Whether one of the files at `urls` has the bytes of `sha`, hashed now.
    @concurrent nonisolated static func holdsBytes(_ sha: String, at urls: [URL]) async -> Bool {
        urls.contains { (try? BlobHash.of(fileAt: $0))?.sha == sha }
    }

    // MARK: Uploads

    private struct Upload: Sendable {
        /// The books whose files these bytes are.
        var books: Set<Book.ID> = []
        var url: URL
        var sha: String
        var ext: String
        var size: Int64
        /// The file's name in format 1, when the library still names it so: it may be moved into place.
        var legacy: String?
    }

    /// Puts this device's book files where the library keeps them, and pins the books being read in the library
    /// while the files live elsewhere. A file the library still names by its format 1 name is renamed to its hash,
    /// and moved into place from `files/` or `current/` rather than uploaded again. Returns the edits to record:
    /// the renames and an `x` record for each copy seen whole.
    func storeFiles(_ places: BlobPlaces, session: EngineSession, options: SyncOptions, report: inout SyncReport) async throws
        -> [(key: String, value: JSONValue)] {
        let replica = session.replica
        let me = await replica.me
        let state = await replica.state
        let now = clock()
        var edits: [(key: String, value: JSONValue)] = []
        // Files still named by format 1 that are hashed here: named by hash from now on.
        for book in store.books {
            for file in book.files {
                guard let sha = session.memory.hashes[file.id], let value = state.value(SyncKey.blob(file.id)), case .object(var o) = value,
                      let h = o["h"]?.string, !BlobName.isSHA(h) else { continue }
                o["h"] = .string(sha)
                edits.append((SyncKey.blob(file.id), .object(o)))
                session.memory.books[book.id]?.regs[SyncKey.blob(file.id)] = Projection.digest(.object(o))
            }
        }
        guard options.files else { return edits }

        // Books kept on this device only after joining another account's library never go up unasked.
        let localOnly = localOnlyBooks
        // Uploads start in the queue order (`SyncPriority`): a book another device asks for jumps it.
        let ranks = syncRanks(state: state, asked: await askedByOthers(replica, state: state))
        func uploads(_ books: [Book], place: String, unconfirmed: Set<String> = []) -> [Upload] {
            var out: [Upload] = []
            // Where each copy is in `out`: a copy two books share goes up once and says "Uploading" on both.
            var index: [String: Int] = [:]
            for book in books.sorted(by: { (ranks[$0.id] ?? .max, $0.id.uuidString) < (ranks[$1.id] ?? .max, $1.id.uuidString) })
                where !localOnly.contains(book.id) {
                for file in book.files {
                    guard let sha = session.memory.hashes[file.id] else { continue }
                    if let at = index[sha] {
                        out[at].books.insert(book.id)
                        continue
                    }
                    guard session.localFiles.contains(file.storedName),
                          StoredCopy(json: state.value(SyncKey.stored(sha, place))) == nil || unconfirmed.contains(sha) else { continue }
                    // Under its stored name, the file may still be in the folder format 1 kept it in.
                    index[sha] = out.count
                    out.append(Upload(books: [book.id], url: store.fileURL(file), sha: sha, ext: file.format.fileExtension,
                                      size: Int64(file.byteCount), legacy: file.storedName))
                }
            }
            return out
        }

        func put(_ list: [Upload], to store: any SyncBackend, place: String, legacyFolder: String) async throws
            -> (ok: [Upload], sent: Int, waits: [BlobStore.PutOutcome]) {
            guard !list.isEmpty else { return ([], 0, []) }
            // These books' covers say "Uploading" while their bytes are on their way, and only then.
            let going = list.reduce(into: Set<Book.ID>()) { $0.formUnion($1.books) }
            uploadingBooks.formUnion(going)
            defer { uploadingBooks.subtract(going) }
            // One listing of the old folder per sync, and only when something is to go up.
            var legacy: Set<String> = []
            if let items = try? await store.list(legacyFolder) { legacy = Set(items.filter { !$0.isFolder }.map(\.name)) }
            let blobs = BlobStore(backend: store, me: me)
            let known = legacy
            let results = try await Self.concurrently(list, limit: max(1, options.parallel)) { upload -> (Upload, BlobStore.PutOutcome, Bool) in
                if let name = upload.legacy, known.contains(name),
                   try await blobs.adopt("\(legacyFolder)/\(name)", local: upload.url, sha: upload.sha, ext: upload.ext, size: upload.size) {
                    return (upload, BlobStore.PutOutcome(stored: true, sent: false), false)
                }
                let outcome = try await blobs.putWithOutcome(.file(upload.url), at: BlobName.blob(upload.sha, ext: upload.ext), size: upload.size)
                return (upload, outcome, outcome.stored)
            }
            return (results.filter(\.1.stored).map(\.0), results.filter(\.2).count, results.map(\.1).filter(\.awaitingUpload))
        }

        if let durable = places.durable {
            // Uploads by the rule: only the books it wants; every book without a rule.
            let books = session.wanted.map { wanted in store.books.filter { wanted.contains($0.id) } } ?? store.books
            let unconfirmed = await unconfirmedCopies(books, place: durable.place, in: durable.store, state: state, session: session)
            let done = try await put(uploads(books, place: durable.place, unconfirmed: unconfirmed), to: durable.store,
                                     place: durable.place, legacyFolder: "files")
            for upload in done.ok {
                edits.append((SyncKey.stored(upload.sha, durable.place), StoredCopy(b: upload.size, at: now).json))
                await replica.noteVerified(upload.sha, place: durable.place)
            }
            report.filesUp += done.sent
            report.noteWaiting(done.waits)
        }
        if places.mode != .library {
            let reading = session.cur.compactMap { store.book($0) }
            let unconfirmed = await unconfirmedCopies(reading, place: BlobName.library, in: places.library, state: state, session: session)
            let done = try await put(uploads(reading, place: BlobName.library, unconfirmed: unconfirmed), to: places.library,
                                     place: BlobName.library, legacyFolder: "current")
            for upload in done.ok {
                edits.append((SyncKey.stored(upload.sha, BlobName.library), StoredCopy(b: upload.size, at: now).json))
            }
            report.currentUp += done.sent
            report.noteWaiting(done.waits)
        }
        return edits
    }

    /// The hashes of `books`' files held here whose copy at `place` is recorded but not seen whole: in a store that
    /// uploads later (iCloud Drive), an earlier build recorded a copy as soon as it was written, and one that never
    /// uploaded (a full iCloud) is no copy. Each is looked at once a session until it is seen whole; one that is not
    /// goes up again, waits for the provider and is told like any other. Nothing is looked at in other stores, where
    /// a copy was recorded only once the server had it.
    func unconfirmedCopies(_ books: [Book], place: String, in target: any SyncBackend, state: ReplicaState,
                           session: EngineSession) async -> Set<String> {
        guard target.caps.contains(.versions) else { return [] }
        var out: Set<String> = []
        for book in books {
            for file in book.files {
                guard let sha = session.memory.hashes[file.id], session.localFiles.contains(file.storedName), !out.contains(sha),
                      let copy = StoredCopy(json: state.value(SyncKey.stored(sha, place))) else { continue }
                if await confirmCopy(sha, ext: file.format.fileExtension, size: copy.b, place: place, in: target, session: session) == false {
                    out.insert(sha)
                }
            }
        }
        return out
    }

    /// Whether a recorded copy is whole in a store that uploads later, seen now or before in this session; nil when
    /// the store cannot be asked now, and true in any other store.
    func confirmCopy(_ sha: String, ext: String, size: Int64, place: String, in target: any SyncBackend, session: EngineSession) async -> Bool? {
        guard target.caps.contains(.versions) else { return true }
        let key = "\(place)|\(sha)"
        if session.copiesConfirmed.contains(key) { return true }
        let item: RemoteItem?
        do { item = try await target.stat(BlobName.blob(sha, ext: ext)) } catch { return nil }
        guard let item, BlobStore.whole(item, size: size) else { return false }
        session.copiesConfirmed.insert(key)
        return true
    }

    // MARK: Requests

    /// Puts the files other devices ask for where they can reach them.
    /// Returns the `x` records of the copies made.
    func serveRequests(_ places: BlobPlaces, session: EngineSession, onlyUserAsked: Bool = false, report: inout SyncReport) async throws
        -> [(key: String, value: JSONValue)] {
        let replica = session.replica
        let me = await replica.me
        let devices = await replica.devices
        guard devices.values.contains(where: { !$0.want.isEmpty }) else {
            session.srv = []
            session.hr = [:]
            session.wantSeen = [:]
            return []
        }
        let heard = await replica.heard
        let state = await replica.state
        let now = clock()
        let shelf = Projection.Shelf(state, hashes: session.hashes)
        var local: [UUID: BookFile] = [:]
        for book in store.books { for file in book.files where session.localFiles.contains(file.storedName) { local[file.id] = file } }
        var edits: [(key: String, value: JSONValue)] = []
        // Every device's requests in one queue, in the queue order (`SyncPriority`) of the books asked for; a
        // request a reader waits on goes before a background one.
        let ranks = syncRanks(state: state)
        var queue: [(dev: Dev, head: Head, want: Head.Want)] = []
        for (dev, head) in devices.sorted(by: { $0.key < $1.key }) where now.timeIntervalSince(heard[dev] ?? head.at) <= Self.requestLifetime {
            for want in head.want where !onlyUserAsked || want.userAsked { queue.append((dev, head, want)) }
        }
        queue.sort {
            ($0.want.userAsked ? 0 : 1, ranks[state.resolve($0.want.b)] ?? .max) < ($1.want.userAsked ? 0 : 1, ranks[state.resolve($1.want.b)] ?? .max)
        }
        // What every holder of a file says of itself, for the election.
        var holdersOf: [String: [ServerElection.Holder]] = [:]
        func holders(_ sha: String, holdsHere: Bool) async -> [ServerElection.Holder] {
            if let known = holdersOf[sha] { return known }
            var out: [ServerElection.Holder] = holdsHere ? [ServerElection.Holder(dev: me, fg: session.fg, heardAgo: 0)] : []
            for (dev, head) in devices where dev != me {
                let ago = now.timeIntervalSince(heard[dev] ?? head.at)
                guard ago <= Self.requestLifetime, let presence = try? await replica.presence(of: dev), presence.holds(sha) else { continue }
                out.append(ServerElection.Holder(dev: dev, fg: head.fg, heardAgo: ago))
            }
            holdersOf[sha] = out
            return out
        }
        var asked: Set<String> = []
        for (dev, head, want) in queue {
            let reach = Set(head.reach).union([BlobName.library])
            for f in shelf.files[state.resolve(want.b)] ?? [] {
                let h = state.value(SyncKey.blob(f))?["h"]?.string
                guard h == want.h || (Projection.unlegacy(want.h) != nil && shelf.file(f, local: local[f])?.storedName == Projection.unlegacy(want.h)),
                      let sha = h.flatMap({ BlobName.isSHA($0) ? $0 : nil }) ?? session.memory.hashes[f] else { continue }
                asked.insert(sha)
                let seenKey = "\(dev.text)|\(sha)"
                if session.wantSeen[seenKey] == nil { session.wantSeen[seenKey] = now }
                guard !session.servedThisPass.contains(sha) else { continue }
                let copies = await replica.storedCopies(sha)
                let ext = state.value(SyncKey.blob(f))?["x"]?.string ?? local[f]?.format.fileExtension ?? ""
                // A recorded copy the asking device reaches serves it, unless it is in a store that uploads later
                // and is not there whole: an earlier build may have recorded a copy that never uploaded.
                var reachable = false
                for (place, copy) in copies.sorted(by: { $0.key < $1.key }) where reach.contains(place) {
                    let held: (any SyncBackend)? = place == BlobName.library ? places.library : place == places.filesPlace ? places.files : nil
                    guard let held else { reachable = true; break }
                    if await confirmCopy(sha, ext: ext, size: copy.b, place: place, in: held, session: session) != false {
                        reachable = true
                        break
                    }
                }
                if reachable {
                    session.srv.remove(sha)
                    session.hr[sha] = nil
                    continue
                }
                // Where it goes: the files store the asker reaches, else a relay through the library store for a
                // reader who waits on it.
                let target: (store: any SyncBackend, place: String)
                var relay = false
                if let durable = places.durable, let filesPlace = places.filesPlace, reach.contains(filesPlace) {
                    target = durable
                } else if want.takesRelay && want.userAsked || places.mode == .library {
                    // A device that reaches only CloudKit gets the relay as a CloudKit asset (the Drive-off bridge).
                    let library = reach.contains(BlobName.cloudOnly) ? (places.library.withFileAssets() ?? places.library) : places.library
                    target = (library, BlobName.library)
                    relay = places.mode != .library
                } else {
                    continue
                }
                let canRelayFromFiles = local[f] == nil && places.files != nil && places.filesPlace.map { copies[$0] != nil } == true
                    && target.place != places.filesPlace
                // Of the devices that hold it, the one chosen serves; the others wait for it.
                let candidates = await holders(sha, holdsHere: local[f] != nil || canRelayFromFiles)
                let serving = Set(devices.filter { $0.value.srv.contains(sha) }.map(\.key))
                let waited = now.timeIntervalSince(session.wantSeen[seenKey] ?? now)
                guard ServerElection.servesNow(me, holders: candidates, serving: serving, waited: waited) else {
                    session.srv.remove(sha)
                    continue
                }
                // The network holds it back unless the reader here said to send anyway.
                if let hold = networkHold, !sendAnyway.contains(sha) {
                    session.hr[sha] = hold.rawValue
                    session.srv.remove(sha)
                    continue
                }
                session.srv.insert(sha)
                let blobs = BlobStore(backend: target.store, me: me)
                var size: Int64
                var ok = false
                do {
                    if let file = local[f] {
                        size = Int64(file.byteCount)
                        let outcome = try await blobs.putWithOutcome(.file(store.fileURL(file)), at: BlobName.blob(sha, ext: ext), size: size)
                        report.noteWaiting([outcome].filter(\.awaitingUpload))
                        ok = outcome.stored
                    } else if canRelayFromFiles, let files = places.files, let filesPlace = places.filesPlace, let copy = copies[filesPlace] {
                        // Only this device reaches the files backend: the file goes through it, staged here first.
                        size = copy.b
                        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("jrl-serve-\(UUID().uuidString)")
                        if let free = Self.freeSpace(near: temporary), free < size {
                            session.hr[sha] = HoldReason.space.rawValue
                            session.srv.remove(sha)
                            continue
                        }
                        defer { try? FileManager.default.removeItem(at: temporary) }
                        try await BlobStore(backend: files, me: me).fetch(sha, ext: ext, to: temporary, part: temporary.appendingPathExtension("part"))
                        let outcome = try await blobs.putWithOutcome(.file(temporary), at: BlobName.blob(sha, ext: ext), size: size)
                        report.noteWaiting([outcome].filter(\.awaitingUpload))
                        ok = outcome.stored
                    } else {
                        continue
                    }
                } catch SyncError.full {
                    session.hr[sha] = HoldReason.quota.rawValue
                    session.srv.remove(sha)
                    continue
                }
                guard ok else { continue }
                session.hr[sha] = nil
                session.servedThisPass.insert(sha)
                sendAnyway.remove(sha)
                edits.append((SyncKey.stored(sha, target.place), StoredCopy(b: size, at: now, relay: relay).json))
                report.filesServed += 1
            }
        }
        // A request that is gone needs nothing more from this device.
        if !onlyUserAsked {
            session.srv.formIntersection(asked)
            session.hr = session.hr.filter { asked.contains($0.key) }
            session.wantSeen = session.wantSeen.filter { asked.contains(String($0.key.split(separator: "|").last ?? "")) }
        }
        return edits
    }

    /// Fetches the files this device asked for once they are where it can reach them, and drops requests that are
    /// done or older than 14 days.
    func fulfilRequests(_ places: BlobPlaces, session: EngineSession, report: inout SyncReport) async throws {
        let snapshotWants = session.memory.wants
        guard !snapshotWants.isEmpty else { return }
        let state = await session.replica.state
        let now = clock()
        var done: Set<UUID> = []
        var fulfilledIDs: Set<UUID> = []
        let ranks = syncRanks(state: state)
        for (id, wants) in Dictionary(grouping: snapshotWants, by: \.b).sorted(by: {
            (ranks[state.resolve($0.key)] ?? .max, $0.key.uuidString) < (ranks[state.resolve($1.key)] ?? .max, $1.key.uuidString)
        }) {
            let live = wants.filter { now.timeIntervalSince($0.at) <= Self.requestLifetime }
            guard !live.isEmpty else { continue }
            let resolved = state.resolve(id)
            guard let book = store.book(id) ?? store.book(resolved) else { continue }
            try await fetchByHash(book, places: places, session: session)
            if book.files.allSatisfy({ $0.visibleCount == 0 || store.hasLocalFile($0) }) {
                done.insert(book.id)
                fulfilledIDs.insert(id)
                fulfilledIDs.insert(book.id)
            }
        }
        // Mutate the live `session.memory.wants` so concurrent `request`/`cancelRequest` updates during `fetchByHash`
        // are preserved, and keep live (<14-day) requests even when `store.book(id)` is temporarily absent.
        session.memory.wants.removeAll { want in
            fulfilledIDs.contains(want.b) || now.timeIntervalSince(want.at) > Self.requestLifetime
        }
        report.requestsFulfilled = done.sorted { $0.uuidString < $1.uuidString }
    }

    /// Downloads one book file by its content hash from the first candidate store that holds it, checking its SHA-256
    /// and evicting any cached library copy once stored locally.
    func fetchBlobFile(_ file: BookFile, sha: String, me: Dev,
                       candidates: [(store: any SyncBackend, evictCached: Bool)],
                       rethrowConnectivity: Bool,
                       progress: (@Sendable (Double) -> Void)? = nil) async throws -> (fetched: Bool, firstFailure: Error?) {
        let target = store.fileURL(file)
        let resumable = store.filesFolder.appendingPathComponent(".\(sha).part")
        var failure: Error?
        for candidate in candidates {
            do {
                try await BlobStore(backend: candidate.store, me: me).fetch(
                    sha,
                    ext: file.format.fileExtension,
                    to: target,
                    part: resumable,
                    progress: progress
                )
                if candidate.evictCached {
                    await candidate.store.evictCachedCopy(BlobName.blob(sha, ext: file.format.fileExtension))
                }
                return (true, nil)
            } catch {
                if error is CancellationError || Task.isCancelled { throw error }
                if let syncError = error as? SyncError {
                    if rethrowConnectivity, syncError == .unreachable || syncError == .unauthorized {
                        throw syncError
                    }
                    if case .notFound = syncError { continue }
                }
                if failure == nil { failure = error }
            }
        }
        return (false, failure)
    }

    /// Downloads the files of a book that a reachable store holds by hash, as `x` records say; checked against the
    /// hash. A copy taken from the library is let go there by a provider that keeps one (iCloud). With no record,
    /// the asker looks for the file by its hash in every store it reaches: a holder
    /// woken for a moment may have put it there before its record went out.
    func fetchByHash(_ book: Book, places: BlobPlaces, session: EngineSession) async throws {
        let replica = session.replica
        let me = await replica.me
        let state = await replica.state
        for file in book.files where file.visibleCount > 0 && !store.hasLocalFile(file) {
            guard let sha = session.memory.hashes[file.id] else { continue }
            let copies = await replica.storedCopies(sha)
            var candidates = places.sources.compactMap { source -> (store: any SyncBackend, evictCached: Bool)? in
                guard copies[source.place] != nil else { return nil }
                return (source.store, source.place == BlobName.library)
            }
            if candidates.isEmpty {
                let ext = state.value(SyncKey.blob(file.id))?["x"]?.string ?? file.format.fileExtension
                for source in places.sources {
                    guard let item = try? await source.store.stat(BlobName.blob(sha, ext: ext)),
                          BlobStore.inPlace(item, size: Int64(file.byteCount)) else { continue }
                    candidates.append((source.store, source.place == BlobName.library))
                }
            }
            guard !candidates.isEmpty else { continue }
            _ = try await fetchBlobFile(file, sha: sha, me: me, candidates: candidates, rethrowConnectivity: true)
        }
    }

    /// Asks the other devices for the files of `book` this device lacks, and publishes the request at once. The
    /// device that holds them puts them where this one can reach them at its next sync, and this device's next sync
    /// fetches them. `userAsked`: the reader waits for it here: it jumps the holder's queues
    /// and may be relayed through the library store. Returns how many files were asked for.
    @discardableResult
    public func request(_ book: Book, userAsked: Bool = true) async throws -> Int {
        guard !legacyFormat, let session = v2 else { throw SyncError.other("The library has not been synced on this device yet.") }
        session.clock.set(clock())
        let state = await session.replica.state
        var added = 0
        for file in book.files where file.visibleCount > 0 && !store.hasLocalFile(file) {
            let h = state.value(SyncKey.blob(file.id))?["h"]?.string ?? session.memory.hashes[file.id] ?? Projection.legacy(file.storedName)
            guard !session.memory.wants.contains(where: { $0.h == h && $0.b == book.id }) else { continue }
            // A relay through the library store only for a book the reader waits for, and not while that store is full.
            let relay = userAsked && uploadError != .full
            session.memory.wants.append(Head.Want(h: h, b: book.id, at: clock(), u: userAsked, r: relay ? Head.Want.relay : Head.Want.store))
            added += 1
        }
        guard added > 0 else { return 0 }
        try session.save()
        if syncing {
            // The running sync publishes it once its own passes are done, so the user's tap is not lost.
            changesDuringSync = true
            requestsDuringSync = true
            return added
        }
        await session.replica.announce(session.announcements)
        try await session.replica.push()
        return added
    }

    /// Withdraws this device's request for a book.
    public func cancelRequest(for id: Book.ID) async throws {
        guard let session = v2, session.memory.wants.contains(where: { $0.b == id }) else { return }
        session.clock.set(clock())
        session.memory.wants.removeAll { $0.b == id }
        try session.save()
        if syncing {
            changesDuringSync = true
            requestsDuringSync = true
            return
        }
        await session.replica.announce(session.announcements)
        try await session.replica.push()
    }

    /// Publishes the requests made or withdrawn while a sync ran, before that sync ends. It loops, as one may come
    /// in during the push; a failed push leaves them saved for the next sync to announce.
    func publishRequestsMadeDuringSync() async {
        while requestsDuringSync, !legacyFormat, let session = v2 {
            requestsDuringSync = false
            session.clock.set(clock())
            await session.replica.announce(session.announcements)
            _ = try? await session.replica.push()
        }
        requestsDuringSync = false
    }

    /// The books this device has asked for and is waiting for.
    public var requestedBooks: Set<Book.ID> { Set(v2?.memory.wants.map(\.b) ?? []) }

    // MARK: Where a book is

    /// Where the files of a book are: here, in the stores the library records (with whether this device reaches
    /// each), and on the devices whose presence lists hold them. Reads presence lists it has not read yet.
    public func whereabouts(of book: Book) async -> BookWhereabouts {
        let files = book.files.filter { $0.visibleCount > 0 }
        var out = BookWhereabouts(files: files.count, onThisDevice: files.filter(store.hasLocalFile).count, stores: [], devices: [],
                                  requested: v2?.memory.wants.contains { $0.b == book.id } ?? false)
        guard let session = v2 else {
            out.known = false
            return out
        }
        let replica = session.replica
        let devices = await replica.devices
        let heard = await replica.heard
        let state = await replica.state
        let reach = Set(session.reach)
        var stores: [String: Int] = [:]
        var held: [Dev: Int] = [:]
        for file in files {
            let h = state.value(SyncKey.blob(file.id))?["h"]?.string
            guard let sha = h.flatMap({ BlobName.isSHA($0) ? $0 : nil }) ?? session.memory.hashes[file.id] else {
                // A file held here and not hashed yet: whether the storage has it is not known.
                if store.hasLocalFile(file) { out.known = false }
                continue
            }
            let copies = await replica.copies(of: sha)
            for place in copies.stores.keys { stores[place, default: 0] += 1 }
            for dev in copies.devices { held[dev, default: 0] += 1 }
        }
        out.stores = stores.sorted { $0.key < $1.key }.map { place, count in
            BookWhereabouts.StoreCopy(place: place, isLibrary: place == BlobName.library, reachable: reach.contains(place), files: count)
        }
        let me = await replica.me
        out.devices = held.filter { $0.key != me }.sorted { $0.key < $1.key }.map { dev, count in
            let head = devices[dev]
            return BookWhereabouts.DeviceCopy(device: dev.text, name: head?.shownName ?? "", kind: head?.kind ?? "", lastSeen: heard[dev],
                                              files: count, serves: head?.serves ?? false, level: head?.rv ?? 0)
        }
        return out
    }

    // MARK: Recently Deleted

    /// The devices heard from within 14 days that run a build without Recently Deleted (reader level below 3),
    /// as their heads name them: such a build deletes a removed book's files at once and makes it gone for good
    /// after 30 days. Empty without a library.
    public func olderDevices() async -> [BookWhereabouts.DeviceCopy] {
        guard let session = v2 else { return [] }
        let replica = session.replica
        let devices = await replica.devices
        let heard = await replica.heard
        let me = await replica.me
        let now = clock()
        return devices.filter { dev, head in
            dev != me && head.rv < TrashRetention.level && now.timeIntervalSince(heard[dev] ?? head.at) <= snapshotPolicy.janitorActive
        }
        .sorted { $0.key < $1.key }
        .map { dev, head in
            BookWhereabouts.DeviceCopy(device: dev.text, name: head.shownName, kind: head.kind, lastSeen: heard[dev], files: 0,
                                       serves: head.serves, level: head.rv)
        }
    }

    /// The library's state of each of these books (live, trash, gone, merged); nil without a library.
    public func libraryLife(of ids: some Sequence<Book.ID>) async -> [Book.ID: BookLife.State]? {
        guard let session = v2 else { return nil }
        let state = await session.replica.state
        var out: [Book.ID: BookLife.State] = [:]
        for id in ids { if let life = state.life(id) { out[id] = life.s } }
        return out
    }

    // MARK: Places

    /// Current and tentative positions used when continuing on another device.
    public func places(of book: Book) async -> [DevicePlace] {
        guard let session = v2 else { return [] }
        let replica = session.replica
        let state = await replica.state
        let devices = await replica.devices
        let me = await replica.me
        func name(_ dev: Dev) -> String { dev == me ? deviceInfo.shownName : devices[dev]?.shownName ?? "" }
        func place(_ dev: Dev, _ pos: FilePos, current: Bool) -> DevicePlace {
            let at = Projection.place(pos, in: book.files, state: state)
            return DevicePlace(device: dev.text, name: name(dev), isThisDevice: dev == me, position: at.position,
                               fraction: at.fraction, at: pos.lr, move: pos.move, isCurrent: current,
                               kind: dev == me ? deviceInfo.kind : devices[dev]?.kind ?? "")
        }
        var out: [DevicePlace] = []
        for p in state.places(in: book.id) {
            out.append(place(p.dev, p.pos, current: true))
            if let tentative = p.pos.u { out.append(place(p.dev, tentative, current: false)) }
        }
        return out.sorted { $0.isCurrent != $1.isCurrent ? $0.isCurrent : $0.at > $1.at }
    }

    /// The place the book opens at by the forward rule (`ReplicaState.currentPlace(in:)`), with the device that
    /// left it; nil before the first sync of format 2 or when no device has a place in it.
    public func currentPlace(of book: Book) async -> DevicePlace? {
        guard let session = v2 else { return nil }
        let replica = session.replica
        let state = await replica.state
        guard let place = state.currentPlace(in: book.id) else { return nil }
        let me = await replica.me
        let name = place.dev == me ? deviceInfo.shownName : await replica.devices[place.dev]?.shownName ?? ""
        let at = Projection.place(place.pos, in: book.files, state: state)
        return DevicePlace(device: place.dev.text, name: name, isThisDevice: place.dev == me, position: at.position,
                           fraction: at.fraction, at: place.pos.lr, move: place.pos.move, isCurrent: true)
    }

    /// The place on screen in `book` was reached by a jump: the contents, a search, a bookmark, the scroll bar. The
    /// place published next for it says so, and so wins over a place further on that was read before it.
    public func noteJump(in book: Book.ID) {
        jumpedPlaces.insert(book)
    }

    /// The other devices this one has heard of, with when it last saw each one's head change. In a stable order (by
    /// name, then by device id), so a list stays still while a device is heard from: never by when it was seen.
    public func peers() async -> [SyncPeer] {
        guard let session = v2 else { return [] }
        let replica = session.replica
        let devices = await replica.devices
        let heard = await replica.heard
        let me = await replica.me
        let behind = await replica.notTakenIn
        return devices.filter { $0.key != me }.map { dev, head in
            SyncPeer(device: dev.text, name: head.shownName, kind: head.kind, lastSeen: heard[dev] ?? head.at, app: head.app, level: head.rv,
                     notTakenIn: behind[dev] ?? 0)
        }
        .sorted(by: SyncPeer.stableOrder)
    }

    /// The furthest place any device reached in a book. It never goes down, so an accidental return to the start
    /// leaves progress and "finished" as they were.
    public func furthestPosition(of book: Book) async -> (position: ReadingPosition, fraction: Double)? {
        guard let session = v2 else { return nil }
        let state = await session.replica.state
        guard let far = state.furthestPlace(in: book.id) else { return nil }
        let at = Projection.place(far.pos, in: book.files, state: state)
        return (at.position, at.fraction)
    }

    /// The offer to continue where another device last read (any book), when that reading is newer than this
    /// device's own last reading and the offer was not declined since that device read.
    public func handoffOffer() async -> ReadingHandoff? {
        guard let session = v2 else { return nil }
        let mine = session.memory.lastReading?.at ?? .distantPast
        let devices = await session.replica.devices
        let me = await session.replica.me
        let state = await session.replica.state
        var best: (dev: Dev, head: Head, last: Head.LastReading)?
        for (dev, head) in devices where dev != me {
            guard let last = head.last, last.at > mine, last.at > (session.memory.silenced[dev.text] ?? .distantPast) else { continue }
            if best.map({ last.at > $0.last.at }) ?? true { best = (dev, head, last) }
        }
        guard let best, let book = store.book(best.last.b) ?? store.book(state.resolve(best.last.b)) else { return nil }
        let at = Projection.place(best.last.pos, in: book.files, state: state)
        return ReadingHandoff(book: book.id, position: at.position, fraction: at.fraction,
                              at: best.last.at, device: best.dev.text, deviceName: best.head.shownName)
    }

    /// "Stay here": the offer is not made again until that device reads again.
    public func dismissHandoff(_ offer: ReadingHandoff) {
        guard let session = v2 else { return }
        session.memory.silenced[offer.device] = max(offer.at, session.memory.silenced[offer.device] ?? .distantPast)
        try? session.save()
    }

    // MARK: Eviction

    /// Deletes this device's copies of book files that are safe to remove (`LocalEvict`).
    /// `asked`: the reader asked for the removal.
    func evictV2(_ session: EngineSession, places: BlobPlaces, keepingBooksReadSince date: Date, keeping: Set<Book.ID>,
                 asked: Bool = false) async -> Int {
        guard let durable = places.durable else { return 0 }
        session.clock.set(clock())
        let replica = session.replica
        let state = await replica.state
        let pending = Set(state.releaseIntents().map(\.sha))
        let held = session.holds.heldShas
        let requested = Set(session.memory.wants.map(\.b))
        let kept = keeping.union(session.cur).union(openBooks).union(aloudBooks.keys)
        let localOnly = localOnlyBooks
        var count = 0
        for book in store.books where book.files.contains(where: store.hasLocalFile) {
            let inUse = kept.contains(book.id) || requested.contains(book.id)
            let recent = !asked && ((book.lastRead ?? book.added) >= date || book.status == .reading || book.status == .toRead)
            let keepHere = !asked && localOnly.contains(book.id)
            var going: [BookFile] = []
            for file in book.files where store.hasLocalFile(file) {
                guard let sha = session.memory.hashes[file.id] else { continue }
                let importedHere = !asked && (store.importedJournal.files.contains(file.id) || store.importedJournal.shas.contains(sha))
                var rule = LocalEvict(optOn: true, inUse: inUse, importedHere: importedHere, onlyHere: true, recent: recent,
                                      remoteConfirmedNow: false, releasePending: pending.contains(sha), hold: held.contains(sha),
                                      keepHere: keepHere, browseSafe: durable.store.browseSafe)
                // The store is asked only when nothing else keeps the file.
                var ifConfirmed = rule
                ifConfirmed.onlyHere = false
                ifConfirmed.remoteConfirmedNow = true
                guard ifConfirmed.allows else { continue }
                let confirmed = (try? await replica.mayEvict(sha, ext: file.format.fileExtension, file: file.id, place: durable.place,
                                                             store: durable.store)) == true
                rule.onlyHere = !confirmed
                rule.remoteConfirmedNow = confirmed
                guard rule.allows else { continue }
                going.append(file)
                session.holds.evicted[sha] = durable.place
                session.holds.missing.remove(sha)
            }
            store.removeLocalCopies(of: going)
            count += going.count
        }
        if count > 0 { session.saveHolds() }
        return count
    }
}

extension SyncEngine {
    /// The space the system can give to files on the volume of `url`. Apple TV has no "important usage" figure, so
    /// it reads the plain free space there.
    nonisolated static func freeSpace(near url: URL) -> Int64? {
        let folder = url.deletingLastPathComponent()
        #if os(tvOS)
        return (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity.map(Int64.init)
        #else
        return (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
        #endif
    }
}
