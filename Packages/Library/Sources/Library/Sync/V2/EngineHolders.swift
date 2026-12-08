import Foundation
import ReaderCore

// Holders and requests in `SyncEngine`: a device that holds a file answers a
// release intent for it (hold, hash again, keep, acknowledge); the releaser lets a store copy go only once a device is
// confirmed now, looked at on every sync; this device lets its own copy go only by the inverse rule; and what the
// app shows about a book whose file is elsewhere, or about the books other devices ask this one for.

/// A book another device asks this device for (the holder's banner).
public struct AskedBook: Sendable, Hashable, Identifiable {
    public var book: Book.ID
    public var device: String
    public var deviceName: String
    public var kind: String
    /// The size of the book's files.
    public var bytes: Int64
    /// The reader there is waiting for it.
    public var userAsked: Bool
    /// Why this device has not sent it yet; nil while nothing holds it back.
    public var held: HoldReason?
    /// The hashes of the book's files, for "Send now".
    public var shas: [String]

    public var id: String { "\(device)|\(book.uuidString)" }
}

extension ReplicaState {
    /// The open release intents, by key.
    func releaseIntents() -> [(key: String, sha: String, place: String, intent: ReleaseIntent)] {
        var out: [(key: String, sha: String, place: String, intent: ReleaseIntent)] = []
        for (k, r) in regs where k.hasPrefix("rel.") {
            guard case .release(let sha, let place)? = SyncKey.parse(k), let intent = ReleaseIntent(json: r.v) else { continue }
            out.append((k, sha, place, intent))
        }
        return out.sorted { $0.key < $1.key }
    }

    /// The hashes of the files of books in Recently Deleted (T): their store copies stay.
    func trashedHashes() -> Set<String> {
        let index = Index(self)
        let trashed = index.life.filter { $0.value.s == .trash }.map(\.key)
        return fileHashes(of: trashed)
    }
}

extension SyncEngine {
    // MARK: Answering release intents

    /// Answers the open release intents for files this device holds, in this order: a
    /// custody hold written to disk, the file hashed again, its backup exclusion cleared, then the answer. A crash
    /// before the answer leaves only a hold. A hold goes when its intent is cleared or replaced. Returns the hashes
    /// this device keeps and whether its answers changed.
    func answerReleases(_ session: EngineSession) async -> (keep: Set<String>, changed: Bool) {
        let replica = session.replica
        let state = await replica.state
        let me = await replica.me
        // A restored copy has not taken its new id yet: it answers nothing (it may be a device wiped since).
        let unable = await replica.restoredCopy || (state.forgottenDevices[me] != nil)
        var local: [String: URL] = [:]
        for book in store.books {
            for file in book.files where session.localFiles.contains(file.storedName) {
                if let sha = session.memory.hashes[file.id] { local[sha] = store.fileURL(file) }
            }
        }
        let intents = state.releaseIntents()
        let open = Set(intents.map(\.intent.id))
        var holds = session.holds
        var changed = false
        for (id, held) in holds.held where !open.contains(id) || local[held.sha] == nil {
            holds.held[id] = nil
            changed = true
        }
        if !unable {
            for item in intents {
                guard let url = local[item.sha], holds.held[item.intent.id]?.v == nil else { continue }
                // (a) The hold first, on disk.
                holds.held[item.intent.id] = CustodyHolds.Held(sha: item.sha, v: nil)
                session.holds = holds
                session.saveHolds()
                // (b) The copy hashed again, off the main thread: a file that is not these bytes holds nothing.
                guard await Self.holdsBytes(item.sha, at: [url]) else {
                    holds.held[item.intent.id] = nil
                    continue
                }
                // (c) A backup of this device keeps it.
                var kept = url
                var values = URLResourceValues()
                values.isExcludedFromBackup = false
                try? kept.setResourceValues(values)
                // (d, e) Kept and answered with the next presence.
                holds.held[item.intent.id]?.v = clock()
                changed = true
            }
        }
        session.holds = holds
        if changed { session.saveHolds() }

        // What this device keeps: held files, files imported here, files no store holds, books kept here only, and
        // every file while the reader keeps them all.
        var keep = holds.heldShas
        let localOnly = localOnlyBooks
        for book in store.books {
            for file in book.files where session.localFiles.contains(file.storedName) {
                guard let sha = session.memory.hashes[file.id] else { continue }
                let onlyHere = await replica.storedCopies(sha).isEmpty
                if keepsAllFiles || onlyHere || localOnly.contains(book.id) || store.importedJournal.files.contains(file.id)
                    || store.importedJournal.shas.contains(sha) {
                    keep.insert(sha)
                }
            }
        }
        return (keep, changed)
    }

