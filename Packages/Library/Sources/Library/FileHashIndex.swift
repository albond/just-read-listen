import Foundation
import ReaderCore

// One book per file content: before a file is added, its hash is looked up among every library
// book, whether or not this device holds the book's copy. The hashes come from the library itself (the hash a sync
// names for each file, which every device sees) and from the files imported here, and are kept on this device, so
// the look-up works before the sync of this launch has run.

extension LibraryStore {
    var fileHashesURL: URL { root.appendingPathComponent("file-hashes.json") }

    /// The hashes of the shelf's files as kept on this device, loaded on first use.
    var knownFileHashes: [UUID: String] {
        if let loaded = fileHashIndex { return loaded }
        let read = (try? Data(contentsOf: fileHashesURL)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        var out: [UUID: String] = [:]
        for (key, sha) in read { if let id = UUID(uuidString: key), BlobName.isSHA(sha) { out[id] = sha } }
        fileHashIndex = out
        return out
    }

    /// Notes the hashes of files (by file id): those a sync names for the library's files, and those of files imported
    /// here. Only the files of books on the shelf or in Recently Deleted are kept. Written only when it changed.
    public func noteFileHashes(_ hashes: [UUID: String]) {
        guard !hashes.isEmpty else { return }
        var index = knownFileHashes
        let before = index
        let ids = Set(books.flatMap { $0.files.map(\.id) }).union(recentlyDeleted.flatMap { $0.book.files.map(\.id) })
        for (id, sha) in hashes where ids.contains(id) && BlobName.isSHA(sha) { index[id] = sha }
        index = index.filter { ids.contains($0.key) }
        guard index != before else { return }
        fileHashIndex = index
        let saved = Dictionary(uniqueKeysWithValues: index.map { ($0.key.uuidString, $0.value) })
        if let data = try? ISO8601JSON.sortedEncoder.encode(saved) { try? data.write(to: fileHashesURL, options: .atomic) }
    }

    /// The shelf's files by the hash of their bytes, as far as it is known here: a copy on this device or not.
    func shelfFilesByHash() -> [String: (book: Book.ID, file: UUID)] {
        let index = knownFileHashes
        var out: [String: (book: Book.ID, file: UUID)] = [:]
        for book in books {
            for file in book.files {
                guard let sha = index[file.id], out[sha] == nil else { continue }
                out[sha] = (book.id, file.id)
            }
        }
        return out
    }

    /// The shelf's book and file that hold these bytes in the library, by the library's hash or by the content id
    /// the bytes name (`ContentID`); nil when the library has no such file.
    func shelfFile(withHash sha: String, in byHash: [String: (book: Book.ID, file: UUID)]) -> (book: Book.ID, file: UUID)? {
        if let found = byHash[sha] { return found }
        let book = ContentID.book(sha: sha), file = ContentID.file(sha: sha, book: book)
        guard let index = shelfIndex(of: book), books[index].files.contains(where: { $0.id == file }) else { return nil }
        return (book, file)
    }

    /// The end of the name an import writes a copy under before it gives the copy its own.
    nonisolated static let importingSuffix = ".importing"

    /// Copies an import was still writing when it was stopped (the app killed): imports run one at a time, so none is
    /// being written now. Each is only part of a file the book's source still has.
    func removeUnfinishedCopies() {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: filesFolder.path) else { return }
        for name in names where name.hasPrefix(".") && name.hasSuffix(Self.importingSuffix) {
            try? fm.removeItem(at: filesFolder.appendingPathComponent(name))
        }
    }

    /// Puts the staged copy of an import in place of a shelf file whose copy is not here. Its bytes are the file's: their
    /// hash is the one the library names for it. False when the copy could not be put there.
    func placeHeldCopy(_ staged: URL, as file: BookFile, sha: String) -> Bool {
        let target = fileURL(file)
        guard !storedLibraryUnreadable, !FileManager.default.fileExists(atPath: target.path),
              (try? FileManager.default.moveItem(at: staged, to: target)) != nil else { return false }
        Self.storedHashes.withLock { $0[target.path] = sha }
        return true
    }
}
