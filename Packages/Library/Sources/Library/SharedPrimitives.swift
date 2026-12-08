import CryptoKit
import Foundation
import Synchronization

/// Fast lower-case hexadecimal SHA-256 formatting without `String(format:)`.
enum SHA256Hex {
    private static let digits: [UInt8] = Array("0123456789abcdef".utf8)

    static func hex(_ bytes: some Sequence<UInt8>) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(64)
        for byte in bytes {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func of(_ data: Data) -> String {
        hex(SHA256.hash(data: data))
    }

    static func of(_ data: Data, prefixBytes: Int) -> String {
        hex(SHA256.hash(data: data).prefix(prefixBytes))
    }

    static func of(_ text: String, prefixBytes: Int) -> String {
        of(Data(text.utf8), prefixBytes: prefixBytes)
    }

    /// Streams a file in 1 MB chunks, returning its lower-case SHA-256 hex digest and byte size.
    static func of(fileAt url: URL) throws -> (sha: String, size: Int64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var size: Int64 = 0
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
            size += Int64(chunk.count)
        }
        return (hex(hasher.finalize()), size)
    }
}

/// Ids of books and files taken from a file's bytes: the SHA-256 the library already names the file by
/// (`ContentHash`). The same file added on several devices before they synced is then one book with one file in the
/// library, not one book per device. Name-based UUIDs (RFC 9562, version 8) of that hash.
public enum ContentID {
    /// The id of a book made from a file with these bytes.
    public static func book(sha: String) -> UUID { make("book|" + sha) }

    /// The id of the file with these bytes in `book`. Each book has its own, so the same bytes in two books stay two
    /// files, which a sync folds into one book (`ReplicaState.duplicateMerges`).
    public static func file(sha: String, book: UUID) -> UUID { make("file|" + book.uuidString + "|" + sha) }

    static func make(_ name: String) -> UUID {
        var b = Array(SHA256.hash(data: Data(name.utf8)).prefix(16))
        b[6] = (b[6] & 0x0F) | 0x80
        b[8] = (b[8] & 0x3F) | 0x80
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }
}

/// A file's size and last change, read from the file system each time without its bytes: the same before and after a
/// step means nothing wrote to the file in between.
struct FileStamp: Sendable, Equatable {
    var size: Int
    var modified: Date

    static func of(_ url: URL) -> FileStamp? {
        SecurityScopedAccess.withAccess(to: url) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = attributes[.size] as? Int, let modified = attributes[.modificationDate] as? Date else { return nil }
            return FileStamp(size: size, modified: modified)
        }
    }
}

/// 64-bit FNV-1a hash, stable across launches and platforms.
enum FNV1a {
    static let offsetBasis: UInt64 = 0xCBF2_9CE4_8422_2325
    static let prime: UInt64 = 0x0100_0000_01B3

    static func hash(_ bytes: some Sequence<UInt8>) -> UInt64 {
        var h = offsetBasis
        for byte in bytes {
            h ^= UInt64(byte)
            h &*= prime
        }
        return h
    }

    static func hash(_ text: String) -> UInt64 {
        hash(text.utf8)
    }
}

/// Shared ISO-8601 JSON coders used by the shelf, viewer places, and format 1 sync records.
enum ISO8601JSON {
    static let sortedEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    static let fastEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

/// Crash-safe file replacement: write temporary file, `fsync` file, close, atomic `rename`, and `fsync` parent folder.
enum DurableFile {
    static func write(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let folder = url.deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: temporary.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            let handle = try FileHandle(forWritingTo: temporary)
            do {
                try handle.write(contentsOf: data)
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            guard rename(temporary.path, url.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            syncDirectory(folder)
        } catch {
            try? fm.removeItem(at: temporary)
            throw error
        }
    }

    static func syncDirectory(_ folder: URL) {
        let fd = open(folder.path, O_RDONLY)
        guard fd >= 0 else { return }
        _ = fsync(fd)
        _ = close(fd)
    }
}

/// Reference-counted security-scoped URL access so concurrent readers on the same URL never revoke access early.
enum SecurityScopedAccess {
    private struct Entry {
        var count: Int
        var started: Bool
    }

    private static let active = Mutex<[URL: Entry]>([:])

    static func withAccess<T>(to url: URL, _ body: () throws -> T) rethrows -> T {
        let key = url.standardizedFileURL
        active.withLock { map in
            if var entry = map[key] {
                entry.count += 1
                map[key] = entry
            } else {
                let started = url.startAccessingSecurityScopedResource()
                map[key] = Entry(count: 1, started: started)
            }
        }
        defer {
            let shouldStop = active.withLock { map -> Bool in
                guard var entry = map[key] else { return false }
                entry.count -= 1
                if entry.count <= 0 {
                    map[key] = nil
                    return entry.started
                }
                map[key] = entry
                return false
            }
            if shouldStop {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return try body()
    }
}
