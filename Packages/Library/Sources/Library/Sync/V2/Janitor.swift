import Foundation

// The janitor: once a month one device deletes the blobs and covers nothing refers to any more, copies pinned
// in the library that no current book or request needs while a durable copy exists, staging files left behind,
// and, 60 days after the last file of format 1 was taken in, the folders of format 1. It is the only code that
// deletes blobs. It deletes a file only when its own view is complete and it has itself seen the file unneeded for
// long enough; dates written by other devices are never used for that.

/// The stores the janitor looks after besides the library backend.
public struct JanitorStores: Sendable {
    /// Where the library says the book files are kept.
    public var mode: FilesPlace
    /// The files backend and its `x` place, when the files live on one apart from the library and it can be reached.
    public var files: (any SyncBackend)?
    public var filesPlace: String?
    /// Every book this device reads now. The head names only `Head.maxCurrent` of them; nil when not known, and
    /// then a head of that many may have been cut.
    public var current: Set<UUID>?
    /// Whether this device holds the bytes of a hash now, checked by hashing its local copy. With the files only
    /// on the devices, a pinned copy in the library goes only on its word and another device's; nil keeps every
    /// such copy.
    public var holdsHere: (@Sendable (String) async -> Bool)?
    /// The library was migrated from format 1 in this folder (`LibraryInfo.fromFormat1`): only then are the folders
    /// of format 1 its own to sweep. A folder the user picked may hold files of their own under those names.
    public var legacySweep: Bool

    public init(mode: FilesPlace, files: (any SyncBackend)? = nil, filesPlace: String? = nil, current: Set<UUID>? = nil,
                holdsHere: (@Sendable (String) async -> Bool)? = nil, legacySweep: Bool = false) {
        self.mode = mode
        self.files = files
        self.filesPlace = filesPlace
        self.current = current
        self.holdsHere = holdsHere
        self.legacySweep = legacySweep
    }
}

public struct JanitorReport: Sendable, Hashable {
    /// Whether this device was the janitor and the round ran.
    public var ran = false
    /// Files deleted, as "lib:<path>" or "<files place>:<path>".
    public var removed: [String] = []
    /// The `x` records cleared for deleted copies.
    public var ops: [Op] = []
}

/// A file the janitor listed in a store.
struct JanitorEntry: Sendable, Hashable {
    /// "lib" or the files backend's place.
    var key: String
    var path: String
    var place: String
    var sha: String
    var ext: String
    var size: Int64
    var cover: Bool

    var id: String { "\(key)|\(path)" }
}

/// What the registers refer to, for the janitor.
struct BlobReferences: Sendable {
    /// Hashes of the files and covers of books that are not gone for good.
    var shas: Set<String> = []
    /// Sizes of files still named by their format 1 name: a blob of such a size may be one of them, moved by a
    /// device whose new name never reached the library.
    var legacySizes: Set<Int64> = []
    /// Whether any file or cover is still named by its format 1 name.
    var legacyLeft = false
}

extension ReplicaState {
    /// The blobs and covers the registers refer to. A file or book removed for good no longer refers to its bytes
    /// once that removal is stable; one whose book is not known yet still does. A book made gone (by an older build
    /// after 30 days, say) still refers to its bytes while a longer Recently Deleted time could keep it: until its
    /// gone date plus the longest retention past 30 days and a week's grace.
    func blobReferences(now: Date = .distantFuture, retention: TrashRetention = .standard, stable: (Reg) -> Bool) -> BlobReferences {
        var out = BlobReferences()
        let index = Index(self)
        let longer = Double(max(0, retention.longest - TrashRetention.ungatedLimit)) * 24 * 3600 + DeletedBook.grace
        func goneForGood(_ b: UUID) -> Bool {
            guard let life = index.life[b], life.s == .gone, let r = index.lifeReg[b] else { return false }
            if retention.longest > TrashRetention.ungatedLimit, now < life.at.addingTimeInterval(longer) { return false }
            return stable(r)
        }
        for (k, r) in regs {
            switch SyncKey.parse(k) {
            case .file(let f, "blob"):
                guard let h = r.v["h"]?.string else { continue }
                if let bookReg = regs[SyncKey.fileBook(f)] {
                    if bookReg.v.isNull {
                        if stable(bookReg) { continue }
                    } else if let b = bookReg.v.string.flatMap(UUID.init(uuidString:)), goneForGood(resolve(b, index)) {
                        continue
                    }
                }
                if BlobName.isSHA(h) {
                    out.shas.insert(h)
                } else if Projection.unlegacy(h) != nil {
                    out.legacyLeft = true
                    if case .int(let b)? = r.v["b"] { out.legacySizes.insert(b) }
                }
            case .book(let b, "cov"):
                guard let h = r.v["h"]?.string, !goneForGood(b) else { continue }
                if BlobName.isSHA(h) { out.shas.insert(h) } else if Projection.unlegacy(h) != nil { out.legacyLeft = true }
            default:
                continue
            }
        }
        return out
    }

