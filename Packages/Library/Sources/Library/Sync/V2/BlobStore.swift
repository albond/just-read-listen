import Foundation
import Synchronization

// Book files and covers by the SHA-256 of their bytes. A blob is uploaded to a staging name and moved
// into place, or put straight at its final name when it is not there yet; it counts as stored only once `stat`
// shows it whole and the provider holds it (iCloud Drive: uploaded), and only then does the device record
// `x.<sha>.<place>`. Downloads go on from a `.part` file and
// are checked against the hash before they are used.

/// The names of content-addressed files.
public enum BlobName {
    /// The `x` place of the library backend.
    public static let library = "lib"
    /// In a head's `reach`: the library is CloudKit alone on that device (iCloud Drive off for the app), so a file
    /// relayed to it goes in as a CloudKit asset. Not a place of `x` records.
    public static let cloudOnly = "ck"

    /// Whether `text` is a SHA-256 in lower-case hex.
    public static func isSHA(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// `blobs/<s2>/<sha>.<ext>`.
    public static func blob(_ sha: String, ext: String) -> String {
        "blobs/\(sha.prefix(2))/\(sha)" + (ext.isEmpty ? "" : "." + ext)
    }

    /// `covers/<s2>/<sha>.jpg`.
    public static func cover(_ sha: String) -> String { "covers/\(sha.prefix(2))/\(sha).jpg" }

    /// The name a cover known by its hash has on a device.
    public static func coverFile(_ sha: String) -> String { "\(sha).jpg" }

    /// The hash a cover's local name carries, when it is named by it.
    public static func sha(ofCoverFile name: String) -> String? {
        guard name.hasSuffix(".jpg") else { return nil }
        let sha = String(name.dropLast(4))
        return isSHA(sha) ? sha : nil
    }

    /// The hash and extension of a blob's file name, `<sha>.<ext>`.
    public static func parse(_ name: String) -> (sha: String, ext: String)? {
        let sha = String(name.prefix(64))
        guard isSHA(sha) else { return nil }
        let rest = name.dropFirst(64)
        if rest.isEmpty { return (sha, "") }
        guard rest.first == "." else { return nil }
        return (sha, String(rest.dropFirst()))
    }

    /// The `x` place of a files backend: `files:` and 8 hex characters of the hash of where the library says the
    /// files are kept, which every device reads the same, however it reaches the server.
    public static func files(_ location: String) -> String {
        "files:" + SHA256Hex.of(location, prefixBytes: 4)
    }
}

/// The SHA-256 of files and data, in lower-case hex.
public enum BlobHash {
    public static func of(_ data: Data) -> String { SHA256Hex.of(data) }

    /// Reads the file in pieces of 1 MB. Returns the hash and the size.
    public static func of(fileAt url: URL) throws -> (sha: String, size: Int64) {
        try SHA256Hex.of(fileAt: url)
    }
}

/// The value of `x.<sha>.<place>`: a copy of `b` bytes was seen whole there at `at`.
public struct StoredCopy: Codable, Sendable, Hashable {
    public var b: Int64
    public var at: Date
    /// A copy put in the library store only to carry a file to a device that asked for it (a relay): it leaves
    /// through the release protocol as soon as that device holds the file. Earlier builds do not write it, and read
    /// past it.
    public var relay = false

    private enum CodingKeys: String, CodingKey { case b, at }

    public init(b: Int64, at: Date, relay: Bool = false) {
        self.b = b
        self.at = at
        self.relay = relay
    }

    public var json: JSONValue {
        var o: [String: JSONValue] = ["b": .int(b), "at": .date(at)]
        if relay { o["r"] = .bool(true) }
        return .object(o)
    }

    public init?(json: JSONValue?) {
        guard let o = json?.object, case .int(let b)? = o["b"], case .int(let ms)? = o["at"] else { return nil }
        self.init(b: b, at: Date(timeIntervalSince1970: Double(ms) / 1000), relay: o["r"]?.bool ?? false)
    }
}

/// Where the bytes to upload are.
public enum BlobSource: Sendable {
    case file(URL)
    case data(Data)
}

/// Content-addressed files on one backend.
public struct BlobStore: Sendable {
    public let backend: any SyncBackend
    /// The device whose staging folder uploads go through.
    public let me: Dev
    private let made: FolderMemo

    /// A blob of up to this size goes in one create-only write on a backend that cannot move files.
    static let directLimit: Int64 = 16 << 20

