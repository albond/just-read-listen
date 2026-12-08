import Foundation
import ReaderCore

/// The archive kinds an import can open to find the books inside.
public enum ArchiveKind: String, Sendable, CaseIterable {
    case zip, rar, sevenZip

    /// Detects an archive from its file name. A book that is itself zipped (`.fb2.zip`, `.fbz`) and the comic
    /// book archives (`.cbz`, `.cbr`, `.cb7`) are not archives of books.
    public init?(fileName: String) {
        let lower = fileName.lowercased()
        guard BookFormat(fileName: lower) == nil else { return nil }
        if lower.hasSuffix(".zip") { self = .zip }
        else if lower.hasSuffix(".rar") { self = .rar }
        else if lower.hasSuffix(".7z") { self = .sevenZip }
        else { return nil }
    }

    /// Detects an archive from its first bytes.
    public init?(signature data: Data) {
        let bytes = [UInt8](data.prefix(8))
        if bytes.starts(with: [0x50, 0x4B, 0x03, 0x04]) || bytes.starts(with: [0x50, 0x4B, 0x05, 0x06]) { self = .zip }
        else if bytes.starts(with: Array("Rar!".utf8) + [0x1A, 0x07]) { self = .rar }
        else if bytes.starts(with: [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) { self = .sevenZip }
        else { return nil }
    }

    /// File name extensions of archives, without the dot, as for a file picker.
    public static let fileExtensions = ["zip", "rar", "7z"]

    nonisolated(unsafe) private static let followingVolumePattern = /(?i).*\.part([0-9]+)\.rar/

    /// A volume of a multi-volume RAR set after the first ("x.part2.rar"): opening the first reads it too.
    public static func isFollowingVolume(_ fileName: String) -> Bool {
        guard let match = fileName.wholeMatch(of: followingVolumePattern), let number = Int(match.1) else { return false }
        return number > 1
    }
}

/// Why the books inside an archive cannot be taken out.
public enum ArchiveError: Error, Equatable, Sendable, LocalizedError {
    /// The archive, or every book in it, needs a password.
    case encrypted
    /// The archive uses a method this reader does not decode.
    case unsupported(String)
    /// The archive is cut short or broken.
    case damaged
    /// The archive continues in a volume that is not next to it.
    case missingVolume

    public var errorDescription: String? {
        switch self {
        case .encrypted: String(localized: "This archive is protected with a password.", bundle: .main)
        case .unsupported(let what): String(localized: "This archive uses \(what), which cannot be unpacked.", bundle: .main)
        case .damaged: String(localized: "This archive is damaged.", bundle: .main)
        case .missingVolume: String(localized: "This archive continues in another part that was not found next to it.", bundle: .main)
        }
    }
}

/// One archive opened to take books out of it, whatever its kind. Entries are listed when it opens; nothing is
/// decompressed until an entry is extracted, and each entry is written to disk in pieces where the kind allows.
public final class BookArchive: Sendable {
    public struct Item: Sendable, Hashable {
        /// The path inside the archive, with `/` between folders.
        public let path: String
        public let size: Int
        /// The entry needs a password.
        public let isEncrypted: Bool
        fileprivate let key: Int

        fileprivate init(path: String, size: Int, isEncrypted: Bool, key: Int) {
            // "./a/b", "a//b" and "a\\b" are all "a/b".
            self.path = path.replacingOccurrences(of: "\\", with: "/").split(separator: "/")
                .filter { $0 != "." }.joined(separator: "/")
            self.size = size
            self.isEncrypted = isEncrypted
            self.key = key
        }

        /// The last part of the path.
        public var name: String { path.split(separator: "/").last.map(String.init) ?? path }
    }

    private enum Backing: Sendable {
        case zip(ZipArchive)
        case rar(RARArchive)
        case sevenZip(SevenZipArchive)
    }

    public let kind: ArchiveKind
    /// The files of the archive in archive order: no folders, no links.
    public let items: [Item]
    private let backing: Backing