    /// The hashes of the files of `books`, after merges.
    func fileHashes(of books: some Sequence<UUID>) -> Set<String> {
        let index = Index(self)
        let wanted = Set(books.map { resolve($0, index) })
        var out: Set<String> = []
        for (f, b) in index.fileBook where wanted.contains(resolve(b, index)) {
            if let h = value(SyncKey.blob(f))?["h"]?.string { out.insert(h) }
        }
        return out
    }
}

extension SyncReplica {
    /// Whether this device is the janitor of the store at `place`: the smallest id among devices heard from within
    /// 14 days that reach it and delete by this build's rules. Every device works it out the same way. The app
    /// version says nothing here: builds of one version differ, and the marketing version is not the sync format.
    func isJanitor(of place: String, _ now: Date) -> Bool {
        var pool: [Dev] = [me]
        for (dev, head) in devices where now.timeIntervalSince(lastHeard(dev) ?? head.at) <= env.snapshots.janitorActive {
            if !head.migrating, head.reach.contains(place), head.rules >= Head.janitorRules { pool.append(dev) }
        }
        return pool.min() == me
    }

    /// Whether a device heard from within 14 days deletes by older rules than this build's (a build that does not
    /// say, or says less). Then this device deletes nothing: what the older rules would keep or let go is not known
    /// here, and such a device cannot be told to stop. It still counts itself the janitor; every device must update.
    func olderJanitorRulesActive(_ now: Date) -> Bool {
        devices.contains { dev, head in
            dev != me && head.rules < Head.janitorRules && now.timeIntervalSince(lastHeard(dev) ?? head.at) <= env.snapshots.janitorActive
        }
    }

    /// The blobs that current books and requests pin: the files of every book a device heard from lately reads now,
    /// and every blob a device asks for. `current` is this device's whole list, when known.
    func pinned(_ now: Date, current: Set<UUID>? = nil) -> Set<String> {
        var books = Set(announcements.cur).union(current ?? [])
        var out = Set(announcements.want.map(\.h))
        for (dev, head) in devices {
            let age = now.timeIntervalSince(lastHeard(dev) ?? head.at)
            if age <= env.snapshots.currentFor { books.formUnion(head.cur) }
            if age <= env.snapshots.wantFor { out.formUnion(head.want.map(\.h)) }
        }
        return out.union(replica.state.fileHashes(of: books))
    }

    /// Whether a list of current books the janitor sees may have been cut at `Head.maxCurrent`: another device heard
    /// from lately names that many, or this device does and its whole list is not known. Then no pin is let go.
    func pinsMayBeCut(_ now: Date, current: Set<UUID>?) -> Bool {
        if current == nil, announcements.cur.count >= Head.maxCurrent { return true }
        return devices.contains { dev, head in
            dev != me && head.cur.count >= Head.maxCurrent && now.timeIntervalSince(lastHeard(dev) ?? head.at) <= env.snapshots.currentFor
        }
    }