    // MARK: The releaser

    /// Evaluates release intents on every sync. Returns how many store copies went.
    func evaluateReleases(_ places: BlobPlaces, session: EngineSession) async throws -> Int {
        let replica = session.replica
        let now = clock()
        guard await replica.everyHeardReads(Head.holdLevel, now), await replica.firstPassDone else { return 0 }
        let state = await replica.state
        let me = await replica.me
        let current = Set(session.cur)
        let pinned = await replica.pinned(now, current: current)
        let requested = Set(await replica.devices.values.flatMap { $0.want.map(\.h) }).union(session.memory.wants.map(\.h))
        let trashed = state.trashedHashes()
        let releaser = await replica.isJanitor(of: BlobName.library, now)
        let olderRules = await replica.olderJanitorRulesActive(now)
        let cut = await replica.pinsMayBeCut(now, current: current)
        var edits: [(key: String, value: JSONValue)] = []
        var removals: [(store: any SyncBackend, path: String, sha: String)] = []
        var holds = session.holds
        // The files rule's store: a copy there is wanted while the rule wants it, and always while
        // releases by the rule are not live (no rule, a device that does not read it, or the dry run).
        let durable = places.durable
        let ruleWanted = session.ruleLive ? session.ruleWanted : nil
        var ruleIdle = holds.ruleIdle ?? [:]
        func isWanted(_ sha: String, at place: String) -> Bool {
            if pinned.contains(sha) || trashed.contains(sha) { return true }
            if place == durable?.place { return ruleWanted.map { $0.contains(sha) } ?? true }
            // Elsewhere only the library's pins are released: the files store keeps every file.
            return place != BlobName.library || places.mode == .library
        }
        var releaserOf: [String: Bool] = [BlobName.library: releaser]
        if let durable, releaserOf[durable.place] == nil { releaserOf[durable.place] = await replica.isJanitor(of: durable.place, now) }

        let intents = state.releaseIntents()
        for item in intents {
            guard ReleaseCheck.mayRelease(wanted: isWanted(item.sha, at: item.place), requested: requested.contains(item.sha),
                                          everyHeardReads: true) else {
                edits.append((item.key, .null))
                holds.idle[item.sha] = nil
                ruleIdle["\(item.place)|\(item.sha)"] = nil
                continue
            }
            guard releaserOf[item.place] == true, !olderRules, !cut else { continue }
            let target: (any SyncBackend)? = item.place == BlobName.library ? places.library : item.place == durable?.place ? durable?.store : nil
            guard let target else { continue }
            if try await confirmedNow(item.sha, intent: item.intent, session: session, now: now) {
                edits.append((item.key, .null))
                edits.append((SyncKey.stored(item.sha, item.place), .null))
                if let ext = extensionOf(item.sha, state: state) { removals.append((target, BlobName.blob(item.sha, ext: ext), item.sha)) }
                holds.idle[item.sha] = nil
                ruleIdle["\(item.place)|\(item.sha)"] = nil
            }
        }

        // New intents for copies in the rule's files store that the rule no longer wants, after the grace the
        // janitor gives a pin, counted from when the releaser first saw the copy unwanted.
        // The grace is counted in the dry run too, so the plan names the copies a live release lets go.
        let counted = session.ruleCounted ? session.ruleWanted : nil
        if let durable, let counted, releaserOf[durable.place] == true, !olderRules, !cut {
            let open = Set(intents.filter { $0.place == durable.place }.map(\.sha))
            let referenced = await replica.references(now).shas
            var seen: Set<String> = []
            for (k, r) in state.regs where k.hasPrefix("x.") {
                guard case .stored(let sha, let place)? = SyncKey.parse(k), place == durable.place, BlobName.isSHA(sha),
                      referenced.contains(sha), StoredCopy(json: r.v) != nil else { continue }
                let key = "\(place)|\(sha)"
                guard !counted.contains(sha), !pinned.contains(sha), !trashed.contains(sha), !requested.contains(sha) else { continue }
                seen.insert(key)
                let since = ruleIdle[key] ?? now
                ruleIdle[key] = since
                guard session.ruleLive, !open.contains(sha), now.timeIntervalSince(since) >= replica.env.snapshots.pinGrace else { continue }
                edits.append((SyncKey.release(sha, place), ReleaseIntent(t0: now, by: me).json))
            }
            ruleIdle = ruleIdle.filter { seen.contains($0.key) || open.contains(String($0.key.split(separator: "|").last ?? "")) }
        } else if durable == nil || counted == nil {
            // Nothing is counted while the rule frees nothing or a device does not read it: the grace starts again.
            ruleIdle = [:]
        }
        holds.ruleIdle = ruleIdle.isEmpty ? nil : ruleIdle

        // New intents: copies in the library store while the files live only on the devices.
        if releaser, !olderRules, !cut, places.mode == .devices {
            let open = Set(intents.map(\.sha))
            // A copy no book names any more is the janitor's (after its own grace), not a release's.
            let referenced = await replica.references(now).shas
            var seen: Set<String> = []
            for (k, r) in state.regs where k.hasPrefix("x.") {
                guard case .stored(let sha, let place)? = SyncKey.parse(k), place == BlobName.library, BlobName.isSHA(sha),
                      referenced.contains(sha), let copy = StoredCopy(json: r.v) else { continue }
                seen.insert(sha)
                if pinned.contains(sha) || trashed.contains(sha) || requested.contains(sha) {
                    holds.idle[sha] = nil
                    continue
                }
                let since = holds.idle[sha] ?? now
                holds.idle[sha] = since
                // A copy relayed to one device goes as soon as that device holds the file; a copy of a book no
                // longer read after the grace the janitor gives a pin.
                let grace = copy.relay ? 0 : replica.env.snapshots.pinGrace
                guard !open.contains(sha), now.timeIntervalSince(since) >= grace else { continue }
                edits.append((SyncKey.release(sha, BlobName.library), ReleaseIntent(t0: now, by: me).json))
            }
            holds.idle = holds.idle.filter { seen.contains($0.key) }
        }
        if holds != session.holds {
            session.holds = holds
            session.saveHolds()
        }
        guard !edits.isEmpty else { return 0 }
        // The records go first: a sync cut short after a delete never leaves a record of a copy that is gone.
        _ = try await replica.record(edits)
        var removed = 0
        for removal in removals {
            try await removal.store.remove(removal.path)
            removed += 1
        }
        await replica.announce(session.announcements)
        try await replica.push()
        return removed
    }

