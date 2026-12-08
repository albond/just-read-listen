import Foundation
import ReaderCore

/// The book files that first entered the library on this device ("ImportedHere"): by file id, and
/// by the SHA-256 of their bytes once a sync has worked it out. Kept on this device only and never synced; only
/// added to. Freeing space by itself will never take such a file off this device. When the journal starts, every
/// file this device holds counts as imported here, as where it first came in is not known.
public struct ImportedJournal: Codable, Sendable, Hashable {
    public var started: Date
    public var files: Set<UUID> = []
    public var shas: Set<String> = []

    public init(started: Date, files: Set<UUID> = [], shas: Set<String> = []) {
        self.started = started
        self.files = files
        self.shas = shas
    }
}

extension LibraryStore {
    var importedURL: URL { root.appendingPathComponent("imported.json") }

    /// The journal as kept; started now from the files held here when there is none yet. Not loaded yet
    /// (`started` is `.distantPast`) while it, or the shelf it starts from, cannot be read.
    func readImportedJournal() -> ImportedJournal {
        let fm = FileManager.default
        if fm.fileExists(atPath: importedURL.path) {
            // Unreadable for now (data protection before the first unlock, an I/O error): left as it is, read later.
            guard let data = try? Data(contentsOf: importedURL) else { return ImportedJournal(started: .distantPast) }
            if let read = try? ISO8601JSON.decoder.decode(ImportedJournal.self, from: data) { return read }
            // Damaged: kept aside, never written over.
            let aside = root.appendingPathComponent("imported-unreadable-\(Int(Date.now.timeIntervalSince1970)).json")
            try? fm.moveItem(at: importedURL, to: aside)
        }
        // Not started while the shelf may lack books the library file holds: their files would be left out.
        guard !storedLibraryUnreadable else { return ImportedJournal(started: .distantPast) }
        let held = books.flatMap(\.files).filter(hasLocalFile).map(\.id)
        let journal = ImportedJournal(started: clock(), files: Set(held))
        writeImportedJournal(journal)
        return journal
    }

    func writeImportedJournal(_ journal: ImportedJournal) {
        if let data = try? ISO8601JSON.sortedEncoder.encode(journal) { try? data.write(to: importedURL, options: .atomic) }
    }

    /// Loads the journal if it was not loaded yet, keeping what was noted meanwhile. False while it still cannot be
    /// (nothing is written then, so a journal that cannot be read for now is never written over).
    @discardableResult
    func loadImportedJournal() -> Bool {
        guard importedJournal.started == .distantPast else { return true }
        let read = readImportedJournal()
        guard read.started != .distantPast else { return false }
        importedJournal = ImportedJournal(started: read.started, files: read.files.union(importedJournal.files),
                                          shas: read.shas.union(importedJournal.shas))
        if importedJournal != read { writeImportedJournal(importedJournal) }
        return true
    }

    /// Notes files imported here now.
    func noteImported(_ ids: some Sequence<UUID>) {
        let loaded = loadImportedJournal()
        let before = importedJournal
        importedJournal.files.formUnion(ids)
        if loaded, importedJournal != before { writeImportedJournal(importedJournal) }
    }

    /// Takes in the hashes a sync worked out, for the files imported here.
    public func noteImportedHashes(_ hashes: [UUID: String]) {
        let loaded = loadImportedJournal()
        let before = importedJournal
        for id in importedJournal.files { if let sha = hashes[id] { importedJournal.shas.insert(sha) } }
        if loaded, importedJournal != before { writeImportedJournal(importedJournal) }
    }

    /// Whether the file with these bytes first entered the library on this device.
    public func importedHere(sha: String) -> Bool { importedJournal.shas.contains(sha) }

    /// Whether this file first entered the library on this device.
    public func importedHere(_ file: BookFile) -> Bool { importedJournal.files.contains(file.id) }
}