    func references(_ now: Date) -> BlobReferences {
        let policy = CompactionPolicy(now: now, active: activeViews(now), tombstoneAge: env.snapshots.tombstoneAge)
        let state = replica.state
        return state.blobReferences(now: now, retention: TrashRetention.read(from: state)) { state.isStable($0.dot, in: policy) }
    }

    /// One round of the janitor, when it is due and this device is the janitor.
    @discardableResult
    public func runJanitor(_ stores: JanitorStores, force: Bool = false) async throws -> JanitorReport {
        var report = JanitorReport()
        guard firstPassDone, !restoredCopy else { return report }
        let now = env.now()
        if !force, let last = upkeep.janitorLast, abs(now.timeIntervalSince(last)) < env.snapshots.janitorEvery { return report }
        guard isJanitor(of: BlobName.library, now), !olderJanitorRulesActive(now) else { return report }
        // A complete view, from a pull a moment ago or one now.
        if !lastPullComplete || lastPullAt.map({ abs(now.timeIntervalSince($0)) > 60 }) ?? true { try await pull() }
        guard lastPullComplete else { return report }
        report.ran = true

        var targets: [(key: String, store: any SyncBackend, place: String)] = [("lib", library, BlobName.library)]
        if let files = stores.files, let place = stores.filesPlace, stores.mode != .library, isJanitor(of: place, now) {
            targets.append((place, files, place))
        }
        var backends: [String: any SyncBackend] = [:]
        var listed: [JanitorEntry] = []
        var seen: Set<String> = []
        var reachable: Set<String> = []
        for target in targets {
            do {
                for (path, item) in try await listShards(target.store, "blobs") {
                    guard let (sha, ext) = BlobName.parse(item.name) else { continue }
                    listed.append(JanitorEntry(key: target.key, path: path, place: target.place, sha: sha, ext: ext, size: Int64(item.size), cover: false))
                }
                if target.key == "lib" {
                    for (path, item) in try await listShards(library, "covers") {
                        guard let (sha, ext) = BlobName.parse(item.name), ext == "jpg" else { continue }
                        listed.append(JanitorEntry(key: target.key, path: path, place: target.place, sha: sha, ext: ext, size: Int64(item.size), cover: true))
                    }
                }
                // Staging files of a files store are swept only once the store is known to be ours (below).
                if target.key == "lib" { try await sweepStaging(target.store, key: target.key, now, &report, seen: &seen) }
                reachable.insert(target.key)
                backends[target.key] = target.store
            } catch let error as SyncError where error == .unreachable && target.key != "lib" {
                continue
            }
        }
        seen.formUnion(listed.map(\.id))

        var refs = references(now)
        // A files store (a server folder) is cleaned only when its owner marker names this library; one without a
        // marker gets it when nothing in it belongs to another library. Another library's folder, or a folder with
        // files of unknown origin, is left as it is.
        for key in reachable where key != "lib" {
            guard let store = backends[key] else { continue }
            if try await ownsStore(store, blobs: listed.filter { $0.key == key }.map(\.sha), refs: refs, now: now) {
                try await sweepStaging(store, key: key, now, &report, seen: &seen)
            } else {
                backends[key] = nil
                listed.removeAll { $0.key == key }
            }
        }
        var doomed = try await janitorCandidates(listed, refs, pinned(now, current: stores.current), stores, now)
        if !doomed.isEmpty, lastPullAt.map({ abs(env.now().timeIntervalSince($0)) > 60 }) ?? true {
            // The listing took a while: the heads are read again, and only what is still unneeded goes.
            try await pull()
            guard lastPullComplete else { return report }
            refs = references(now)
            let again = Set(try await janitorCandidates(listed, refs, pinned(now, current: stores.current), stores, now).map(\.id))
            doomed = doomed.filter { again.contains($0.id) }
        }
        doomed = doomed.filter { backends[$0.key] != nil }
        // The records of the copies go first, into the journal: a round cut short after a delete never leaves a
        // record of a copy that is gone, only a copy without a record, which an upload records again.
        var clears: [(key: String, value: JSONValue)] = []
        for entry in doomed {
            let key = SyncKey.stored(entry.sha, entry.place)
            if !entry.cover, let r = replica.state.regs[key], !r.v.isNull, !clears.contains(where: { $0.key == key }) { clears.append((key, .null)) }
        }
        if !clears.isEmpty { report.ops = try record(clears) }
        for entry in doomed {
            guard let store = backends[entry.key] else { continue }
            try await store.remove(entry.path)
            report.removed.append("\(entry.key):\(entry.path)")
            upkeep.unreferenced[entry.id] = nil
            upkeep.pinIdle[entry.id] = nil
            verified.remove("\(entry.place)|\(entry.sha)")
        }
        // What is known stays bounded: files listed this round in stores that could be read.
        let listedHere = seen, readable = reachable
        let keep: @Sendable (String) -> Bool = { id in listedHere.contains(id) || !readable.contains(String(id.prefix { $0 != "|" })) }
        upkeep.unreferenced = upkeep.unreferenced.filter { keep($0.key) }
        upkeep.pinIdle = upkeep.pinIdle.filter { keep($0.key) }

        // Copies still in place after this round: what a book file of format 1 may be checked against.
        let gone = Set(report.removed)
        let inPlace = listed.filter { !$0.cover && backends[$0.key] != nil && !gone.contains("\($0.key):\($0.path)") }
        try await sweepLegacy(refs, stores, now, &report, blobs: inPlace, stores: backends)
        upkeep.janitorLast = now
        try save()
        if !clears.isEmpty { try await push() }
        return report
    }

