import Foundation
import ReaderCore

// The files rule in `SyncEngine`: which books' files are kept in storage.

extension ReplicaState {
    /// The pins the library holds, by book after merges: on or off, with their dates.
    func bookPins() -> [UUID: BookPin] {
        var out: [UUID: (BookPin, HLC)] = [:]
        for (k, r) in regs where k.hasPrefix("b.") && k.hasSuffix(".keep") {
            guard case .pin(let b)? = SyncKey.parse(k), let pin = BookPin(json: r.v) else { continue }
            let id = resolve(b)
            if let known = out[id], known.1 > r.t { continue }
            out[id] = (pin, r.t)
        }
        return out.mapValues(\.0)
    }
}

extension SyncEngine {
    /// The books this device pinned before pins were synced, as the app keeps them: they count as pins here until
    /// the synced pins stand.
    public func adoptLocalPins(_ ids: Set<Book.ID>) {
        localPins = ids
        if !pinsSynced, pins != ids { pins = ids }
    }

    /// Pins or unpins books in storage for every device ("Keep in storage"). On this device at once; for the other
    /// devices with the next sync that may write pins (the rule level). The edit is kept on disk at once, with when
    /// it was made, so it goes out stamped then even after a quit before that sync.
    public func setPins(_ ids: Set<Book.ID>, on: Bool) {
        if on { localPins.formUnion(ids) } else { localPins.subtract(ids) }
        var edits = pendingPinEdits()
        let at = clock()
        for id in ids { edits[id] = BookPin(on: on, at: at) }
        savePinEdits(edits)
        if on { pins.formUnion(ids) } else { pins.subtract(ids) }
    }

    /// Where the pins and unpins not yet written to the library are kept: beside the outbox, in the state folder of
    /// the library (moved aside with it when the library changes).
    var pinEditsURL: URL { v2Folder.appendingPathComponent("pin-edits.json") }

    /// The pins and unpins made here and not yet written to the library, read from disk the first time.
    func pendingPinEdits() -> [Book.ID: BookPin] {
        if let pinEdits { return pinEdits }
        var out: [Book.ID: BookPin] = [:]
        let read = (try? Data(contentsOf: pinEditsURL)).flatMap { try? JSONValue(parsing: $0) }?.object ?? [:]
        for (key, value) in read {
            if let id = UUID(uuidString: key), let pin = BookPin(json: value) { out[id] = pin }
        }
        pinEdits = out
        return out
    }

    /// Keeps the pending pins and unpins, written whole and atomically; none left removes the file.
    func savePinEdits(_ edits: [Book.ID: BookPin]) {
        pinEdits = edits
        let fm = FileManager.default
        guard !edits.isEmpty else {
            try? fm.removeItem(at: pinEditsURL)
            return
        }
        let json = JSONValue.object(Dictionary(uniqueKeysWithValues: edits.map { ($0.key.uuidString, $0.value.json) }))
        try? fm.createDirectory(at: v2Folder, withIntermediateDirectories: true)
        try? json.canonicalData.write(to: pinEditsURL, options: .atomic)
    }

    /// The id of the store a rule keeps its files in, as this device reaches it: the name its `x` records
    /// carry.
    func ruleStoreID(_ place: FileRule.Place, _ places: BlobPlaces) -> String? {
        switch place {
        case .none: nil
        case .library: BlobName.library
        case .smb, .webdav: places.filesPlace
        }
    }

    /// The answer to the file-rule question: the library's rule ("which" and days) from now on here, or this device's
    /// own, which then goes out over the library's at the next sync. Returns the rule taken, nil without a question.
    @discardableResult
    public func answerRuleQuestion(takeTheirs: Bool) -> FileRule? {
        guard let question = ruleQuestion else { return nil }
        ruleQuestion = nil
        if takeTheirs {
            knownRule = question.theirs
            fileRule = FileRule(place: question.mine.place, which: question.theirs.which, freeAfter: question.theirs.freeAfter)
            return fileRule
        }
        fileRuleEdited = true
        return question.mine
    }

