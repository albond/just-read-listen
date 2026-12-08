import Foundation
import os
import ReaderCore

// The same file in two books: two live books whose files are the same bytes (a
// file imported on two devices before they synced, or twice by the import bug fixed earlier) become one, the older
// keeping the other. First the merged book's checked bytes go to the keeper's file where the keeper's copy is not
// here; then the keeper takes the merged book's marks, place and status; then the merged book goes `into` the
// keeper. Explicit marks and device positions still refer to the merged files.

extension SyncEngine {
    /// How a book merged into a keeper of the same files maps onto it: each file of the book to the keeper's file of
    /// the same bytes, and the hash of those bytes. Nil when a file of the book has no keeper file of its bytes, or is
    /// the keeper's own (a merge by hand, which hands its files over). A hash the library names is not a check of the
    /// bytes here: `checkSameFileBytes` makes that. `keeperBook` is the keeper as it is about to be, when not as the
    /// shelf has it.
    func sameFileLink(_ book: Book, keeper id: UUID, keeperBook: Book? = nil, state: ReplicaState, session: EngineSession)
        -> (keeper: UUID, files: [UUID: UUID], hashes: [UUID: String])? {
        guard id != book.id, let keeper = keeperBook ?? store.book(id), !book.files.isEmpty else { return nil }
        func sha(_ file: BookFile) -> String? {
            let h = state.value(SyncKey.blob(file.id))?["h"]?.string ?? session.memory.hashes[file.id]
            return h.flatMap { BlobName.isSHA($0) ? $0 : nil }
        }
        let keeperIDs = Set(keeper.files.map(\.id))
        var bySha: [String: UUID] = [:]
        for file in keeper.files { if let h = sha(file), bySha[h] == nil { bySha[h] = file.id } }
        var files: [UUID: UUID] = [:]
        var hashes: [UUID: String] = [:]
        for file in book.files {
            guard !keeperIDs.contains(file.id), let h = sha(file), let k = bySha[h] else { return nil }
            files[file.id] = k
            hashes[file.id] = h
        }
        return (id, files, hashes)
    }

    /// The copies here of a merged book's files and of the keeper's files they map to, hashed now: the merged book's
    /// files whose copy holds their bytes, the keeper's files whose copy does, and whether a copy of the merged book
    /// holds other bytes. Only a keeper copy checked here lets a copy of the merged book go.
    func checkSameFileBytes(_ book: Book, link: (keeper: UUID, files: [UUID: UUID], hashes: [UUID: String]), keeperBook: Book? = nil)
        async -> (merged: Set<UUID>, keeper: Set<UUID>, foreign: Bool) {
        var merged: Set<UUID> = [], keeperChecked: Set<UUID> = [], foreign = false
        for file in book.files where store.hasLocalFile(file) {
            if let h = link.hashes[file.id], await Self.holdsBytes(h, at: [store.fileURL(file)]) {
                merged.insert(file.id)
            } else {
                foreign = true
            }
        }
        if let keeper = keeperBook ?? store.book(link.keeper) {
            for (from, k) in link.files where !keeperChecked.contains(k) {
                guard let file = keeper.files.first(where: { $0.id == k }), store.hasLocalFile(file), let h = link.hashes[from],
                      await Self.holdsBytes(h, at: [store.fileURL(file)]) else { continue }
                keeperChecked.insert(k)
            }
        }
        return (merged, keeperChecked, foreign)
    }

