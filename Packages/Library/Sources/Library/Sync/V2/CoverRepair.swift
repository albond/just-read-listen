import Foundation
import ReaderCore

// The cover repair index: every cover the library names, for a book on the shelf or in Recently
// Deleted, is put in every store that keeps covers and lacks it, by any device that holds its bytes. A cover that
// is in iCloud Drive but not in CloudKit goes up to CloudKit too, so a device with iCloud Drive off for the app
// still gets it. What each store is known to hold is remembered, so a cover is looked for there once; each sync
// looks for at most `coverRepairPerSync` covers a store, the books being read first.

/// One store that keeps covers: whether it holds one, and putting one there.
struct CoverStore: Sendable {
    enum Holding: Sendable { case stored, pending, missing }

    /// A stable name of the store, for the repair index.
    let id: String
    let holding: @Sendable (_ path: String) async throws -> Holding
    /// Puts a cover there; true once the store holds it.
    let put: @Sendable (_ data: Data, _ path: String) async throws -> Bool
}

extension CoverStore {
    /// The stores of a backend that keep covers: CloudKit and the folder beside it each count on their own.
    static func of(_ backend: any SyncBackend, me: Dev) -> [CoverStore] {
        guard let cloudKit = backend as? CloudKitLibraryBackend else { return [plain(backend, me: me, id: "lib")] }
        var out: [CoverStore] = []
        if let folder = cloudKit.folder { out.append(plain(folder, me: me, id: "drive")) }
        if cloudKit.folder == nil || cloudKit.coverAssets {
            let cloud = cloudKit.cloud
            out.append(CoverStore(id: "ck", holding: { path in
                if await cloud.storedItem(path) != nil { return .stored }
                return await cloud.item(path) != nil ? .pending : .missing
            }, put: { data, path in
                guard await cloud.canHold(path) else { return false }
                try await cloud.put(data, at: path, mode: .replace)
                return await cloud.storedItem(path) != nil
            }))
        }
        return out
    }

    private static func plain(_ backend: any SyncBackend, me: Dev, id: String) -> CoverStore {
        let blobs = BlobStore(backend: backend, me: me)
        return CoverStore(id: id + "|" + (backend.address ?? ""), holding: { path in
            guard let item = try await backend.stat(path) else { return .missing }
            return item.uploaded ? .stored : .pending
        }, put: { data, path in
            try await blobs.putWithOutcome(.data(data), at: path, size: Int64(data.count)).stored
        })
    }
}

extension SyncEngine {
    /// Puts the covers the library names into every store that lacks them, from the bytes this device holds. A
    /// cover that cannot go up now stops nothing else: it is looked for again by the next sync.
    func repairCovers(_ backend: any SyncBackend, state: ReplicaState, session: EngineSession, report: inout SyncReport) async throws {
        let stores = CoverStore.of(backend, me: await session.replica.me)
        guard !stores.isEmpty else { return }
        // Forget the index of stores no longer in use.
        let ids = Set(stores.map(\.id))
        session.memory.coverIndex = session.memory.coverIndex.filter { ids.contains($0.key) }

        // The covers the library names, for books live or in Recently Deleted.
        var named: Set<String> = []
        for (key, reg) in state.regs {
            guard case .book(let b, "cov")? = SyncKey.parse(key), let sha = reg.v["h"]?.string, BlobName.isSHA(sha),
                  let life = state.life(b), life.s == .live || life.s == .trash else { continue }
            named.insert(sha)
        }
        guard !named.isEmpty else { return }

        // The covers held here, by hash, the books being read first (status order, then the most recently read).
        let hashes = session.hashes
        let shelf = booksInSyncOrder(state: state)
        var held: [(sha: String, name: String, folder: URL)] = []
        var seen: Set<String> = []
        let coversFolder = store.coversFolder
        for book in shelf {
            guard let name = book.coverName, let sha = hashes.cover(name), named.contains(sha), seen.insert(sha).inserted else { continue }
            held.append((sha, name, coversFolder))
        }
        for entry in store.recentlyDeleted {
            guard let name = entry.book.coverName, let sha = hashes.cover(name), named.contains(sha), !seen.contains(sha),
                  let large = store.deletedCoverURL(of: entry, size: .large) else { continue }
            seen.insert(sha)
            held.append((sha, name, large.deletingLastPathComponent()))
        }

        let limit = max(0, coverRepairPerSync)
        for coverStore in stores {
            let known = session.memory.coverIndex[coverStore.id] ?? []
            let due = Array(held.filter { !known.contains($0.sha) }.prefix(limit))
            guard !due.isEmpty else { continue }
            let results = try await Self.concurrently(due, limit: 4) { item -> (String, Bool, Bool) in
                let path = BlobName.cover(item.sha)
                do {
                    switch try await coverStore.holding(path) {
                    case .stored: return (item.sha, true, false)
                    case .pending: return (item.sha, false, false)
                    case .missing: break
                    }
                    // Only bytes that are this very cover go up.
                    guard let data = LibraryStore.syncedCoverData(named: item.name, in: item.folder), BlobHash.of(data) == item.sha else {
                        return (item.sha, false, false)
                    }
                    let stored = try await coverStore.put(data, path)
                    return (item.sha, stored, true)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    return (item.sha, false, false)
                }
            }
            for (sha, stored, sent) in results {
                if stored { session.memory.coverIndex[coverStore.id, default: []].insert(sha) }
                if sent { report.coversUp += 1 }
            }
        }
    }
}

