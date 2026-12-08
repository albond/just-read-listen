import Foundation

/// A sync folder on this device: one the user picked in iCloud Drive, or any folder another app keeps in step
/// (Dropbox, Syncthing, a network share). The caller starts security-scoped access to `root` before syncing.
/// Reads and writes go through a file coordinator, so the provider never sees half a file.
public struct FolderBackend: SyncBackend {
    public let root: URL
    /// How long a read waits for a file that is still only in the cloud to arrive while nothing of it arrives:
    /// a large file that keeps coming in is waited for as long as it takes.
    public var downloadTimeout: Duration
    /// A partly copied file left behind by an upload that was cut short is cleared after this long.
    static let staleUpload: TimeInterval = 24 * 3600
    /// For a folder in iCloud: what reports the heads that changed, so nothing needs to be listed to notice them.
    public var changeWatch: UbiquitousChangeWatch?
    /// Whether listing a folder clears the stale upload parts in it. False for a folder that must never be changed,
    /// such as one only read for an import.
    public var sweepsUploadParts: Bool
    /// The folder is a share on a server (SMB), which the user does not browse as their own files: a copy kept
    /// there lets a device free its own (BrowseSafe). False for iCloud Drive or a picked folder.
    public var browseSafe: Bool

    public init(root: URL, downloadTimeout: Duration = .seconds(120), changeWatch: UbiquitousChangeWatch? = nil,
                sweepsUploadParts: Bool = true, browseSafe: Bool = false) {
        self.root = root
        self.downloadTimeout = downloadTimeout
        self.changeWatch = changeWatch
        self.sweepsUploadParts = sweepsUploadParts
        self.browseSafe = browseSafe
    }

    func url(_ path: String) -> URL {
        path.isEmpty ? root : root.appendingPathComponent(path)
    }

    public var address: String? { "file://" + root.standardizedFileURL.resolvingSymlinksInPath().path }
    public var summary: String { root.lastPathComponent }

