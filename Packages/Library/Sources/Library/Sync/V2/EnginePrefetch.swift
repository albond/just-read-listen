import Foundation
import ReaderCore

// This device's own copies (the user's "Optimize Storage" and Q-C): the books being read
// or meant to be read come down on their own while the network is free, so they open at once; and the settings say
// beforehand how much "Free space" would let go. Neither ever deletes anything: freeing stays `evictV2`'s, under the
// inverse rule.

extension SyncEngine {
    /// The books whose files a download ahead brings: Reading and To read books on the shelf with a file not
    /// here, each such file with a copy recorded in a store this device reaches, and none kept on this device only;
    /// in the order of `SyncPriority`. Empty before the first sync of format 2.
    public func prefetchCandidates() async -> [Book.ID] {
        guard let session = v2, let places = session.places else { return [] }
        let replica = session.replica
        let state = await replica.state
        let reach = Set(places.sources.map(\.place))
        let localOnly = localOnlyBooks
        var books: [Book] = []
        for book in store.books where book.status == .reading || book.status == .toRead {
            guard !localOnly.contains(book.id), state.life(book.id).map({ $0.s == .live }) ?? false else { continue }
            let missing = book.files.filter { $0.visibleCount > 0 && !store.hasLocalFile($0) }
            guard !missing.isEmpty else { continue }
            var stored = true
            for file in missing {
                let h = state.value(SyncKey.blob(file.id))?["h"]?.string ?? session.memory.hashes[file.id]
                guard let sha = h, BlobName.isSHA(sha), !(await replica.storedCopies(sha)).keys.filter(reach.contains).isEmpty else {
                    stored = false
                    break
                }
            }
            if stored { books.append(book) }
        }
        return SyncPriority(opening: openBooks).sorted(books).map(\.id)
    }

    /// Downloads ahead the files of `prefetchCandidates()`, at most `limit` books, one after another; a book that
    /// fails waits for the next time. Returns the books whose files came.
    @discardableResult
    public func prefetch(library: any SyncBackend, files: (any SyncBackend)?, options: SyncOptions = SyncOptions(),
                         limit: Int = 20) async -> [Book.ID] {
        var done: [Book.ID] = []
        for id in await prefetchCandidates().prefix(limit) {
            guard !Task.isCancelled, let book = store.book(id) else { break }
            if (try? await fetchFiles(of: book, library: library, files: files, options: options)) != nil { done.append(id) }
        }
        return done
    }

    /// What "Free space for books not opened in" would let go now ("shows what would be freed"): the
    /// books the inverse rule frees whose store copy the library records, without asking the store. The freeing
    /// itself still asks the store for each copy in that sync. Zero while the files stay in a store the user can
    /// empty by browsing, or only on the devices.
    public func freeSpacePreview(keepingBooksReadSince date: Date, keeping: Set<Book.ID> = []) async -> FilePlan.Item {
        guard let session = v2, let durable = session.places?.durable else { return FilePlan.Item() }
        let replica = session.replica
        let state = await replica.state
        let pending = Set(state.releaseIntents().map(\.sha))
        let held = session.holds.heldShas
        let requested = Set(session.memory.wants.map(\.b))
        let kept = keeping.union(session.cur).union(openBooks).union(aloudBooks.keys)
        let localOnly = localOnlyBooks
        var out = FilePlan.Item()
        for book in store.books where book.files.contains(where: store.hasLocalFile) {
            let inUse = kept.contains(book.id) || requested.contains(book.id)
            let recent = (book.lastRead ?? book.added) >= date || book.status == .reading || book.status == .toRead
            var bytes: Int64 = 0
            for file in book.files where store.hasLocalFile(file) {
                guard let sha = session.memory.hashes[file.id] else { continue }
                let importedHere = store.importedJournal.files.contains(file.id) || store.importedJournal.shas.contains(sha)
                let recorded = StoredCopy(json: state.value(SyncKey.stored(sha, durable.place))) != nil
                let rule = LocalEvict(optOn: true, inUse: inUse, importedHere: importedHere, onlyHere: !recorded, recent: recent,
                                      remoteConfirmedNow: recorded, releasePending: pending.contains(sha), hold: held.contains(sha),
                                      keepHere: localOnly.contains(book.id), browseSafe: durable.store.browseSafe)
                if rule.allows { bytes += Int64(file.byteCount) }
            }
            if bytes > 0 {
                out.books += 1
                out.bytes += bytes
            }
        }
        return out
    }
}