    /// Whether a files store is this library's own, by its owner marker `jrl-store.json`. A store without one is
    /// claimed (the marker written) when its `blobs/` is empty or every blob in it is one this library names.
    func ownsStore(_ store: any SyncBackend, blobs: [String], refs: BlobReferences, now: Date) async throws -> Bool {
        guard let library = libraryID else { return false }
        if try await store.stat(StoreMarker.path) != nil {
            guard let data = try? await store.read(StoreMarker.path), let marker = StoreMarker(data: data) else { return false }
            return marker.library == library
        }
        guard blobs.allSatisfy(refs.shas.contains) else { return false }
        let marker = StoreMarker(library: library, instance: UUID().uuidString.lowercased(), created: now)
        guard try await store.write(marker.data, to: StoreMarker.path, mode: .createOnly) else {
            // Another device wrote one a moment ago.
            return (try? await store.read(StoreMarker.path)).flatMap(StoreMarker.init(data:))?.library == library
        }
        return true
    }

    /// What the janitor may delete of what it listed, by what it has itself seen of each file: a blob or cover
    /// nothing refers to, seen so for 14 days and not as large as a file still named by format 1; and in the
    /// library while the files live elsewhere, a pinned blob no current book or request named for 7 days that has a
    /// copy elsewhere, while no list of current books may have been cut.
    func janitorCandidates(_ listed: [JanitorEntry], _ refs: BlobReferences, _ pins: Set<String>, _ stores: JanitorStores,
                           _ now: Date) async throws -> [JanitorEntry] {
        var out: [JanitorEntry] = []
        let cut = pinsMayBeCut(now, current: stores.current)
        for entry in listed {
            let id = entry.id
            if pins.contains(entry.sha) && !entry.cover {
                upkeep.unreferenced[id] = nil
                upkeep.pinIdle[id] = nil
                continue
            }
            if refs.shas.contains(entry.sha) {
                upkeep.unreferenced[id] = nil
                // With the files only on the devices, no device's word is confirmed enough yet (holders and the
                // release protocol come later): a referenced library copy stays.
                guard !entry.cover, entry.key == "lib", stores.mode != .library, stores.mode != .devices, !cut else {
                    upkeep.pinIdle[id] = nil
                    continue
                }
                let idle = upkeep.pinIdle[id] ?? now
                upkeep.pinIdle[id] = idle
                guard now.timeIntervalSince(idle) >= env.snapshots.pinGrace,
                      try await durableElsewhere(entry.sha, ext: entry.ext, stores) else { continue }
                out.append(entry)
                continue
            }
            upkeep.pinIdle[id] = nil
            // A blob as large as a file still named by format 1 may be that file, moved by a device whose new name
            // never arrived.
            if !entry.cover, refs.legacySizes.contains(entry.size) { continue }
            let first = upkeep.unreferenced[id] ?? now
            upkeep.unreferenced[id] = first
            if now.timeIntervalSince(first) >= env.snapshots.unreferencedGrace { out.append(entry) }
        }
        return out
    }