    /// Merges the books of the same files the library's rule names (`ReplicaState.duplicateMerges`), when every device
    /// heard from lately reads the merge level. A book open, read aloud, waiting for its changes, or with bytes
    /// here that are not its file's waits for a later sync. Returns how many books were merged into another.
    func mergeSameFiles(_ session: EngineSession) async -> Int {
        let replica = session.replica
        let now = clock()
        guard !importOnly else { return 0 }
        let firstPass = await replica.firstPassDone, restored = await replica.restoredCopy
        guard firstPass, !restored, await replica.everyHeardReads(Head.mergeLevel, now) else {
            await noteFoldHeldBack(session, firstPass: firstPass, restored: restored, now: now)
            return 0
        }
        let state = await replica.state
        var held: [String] = []
        defer { noteFold(held.isEmpty ? nil : "Books of the same file not folded: " + held.joined(separator: "; ")) }
        // A merge remembered but never made (a stop before the shelf changed) is dropped.
        for id in session.memory.sameFileMerges.keys where store.book(id) != nil { session.memory.sameFileMerges[id] = nil }
        let busy = openBooks.union(aloudBooks.keys).union(session.heldBack).union(session.memory.pending)
        var merged = 0
        for pair in state.duplicateMerges() {
            let names = "\(pair.from.uuidString) into \(pair.into.uuidString)"
            if busy.contains(pair.into) || busy.contains(pair.from) {
                held.append("\(names): open, read aloud or with changes waiting here")
                continue
            }
            guard let book = store.book(pair.from), let keeper = store.book(pair.into) else {
                held.append("\(names): not on this shelf")
                continue
            }
            guard !book.apart, !keeper.apart else {
                held.append("\(names): kept apart")
                continue
            }
            guard let link = sameFileLink(book, keeper: pair.into, state: state, session: session) else {
                held.append("\(names): a file's hash is not known")
                continue
            }
            // The bytes here are hashed now; bytes that are not the file's stop the merge.
            let checked = await checkSameFileBytes(book, link: link)
            guard !checked.foreign, store.book(pair.from) != nil, !openBooks.contains(pair.from), !openBooks.contains(pair.into)
            else {
                held.append("\(names): " + (checked.foreign ? "a copy here holds other bytes" : "opened meanwhile"))
                continue
            }
            session.memory.sameFileMerges[pair.from] = pair.into
            try? session.save()
            let placeBefore = store.book(pair.into)?.position
            // The merged book's place is in the library only when what this device last sent of it is its place now.
            let placeSent = store.book(pair.from).map { Projection.digest(Projection.placeValue(of: $0)) }
                .map { $0 == session.memory.books[pair.from]?.place } ?? false
            guard store.mergeSameFiles(pair.from, into: pair.into, files: link.files, link: checked.merged,
                                       keeperChecked: checked.keeper,
                                       statusFromOther: Self.statusSetLater(pair.from, than: pair.into, state: state)) else {
                session.memory.sameFileMerges[pair.from] = nil
                held.append("\(names): the shelf refused it")
                continue
            }
            // The shelf could not be written: nothing of the fold is remembered as sent, and the sync stops (the
            // caller). Started again from the disk, the fold is made again; a later write of this shelf carries it.
            guard store.retryUnwrittenShelf() else {
                merged += 1
                break
            }
            // A place the merged book brought was read where it was published, under that book: the library already
            // has it in the keeper's places, so it does not go out again as this device's own. One read here and not
            // sent yet does go out.
            if placeSent, let keeper = store.book(pair.into), keeper.position != placeBefore,
               var memory = session.memory.books[pair.into] {
                memory.place = Projection.digest(Projection.placeValue(of: keeper))
                session.memory.books[pair.into] = memory
            }
            // The keeper's files now here with checked bytes are known by their hashes.
            for (from, to) in link.files where checked.merged.contains(from) || checked.keeper.contains(to) {
                if let h = link.hashes[from] { session.memory.hashes[to] = h }
            }
            merged += 1
        }
        if merged > 0 { try? session.save() }
        return merged
    }

    /// Notes why no fold could run at all while the library has books of the same file to fold: the devices that hold
    /// it back (`Head.mergeLevel`) or the replica not ready. Looked at only while it is held back.
    func noteFoldHeldBack(_ session: EngineSession, firstPass: Bool, restored: Bool, now: Date) async {
        let replica = session.replica
        let pairs = await replica.state.duplicateMerges()
        guard !pairs.isEmpty else { return noteFold(nil) }
        var why: [String] = []
        if !firstPass { why.append("the first full read of the library is not over (a device's record could not be read)") }
        if restored { why.append("this device is a restored copy and takes a new id first") }
        let heard = await replica.heard
        for (dev, info) in await replica.devicesBelow(Head.mergeLevel, now) {
            let last = heard[dev] ?? info.at
            why.append("device \(dev.text) \"\(info.shownName)\" (\(info.kind), app \(info.app), reader level \(info.rv), last heard "
                       + "\(ISO8601DateFormatter().string(from: last))) reads below level \(Head.mergeLevel)")
        }
        noteFold("\(pairs.count) books of the same file wait to be folded: " + why.joined(separator: "; "))
    }