    /// The rule's part of a sync, after the core pass put what came in on the shelf: the rule and pins written once
    /// every device reads them, the rule in force (this device's place, the library's "which" and days), the books
    /// it wants, and the books announced as read now.
    func applyFileRule(_ session: EngineSession, current: Set<Book.ID>, places: BlobPlaces, seenAtEdit: HLC) async throws {
        let replica = session.replica
        let now = clock()
        let gate = await replica.everyHeardReads(Head.ruleLevel, now)
        let me = await replica.me
        var state = await replica.state
        // This device's rule, naming the store it keeps the files in.
        let own = fileRule.map { FileRule(place: $0.place, which: $0.which, freeAfter: $0.freeAfter, store: ruleStoreID($0.place, places)) }
        var pending = pendingPinEdits()
        if gate {
            var edits: [String: JSONValue] = [:]
            var editedAt: [String: Date] = [:]
            if let rule = own {
                let synced = FileRule(json: state.value(SyncKey.fileRule))
                if synced == nil || fileRuleEdited, synced != rule { edits[SyncKey.fileRule] = rule.json }
                fileRuleEdited = false
            }
            // Pins made here before they were synced go out once, dated now; a book with a pin or an unpin in the
            // library already keeps it.
            for id in localPins.sorted(by: { $0.uuidString < $1.uuidString }) where store.book(id) != nil && pending[id] == nil {
                if state.regs[SyncKey.pin(id)] == nil { edits[SyncKey.pin(id)] = BookPin(on: true, at: now).json }
            }
            // Pins and unpins made here, stamped when they were made.
            for (id, pin) in pending {
                let known = state.value(SyncKey.pin(id)).flatMap { BookPin(json: $0) }
                if known?.on != pin.on || pin.on {
                    edits[SyncKey.pin(id)] = pin.json
                    editedAt[SyncKey.pin(id)] = pin.at
                }
            }
            if !edits.isEmpty {
                _ = try await replica.record(edits.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }, editedAt: editedAt, seen: seenAtEdit)
                state = await replica.state
            }
            // Only what went out leaves the list: an edit made meanwhile stays for the next sync.
            var left = pendingPinEdits()
            for (id, pin) in pending where left[id] == pin { left[id] = nil }
            if left != pendingPinEdits() { savePinEdits(left) }
            pending = left
        }
        let synced = gate ? FileRule(json: state.value(SyncKey.fileRule)) : nil
        if synced != syncedRule { syncedRule = synced }
        // The file-rule question: another device keeping its files in the same store chose another rule than this
        // device's own. A rule here that still equals the library's as last taken only lags behind and follows; one
        // of its own is asked about, once, and stands here until answered.
        var question: RuleQuestion?
        if let own, let synced, let reg = state.regs[SyncKey.fileRule], reg.d != me, synced.samePlace(as: own), !synced.sameChoice(as: own) {
            let lags = knownRule.map { $0.samePlace(as: own) && $0.sameChoice(as: own) } ?? false
            if !lags {
                let name = await replica.devices[reg.d]?.shownName
                question = RuleQuestion(theirs: synced, mine: own, device: name)
            }
        }
        if question != ruleQuestion { ruleQuestion = question }
        if question == nil, let own, let synced, synced.samePlace(as: own) { knownRule = synced }
        let libraryPins = state.bookPins()
        var pinned: Set<Book.ID> = gate ? Set(libraryPins.filter(\.value.on).keys) : localPins
        // Edits not written yet stand here meanwhile.
        for (id, pin) in pending { if pin.on { pinned.insert(id) } else { pinned.remove(id) } }
        if pinned != pins { pins = pinned }
        if pinsSynced != gate { pinsSynced = gate }