// The cover level: today's covers, kept at 1200 px, are re-encoded once to the canonical 600 px on
// the janitor device. The re-encoded `cov` carries `from`, the hash of the cover it replaces, and a device takes it
// only where its own cover is that one: a device holding the sharper cover keeps showing it, and a cover changed
// meanwhile on any device wins over the re-encode. Covers the reader chose or made are never re-encoded.

extension SyncReplica {
    /// Whether this build and every device heard from within 14 days announce at least `level`. Nothing is known of
    /// the other devices before the first full pass, so the answer is no until then. Levels that bring new keys
    /// (`Head.keyLevels`) also wait for every known device below `Head.unknownKeysLevel`, however long ago it was
    /// heard from: such a build rejects a whole head holding a key it does not know, so it would stop taking anything
    /// from this device once it comes back. "Forget device" releases it.
    func everyHeardReads(_ level: Int, _ now: Date) -> Bool {
        guard Head.readerLevel >= level, firstPassDone else { return false }
        return devicesBelow(level, now).isEmpty
    }

    /// The other devices that hold back what needs `level` (`everyHeardReads`), with their heads.
    func devicesBelow(_ level: Int, _ now: Date) -> [(dev: Dev, head: Head)] {
        let newKeys = Head.keyLevels.contains(level)
        return devices.filter { dev, head in
            guard dev != me, head.rv < level else { return false }
            if newKeys, head.rv < Head.unknownKeysLevel {
                // A forgotten device counts again only once it publishes past what was forgotten of it.
                let forgotten = state.regs[SyncKey.forgot(dev)].flatMap { ForgottenDevice(json: $0.v) }
                if forgotten.map({ head.seq > $0.seq }) ?? true { return true }
            }
            return now.timeIntervalSince(lastHeard(dev) ?? head.at) <= env.snapshots.janitorActive
        }
        .map { (dev: $0.key, head: $0.value) }
        .sorted { $0.dev < $1.dev }
    }
}