    /// Whether a device holds the file of `sha` confirmed now for `intent`: its presence, read from
    /// the store in this pass, fresh, holding, keeping and answering the intent. This device counts itself the same
    /// way. A forgotten device or a restored copy never counts.
    func confirmedNow(_ sha: String, intent: ReleaseIntent, session: EngineSession, now: Date) async throws -> Bool {
        let replica = session.replica
        let me = await replica.me
        let forgotten = await replica.state.forgottenDevices
        let devices = await replica.devices
        let heard = await replica.heard
        let restored = await replica.restoredCopy
        var candidates: [Dev] = [me]
        for (dev, head) in devices.sorted(by: { $0.key < $1.key }) where dev != me {
            guard now.timeIntervalSince(heard[dev] ?? head.at) <= ReleaseCheck.fresh * 2 else { continue }
            candidates.append(dev)
        }
        for dev in candidates {
            let unable = forgotten[dev] != nil || (dev == me && restored) || isUnableToAck(dev, session: session)
            guard !unable else { continue }
            let presence = await replica.freshPresence(of: dev)
            if ReleaseCheck.confirms(presence, sha: sha, intent: intent, now: now, unableToAck: unable) { return true }
        }
        return false
    }

    /// The extension of a blob's file, as a file of the library names it.
    func extensionOf(_ sha: String, state: ReplicaState) -> String? {
        for (k, r) in state.regs where k.hasPrefix("f.") && k.hasSuffix(".blob") {
            if r.v["h"]?.string == sha { return r.v["x"]?.string ?? "" }
        }
        return nil
    }

    // MARK: Copies let go