    public init(backend: any SyncBackend, me: Dev) {
        self.backend = backend
        self.me = me
        made = FolderMemo()
    }

    final class FolderMemo: Sendable {
        let folders = Mutex<Set<String>>([])
        func needs(_ folder: String) -> Bool { folders.withLock { $0.insert(folder).inserted } }
        func forget(_ folder: String) { _ = folders.withLock { $0.remove(folder) } }
    }

    /// Whether an entry is the whole file where it is kept: in place whole, and held by the provider, not only
    /// waiting on this device for an upload that may never come (a full iCloud).
    public static func whole(_ item: RemoteItem, size: Int64) -> Bool {
        item.uploaded && inPlace(item, size: size)
    }

    /// Whether the whole file is in place: its size, or a file still only in the cloud, which may not tell it.
    static func inPlace(_ item: RemoteItem, size: Int64) -> Bool {
        Int64(item.size) == size || (!item.downloaded && item.size == 0)
    }

    /// Whether the blob is in place whole.
    public func holds(_ sha: String, ext: String, size: Int64) async throws -> Bool {
        guard let item = try await backend.stat(BlobName.blob(sha, ext: ext)) else { return false }
        return Self.whole(item, size: size)
    }

    /// Puts the blob in place unless it is there already, and checks it. Returns true when the blob is in place
    /// whole: only then may an `x` record say so.
    @discardableResult
    public func put(_ source: BlobSource, sha: String, ext: String, size: Int64) async throws -> Bool {
        try await putWithOutcome(source, at: BlobName.blob(sha, ext: ext), size: size).stored
    }

    /// Puts a cover in place, unless it is there already.
    @discardableResult
    public func putCover(_ data: Data, sha: String) async throws -> Bool {
        try await putWithOutcome(.data(data), at: BlobName.cover(sha), size: Int64(data.count)).stored
    }

    func put(_ source: BlobSource, at path: String, size: Int64) async throws -> Bool {
        try await putWithOutcome(source, at: path, size: size).stored
    }

    /// What a put came to.
    struct PutOutcome: Sendable, Hashable {
        /// The copy is in place whole and the provider holds it: only then may an `x` record say so.
        var stored: Bool
        /// This call wrote the bytes.
        var sent: Bool
        /// The bytes are in place whole, but the provider (iCloud Drive) has not uploaded them yet.
        var awaitingUpload: Bool = false
        /// Why the provider is not uploading them, when it says.
        var uploadError: SyncError?
        /// Where the copy is, so a copy found waiting by two steps counts once.
        var path = ""
    }

    func putWithOutcome(_ source: BlobSource, at path: String, size: Int64) async throws -> PutOutcome {
        // In place whole already: stored once the provider holds it; until then it waits and is not written again.
        let existing = try await backend.stat(path)
        if let existing, Self.inPlace(existing, size: size) { return Self.outcome(existing, at: path, sent: false) }
        if existing == nil {
            try await place(source, at: path, size: size)
        }
        if let item = try await backend.stat(path), Self.inPlace(item, size: size) { return Self.outcome(item, at: path, sent: true) }
        // Part of the file is there (a write cut short): the only case where an immutable name is written again.
        try await write(source, to: path)
        guard let item = try await backend.stat(path), Self.inPlace(item, size: size) else { return PutOutcome(stored: false, sent: false, path: path) }
        return Self.outcome(item, at: path, sent: true)
    }

    private static func outcome(_ item: RemoteItem, at path: String, sent: Bool) -> PutOutcome {
        PutOutcome(stored: item.uploaded, sent: sent, awaitingUpload: !item.uploaded, uploadError: item.uploaded ? nil : item.uploadError,
                   path: path)
    }

