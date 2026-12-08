import Foundation
import ReaderCore

// The books being read, kept whole in the library's own folder while the book files live elsewhere (a server,
// or only the devices), so any device can open them. Each device lists its current books in
// `current/<device>.json`; a file leaves `current/` only when no device lists its book and the files backend
// holds it whole.

extension SyncEngine {
    /// The file name of this device's current list.
    var currentListName: String { Self.safeName(deviceID) + ".json" }

    func syncCurrent(_ library: any SyncBackend, _ mode: FilesMode, current: Set<Book.ID>, books: [UUID: RemoteItem],
                     unreadable: Bool, now: Date, report: inout SyncReport) async throws {
        let items = try await library.list("current")
        let own = currentListName
        let lists = items.filter { !$0.isFolder && $0.name.hasSuffix(".json") && !$0.name.hasPrefix(".") }
        let files = Dictionary(items.filter { !$0.isFolder && !$0.name.hasSuffix(".json") && !$0.name.hasPrefix(".") }.map { ($0.name, $0) },
                               uniquingKeysWith: { a, _ in a })

        // This device's list: none while the files live in the library's folder anyway.
        let mine: [UUID] = mode.isLibrary ? [] : store.books.map(\.id).filter { current.contains($0) }.sorted { $0.uuidString < $1.uuidString }
        let listed = lists.contains { $0.name == own }
        if mine.isEmpty {
            if listed { try await library.remove("current/\(own)") }
            state.ownCurrent = []
            state.ownCurrentWritten = nil
        } else {
            let stale = state.ownCurrentWritten.map { now.timeIntervalSince($0) > Self.currentRenewal } ?? true
            if !listed || state.ownCurrent != mine || stale {
                // The list goes first, so no other device takes the files that follow for ones nobody reads.
                let list = CurrentList(device: deviceID, updated: now, books: mine)
                try await library.write(try SyncCoding.encode(list), to: "current/\(own)")
                state.ownCurrent = mine
                state.ownCurrentWritten = now
            }
        }

        // The other devices' lists, read when they changed; one not renewed for long counts as gone.
        var known = state.currentLists ?? [:]
        var wanted = Set(mine)
        var doubtful = unreadable
        let names = Set(lists.map(\.name))
        known = known.filter { names.contains($0.key) }
        for item in lists where item.name != own {
            if known[item.name]?.signature != item.signature {
                guard let data = try? await library.read("current/\(item.name)"),
                      let list = try? SyncCoding.decode(CurrentList.self, from: data) else {
                    // A list that cannot be read now may name any book: nothing is taken out this time.
                    doubtful = true
                    known[item.name] = nil
                    continue
                }
                known[item.name] = SyncState.CurrentListState(signature: item.signature, list: list)
            }
            guard let list = known[item.name]?.list else { continue }
            if now.timeIntervalSince(list.updated) > Self.currentLifetime {
                try await library.remove("current/\(item.name)")
                known[item.name] = nil
                continue
            }
            wanted.formUnion(list.books)
        }
        state.currentLists = known

        // The files those books need. A book with a map this device could not read leaves nothing to go on.
        var needed: Set<String> = []
        for id in wanted {
            if let book = store.book(id) {
                needed.formUnion(book.files.map(\.storedName))
            } else if let sync = state.books[id] {
                needed.formUnion(sync.files)
            } else if books[id] != nil, state.gone[id] == nil {
                doubtful = true
            }
            // No map at all: the book is gone from the library, and its files with it.
        }

        // This device's current files the folder lacks, from its own copies only.
        let uploads = mine.compactMap { store.book($0) }.flatMap(\.files).filter { file in
            files[file.storedName] == nil && store.hasLocalFile(file)
        }
        let local = uploads.map { (url: store.fileURL($0), name: $0.storedName) }
        report.currentUp = try await Self.concurrently(local, limit: 2) { upload in
            try await library.upload(upload.url, to: "current/\(upload.name)")
        }.count

        // Files of books no device reads any more, each only once the files backend holds it whole now. With the
        // files only on the devices, `current/` may hold the one copy outside a device that is gone: nothing leaves.
        guard !doubtful, let durable = mode.backend(library) else { return }
        for name in files.keys.sorted() where !needed.contains(name) {
            guard let current = files[name], let kept = try? await durable.stat("files/\(name)"),
                  !kept.isFolder, BlobStore.whole(kept, size: Int64(current.size)) else { continue }
            try await library.remove("current/\(name)")
            report.currentRemoved += 1
        }
    }
}