    /// Whether a pinned blob has a durable copy elsewhere, so that the pin can be released.
    func durableElsewhere(_ sha: String, ext: String, _ stores: JanitorStores) async throws -> Bool {
        switch stores.mode {
        case .library:
            return false
        case .devices:
            guard let holdsHere = stores.holdsHere else { return false }
            let now = env.now()
            var listed = false
            for (dev, head) in devices where dev != me && now.timeIntervalSince(lastHeard(dev) ?? head.at) <= env.snapshots.janitorActive {
                if let presence = try? await presence(of: dev), presence.holds(sha) {
                    listed = true
                    break
                }
            }
            guard listed else { return false }
            return await holdsHere(sha)
        case .smb, .webdav:
            guard let files = stores.files, let place = stores.filesPlace,
                  let copy = StoredCopy(json: replica.state.value(SyncKey.stored(sha, place))),
                  let item = try await files.stat(BlobName.blob(sha, ext: ext)), BlobStore.whole(item, size: copy.b) else { return false }
            verified.insert("\(place)|\(sha)")
            return true
        }
    }

    /// The files in the shards of `folder` (`blobs`, `covers`): one listing of the folder and one of each shard.
    func listShards(_ store: any SyncBackend, _ folder: String) async throws -> [(path: String, item: RemoteItem)] {
        var out: [(path: String, item: RemoteItem)] = []
        for shard in try await store.list(folder) where shard.isFolder && shard.name.count == 2 {
            for item in try await store.list("\(folder)/\(shard.name)") where !item.isFolder && !item.name.hasPrefix(".") {
                out.append(("\(folder)/\(shard.name)/\(item.name)", item))
            }
        }
        return out
    }

    /// Staging files: this device's own go now (no upload runs while the janitor does), another device's once the
    /// janitor has seen them for a day.
    func sweepStaging(_ store: any SyncBackend, key: String, _ now: Date, _ report: inout JanitorReport, seen: inout Set<String>) async throws {
        for folder in try await store.list("tmp") where folder.isFolder {
            for item in try await store.list("tmp/\(folder.name)") where !item.isFolder {
                let path = "tmp/\(folder.name)/\(item.name)"
                let id = "\(key)|\(path)"
                seen.insert(id)
                let first = upkeep.tmpSeen[id] ?? now
                upkeep.tmpSeen[id] = first
                guard folder.name == me.text || now.timeIntervalSince(first) >= env.snapshots.stagingGrace else { continue }
                try await store.remove(path)
                upkeep.tmpSeen[id] = nil
                report.removed.append("\(key):\(path)")
            }
        }
        upkeep.tmpSeen = upkeep.tmpSeen.filter { !$0.key.hasPrefix("\(key)|") || seen.contains($0.key) }
    }

    /// Removes the folders and files of format 1 once nothing refers to them any more.
    func sweepLegacy(_ refs: BlobReferences, _ stores: JanitorStores, _ now: Date, _ report: inout JanitorReport,
                     blobs: [JanitorEntry] = [], stores backends: [String: any SyncBackend] = [:]) async throws {
        let migrating = lastHead?.migrating == true || devices.values.contains { $0.migrating || $0.fmt < 2 }
        guard stores.legacySweep, !refs.legacyLeft, !migrating else {
            upkeep.legacyClean = nil
            return
        }
        let since = upkeep.legacyClean ?? now
        upkeep.legacyClean = since
        guard now.timeIntervalSince(since) >= env.snapshots.legacyGrace else { return }
        for folder in ["books", "stats"] {
            guard let items = try? await library.list(folder) else { continue }
            for item in items where !item.isFolder && Self.isLegacyName(item.name, in: folder) {
                try await library.remove("\(folder)/\(item.name)")
                report.removed.append("lib:\(folder)/\(item.name)")
            }
        }
        for item in try await library.list("covers") where !item.isFolder && Self.isLegacyName(item.name, in: "covers") {
            try await library.remove("covers/\(item.name)")
            report.removed.append("lib:covers/\(item.name)")
        }
        if try await library.stat("settings.json") != nil, let data = try? await library.read("settings.json"),
           (try? SyncCoding.decode(SettingsRecord.self, from: data)) != nil {
            try await library.remove("settings.json")
            report.removed.append("lib:settings.json")
        }
        for (key, store) in backends.sorted(by: { $0.key < $1.key }) {
            try await sweepLegacyBookFiles(store, key: key, blobs: blobs, refs: refs, &report)
        }
    }

