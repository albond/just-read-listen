import Formats
import Foundation
import ReaderCore
import Synchronization

/// How far an import has come, for the shelf to show while a large one runs.
public struct ImportProgress: Sendable, Equatable {
    /// 0...1 over the whole import.
    public var fraction: Double
    /// The file or archive being read.
    public var name: String
    /// True while books are taken out of an archive.
    public var unpacking: Bool

    public init(fraction: Double, name: String, unpacking: Bool) {
        self.fraction = fraction
        self.name = name
        self.unpacking = unpacking
    }
}

/// Passes progress from the import's background work to the shelf, at most a few times a second.
final class ImportProgressSink: Sendable {
    private let send: @Sendable (ImportProgress) -> Void
    private let last = Mutex<(time: ContinuousClock.Instant, fraction: Double)?>(nil)

    init(_ send: @escaping @Sendable (ImportProgress) -> Void) { self.send = send }

    func report(_ progress: ImportProgress) {
        let now = ContinuousClock.now
        let due = last.withLock { last -> Bool in
            if let last, now - last.time < .milliseconds(100), abs(progress.fraction - last.fraction) < 0.05 { return false }
            last = (now, progress.fraction)
            return true
        }
        if due { send(progress) }
    }
}

extension LibraryStore {
    /// A file ready to be read: one the reader picked, or one taken out of an archive they picked.
    struct ImportCandidate: Sendable {
        var url: URL
        /// The name the book file had, kept as its original name.
        var name: String
        /// Taken out of an archive into the import's own folder, so it can be moved rather than copied.
        var unpacked: Bool
        /// The archive picked that it was taken out of.
        var archive: URL? = nil
    }

    /// What reading a file found: a book, or why it was not taken.
    enum Inspection: Sendable {
        case book(Inspected)
        case refused(ImportReport.Skip)
    }

    /// Deepest archive inside an archive that is still opened.
    nonisolated static let archiveDepth = 3

    /// Whether a file can be imported: a book, or an archive of books.
    public nonisolated static func isImportable(fileName: String) -> Bool {
        BookFormat(fileName: fileName) != nil || ArchiveKind(fileName: fileName) != nil
    }

    /// Opens the archives among `urls` into `workspace` and lists every file to read, in the order given and,
    /// inside an archive, in natural path order. Archives that give nothing are reported; so are those of `urls`
    /// with a book that could not be written out (`notCopied`: the disk full, say), not the archive's fault.
    nonisolated static func expand(_ urls: [URL], workspace: URL, progress: ImportProgressSink?)
        -> (candidates: [ImportCandidate], skips: [ImportReport.Skip], notCopied: [URL]) {
        var candidates: [ImportCandidate] = []
        var skips: [ImportReport.Skip] = []
        var notCopied: [URL] = []
        // The later volumes of a RAR set are read through the first; alone they cannot be opened.
        let firstVolumes = Set(urls.compactMap { url -> String? in
            let name = url.lastPathComponent
            guard ArchiveKind(fileName: name) == .rar, !ArchiveKind.isFollowingVolume(name) else { return nil }
            return volumeSetName(name)
        })
        let archives = urls.filter { ArchiveKind(fileName: $0.lastPathComponent) != nil }
        var opened = 0
        var counter = 0
        for url in urls {
            let name = url.lastPathComponent
            guard ArchiveKind(fileName: name) != nil else {
                candidates.append(ImportCandidate(url: url, name: name, unpacked: false))
                continue
            }
            if ArchiveKind.isFollowingVolume(name) {
                if !firstVolumes.contains(volumeSetName(name)) {
                    skips.append(.init(name: name, reason: .archive, message: ArchiveError.missingVolume.errorDescription))
                }
                continue
            }
            let share = (start: Double(opened) / Double(archives.count), width: 1 / Double(archives.count))
            opened += 1
            SecurityScopedAccess.withAccess(to: url) {
                var written = true
                unpack(url, name: name, from: url, into: workspace, depth: 0, counter: &counter, candidates: &candidates, skips: &skips,
                       written: &written) { done in
                    progress?.report(ImportProgress(fraction: share.start + share.width * done, name: name, unpacking: true))
                }
                if !written { notCopied.append(url) }
            }
        }
        return (candidates, skips, notCopied)
    }

    /// "Road.part2.rar" and "Road.part01.rar" are both of the set "road".
    nonisolated private static func volumeSetName(_ name: String) -> String {
        name.replacing(/(?i)\.part[0-9]+\.rar$/, with: "").lowercased()
    }

