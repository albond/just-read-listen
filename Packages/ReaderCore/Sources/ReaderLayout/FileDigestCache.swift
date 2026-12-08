import Foundation

/// The digests of stored book files, kept in `files.json` by the file's name, byte
/// count and modification date: a library's stored file never changes, so its bytes are read once, off the open path,
/// at the lowest priority. A changed size or date reads them again.
public actor FileDigestCache {
    struct Known: Codable, Sendable {
        var digest: String
        var used: Double
    }

    private let location: URL
    private var known: [String: Known] = [:]
    private var running: [String: Task<Data?, Never>] = [:]
    /// Files read, for tests.
    public private(set) var reads = 0
    static let limit = 4_096

    public init(root: URL) {
        location = root.appending(path: "files.json")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: location), let read = try? JSONDecoder().decode([String: Known].self, from: data) {
            known = read
        }
    }

    /// The digest of the file at `url`, read now at background priority unless known for its size and date.
    public func digest(of url: URL) async -> Data? {
        // A URL keeps the values it read once; a file written again since must be looked at afresh.
        var url = url
        url.removeAllCachedResourceValues()
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize else { return nil }
        let date = values.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
        let name = "\(url.lastPathComponent)|\(size)|\(date)"
        if let found = known[name], let data = Data(hex: found.digest) {
            known[name]?.used = Date().timeIntervalSinceReferenceDate
            return data
        }
        if let task = running[name] { return await task.value }
        let task = Task.detached(priority: .background) { try? ContentDigest.file(at: url) }
        running[name] = task
        let digest = await task.value
        running[name] = nil
        guard let digest else { return nil }
        reads += 1
        known[name] = Known(digest: digest.hex, used: Date().timeIntervalSinceReferenceDate)
        if known.count > Self.limit {
            let kept = known.sorted { $0.value.used > $1.value.used }.prefix(Self.limit * 3 / 4)
            known = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        if let data = try? JSONEncoder().encode(known) { try? data.write(to: location, options: .atomic) }
        return digest
    }

    /// The digest of the file at `url` when it is known for its size and date already; never reads the file (a look
    /// at its size and date only), so it is fit for the open path.
    public func known(of url: URL) -> Data? {
        var url = url
        url.removeAllCachedResourceValues()
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize else { return nil }
        let date = values.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
        return known["\(url.lastPathComponent)|\(size)|\(date)"].flatMap { Data(hex: $0.digest) }
    }

    /// A digest already taken elsewhere for this file (the viewer hashes what it opens), so it is not read again.
    public func remember(_ digest: Data, for url: URL) {
        var url = url
        url.removeAllCachedResourceValues()
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]), let size = values.fileSize else { return }
        let date = values.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
        known["\(url.lastPathComponent)|\(size)|\(date)"] = Known(digest: digest.hex, used: Date().timeIntervalSinceReferenceDate)
    }
}

extension Data {
    init?(hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}
