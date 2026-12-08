import Foundation

// What sync format 2 asks of a backend beyond reading and writing whole files. Every addition has a default built
// from the basic methods, so a backend that knows nothing of format 2 still works, only with more requests.

/// What a backend can do beyond the basics.
public struct BackendCaps: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// Versions carry a tag that changes with the content, and a read can be made conditional on it.
    public static let etags = BackendCaps(rawValue: 1 << 0)
    /// A replacing write is atomic: a reader sees the old file or the new one, never a mix.
    public static let atomicReplace = BackendCaps(rawValue: 1 << 1)
    /// Files can be moved on the backend itself.
    public static let move = BackendCaps(rawValue: 1 << 2)
    /// A download can go on from an offset.
    public static let range = BackendCaps(rawValue: 1 << 3)
    /// A write can refuse to replace an existing file, in one step.
    public static let createOnly = BackendCaps(rawValue: 1 << 4)
    /// The provider reports changed paths through `changes`, so nothing needs to be listed to notice them.
    public static let push = BackendCaps(rawValue: 1 << 5)
    /// The provider may keep conflicting versions of a file (iCloud).
    public static let versions = BackendCaps(rawValue: 1 << 6)
}

/// The outcome of a conditional read.
public enum ReadResult: Sendable, Hashable {
    /// The file is still the version of the tag given.
    case unchanged
    /// The file, and the tag of this version when the backend has one.
    case data(Data, tag: String?)
    case missing
    /// The file exists but is not on this device yet (an iCloud placeholder); its download has been started.
    case pending
}

public enum WriteMode: Sendable, Hashable {
    case replace
    case createOnly
}

extension SyncBackend {
    public var caps: BackendCaps { [] }

    /// Lists the folder above and picks the entry.
    public func stat(_ path: String) async throws -> RemoteItem? {
        let (folder, name) = Self.split(path)
        return try await list(folder).first { $0.name == name }
    }

    /// Compares the entry's signature with the tag, then reads the whole file.
    public func read(_ path: String, ifNot tag: String?) async throws -> ReadResult {
        guard let item = try await stat(path) else { return .missing }
        if let tag, item.signature == tag { return .unchanged }
        do {
            return .data(try await read(path), tag: item.signature)
        } catch SyncError.notFound {
            return .missing
        }
    }

    /// Checks for the file first when asked not to replace it. Two writers racing on one immutable name write the
    /// same bytes, so the gap between the check and the write is harmless.
    @discardableResult
    public func write(_ data: Data, to path: String, mode: WriteMode) async throws -> Bool {
        if mode == .createOnly, try await stat(path) != nil { return false }
        try await write(data, to: path)
        return true
    }

    /// Copies the file through this device and removes the original.
    public func move(_ from: String, to: String) async throws {
        let data = try await read(from)
        try await write(data, to: to)
        try await remove(from)
    }

    /// Downloads the whole file again.
    public func download(_ path: String, to local: URL, from offset: Int64, progress: (@Sendable (Double) -> Void)?) async throws {
        try await download(path, to: local, progress: progress)
    }

    public var changes: AsyncStream<Set<String>>? { nil }

    public func libraryAbsenceIsDefinite() async -> Bool { true }

    public func conflictVersions(_ path: String) async throws -> [Data] { [] }

    public func resolveConflicts(_ path: String) async throws {}

    /// Reads the whole file and keeps the range.
    public func read(_ path: String, offset: Int64, length: Int) async throws -> Data {
        let data = try await read(path)
        let start = Int(min(max(0, offset), Int64(data.count)))
        return data.subdata(in: start..<min(data.count, start + max(0, length)))
    }

    public func evictCachedCopy(_ path: String) async {}

    public var browseSafe: Bool { false }

    public var reachesOnlyCloud: Bool { false }

    public func withFileAssets() -> (any SyncBackend)? { nil }

    /// The folder and the name of a path: "heads/a.jrh" gives ("heads", "a.jrh").
    static func split(_ path: String) -> (folder: String, name: String) {
        let parts = path.split(separator: "/").map(String.init)
        return (parts.dropLast().joined(separator: "/"), parts.last ?? "")
    }
}