    /// Takes the books out of one archive, and out of the archives inside it; `picked` is the archive picked.
    /// `written` turns false when a book could not be written out for a reason other than the archive.
    nonisolated private static func unpack(_ url: URL, name: String, from picked: URL, into workspace: URL, depth: Int, counter: inout Int,
                                           candidates: inout [ImportCandidate], skips: inout [ImportReport.Skip],
                                           written: inout Bool, progress: (Double) -> Void) {
        let archive: BookArchive
        do {
            archive = try BookArchive(url: url)
        } catch {
            skips.append(.init(name: name, reason: .archive, message: archiveMessage(error)))
            return
        }
        defer { archive.releaseMemory() }
        let books = archive.items.filter { item in
            let parts = item.path.split(separator: "/")
            guard !parts.contains(where: { $0.hasPrefix(".") || $0 == "__MACOSX" }) else { return false }
            if ArchiveKind(fileName: item.name) != nil { return depth + 1 < archiveDepth && !ArchiveKind.isFollowingVolume(item.name) }
            return BookFormat(fileName: item.name) != nil
        }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        guard !books.isEmpty else {
            skips.append(.init(name: name, reason: .archive, message: String(localized: "There are no books in this archive.", bundle: .main)))
            return
        }
        if books.allSatisfy(\.isEncrypted) {
            skips.append(.init(name: name, reason: .archive, message: ArchiveError.encrypted.errorDescription))
            return
        }
        let total = max(books.reduce(0) { $0 + max($1.size, 1) }, 1)
        var done = 0
        for item in books {
            defer {
                done += max(item.size, 1)
                progress(Double(done) / Double(total))
            }
            if item.isEncrypted {
                skips.append(.init(name: item.name, reason: .protected, message: ArchiveError.encrypted.errorDescription))
                continue
            }
            // Each file in a folder of its own, so two books of the same name in different folders both arrive.
            counter += 1
            let folder = workspace.appendingPathComponent(String(counter), isDirectory: true)
            let destination = folder.appendingPathComponent(item.name)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try archive.extract(item, to: destination)
            } catch {
                if !(error is ArchiveError) { written = false }
                skips.append(.init(name: item.name, reason: .unreadable, message: archiveMessage(error)))
                continue
            }
            if ArchiveKind(fileName: item.name) != nil {
                unpack(destination, name: item.name, from: picked, into: workspace, depth: depth + 1, counter: &counter,
                       candidates: &candidates, skips: &skips, written: &written) { _ in }
                try? FileManager.default.removeItem(at: destination)
            } else {
                candidates.append(ImportCandidate(url: destination, name: item.name, unpacked: true, archive: picked))
            }
        }
    }

    nonisolated private static func archiveMessage(_ error: Error) -> String {
        (error as? ArchiveError)?.errorDescription ?? ArchiveError.damaged.errorDescription ?? ""
    }

    /// Reads a file's metadata off the main actor, or says why it cannot be imported.
    /// `generation` is the parser generation the book will be read with (`LibraryStore.writesGeneration`).
    nonisolated static func inspect(_ candidate: ImportCandidate, generation: Int = 0) -> Inspection {
        let url = candidate.url
        let name = candidate.name
        guard let format = BookFormat(fileName: name) else {
            return .refused(.init(name: name, reason: .unreadable, message: nil))
        }
        return SecurityScopedAccess.withAccess(to: url) {
            if BookProtection.isProtected(url: url, format: format) {
                return .refused(.init(name: name, reason: .protected, message: ProtectedBookError().errorDescription))
            }
            let content: any BookContent
            do {
                // The file may sit under another name than the one it is added under (taken out of an archive,
                // received from another app); the book is named after the latter.
                content = try BookOpener.open(url: url, format: format, options: OpenOptions().with(model: format.isPaged ? 0 : generation),
                                              context: OpenContext(displayName: name))
            } catch {
                if BookProtection.isProtection(error) {
                    return .refused(.init(name: name, reason: .protected, message: (error as? LocalizedError)?.errorDescription))
                }
                return .refused(.init(name: name, reason: .unreadable, message: (error as? LocalizedError)?.errorDescription))
            }
            // A book of pages carries no cover picture of its own: its cover page is drawn instead.
            let cover = content.metadata.cover ?? (content as? PageBookContent)?.coverImage()
            let covers = cover.map(coverImages) ?? [:]
            return .book(Inspected(source: url, name: name, format: format, metadata: content.metadata,
                                   chapterCount: content.chapters.count, automatic: content.chapters.contains { $0.automatic },
                                   covers: covers, coverPrint: covers[.large].flatMap(coverPrint), coverThumb: coverThumb(covers)))
        }
    }

    /// Reads many files a few at a time, keeping their order.
    nonisolated static func inspectAll(_ candidates: [ImportCandidate], progress: ImportProgressSink?, start: Double,
                                       generation: Int = 0) async -> [Inspection] {
        guard !candidates.isEmpty else { return [] }
        // Opening a book can hold its text and cover in memory: a few at once keep the cores busy without piling up.
        let width = min(max(ProcessInfo.processInfo.activeProcessorCount / 2, 2), 4)
        var results = [Inspection?](repeating: nil, count: candidates.count)
        await withTaskGroup(of: (Int, Inspection).self) { group in
            var next = 0
            var done = 0
            func add() {
                guard next < candidates.count else { return }
                let index = next
                let candidate = candidates[index]
                next += 1
                group.addTask { (index, inspect(candidate, generation: generation)) }
            }
            for _ in 0..<width { add() }
            for await (index, inspection) in group {
                results[index] = inspection
                done += 1
                progress?.report(ImportProgress(fraction: start + (1 - start) * Double(done) / Double(candidates.count),
                                                name: candidates[index].name, unpacking: false))
                add()
            }
        }
        return results.map { $0 ?? .refused(.init(name: "", reason: .unreadable, message: nil)) }
    }
}