    /// The book files format 1 left in `files/` and `current/` of a store go only where a verified copy is in place:
    /// a blob in one of this library's stores that a book (live or in Recently Deleted) names, as large as the file,
    /// and whose sha the file's own bytes hash to, read now. A file with no such copy, or one that cannot be read,
    /// stays: it may be the only copy of a book.
    func sweepLegacyBookFiles(_ store: any SyncBackend, key: String, blobs: [JanitorEntry], refs: BlobReferences,
                              _ report: inout JanitorReport) async throws {
        let named = blobs.filter { refs.shas.contains($0.sha) }
        guard !named.isEmpty else { return }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("jrl-legacy-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        for folder in ["files", "current"] {
            let items: [RemoteItem]
            do { items = try await store.list(folder) } catch SyncError.notFound { continue }
            for item in items where !item.isFolder && !item.name.hasPrefix(".") && item.size > 0 {
                let sameSize = named.filter { $0.size == Int64(item.size) }
                guard !sameSize.isEmpty else { continue }
                let path = "\(folder)/\(item.name)"
                let local = scratch.appendingPathComponent(UUID().uuidString)
                guard (try? await store.download(path, to: local, progress: nil)) != nil,
                      let sha = try? SHA256Hex.of(fileAt: local).sha else { continue }
                try? FileManager.default.removeItem(at: local)
                guard sameSize.contains(where: { $0.sha == sha }) else { continue }
                try await store.remove(path)
                report.removed.append("\(key):\(path)")
            }
        }
    }

    /// Whether a file in a folder of format 1 has a name format 1 gives: a book map `<uuid>.json`, a device's
    /// statistics `<name>.json`, a cover `<uuid>.jpg` or `<uuid>-<tag>.jpg`.
    static func isLegacyName(_ name: String, in folder: String) -> Bool {
        switch folder {
        case "books": return name.hasSuffix(".json") && UUID(uuidString: String(name.dropLast(5))) != nil
        case "stats": return name.hasSuffix(".json") && !name.hasPrefix(".")
        case "covers": return name.hasSuffix(".jpg") && name.count >= 40 && UUID(uuidString: String(name.prefix(36))) != nil
        default: return false
        }
    }
}

/// `jrl-store.json` at the root of a files store: the library whose book files it holds. The janitor deletes nothing
/// in a store without this library's marker. Old builds do not read it.
struct StoreMarker: Sendable, Hashable {
    static let path = "jrl-store.json"
    var library: UUID
    var instance: String
    var created: Date

    var data: Data {
        JSONValue.object(["library": .string(library.uuidString), "instance": .string(instance), "created": .date(created)]).canonicalData
    }

    init(library: UUID, instance: String, created: Date) {
        self.library = library
        self.instance = instance
        self.created = created
    }

    init?(data: Data) {
        guard let json = try? JSONValue(parsing: data), let text = json["library"]?.string, let library = UUID(uuidString: text) else { return nil }
        self.library = library
        instance = json["instance"]?.string ?? ""
        created = (json["created"]).flatMap { value -> Date? in
            if case .int(let ms) = value { return Date(timeIntervalSince1970: Double(ms) / 1000) }
            return nil
        } ?? .distantPast
    }
}
