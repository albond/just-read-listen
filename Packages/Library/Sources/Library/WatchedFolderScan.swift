import Foundation

/// What the watched folders keep of the files they handed to the library, and how a check tells a new file from one
/// handed over before. The list must outlive updates and a folder found again under another path (a share mounted
/// elsewhere, a bookmark resolved afresh, a name in another Unicode form): a file seen once is never offered again as
/// new. Whether the library holds a file already is the import's to tell, by its bytes.
public enum WatchedFolderScan {
    /// What a file looked like when it was handed to the library.
    public struct Seen: Codable, Hashable, Sendable {
        public var size: Int
        public var modified: Date

        public init(size: Int, modified: Date) {
            self.size = size
            self.modified = modified
        }
    }

    /// A book file found in a folder.
    public struct Found: Sendable, Equatable {
        /// Path inside the folder.
        public var path: String
        public var url: URL
        public var size: Int
        /// The size a moment later. It differs while the file is still being written.
        public var sizeAgain: Int
        public var modified: Date
        /// False for a cloud file that is not on the device yet.
        public var downloaded = true

        public init(path: String, url: URL, size: Int, sizeAgain: Int, modified: Date, downloaded: Bool = true) {
            self.path = path
            self.url = url
            self.size = size
            self.sizeAgain = sizeAgain
            self.modified = modified
            self.downloaded = downloaded
        }
    }

    /// The key a path inside a folder is kept under: its Unicode form fixed (a share or a file system may give the same
    /// name precomposed or decomposed) and without a leading or trailing slash.
    public static func key(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// The path of `url` inside the folder at `root`, by path components, both resolved alike. A file the resolved
    /// paths do not place inside the folder is kept under its name alone, as before.
    public static func relativePath(of url: URL, root: URL) -> String {
        func parts(_ url: URL) -> [String] {
            url.standardizedFileURL.resolvingSymlinksInPath().pathComponents.map(\.precomposedStringWithCanonicalMapping)
        }
        let base = parts(root), path = parts(url)
        guard path.count > base.count, Array(path.prefix(base.count)) == base else { return key(url.lastPathComponent) }
        return path.dropFirst(base.count).joined(separator: "/")
    }

    /// The seen list as a check looks things up in it: by key, and by file name and size for entries kept under
    /// another form of their path (a list from an earlier build, or a folder whose path resolved differently).
    public struct SeenIndex: Sendable {
        var keys: Set<String> = []
        var names: Set<NameSize> = []

        struct NameSize: Hashable, Sendable {
            var name: String
            var size: Int
        }

        /// `present`: the keys of the files a check found. An entry found under its own key is only that file; an entry
        /// whose key no longer turns up stands for a file of its name and size wherever the check finds it now.
        public init(_ seen: [String: Seen], present: Set<String> = []) {
            for (path, file) in seen {
                let k = key(path)
                keys.insert(k)
                if !present.contains(k) { names.insert(NameSize(name: Self.name(of: k), size: file.size)) }
            }
        }

        static func name(of key: String) -> String { key.split(separator: "/").last.map(String.init) ?? key }

        /// Whether a file at `path` (inside the folder) with this size was handed over before.
        public func contains(_ path: String, size: Int) -> Bool {
            let k = key(path)
            return keys.contains(k) || names.contains(NameSize(name: Self.name(of: k), size: size))
        }

        /// Whether the path itself is in the list; a listing skips reading such a file again.
        public func containsPath(_ path: String) -> Bool { keys.contains(key(path)) }
    }

    /// Splits what a check found: the files to import now, and what to record as seen once they are handed out.
    /// A file already seen is left alone. A cloud file not on the device yet, or one changed in the last `settle`
    /// seconds or still growing, waits for a later check. `present`: the paths of every book file the check saw in the
    /// folder, also those a listing skipped as seen; a seen file still in its place is not taken for one moved elsewhere.
    public static func pick(_ found: [Found], seen: [String: Seen], present: Set<String> = [], now: Date, settle: TimeInterval)
        -> (new: [Found], record: [String: Seen]) {
        let index = SeenIndex(seen, present: Set(present.map(key)).union(found.map { key($0.path) }))
        var new: [Found] = []
        var record: [String: Seen] = [:]
        for file in found where !index.contains(file.path, size: file.size) {
            guard file.downloaded, file.size == file.sizeAgain, abs(now.timeIntervalSince(file.modified)) >= settle else { continue }
            record[key(file.path)] = Seen(size: file.size, modified: file.modified)
            new.append(file)
        }
        return (new, record)
    }

    /// What of `record` to keep as seen once its files were handed to the import: all but those the import could not
    /// copy into the library (`ImportReport.notCopied`: the disk full, say), which a later check offers again. A file
    /// that could not be read as a book stays recorded, so it is not tried again and again.
    public static func record(_ record: [String: Seen], handed: [Found], notCopied: Set<URL>) -> [String: Seen] {
        guard !notCopied.isEmpty else { return record }
        var out = record
        for file in handed where notCopied.contains(file.url) { out[key(file.path)] = nil }
        return out
    }
}

/// A watched folder as the list keeps it (`WatchedFolders.json` in Application Support). Read leniently: a field an
/// earlier or later build did not write takes its default, so an update never loses the folders or what they handed
/// over, and one entry that cannot be read leaves the others.
public struct WatchedFolder: Identifiable, Codable, Sendable {
    public var id = UUID()
    public var name: String
    /// Where the folder was last found; tells the same folder added twice.
    public var path: String
    public var bookmark: Data
    public var added = Date.now
    public var lastChecked: Date?
    /// Files already handed to the library, by their path inside the folder (`WatchedFolderScan.key`).
    public var seen: [String: WatchedFolderScan.Seen] = [:]
    /// The smb:// address of the share the folder is on, to connect to it again; nil for a folder on this device.
    public var server: String?
    /// Why the folder can't be read right now. Not saved: the next check finds it again.
    public var problem: String?

    /// True when the folder is on a server whose share is not mounted now.
    public var notConnected: Bool { server != nil && problem != nil }

    enum CodingKeys: String, CodingKey { case id, name, path, bookmark, added, lastChecked, seen, server }

    public init(name: String, path: String, bookmark: Data) {
        self.name = name
        self.path = path
        self.bookmark = bookmark
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bookmark = try c.decode(Data.self, forKey: .bookmark)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        path = (try? c.decodeIfPresent(String.self, forKey: .path)) ?? ""
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? (path as NSString).lastPathComponent
        added = (try? c.decodeIfPresent(Date.self, forKey: .added)) ?? .distantPast
        lastChecked = try? c.decodeIfPresent(Date.self, forKey: .lastChecked)
        seen = (try? c.decodeIfPresent([String: WatchedFolderScan.Seen].self, forKey: .seen)) ?? [:]
        server = try? c.decodeIfPresent(String.self, forKey: .server)
    }

    /// The folders of a saved list; an entry that cannot be read is left out, the others stay. Nil when the data is
    /// not a list at all.
    public static func list(from data: Data, decoder: JSONDecoder) -> [WatchedFolder]? {
        struct Entry: Decodable {
            var folder: WatchedFolder?
            init(from decoder: any Decoder) throws { folder = try? WatchedFolder(from: decoder) }
        }
        return (try? decoder.decode([Entry].self, from: data)).map { $0.compactMap(\.folder) }
    }
}
