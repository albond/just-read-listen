import Foundation
import Formats
import ReaderCore

// A device that receives a book before its cover showed the drawn cover even once the book's file was here: a
// downloaded file never gave its cover. Now the file's own cover stands in, on this device only:
// the library's record and the cover it names are not touched, nothing is synced, and the named cover wins as soon
// as it arrives. Stand-ins are a cache, not the reader's data: they may be dropped at any time.

extension LibraryStore {
    var standInFolder: URL { root.appendingPathComponent("CoverStandIns", isDirectory: true) }

    private func standInURL(_ id: Book.ID) -> URL { standInFolder.appendingPathComponent("\(id.uuidString).jpg") }

    /// The large stand-in cover of a book; it may not exist.
    func standInCoverURL(_ id: Book.ID) -> URL { standInURL(id) }

    /// The cover to show for a book in this size: the one the library names, or, while that has not reached this
    /// device, the stand-in from the book's own file. Nil for a book with the drawn cover.
    public func shownCoverURL(for book: Book, size: CoverSize) -> URL? {
        guard let name = book.coverName else { return nil }
        if standInCovers.contains(book.id), !FileManager.default.fileExists(atPath: coversFolder.appendingPathComponent(name).path) {
            return Self.coverURL(size, ofCover: standInURL(book.id))
        }
        return coverURL(for: book, size: size)
    }

    /// Looks for books whose named cover is not on this device while their file is, and gives each its file's own
    /// cover as a stand-in; drops the stand-ins whose named cover has arrived or whose book is gone. Each book's
    /// files are read for a cover at most once a launch.
    public func takeOwnCovers() async {
        // One pass at a time: a pass asked for meanwhile runs once this one is done.
        guard !standInPassRunning else {
            standInPassAgain = true
            return
        }
        standInPassRunning = true
        defer { standInPassRunning = false }
        repeat {
            standInPassAgain = false
            await standInPass()
        } while standInPassAgain
    }

    private func standInPass() async {
        struct Candidate: Sendable {
            var id: Book.ID
            var coverName: String
            /// The book's files, the newest first: the newest part of a book usually carries the current cover.
            var files: [(url: URL, format: BookFormat)]
        }
        let candidates = books.compactMap { book -> Candidate? in
            guard let name = book.coverName else { return nil }
            return Candidate(id: book.id, coverName: name, files: book.files.reversed().map { (fileURL($0), $0.format) })
        }
        let covers = coversFolder
        let folder = standInFolder
        let tried = standInTried
        let found = await Task.detached(priority: .utility) { () -> (shown: Set<Book.ID>, looked: Set<Book.ID>) in
            let fm = FileManager.default
            var shown: Set<Book.ID> = []
            var looked: Set<Book.ID> = []
            for candidate in candidates {
                if Task.isCancelled { break }
                guard !fm.fileExists(atPath: covers.appendingPathComponent(candidate.coverName).path) else { continue }
                let standIn = folder.appendingPathComponent("\(candidate.id.uuidString).jpg")
                if fm.fileExists(atPath: standIn.path) {
                    shown.insert(candidate.id)
                    continue
                }
                let here = candidate.files.filter { fm.fileExists(atPath: $0.url.path) }
                // Not downloaded yet: looked at again once a file arrives.
                guard !here.isEmpty, !tried.contains(candidate.id) else { continue }
                looked.insert(candidate.id)
                for file in here {
                    guard let picture = Self.coverPicture(of: file.url, format: file.format) else { continue }
                    try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
                    if Self.writeCover(Self.coverImages(picture), named: standIn.lastPathComponent, in: folder) {
                        shown.insert(candidate.id)
                        break
                    }
                }
            }
            // Stand-ins no book needs any more.
            let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
            for name in names {
                let stem = String(name.prefix(36))
                guard let id = UUID(uuidString: stem), !shown.contains(id) else { continue }
                try? fm.removeItem(at: folder.appendingPathComponent(name))
            }
            return (shown, looked)
        }.value
        standInTried.formUnion(found.looked)
        if found.shown != standInCovers { standInCovers = found.shown }
    }
}