        guard var rule = fileRule else {
            session.wanted = nil
            session.ruleWanted = nil
            session.ruleLive = false
            session.ruleCounted = false
            if currentInStorage != current { currentInStorage = current }
            filesGoingUp = Self.goingUp(places, wanted: nil, cur: session.cur)
            if filePlan != nil { filePlan = nil }
            return
        }
        // The library's "which" and days stand for the place they were chosen for; a device keeping its files in
        // another place keeps its own until the reader chooses: a rule for iCloud never thins a server.
        if let synced, question == nil, let own, synced.samePlace(as: own) {
            rule = FileRule(place: rule.place, which: synced.which, freeAfter: synced.freeAfter, store: own.store)
        }
        var wanted: Set<Book.ID> = []
        for book in store.books where wants(book, rule: rule, pinned: pinned, pinDate: libraryPins[book.id]?.at, now: now) {
            wanted.insert(book.id)
        }
        let here = Set(store.books.map(\.id))
        // The books announced as read now are pinned in the library while the files live elsewhere: those the rule
        // wants as current books (whatever "which" says, so "All books" on a server never fills the library store
        // too), the open ones, and the pins. A pin is the reader's own choice: with no files store it still puts the
        // book in the library, as "Upload to iCloud" did.
        var currentRule = rule
        currentRule.which = .current
        var cur = pinned.intersection(here)
        if rule.hasStore {
            cur.formUnion(current)
            for book in store.books where wants(book, rule: currentRule, pinned: pinned, pinDate: libraryPins[book.id]?.at, now: now) {
                cur.insert(book.id)
            }
        }
        session.cur = cur.sorted { $0.uuidString < $1.uuidString }
        if currentInStorage != cur { currentInStorage = cur }
        session.wanted = rule.keepsEverything ? nil : wanted.union(pinned.intersection(here))
        filesGoingUp = Self.goingUp(places, wanted: session.wanted, cur: session.cur)
        var shas = state.fileHashes(of: session.wanted ?? here)
        shas.formUnion(state.trashedHashes())
        session.ruleWanted = shas
        session.ruleCounted = gate && rule.hasStore && !rule.keepsEverything
        session.ruleLive = session.ruleCounted && ruleReleases
    }

    /// The books whose files the uploads take (`storeFiles`): with a files store, the books the rule wants (every
    /// book without a rule); while the files live apart from the library, the books announced as read now too.
    nonisolated static func goingUp(_ places: BlobPlaces, wanted: Set<Book.ID>?, cur: [Book.ID]) -> (all: Bool, books: Set<Book.ID>) {
        var books: Set<Book.ID> = []
        if places.durable != nil, let wanted { books = wanted }
        if places.mode != .library { books.formUnion(cur) }
        return (places.durable != nil && wanted == nil, books)
    }

    /// Whether the files of a book go up to storage, as the last sync's rule worked it out; the one answer for
    /// "still uploading" and for the cover's sign. Never for a book kept on this device only. Nil before the rule's
    /// part of a sync ran.
    public func filesGoUp(_ id: Book.ID) -> Bool? {
        guard !localOnlyBooks.contains(id) else { return false }
        guard let up = filesGoingUp else { return nil }
        return up.all || up.books.contains(id)
    }

    /// `W` of one book on the shelf; D counts from the latest of its last reading on any device,
    /// its pin and its adding.
    func wants(_ book: Book, rule: FileRule, pinned: Set<Book.ID>, pinDate: Date?, now: Date) -> Bool {
        let isPinned = pinned.contains(book.id)
        let lastUse = [book.lastRead, isPinned ? pinDate : nil, book.added].compactMap { $0 }.max()
        return FileWant(store: rule.hasStore, current: book.status == .reading || book.status == .toRead, all: rule.which == .all,
                        pinned: isPinned, paused: book.status == .paused, unused: rule.unused(lastUse: lastUse, now: now),
                        trashed: false).wanted
    }

    /// The store the rule keeps files in as this device is set up: the files store, or the library while the files
    /// live on the devices (its pins); nil without a rule or a store.
    func ruleStore(_ places: BlobPlaces) -> (store: any SyncBackend, place: String)? {
        guard let rule = fileRule, rule.hasStore else { return nil }
        return places.durable ?? (places.library, BlobName.library)
    }

    /// The dry run: what the rule uploads, frees and keeps now, without doing any of it, and
    /// which books only this device or another one holds. Run on every sync, after the releases.
    func planFiles(_ places: BlobPlaces, session: EngineSession) async {
        let replica = session.replica
        let state = await replica.state
        let me = await replica.me
        let now = clock()
        let devices = await replica.devices
        let heard = await replica.heard
        var others: [(dev: Dev, presence: Presence)] = []
        for (dev, head) in devices.sorted(by: { $0.key < $1.key }) where dev != me {
            guard now.timeIntervalSince(heard[dev] ?? head.at) <= Self.requestLifetime,
                  let presence = try? await replica.presence(of: dev) else { continue }
            others.append((dev, presence))
        }
        let held = heldHashes(session)

        // Only here, only there: books with a file no store has a record of.
        var stored: Set<String> = []
        for (k, r) in state.regs where k.hasPrefix("x.") && !r.v.isNull {
            if case .stored(let sha, _)? = SyncKey.parse(k) { stored.insert(sha) }
        }
        var only = FilePlan.Item()
        var there: [String: Int] = [:]
        var onlyBooks: [Book.ID] = []
        var thereBooks: [String: [Book.ID]] = [:]
        for book in store.books {
            let shas = book.files.compactMap { f -> String? in
                let h = state.value(SyncKey.blob(f.id))?["h"]?.string
                return h.flatMap { BlobName.isSHA($0) ? $0 : nil } ?? session.memory.hashes[f.id]
            }
            guard !shas.isEmpty, shas.count == book.files.count else { continue }
            if shas.allSatisfy(stored.contains) { continue }
            let holders = others.filter { o in shas.allSatisfy(o.presence.holds) }.map(\.dev)
            if book.files.allSatisfy(store.hasLocalFile) {
                if holders.isEmpty {
                    only.books += 1
                    only.bytes += book.files.reduce(Int64(0)) { $0 + Int64($1.byteCount) }
                    onlyBooks.append(book.id)
                }
            } else if holders.count == 1 {
                there[holders[0].text, default: 0] += 1
                thereBooks[holders[0].text, default: []].append(book.id)
            }
        }
        if only != onlyHere { onlyHere = only }
        if there != onlyThere { onlyThere = there }
        let order = SyncPriority()
        func ordered(_ ids: [Book.ID]) -> [Book.ID] { order.sorted(ids.compactMap(store.book)).map(\.id) }
        let onlyOrdered = ordered(onlyBooks)
        if onlyOrdered != onlyHereBooks { onlyHereBooks = onlyOrdered }
        let thereOrdered = thereBooks.mapValues(ordered)
        if thereOrdered != onlyThereBooks { onlyThereBooks = thereOrdered }

        guard let target = ruleStore(places), let wantedShas = session.ruleWanted else {
            if filePlan != nil { filePlan = nil }
            return
        }
        var plan = FilePlan()
        let holderLevel = await replica.everyHeardReads(Head.holdLevel, now)
        plan.live = session.ruleLive || (places.durable == nil && holderLevel)
        plan.dryRun = session.ruleCounted && !session.ruleLive && places.durable != nil
        plan.pinned = pins.count
        // Uploads: books the rule wants whose files are here and not in the store yet.
        let going = places.durable == nil ? Set(session.cur) : (session.wanted ?? Set(store.books.map(\.id)))
        for book in store.books where going.contains(book.id) && !localOnlyBooks.contains(book.id) {
            let missing = book.files.filter { f in
                guard store.hasLocalFile(f), let sha = session.memory.hashes[f.id] else { return false }
                return StoredCopy(json: state.value(SyncKey.stored(sha, target.place))) == nil
            }
            guard !missing.isEmpty else { continue }
            plan.upload.books += 1
            plan.upload.bytes += missing.reduce(Int64(0)) { $0 + Int64($1.byteCount) }
        }
        // Copies no longer wanted: those a device holds leave after the grace, the others stay. What keeps a copy is
        // what keeps it in `evaluateReleases`: the books any device reads now (heads), Recently Deleted, the files
        // asked for, and in the files store the rule; so the plan names exactly what a live release lets go.
        let current = Set(session.cur)
        let requested = Set(devices.values.flatMap { $0.want.map(\.h) }).union(session.memory.wants.map(\.h))
        var wantedHere = (await replica.pinned(now, current: current)).union(state.trashedHashes()).union(requested)
        if places.durable != nil { wantedHere.formUnion(wantedShas) }
        let referenced = await replica.references(now).shas
        let grace = replica.env.snapshots.pinGrace
        let idle = places.durable == nil ? session.holds.idle : (session.holds.ruleIdle ?? [:])
        // While a list of read-now books may be cut, or a device deletes by older rules, nothing leaves yet.
        let cut = await replica.pinsMayBeCut(now, current: current)
        let olderRules = await replica.olderJanitorRulesActive(now)
        let heldBack = cut || olderRules
        for (k, r) in state.regs where k.hasPrefix("x.") {
            guard case .stored(let sha, let place)? = SyncKey.parse(k), place == target.place, BlobName.isSHA(sha),
                  referenced.contains(sha), !wantedHere.contains(sha), let copy = StoredCopy(json: r.v) else { continue }
            plan.unwanted[sha] = place
            if held.contains(sha) || others.contains(where: { $0.presence.holds(sha) }) {
                plan.free.books += 1
                plan.free.bytes += copy.b
                let key = places.durable == nil ? sha : "\(place)|\(sha)"
                // A relayed copy goes without a grace only from the library while the files live on the devices.
                let wait = places.durable == nil && copy.relay ? 0 : grace
                if !heldBack, let since = idle[key], now.timeIntervalSince(since) >= wait { plan.freeNow.insert(sha) }
            } else {
                plan.onlyCopy.books += 1
                plan.onlyCopy.bytes += copy.b
            }
        }
        if plan != filePlan { filePlan = plan }
    }
}