    /// Looks again at the store copies of files this device let go: one the store no longer
    /// has is told ("12 books are no longer in iCloud"). A file back on this device is no longer watched. At most
    /// `limit` copies are asked about per sync, the longest unchecked first.
    func recheckEvicted(_ places: BlobPlaces, session: EngineSession, limit: Int = 20) async {
        var holds = session.holds
        guard !holds.evicted.isEmpty else {
            if !evictedMissing.isEmpty { evictedMissing = [] }
            return
        }
        let held = heldHashes(session)
        for sha in holds.evicted.keys where held.contains(sha) {
            holds.evicted[sha] = nil
            holds.missing.remove(sha)
        }
        let state = await session.replica.state
        let stores = Dictionary(places.sources.map { ($0.place, $0.store) }, uniquingKeysWith: { a, _ in a })
        for (sha, place) in holds.evicted.sorted(by: { $0.key < $1.key }).prefix(limit) {
            guard let target = stores[place], let ext = extensionOf(sha, state: state) else { continue }
            do {
                if let item = try await target.stat(BlobName.blob(sha, ext: ext)), item.size > 0 {
                    holds.missing.remove(sha)
                } else {
                    holds.missing.insert(sha)
                }
            } catch {
                // Out of reach says nothing about the copy.
                continue
            }
        }
        if holds != session.holds {
            session.holds = holds
            session.saveHolds()
        }
        var books: Set<Book.ID> = []
        for book in store.books where book.files.contains(where: { f in session.memory.hashes[f.id].map(holds.missing.contains) ?? false }) {
            books.insert(book.id)
        }
        if books != evictedMissing { evictedMissing = books }
    }

    // MARK: What the app shows

    /// What `OpenRoute` needs to choose how a book whose file is not here opens: whether a reachable store holds it
    /// (by its `x` record, or by looking for the file by its hash in every store this device reaches), whether the
    /// files store is not set up here, and the devices that hold it with whether each answers now and why not.
    public func openRoute(of book: Book, downloading: Bool = false, stalled: Bool = false) async -> OpenRoute.Inputs {
        let files = book.files.filter { $0.visibleCount > 0 }
        let missing = files.filter { !store.hasLocalFile($0) }
        var inputs = OpenRoute.Inputs(here: missing.isEmpty, downloading: downloading, stalled: stalled)
        guard !missing.isEmpty, let session = v2 else { return inputs }
        let found = await whereabouts(of: book)
        inputs.inReachableStore = found.isReachable
        let replica = session.replica
        let state = await replica.state
        let shas = missing.compactMap { file -> String? in
            let h = state.value(SyncKey.blob(file.id))?["h"]?.string
            return h.flatMap { BlobName.isSHA($0) ? $0 : nil } ?? session.memory.hashes[file.id]
        }
        // The asker's look: a copy in a store this device reaches, with or without a record of it.
        if !inputs.inReachableStore, let places = session.places, shas.count == missing.count {
            var all = true
            for (file, sha) in zip(missing, shas) {
                let ext = state.value(SyncKey.blob(file.id))?["x"]?.string ?? file.format.fileExtension
                var any = false
                for source in places.sources {
                    if let item = try? await source.store.stat(BlobName.blob(sha, ext: ext)), BlobStore.inPlace(item, size: Int64(file.byteCount)) {
                        any = true
                        break
                    }
                }
                if !any { all = false; break }
            }
            inputs.inReachableStore = all
        }
        if let recorded = filesLocation, recorded.place == .smb || recorded.place == .webdav, session.places?.filesPlace == nil {
            inputs.storeNotSetUp = true
        }
        let devices = await replica.devices
        let heard = await replica.heard
        let now = clock()
        inputs.holders = found.devices.filter { $0.files >= found.files }.compactMap { copy in
            guard let dev = Dev(copy.device), let head = devices[dev] else { return nil }
            let ago = now.timeIntervalSince(heard[dev] ?? head.at)
            let serving = shas.contains { head.srv.contains($0) }
            let reason = shas.lazy.compactMap { head.hr[$0].flatMap(HoldReason.init(rawValue:)) }.first
            let answers = reason == nil && (head.fg == true || serving || ago <= ServerElection.awake)
            return OpenRoute.Holder(device: copy.device, name: copy.name, kind: copy.kind, answers: answers, reason: reason)
        }
        .sorted { ($0.answers ? 0 : 1, $0.device) < ($1.answers ? 0 : 1, $1.device) }
        if inputs.holders.isEmpty, let file = missing.first, let reg = state.regs[SyncKey.blob(file.id)] {
            let me = await replica.me
            if reg.d != me, let head = devices[reg.d] {
                inputs.lastSeen = (head.shownName, heard[reg.d] ?? head.at)
            } else if let forgotten = state.forgottenDevices[reg.d] {
                inputs.lastSeen = (forgotten.name, forgotten.at)
            }
        }
        return inputs
    }

