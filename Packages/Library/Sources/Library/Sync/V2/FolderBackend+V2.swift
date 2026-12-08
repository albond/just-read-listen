import Foundation

// Format 2 on a folder of this device: iCloud Drive, a mounted SMB share, or any folder another app keeps in step.
// Tags are the size and time of change, which a network share may report late; the puller reads every head now
// and then for that reason.

extension FolderBackend {
    public var caps: BackendCaps {
        var caps: BackendCaps = [.atomicReplace, .move, .createOnly]
        if changeWatch != nil { caps.formUnion([.push, .versions]) }
        return caps
    }

    public var changes: AsyncStream<Set<String>>? { changeWatch?.changes }

    /// In iCloud Drive, once the first full look of the watch has finished without `library.json`; without a watch
    /// (a folder another app keeps in step, a share) what the folder holds is all there is.
    public func libraryAbsenceIsDefinite() async -> Bool {
        guard let changeWatch else { return true }
        return changeWatch.gatherFinished && !changeWatch.lists("library.json")
    }

    public func stat(_ path: String) async throws -> RemoteItem? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { throw SyncError.unreachable }
        var target = url(path)
        target.removeAllCachedResourceValues()
        let name = target.lastPathComponent
        if fm.fileExists(atPath: target.path) {
            let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey, .isUbiquitousItemKey,
                                             .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsUploadedKey,
                                             .ubiquitousItemUploadingErrorKey]
            let values = try? target.resourceValues(forKeys: keys)
            var downloaded = true
            if values?.isUbiquitousItem == true, let status = values?.ubiquitousItemDownloadingStatus { downloaded = status == .current }
            let upload = Self.uploadState(values, downloaded: downloaded)
            return RemoteItem(name: name, size: values?.fileSize ?? 0, modified: values?.contentModificationDate, tag: nil,
                              isFolder: values?.isDirectory ?? false, downloaded: downloaded,
                              uploaded: upload.uploaded, uploadError: upload.error)
        }
        if fm.fileExists(atPath: Self.placeholder(of: target).path) {
            return RemoteItem(name: name, size: 0, modified: nil, tag: nil, downloaded: false)
        }
        return nil
    }

    /// Never waits for the cloud: a file that is not on this device yet has its download started and is reported
    /// as pending.
    public func read(_ path: String, ifNot tag: String?) async throws -> ReadResult {
        guard let item = try await stat(path) else { return .missing }
        if !item.downloaded {
            try? FileManager.default.startDownloadingUbiquitousItem(at: url(path))
            return .pending
        }
        let signature = item.signature
        if let tag, tag == signature { return .unchanged }
        do {
            let data = try coordinated(reading: url(path)) { try Data(contentsOf: $0) }
            return .data(data, tag: signature)
        } catch SyncError.notFound {
            return .missing
        }
    }

    /// A new file is written next to its place and moved in with an exclusive rename, so it appears whole or not at
    /// all, and an existing one is never touched.
    @discardableResult
    public func write(_ data: Data, to path: String, mode: WriteMode) async throws -> Bool {
        guard mode == .createOnly else {
            try await write(data, to: path)
            return true
        }
        let target = url(path)
        try makeParent(of: target)
        let fm = FileManager.default
        if fm.fileExists(atPath: Self.placeholder(of: target).path) { return false }
        var created = true
        try coordinated(writing: target, options: []) { url in
            let part = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).part")
            try data.write(to: part)
            defer { try? fm.removeItem(at: part) }
            if renamex_np(part.path, url.path, UInt32(RENAME_EXCL)) == 0 { return }
            switch errno {
            case EEXIST: created = false
            case ENOTSUP, EINVAL:
                // A share that cannot rename exclusively: checked first, which only immutable names rely on.
                if fm.fileExists(atPath: url.path) { created = false } else { try fm.moveItem(at: part, to: url) }
            default:
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        return created
    }

    public func move(_ from: String, to: String) async throws {
        let source = url(from), target = url(to)
        try makeParent(of: target)
        var failure: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator().coordinate(writingItemAt: source, options: .forMoving, writingItemAt: target, options: .forReplacing,
                                       error: &failure) { source, target in
            result = Result {
                let fm = FileManager.default
                if fm.fileExists(atPath: target.path) { _ = try fm.replaceItemAt(target, withItemAt: source) } else {
                    try fm.moveItem(at: source, to: target)
                }
            }
        }
        if let failure { throw Self.map(failure, source.lastPathComponent) }
        do { try result?.get() } catch { throw Self.map(error, source.lastPathComponent) }
    }

    public func read(_ path: String, offset: Int64, length: Int) async throws -> Data {
        try coordinated(reading: url(path)) { url in
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(max(0, offset)))
            return try handle.read(upToCount: max(0, length)) ?? Data()
        }
    }

    /// Only a file iCloud keeps has a local copy to drop.
    public func evictCachedCopy(_ path: String) async {
        let target = url(path)
        guard (try? target.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true else { return }
        try? FileManager.default.evictUbiquitousItem(at: target)
    }

    #if os(iOS) || os(macOS) || os(visionOS)
    public func conflictVersions(_ path: String) async throws -> [Data] {
        guard let versions = NSFileVersion.unresolvedConflictVersionsOfItem(at: url(path)), !versions.isEmpty else { return [] }
        return versions.compactMap { try? Data(contentsOf: $0.url) }
    }

    public func resolveConflicts(_ path: String) async throws {
        let target = url(path)
        guard let versions = NSFileVersion.unresolvedConflictVersionsOfItem(at: target), !versions.isEmpty else { return }
        try coordinated(writing: target, options: []) { url in
            for version in versions { version.isResolved = true }
            try NSFileVersion.removeOtherVersionsOfItem(at: url)
        }
    }
    #endif
}