    /// Opens an archive file; its kind is read from its first bytes, then from its name.
    public convenience init(url: URL) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard let kind = ArchiveKind(signature: data) ?? ArchiveKind(fileName: url.lastPathComponent) else { throw ArchiveError.damaged }
        if kind == .rar {
            // The following volumes are found next to the first.
            try self.init(rar: Self.mapped { try RARArchive(url: url) })
        } else {
            try self.init(data: data, kind: kind)
        }
    }

    public convenience init(data: Data, kind: ArchiveKind? = nil) throws {
        guard let kind = kind ?? ArchiveKind(signature: data) else { throw ArchiveError.damaged }
        switch kind {
        case .zip:
            let archive = try Self.mapped { try ZipArchive(data: data) }
            let items = archive.entries.enumerated().compactMap { index, entry -> Item? in
                guard !entry.path.hasSuffix("/") else { return nil }
                return Item(path: entry.path, size: entry.uncompressedSize, isEncrypted: entry.isEncrypted, key: index)
            }
            self.init(kind: .zip, items: items, backing: .zip(archive))
        case .rar:
            try self.init(rar: Self.mapped { try RARArchive(data: data) })
        case .sevenZip:
            let archive = try Self.mapped { try SevenZipArchive(data: data) }
            let items = archive.entries.enumerated().compactMap { index, entry -> Item? in
                guard !entry.isDirectory, !entry.isSymbolicLink else { return nil }
                return Item(path: entry.path, size: entry.size, isEncrypted: entry.isEncrypted, key: index)
            }
            self.init(kind: .sevenZip, items: items, backing: .sevenZip(archive))
        }
    }

    private convenience init(rar archive: RARArchive) {
        let items = archive.entries.enumerated().compactMap { index, entry -> Item? in
            guard !entry.isDirectory, !entry.isSymbolicLink else { return nil }
            return Item(path: entry.name, size: entry.size, isEncrypted: entry.isEncrypted, key: index)
        }
        self.init(kind: .rar, items: items, backing: .rar(archive))
    }

    private init(kind: ArchiveKind, items: [Item], backing: Backing) {
        self.kind = kind
        self.items = items
        self.backing = backing
    }

    /// Writes an entry to `url`, replacing what is there. A failed write leaves nothing behind.
    public func extract(_ item: Item, to url: URL) throws {
        if item.isEncrypted { throw ArchiveError.encrypted }
        let manager = FileManager.default
        try? manager.removeItem(at: url)
        do {
            switch backing {
            case .zip(let archive):
                // Inflated in pieces straight into the file: a large entry is never held whole.
                guard manager.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try Self.mapped { try archive.read(at: item.key) { try handle.write(contentsOf: $0) } }
                try handle.close()
            case .rar(let archive):
                let entry = archive.entries[item.key]
                guard manager.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try Self.mapped {
                    try archive.extract(entry) { chunk in
                        try handle.write(contentsOf: chunk)
                        return true
                    }
                }
                try handle.close()
            case .sevenZip(let archive):
                try Self.mapped { try archive.extract(archive.entries[item.key], to: url) }
            }
        } catch {
            try? manager.removeItem(at: url)
            throw error
        }
    }

    /// Frees the decoder memory the archive keeps between reads.
    public func releaseMemory() {
        switch backing {
        case .zip: break
        case .rar(let archive): archive.releaseMemory()
        case .sevenZip(let archive): archive.releaseCachedDecoder()
        }
    }

    /// Runs `body`, turning each reader's own errors into `ArchiveError`.
    private static func mapped<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as RARError {
            switch error {
            case .encrypted, .encryptedHeaders: throw ArchiveError.encrypted
            case .unsupported(let what): throw ArchiveError.unsupported(what)
            case .missingVolume: throw ArchiveError.missingVolume
            default: throw ArchiveError.damaged
            }
        } catch let error as SevenZipError {
            switch error {
            case .encrypted: throw ArchiveError.encrypted
            case .unsupported(let what): throw ArchiveError.unsupported(what)
            default: throw ArchiveError.damaged
            }
        } catch let error as FormatError {
            switch error {
            case .unsupported(let what) where what == "encrypted zip entry": throw ArchiveError.encrypted
            case .unsupported(let what): throw ArchiveError.unsupported(what)
            default: throw ArchiveError.damaged
            }
        }
    }
}