    /// A new blob: staged and moved in where the backend moves files, otherwise put at its name once, refused when
    /// it is there already.
    private func place(_ source: BlobSource, at path: String, size: Int64) async throws {
        if let dav = backend as? WebDAVBackend {
            if dav.probe.move.withLock({ $0 }) != false {
                let folder = "tmp/\(me.text)"
                let staged = "\(folder)/\(UUID().uuidString.lowercased())"
                var stagedOK = false
                do {
                    if made.needs(folder) { try await dav.ensureFolder(folder) }
                    try await write(source, to: staged)
                    stagedOK = true
                } catch SyncError.notFound {
                    made.forget(folder)
                } catch {
                    made.forget(folder)
                    throw error
                }
                if stagedOK {
                    do {
                        if try await dav.tryMove(staged, to: path) { return }
                        try? await dav.remove(staged)
                    } catch {
                        try? await dav.remove(staged)
                        throw error
                    }
                }
            }
        } else if backend.caps.contains(.move) {
            let folder = "tmp/\(me.text)"
            if made.needs(folder) { try await backend.ensureFolder(folder) }
            let staged = "\(folder)/\(UUID().uuidString.lowercased())"
            try await write(source, to: staged)
            do {
                try await backend.move(staged, to: path)
            } catch {
                try? await backend.remove(staged)
                throw error
            }
            return
        }
        switch source {
        case .data(let data):
            try await backend.write(data, to: path, mode: .createOnly)
        case .file(let url) where size <= Self.directLimit:
            try await backend.write(Data(contentsOf: url), to: path, mode: .createOnly)
        case .file(let url):
            // Too large to hold in memory: checked first, which an immutable name allows, as two writers write the same bytes.
            try await backend.upload(url, to: path)
        }
    }

    private func write(_ source: BlobSource, to path: String) async throws {
        switch source {
        case .data(let data): try await backend.write(data, to: path)
        case .file(let url): try await backend.upload(url, to: path)
        }
    }

    /// Downloads the blob to `target`, going on from what `part` holds when the backend can, and checks the bytes
    /// against the hash. A mismatch deletes the part and fetches the whole file once more.
    public func fetch(_ sha: String, ext: String, to target: URL, part: URL, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        try await fetch(BlobName.blob(sha, ext: ext), sha: sha, to: target, part: part, progress: progress)
    }

    public func fetchCover(_ sha: String, to target: URL, part: URL) async throws {
        try await fetch(BlobName.cover(sha), sha: sha, to: target, part: part, progress: nil)
    }

    func fetch(_ path: String, sha: String, to target: URL, part: URL, progress: (@Sendable (Double) -> Void)?) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
        for attempt in 0..<2 {
            var offset: Int64 = 0
            if attempt == 0, backend.caps.contains(.range), let size = (try? fm.attributesOfItem(atPath: part.path))?[.size] as? Int64 {
                offset = size
            } else {
                try? fm.removeItem(at: part)
            }
            try await backend.download(path, to: part, from: offset, progress: progress)
            let (got, _) = try BlobHash.of(fileAt: part)
            if got == sha {
                try? fm.removeItem(at: target)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: part, to: target)
                return
            }
            try? fm.removeItem(at: part)
        }
        throw SyncError.other("A file downloaded from the sync folder did not match its checksum.")
    }

    /// Takes a file of format 1 (`files/<stored name>` or `current/<stored name>`) into its content-addressed place
    /// without uploading it again: its size must match the local copy, and so must its first and last 64 KB
    /// where the backend reads ranges. When the blob is there already, the old copy goes once the blob is checked.
    /// Returns true when the blob is in place whole.
    public func adopt(_ legacy: String, local: URL, sha: String, ext: String, size: Int64) async throws -> Bool {
        let path = BlobName.blob(sha, ext: ext)
        if let item = try await backend.stat(path) {
            if Self.whole(item, size: size) {
                try await backend.remove(legacy)
                return true
            }
            // In place but not uploaded yet: the old copy, which may be the only one the provider holds, is left as
            // it is, and the blob waits for its upload (`putWithOutcome`).
            if Self.inPlace(item, size: size) { return false }
        }
        guard let item = try await backend.stat(legacy), Self.whole(item, size: size) else { return false }
        if item.downloaded, try await !sameEnds(legacy, local: local, size: size) { return false }
        try await backend.move(legacy, to: path)
        guard let moved = try await backend.stat(path) else { return false }
        return Self.whole(moved, size: size)
    }

    /// Whether the first and last 64 KB of a remote file are those of the local one.
    func sameEnds(_ path: String, local: URL, size: Int64) async throws -> Bool {
        let span = Int64(64 * 1024)
        let handle = try FileHandle(forReadingFrom: local)
        defer { try? handle.close() }
        var ranges: [(Int64, Int)] = [(0, Int(min(span, size)))]
        if size > span { ranges.append((max(span, size - span), Int(min(span, size - span)))) }
        for (offset, length) in ranges {
            try handle.seek(toOffset: UInt64(offset))
            let mine = try handle.read(upToCount: length) ?? Data()
            let theirs = try await backend.read(path, offset: offset, length: length)
            if mine != theirs { return false }
        }
        return true
    }
}