    /// The books other devices ask this device for: books whose files are all here, asked for by a device heard
    /// from within the life of a request, and not yet where it can take them.
    func findAskedOfMe(_ session: EngineSession) async -> [AskedBook] {
        let replica = session.replica
        let devices = await replica.devices
        let heard = await replica.heard
        let me = await replica.me
        let state = await replica.state
        let now = clock()
        var out: [AskedBook] = []
        for (dev, head) in devices.sorted(by: { $0.key < $1.key }) where dev != me {
            guard now.timeIntervalSince(heard[dev] ?? head.at) <= Self.requestLifetime else { continue }
            let reach = Set(head.reach).union([BlobName.library])
            var asked: [Book.ID: (userAsked: Bool, shas: Set<String>)] = [:]
            for want in head.want {
                let id = state.resolve(want.b)
                guard let book = store.book(id) ?? store.book(want.b) else { continue }
                let files = book.files.filter { $0.visibleCount > 0 }
                guard !files.isEmpty, files.allSatisfy(store.hasLocalFile) else { continue }
                // Already where it can take it.
                if BlobName.isSHA(want.h), (await replica.storedCopies(want.h)).keys.contains(where: reach.contains) { continue }
                var entry = asked[book.id] ?? (false, [])
                entry.userAsked = entry.userAsked || want.userAsked
                if BlobName.isSHA(want.h) { entry.shas.insert(want.h) }
                asked[book.id] = entry
            }
            for (id, entry) in asked.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
                guard let book = store.book(id) else { continue }
                let bytes = book.files.filter { $0.visibleCount > 0 }.reduce(Int64(0)) { $0 + Int64($1.byteCount) }
                let reason = entry.shas.lazy.compactMap { session.hr[$0].flatMap(HoldReason.init(rawValue:)) }.first
                out.append(AskedBook(book: id, device: dev.text, deviceName: head.shownName, kind: head.kind, bytes: bytes,
                                     userAsked: entry.userAsked, held: reason, shas: entry.shas.sorted()))
            }
        }
        return out
    }

    /// Copies a file from outside to `part`, checks its hash there and moves it to `target`; off the main thread, as
    /// a book file may be large. False when the copy fails or its bytes are not `sha`.
    @concurrent nonisolated static func place(_ url: URL, sha: String, part: URL, target: URL) async -> Bool {
        SecurityScopedAccess.withAccess(to: url) { () -> Bool in
            let fm = FileManager.default
            try? fm.removeItem(at: part)
            guard (try? fm.copyItem(at: url, to: part)) != nil, (try? BlobHash.of(fileAt: part))?.sha == sha else {
                try? fm.removeItem(at: part)
                return false
            }
            try? fm.removeItem(at: target)
            return (try? fm.moveItem(at: part, to: target)) != nil
        }
    }

    /// "Send now" on the holder: these books go with the next sync whatever the network.
    public func sendNow(_ asked: [AskedBook]) {
        sendAnyway.formUnion(asked.flatMap(\.shas))
    }

    /// A file from outside (AirDrop, "Choose the File…", a watched folder) whose bytes are a file of a book in the
    /// library that is missing here: put in place as that file, checked by its hash, so the book opens with no
    /// question and no second book. Returns the book, or nil when no live book here lacks a file
    /// of these bytes. `only` limits it to one book (the reader's "Choose the File…").
    @discardableResult
    public func placeReceivedFile(_ url: URL, only: Book.ID? = nil) async -> Book.ID? {
        guard let session = v2 else { return nil }
        let state = await session.replica.state
        let source = url
        guard let sha = await Task.detached(priority: .userInitiated, operation: { ContentHash.of(source) }).value else { return nil }
        for book in store.books where only == nil || book.id == only {
            if let life = state.life(book.id), life.s != .live { continue }
            for file in book.files where !store.hasLocalFile(file) {
                let h = state.value(SyncKey.blob(file.id))?["h"]?.string ?? session.memory.hashes[file.id]
                guard h == sha else { continue }
                let target = store.fileURL(file)
                let part = store.filesFolder.appendingPathComponent(".\(sha).received")
                guard await Self.place(url, sha: sha, part: part, target: target) else { continue }
                session.memory.hashes[file.id] = sha
                if book.files.allSatisfy(store.hasLocalFile) {
                    session.memory.wants.removeAll { $0.b == book.id }
                    try? session.save()
                }
                return book.id
            }
        }
        return nil
    }
}