extension SyncEngine {
    /// Makes the canonical bytes of covers the library names as they are here, larger than the canonical size, up
    /// to `coverReencodePerSync`, the books being read first. The cover file here stays and stays shown; the
    /// canonical bytes are written next to it, so the cover's hash becomes theirs and its `cov` goes out like a
    /// changed cover (uploaded and confirmed first), with `from`. Returns how many were re-encoded.
    func reencodeCovers(state: ReplicaState, session: EngineSession) async -> Int {
        struct Job: Sendable {
            /// Every book naming this cover file here.
            var ids: [UUID]
            var name: String
            var from: String
            /// The op naming the cover, by book.
            var dots: [UUID: String]
            var large: URL
        }
        let folder = store.coversFolder
        var jobs: [Job] = []
        var jobOfName: [String: Int] = [:]
        // A cover a book's reader chose or made is never re-encoded, whichever book names it.
        let chosen = Set(store.books.filter { $0.coverSource == .user || $0.coverSource == .playground }.compactMap(\.coverName))
        for book in booksInSyncOrder(state: state) {
            guard let name = book.coverName, !chosen.contains(name), session.memory.coverFrom[book.id] == nil,
                  let from = session.hashes.cover(name), BlobName.isSHA(from),
                  let register = state.regs[SyncKey.cover(book.id)], register.v["h"]?.string == from else { continue }
            let dot = EngineMemory.dotText(register.dot)
            if let index = jobOfName[name] {
                if jobs[index].from == from {
                    jobs[index].ids.append(book.id)
                    jobs[index].dots[book.id] = dot
                }
                continue
            }
            guard jobs.count < max(0, coverReencodePerSync) else { continue }
            let large = folder.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: large.path),
                  !FileManager.default.fileExists(atPath: LibraryStore.coverURL(.canonical, ofCover: large).path) else { continue }
            jobOfName[name] = jobs.count
            jobs.append(Job(ids: [book.id], name: name, from: from, dots: [book.id: dot], large: large))
        }
        guard !jobs.isEmpty else { return 0 }
        let results = (try? await Self.concurrently(jobs, limit: 2) { job -> (Job, String?, String?) in
            // Only the very bytes the library names are re-encoded.
            guard let data = try? Data(contentsOf: job.large), BlobHash.of(data) == job.from else { return (job, nil, nil) }
            let canonical = LibraryStore.coverURL(.canonical, ofCover: job.large)
            guard let side = LibraryStore.longestSide(data), side > CoverSize.canonical.pixels else {
                // Small enough as it is: the cover is its own canonical copy (a link to the same file), and is not
                // looked at again.
                if (try? FileManager.default.linkItem(at: job.large, to: canonical)) == nil { try? data.write(to: canonical, options: .atomic) }
                return (job, nil, nil)
            }
            guard let bytes = LibraryStore.thumbnail(data, size: .canonical), (try? bytes.write(to: canonical, options: .atomic)) != nil
            else { return (job, nil, nil) }
            return (job, BlobHash.of(bytes), ThumbHash.of(imageData: bytes))
        }) ?? []
        var count = 0
        for (job, sha, thumb) in results {
            guard let sha, sha != job.from else { continue }
            session.memory.coverHashes[job.name] = sha
            for id in job.ids {
                session.memory.coverFrom[id] = EngineMemory.CoverFrom(name: job.name, from: job.from, dot: job.dots[id] ?? "")
                // Compared with the library again, though the book itself did not change.
                session.memory.rehashed.insert(id)
                if let thumb, store.book(id)?.coverThumb == nil { store.noteCoverThumb(thumb, for: id) }
            }
            count += 1
        }
        return count
    }

    /// Adds `from` to the `cov` ops of covers re-encoded here, when the book still names the re-encoded cover; a
    /// re-encode whose book has another cover by now is dropped. Returns the books whose re-encode goes now.
    func markReencodes(_ edits: inout [(key: String, value: JSONValue)], shelf: [UUID: Book], session: EngineSession) -> Set<UUID> {
        guard !session.memory.coverFrom.isEmpty else { return [] }
        var sent: Set<UUID> = []
        for (id, note) in session.memory.coverFrom where shelf[id]?.coverName != note.name {
            session.memory.coverFrom[id] = nil
        }
        for index in edits.indices {
            guard case .book(let b, "cov") = SyncKey.parse(edits[index].key), let note = session.memory.coverFrom[b],
                  case .object(var value) = edits[index].value, let sha = value["h"]?.string,
                  sha == session.hashes.cover(note.name), sha != note.from else { continue }
            value["from"] = .string(note.from)
            value["fd"] = .string(note.dot)
            edits[index].value = .object(value)
            sent.insert(b)
        }
        return sent
    }

    /// After the ops of this device's changes are recorded: a re-encode sent is done with, and a cover changed here
    /// remembers the op it replaced, so a re-encode of that op's cover, made meanwhile elsewhere, loses to it.
    func noteCoverChanges(_ edits: [(key: String, value: JSONValue)], before: ReplicaState, reencodes: Set<UUID>,
                          session: EngineSession) {
        for id in reencodes { session.memory.coverFrom[id] = nil }
        for edit in edits {
            guard case .book(let b, "cov") = SyncKey.parse(edit.key), !reencodes.contains(b) else { continue }
            if let old = before.regs[edit.key], old.v["h"]?.string != edit.value["h"]?.string {
                session.memory.coverReplaced[b] = EngineMemory.dotText(old.dot)
            }
        }
    }

    /// How a book takes a `cov` that came with `from`. Nil when it does not carry one, or when the book simply
    /// takes it.
    enum ReencodeTake {
        /// This device holds the cover the re-encode came from: it keeps its file, now known by the new hash.
        case keepSharper(name: String)
        /// This device changed the cover after the one the re-encode came from: its own stays, and is sent again.
        case keepMine
    }

    func reencodeTake(_ id: UUID, register: Reg?, local: Book?, me: Dev, session: EngineSession) -> ReencodeTake? {
        guard let register, case .object(let value) = register.v else { return nil }
        guard let from = value["from"]?.string else {
            // A later change of the cover by another device: this device's own change is no longer the newest.
            if register.d != me { session.memory.coverReplaced[id] = nil }
            return nil
        }
        guard register.d != me, let local else { return nil }
        // The re-encode replaced the very op this device's own change replaced: the two were made side by side.
        if let replaced = value["fd"]?.string, session.memory.coverReplaced[id] == replaced { return .keepMine }
        if let name = local.coverName, session.hashes.cover(name) == from,
           FileManager.default.fileExists(atPath: store.coversFolder.appendingPathComponent(name).path) {
            return .keepSharper(name: name)
        }
        return nil
    }

    /// The covers the books on the shelf name and how many of them are here.
    func countCovers(_ report: inout SyncReport) {
        let folder = store.coversFolder
        let names = Set(store.books.compactMap(\.coverName))
        report.coversNamed = names.count
        report.coversHere = names.filter { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }.count
    }
}
