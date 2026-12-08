import Foundation

/// Comic book ZIP adapter backed by the unified `ZipArchive` reader: hands stored entries directly to ImageIO
/// from the memory-mapped file without copying, and supports partial prefix inflation for image header probing.
struct ComicZip: Sendable {
    typealias Entry = ZipArchive.Entry

    let archive: ZipArchive

    var file: MappedBytes { archive.file }
    var entries: [Entry] { archive.entries }

    static var largestEntry: Int { ZipArchive.maxEntryBytes }

    init(file: MappedBytes) throws {
        do {
            archive = try ZipArchive(file: file, allowEmpty: false)
        } catch {
            throw PageBookError.damaged
        }
    }

    /// The whole entry: a stored one is the mapped bytes themselves, a deflated one is inflated.
    func bytes(_ entry: Entry) throws -> ComicBytes {
        if entry.isEncrypted { throw PageBookError.protected }
        let range: Range<Int>
        do {
            range = try archive.bodyRange(of: entry)
        } catch {
            throw PageBookError.damaged
        }
        switch entry.method {
        case 0:
            return .mapped(archive.file, range)
        case 8:
            guard entry.size > 0, entry.size <= Self.largestEntry, !range.isEmpty else { throw PageBookError.damaged }
            do {
                let data = try archive.inflateWhole(range, expected: entry.size, name: entry.path)
                return .data(data)
            } catch {
                throw PageBookError.damaged
            }
        default:
            throw PageBookError.unsupported("ZIP compression method \(entry.method)")
        }
    }

    /// At least the first `length` bytes of an entry (all of it when stored), and whether that is all of it.
    func prefix(_ entry: Entry, length: Int) throws -> (bytes: ComicBytes, complete: Bool) {
        if entry.method == 8, entry.size > length {
            if entry.isEncrypted { throw PageBookError.protected }
            do {
                let range = try archive.bodyRange(of: entry)
                let data = try archive.inflatePrefix(range, upTo: length)
                return (.data(data), false)
            } catch {
                throw PageBookError.damaged
            }
        }
        return (try bytes(entry), true)
    }
}
