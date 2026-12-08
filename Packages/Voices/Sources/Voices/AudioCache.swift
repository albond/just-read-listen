import CryptoKit
import Foundation

/// Speech already made, kept on disk so a page read again plays at once and costs nothing. Each clip is two
/// files named by its key: the audio, and a small JSON with its format and word times. The least recently played
/// clips go first when the cache is trimmed.
public actor AudioCache {
    /// Raise when the way audio is made changes, so older clips are not played for new requests.
    public static let formatVersion = 1

    public let root: URL
    private var files: FileManager { .default }

    public init(root: URL) {
        self.root = root
        Self.prepare(root)
    }

    private static func prepare(_ root: URL) {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // Speech can always be made again, so it does not belong in backups.
        var folder = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }

    // MARK: Keys

    /// The key for a request: a SHA-256 of everything that changes the sound — engine, voice, model, language,
    /// pitch, the cache format and the exact text — plus `extra` for engine settings such as speed or steps.
    public static func key(for request: SynthesisRequest, extra: String = "") -> String {
        let parts = [
            "v\(formatVersion)",
            request.voice.engine.rawValue,
            request.voice.voiceID,
            request.voice.model,
            request.language,
            String(request.pitch),
            extra,
            request.text,
        ]
        // A separator no text uses keeps "a|b" + "c" apart from "a" + "b|c".
        let joined = parts.map { "\($0.utf8.count):\($0)" }.joined(separator: "\u{1F}")
        return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Reading and writing

    private struct Entry: Codable {
        var version: Int
        var format: String
        var timings: [WordTiming]
    }

    private func metaURL(_ key: String) -> URL { root.appending(path: "\(key).json") }
    private func audioURL(_ key: String, format: String) -> URL { root.appending(path: "\(key).\(format)") }

    /// Keys and formats come from the app, but only plain names may become file names.
    private static func isSafe(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 128 && name.unicodeScalars.allSatisfy { $0.isASCII && CharacterSet.alphanumerics.contains($0) }
    }

    /// The clip stored under `key`, or nil. Reading it marks it as recently used.
    public func clip(for key: String) -> SpeechClip? {
        guard Self.isSafe(key),
              let data = try? Data(contentsOf: metaURL(key)),
              let entry = try? JSONDecoder().decode(Entry.self, from: data),
              entry.version == Self.formatVersion, Self.isSafe(entry.format),
              let audio = try? Data(contentsOf: audioURL(key, format: entry.format)) else { return nil }
        touch(key, format: entry.format)
        return SpeechClip(audio: audio, format: entry.format, timings: entry.timings)
    }

    public func contains(_ key: String) -> Bool {
        Self.isSafe(key) && files.fileExists(atPath: metaURL(key).path)
    }

    /// Keeps a clip under `key`, replacing one stored before.
    public func store(_ clip: SpeechClip, key: String) throws {
        let format = clip.format.lowercased()
        guard Self.isSafe(key), Self.isSafe(format), format != "json" else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        if !files.fileExists(atPath: root.path) { Self.prepare(root) }
        remove(key)
        try? files.removeItem(at: audioURL(key, format: format))
        // The audio goes first; the JSON written after it marks the clip as complete.
        try clip.audio.write(to: audioURL(key, format: format), options: .atomic)
        let entry = Entry(version: Self.formatVersion, format: format, timings: clip.timings)
        try JSONEncoder().encode(entry).write(to: metaURL(key), options: .atomic)
    }

    /// Forgets one clip.
    public func remove(_ key: String) {
        guard Self.isSafe(key) else { return }
        // The JSON names the audio's format, so only this clip's files are touched, not the whole folder. Audio
        // left without its JSON is cleared by `trim`.
        if let data = try? Data(contentsOf: metaURL(key)),
           let entry = try? JSONDecoder().decode(Entry.self, from: data), Self.isSafe(entry.format) {
            try? files.removeItem(at: audioURL(key, format: entry.format))
        }
        try? files.removeItem(at: metaURL(key))
    }

    private func touch(_ key: String, format: String) {
        let now = Date()
        for url in [metaURL(key), audioURL(key, format: format)] {
            try? files.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
        }
    }

    // MARK: Size

    private struct Group {
        var urls: [URL] = []
        var size: Int64 = 0
        var used = Date.distantPast
        var complete = false
    }

    /// The files of the cache by key, with their size and when they were last played.
    private func entries() -> [String: Group] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let urls = try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            return [:]
        }
        var groups: [String: Group] = [:]
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            let key = url.deletingPathExtension().lastPathComponent
            var group = groups[key] ?? Group()
            group.urls.append(url)
            group.size += Int64(values.fileSize ?? 0)
            // Reading a clip moves its modification date to now, so the date says when it was last played.
            let used = values.contentModificationDate ?? .distantPast
            group.used = max(group.used, used)
            if url.pathExtension == "json" { group.complete = true }
            groups[key] = group
        }
        return groups
    }

    /// Bytes the cache takes on disk.
    public func totalSize() -> Int64 {
        entries().values.reduce(0) { $0 + $1.size }
    }

    /// Removes clips, least recently played first, until the cache is no bigger than `limit` bytes. Leftovers of
    /// clips that were never finished go first. Returns the remaining byte count.
    @discardableResult
    public func trim(toBytes limit: Int64) -> Int64 {
        let groups = entries()
        var total = groups.values.reduce(0) { $0 + $1.size }
        let order = groups.sorted { left, right in
            if left.value.complete != right.value.complete { return !left.value.complete }
            return left.value.used < right.value.used
        }
        for (_, group) in order {
            guard total > limit || !group.complete else { break }
            for url in group.urls { try? files.removeItem(at: url) }
            total -= group.size
        }
        return max(0, total)
    }

    /// Empties the cache.
    public func removeAll() {
        for (_, group) in entries() {
            for url in group.urls { try? files.removeItem(at: url) }
        }
    }
}