    /// Keeps why folds were held back and logs it when it changes.
    func noteFold(_ note: String?) {
        guard note != foldHeldBack else { return }
        foldHeldBack = note
        if let note { Self.foldLog.notice("\(note, privacy: .public)") }
    }

    nonisolated static let foldLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Library", category: "sync")

    /// Whether the status of book `a` was set after that of book `b`, by the library's registers. A status sent with
    /// the book when it was added (within `statusOfImport` of its date added) was set by nobody and is older than any.
    nonisolated static func statusSetLater(_ a: UUID, than b: UUID, state: ReplicaState) -> Bool {
        func changed(_ id: UUID) -> HLC? {
            guard let reg = state.regs[SyncKey.status(id)] else { return nil }
            let added = Projection.date(state.value(SyncKey.meta(id))?["ad"]).map { HybridClock.wallMs($0) } ?? 0
            return reg.t.ms > added + statusOfImport ? reg.t : nil
        }
        guard let mine = changed(a) else { return false }
        return changed(b).map { mine > $0 } ?? true
    }

    /// How long after a book was added a status register still counts as the one it was added with, in milliseconds.
    nonisolated static let statusOfImport: UInt64 = 60_000

    /// Where a book another device merged while it was open here (`mergedWhileOpen`) was read here, as the same place
    /// in the keeper; nil when it has no place or it cannot be mapped.
    public func keeperPlace(ofMerged id: Book.ID) async -> ReadingPosition? {
        guard let keeperID = mergedWhileOpen[id], let book = store.book(id), let position = book.position,
              let keeper = store.book(keeperID) else { return nil }
        #if DEBUG
        // A merge a UI test stood in for has its own file link and no session.
        if v2 == nil, let files = Self.testMergeLinks[id] {
            return LibraryStore.moved(position, from: book.files, to: keeper.files, files: files)
        }
        #endif
        guard let session = v2 else { return nil }
        let state = await session.replica.state
        guard let link = sameFileLink(book, keeper: keeperID, state: state, session: session) else { return nil }
        return LibraryStore.moved(position, from: book.files, to: keeper.files, files: link.files)
    }

    #if DEBUG
    /// The file links of merges a UI test stood in for, by merged book.
    private static var testMergeLinks: [Book.ID: [UUID: UUID]] = [:]

    /// For a UI test run: another device merged the open book `id` into `keeperID`, a book of the same files, as a
    /// sync would tell it. Their files are linked in order, so both must have as many. The reader goes on in the
    /// keeper; `finishMergeForTests` takes the book off the shelf once it is closed.
    public func mergeWhileOpenForTests(_ id: Book.ID, into keeperID: Book.ID) {
        guard id != keeperID, let book = store.book(id), let keeper = store.book(keeperID),
              !book.files.isEmpty, book.files.count == keeper.files.count else { return }
        Self.testMergeLinks[id] = Dictionary(uniqueKeysWithValues: zip(book.files.map(\.id), keeper.files.map(\.id)))
        mergedWhileOpen[id] = keeperID
    }

    /// For a UI test run: the merged book, now closed, folds into its keeper, as the sync that took it off the shelf
    /// would do. The keeper's copies here are copies of the same bytes.
    public func finishMergeForTests(_ id: Book.ID) {
        guard let keeperID = mergedWhileOpen[id], let files = Self.testMergeLinks[id] else { return }
        store.mergeSameFiles(id, into: keeperID, files: files, link: [], keeperChecked: Set(files.values))
        mergedWhileOpen[id] = nil
        Self.testMergeLinks[id] = nil
    }
    #endif

    /// Merges sent: a merged book the library holds as merged is no longer remembered as one to send.
    func forgetSentMerges(_ session: EngineSession) async {
        guard !session.memory.sameFileMerges.isEmpty else { return }
        let state = await session.replica.state
        let sent = session.memory.sameFileMerges.filter { state.life($0.key)?.s == .into }
        guard !sent.isEmpty else { return }
        for id in sent.keys { session.memory.sameFileMerges[id] = nil }
        try? session.save()
    }
}