    public func list(_ folder: String) async throws -> [RemoteItem] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { throw SyncError.unreachable }
        let directory = url(folder)
        guard fm.fileExists(atPath: directory.path) else { return [] }
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey, .isUbiquitousItemKey,
                                      .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsUploadedKey, .ubiquitousItemUploadingErrorKey]
        let entries = try coordinated(reading: directory) { url in
            try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: [])
        }
        var items: [String: RemoteItem] = [:]
        var stale: [URL] = []
        for entry in entries {
            let name = entry.lastPathComponent
            if Self.isUploadPart(name) {
                // Only one whose file is in place and holds every byte of it: a part may be a whole copy that was
                // never moved in, and in a backup or another library's folder it may be the only one.
                let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if sweepsUploadParts, let modified, Date.now.timeIntervalSince(modified) > Self.staleUpload,
                   let target = Self.uploadPartTarget(name),
                   Self.partIsCovered(entry, by: entry.deletingLastPathComponent().appendingPathComponent(target)) {
                    stale.append(entry)
                }
                continue
            }
            if let real = Self.placeholderTarget(name) {
                // An older iCloud Drive keeps a file not yet downloaded as ".Name.icloud".
                if items[real] == nil { items[real] = RemoteItem(name: real, size: 0, modified: nil, tag: nil, downloaded: false) }
                continue
            }
            if name.hasPrefix(".") { continue }
            let values = try? entry.resourceValues(forKeys: Set(keys))
            var downloaded = true
            if values?.isUbiquitousItem == true, let status = values?.ubiquitousItemDownloadingStatus { downloaded = status == .current }
            let upload = Self.uploadState(values, downloaded: downloaded)
            items[name] = RemoteItem(name: name, size: values?.fileSize ?? 0, modified: values?.contentModificationDate, tag: nil,
                                     isFolder: values?.isDirectory ?? false, downloaded: downloaded,
                                     uploaded: upload.uploaded, uploadError: upload.error)
        }
        for part in stale { try? coordinated(writing: part, options: .forDeleting) { try fm.removeItem(at: $0) } }
        return items.values.sorted { $0.name < $1.name }
    }

    /// ".Name.part" and ".Name.<id>.part", as uploads copy them before moving them in place.
    static func isUploadPart(_ name: String) -> Bool {
        name.hasPrefix(".") && name.hasSuffix(".part") && name.count > ".part".count + 1
    }

    /// The name of the file an upload part was copied for: "Name" for ".Name.part" and ".Name.<UUID>.part".
    static func uploadPartTarget(_ part: String) -> String? {
        guard isUploadPart(part) else { return nil }
        var name = String(part.dropFirst().dropLast(".part".count))
        if let dot = name.lastIndex(of: "."), UUID(uuidString: String(name[name.index(after: dot)...])) != nil {
            name = String(name[..<dot])
        }
        return name.isEmpty ? nil : name
    }

    /// Whether the file an upload part was copied for is here, downloaded, and starts with every byte of the part
    /// (the same file, or the start of it from an upload cut short): only then is the part no copy of its own. A file
    /// still only in the cloud cannot be read to tell, so its part stays.
    static func partIsCovered(_ part: URL, by target: URL) -> Bool {
        let fm = FileManager.default
        var folder: ObjCBool = false
        guard fm.fileExists(atPath: target.path, isDirectory: &folder), !folder.boolValue,
              !isUbiquitous(target) || isCurrent(target) else { return false }
        let partSize = LibraryStore.fileSize(part), targetSize = LibraryStore.fileSize(target)
        guard targetSize > 0, partSize <= targetSize,
              let a = try? FileHandle(forReadingFrom: part), let b = try? FileHandle(forReadingFrom: target) else { return false }
        defer { try? a.close(); try? b.close() }
        do {
            // `read` gives nil or nothing at the end.
            while let x = try a.read(upToCount: 1 << 20), !x.isEmpty {
                guard let y = try b.read(upToCount: x.count), y == x else { return false }
            }
            return true
        } catch {
            return false
        }
    }

    /// Whether a file is there, downloaded or still only in the cloud.
    static func isInPlace(_ url: URL) -> Bool {
        let fm = FileManager.default
        var folder: ObjCBool = false
        if fm.fileExists(atPath: url.path, isDirectory: &folder) { return !folder.boolValue }
        return fm.fileExists(atPath: placeholder(of: url).path)
    }

    public func read(_ path: String) async throws -> Data {
        let target = url(path)
        try await materialize(target)
        return try coordinated(reading: target) { try Data(contentsOf: $0) }
    }

    public func write(_ data: Data, to path: String) async throws {
        let target = url(path)
        try makeParent(of: target)
        try coordinated(writing: target, options: .forReplacing) { try data.write(to: $0, options: .atomic) }
    }

    public func download(_ path: String, to local: URL, progress: (@Sendable (Double) -> Void)?) async throws {
        let source = url(path)
        try await materialize(source) { fraction in progress?(fraction * 0.95) }
        try coordinated(reading: source) { url in
            let fm = FileManager.default
            try? fm.removeItem(at: local)
            try fm.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: url, to: local)
        }
        progress?(1)
    }

    public func upload(_ local: URL, to path: String) async throws {
        let target = url(path)
        try makeParent(of: target)
        try coordinated(writing: target, options: .forReplacing) { url in
            // Copied next to the target first, then moved in place, so the file appears whole. The copy has one
            // name per target, so an upload cut short leaves at most one, which the next upload replaces.
            let fm = FileManager.default
            let part = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).part")
            try? fm.removeItem(at: part)
            try Self.copyContents(of: local, to: part)
            do {
                // A copy keeps the date of the file it was made from; the folder should show when it arrived.
                try fm.setAttributes([.modificationDate: Date.now], ofItemAtPath: part.path)
                if fm.fileExists(atPath: url.path) { _ = try fm.replaceItemAt(url, withItemAt: part) } else { try fm.moveItem(at: part, to: url) }
            } catch {
                try? fm.removeItem(at: part)
                throw error
            }
        }
    }

    /// A clone where the volume makes one (the app's iCloud folder on the same APFS volume: no second copy of the
    /// bytes), and otherwise a copy of only the bytes. A share (SMB on a NAS) may refuse the extended attributes macOS
    /// puts on local files, such as com.apple.provenance, and a full copy then fails after the file was made.
    static func copyContents(of source: URL, to target: URL) throws {
        if copyfile(source.path, target.path, nil, copyfile_flags_t(COPYFILE_CLONE_FORCE)) == 0 { return }
        try? FileManager.default.removeItem(at: target)
        guard copyfile(source.path, target.path, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: target)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
    }

    public func remove(_ path: String) async throws {
        // Files only: an empty path is the whole sync folder, and a folder would go with everything in it.
        guard path.contains(where: { $0 != "/" }) else { throw SyncError.other("Refused to delete the sync folder itself.") }
        let target = url(path)
        let placeholder = Self.placeholder(of: target)
        let fm = FileManager.default
        var folder: ObjCBool = false
        if fm.fileExists(atPath: target.path, isDirectory: &folder), folder.boolValue {
            throw SyncError.other("Refused to delete the folder \(path) in the sync folder.")
        }
        for item in [target, placeholder] where fm.fileExists(atPath: item.path) {
            try coordinated(writing: item, options: .forDeleting) { try fm.removeItem(at: $0) }
        }
    }

    public func ensureFolder(_ path: String) async throws {
        guard FileManager.default.fileExists(atPath: root.path) else { throw SyncError.unreachable }
        do { try FileManager.default.createDirectory(at: url(path), withIntermediateDirectories: true) } catch { throw Self.map(error, path) }
    }

    // MARK: Cloud placeholders

    /// "Name" for ".Name.icloud".
    static func placeholderTarget(_ name: String) -> String? {
        guard name.hasPrefix("."), name.hasSuffix(".icloud"), name.count > ".icloud".count + 1 else { return nil }
        return String(name.dropFirst().dropLast(".icloud".count))
    }

    static func placeholder(of url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
    }

    /// Waits until the current version of a file kept in the cloud is on this device. A plain local file is
    /// there already. An older copy on the device is never taken for the current one. The wait ends with an
    /// error only when nothing has arrived for `downloadTimeout`; `progress` gets 0...1 as the file comes in.
    func materialize(_ url: URL, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        let fm = FileManager.default
        let present = fm.fileExists(atPath: url.path)
        guard present || fm.fileExists(atPath: Self.placeholder(of: url).path) else {
            throw fm.fileExists(atPath: root.path) ? SyncError.notFound(url.lastPathComponent) : SyncError.unreachable
        }
        if present, !Self.isUbiquitous(url) || Self.isCurrent(url) { return }
        do { try fm.startDownloadingUbiquitousItem(at: url) } catch { throw Self.map(error, url.lastPathComponent) }
        let clock = ContinuousClock()
        var watch = StallWatch(window: downloadTimeout, start: clock.now)
        while true {
            if fm.fileExists(atPath: url.path), Self.isCurrent(url) { return }
            let state = Self.downloadState(url)
            if let error = state.error { throw Self.map(error, url.lastPathComponent) }
            if let fraction = state.fraction { progress?(fraction) }
            guard watch.note(state.marker, at: clock.now) else { break }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw SyncError.other("\(url.lastPathComponent) did not download from the cloud in time.")
    }

    /// How far a cloud download has come: what changes as it moves, the share of the file on the device, and
    /// the provider's error, if it gave up.
    private static func downloadState(_ url: URL) -> (marker: String, fraction: Double?, error: Error?) {
        var url = url
        url.removeAllCachedResourceValues()
        let keys: Set<URLResourceKey> = [.fileSizeKey, .fileAllocatedSizeKey, .totalFileAllocatedSizeKey, .ubiquitousItemIsDownloadingKey,
                                         .ubiquitousItemDownloadingStatusKey, .ubiquitousItemDownloadingErrorKey]
        let values = try? url.resourceValues(forKeys: keys)
        let size = values?.fileSize ?? 0
        let allocated = values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? 0
        let fraction = size > 0 && allocated > 0 ? min(Double(allocated) / Double(size), 1) : nil
        let marker = "\(allocated)|\(size)|\(values?.ubiquitousItemDownloadingStatus?.rawValue ?? "-")"
        return (marker, fraction, values?.ubiquitousItemDownloadingError)
    }

    /// Whether the provider holds a file, and why not when it says. A file no provider keeps is where it is kept, and
    /// one not on this device came from the cloud; a file the provider keeps that is here counts as uploaded only
    /// once the provider says so, as iCloud Drive may hold it back for good when the user's iCloud is full.
    static func uploadState(ubiquitous: Bool, downloaded: Bool, isUploaded: Bool?, error: Error?) -> (uploaded: Bool, error: SyncError?) {
        guard ubiquitous, downloaded, isUploaded != true else { return (true, nil) }
        return (false, error.map { map($0, "") })
    }

    static func uploadState(_ values: URLResourceValues?, downloaded: Bool) -> (uploaded: Bool, error: SyncError?) {
        guard values?.isDirectory != true else { return (true, nil) }
        return uploadState(ubiquitous: values?.isUbiquitousItem == true, downloaded: downloaded, isUploaded: values?.ubiquitousItemIsUploaded,
                           error: values?.ubiquitousItemUploadingError)
    }

    static func isUbiquitous(_ url: URL) -> Bool {
        var url = url
        url.removeAllCachedResourceValues()
        return (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true
    }

    static func isCurrent(_ url: URL) -> Bool {
        var url = url
        url.removeAllCachedResourceValues()
        guard let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]) else { return false }
        guard values.isUbiquitousItem == true else { return true }
        return values.ubiquitousItemDownloadingStatus == .current
    }

    /// Ends a wait only when nothing has moved for a while: each new marker starts the window again.
    struct StallWatch {
        let window: Duration
        private var last: String?
        private var since: ContinuousClock.Instant

        init(window: Duration, start: ContinuousClock.Instant) {
            self.window = window
            since = start
        }

        /// Notes what is seen now; false once the same thing has been seen for the whole window.
        mutating func note(_ marker: String, at now: ContinuousClock.Instant) -> Bool {
            if marker != last {
                last = marker
                since = now
                return true
            }
            return now - since < window
        }
    }

    // MARK: Coordination

    func makeParent(of url: URL) throws {
        guard FileManager.default.fileExists(atPath: root.path) else { throw SyncError.unreachable }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch { throw Self.map(error, url.lastPathComponent) }
    }

    func coordinated<T>(reading url: URL, _ body: (URL) throws -> T) throws -> T {
        var failure: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &failure) { url in result = Result { try body(url) } }
        if let failure { throw Self.map(failure, url.lastPathComponent) }
        guard let result else { throw SyncError.other("\(url.lastPathComponent) could not be read.") }
        do { return try result.get() } catch { throw Self.map(error, url.lastPathComponent) }
    }

    func coordinated(writing url: URL, options: NSFileCoordinator.WritingOptions, _ body: (URL) throws -> Void) throws {
        var failure: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: options, error: &failure) { url in result = Result { try body(url) } }
        if let failure { throw Self.map(failure, url.lastPathComponent) }
        guard let result else { throw SyncError.other("\(url.lastPathComponent) could not be written.") }
        do { try result.get() } catch { throw Self.map(error, url.lastPathComponent) }
    }

    static func map(_ error: Error, _ name: String) -> SyncError {
        if let error = error as? SyncError { return error }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain {
            switch CocoaError.Code(rawValue: ns.code) {
            case .fileNoSuchFile, .fileReadNoSuchFile: return .notFound(name)
            case .fileWriteOutOfSpace: return .full
            case .fileReadNoPermission, .fileWriteNoPermission: return .unauthorized
            case .fileWriteVolumeReadOnly: return .unauthorized
            case .ubiquitousFileNotUploadedDueToQuota: return .full
            case .ubiquitousFileUbiquityServerNotAvailable: return .unreachable
            default: break
            }
        }
        if ns.domain == NSPOSIXErrorDomain {
            switch ns.code {
            case Int(ENOENT): return .notFound(name)
            case Int(ENOSPC), Int(EDQUOT): return .full
            case Int(EACCES), Int(EPERM), Int(EROFS): return .unauthorized
            default: break
            }
        }
        // iCloud Drive, as a file provider, may give its own reasons, or wrap one of the above.
        if ns.domain == fileProviderErrorDomain {
            switch ns.code {
            case -1003: return .full          // insufficientQuota
            case -1004, -2005: return .unreachable // serverUnreachable, cannotSynchronize
            case -1000: return .unauthorized  // notAuthenticated
            default: break
            }
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error {
            let mapped = map(underlying, name)
            if mapped != .other((underlying as NSError).localizedDescription) { return mapped }
        }
        return .other(ns.localizedDescription)
    }

    /// `NSFileProviderErrorDomain`, named here so the module needs no file provider framework (not on watchOS).
    static let fileProviderErrorDomain = "NSFileProviderErrorDomain"
}
