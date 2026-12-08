import Foundation
import ReaderCore

/// A book's files coming to this device: from which storage, how many bytes in all and how far it has come, so the
/// cover and the reader can say "From iCloud · 2.1 of 4.3 MB" instead of showing a bare spinner.
public struct FileDownload: Equatable, Sendable {
    /// The storage the files come from, by its kind.
    public let source: StorageKind
    /// The size of the files still missing when the download started.
    public let totalBytes: Int64
    /// How far it has come, 0...1, weighted by the files' sizes.
    public var fraction: Double

    public init(source: StorageKind, totalBytes: Int64, fraction: Double = 0) {
        self.source = source
        self.totalBytes = max(0, totalBytes)
        self.fraction = fraction
    }

    /// The bytes that have come so far.
    public var doneBytes: Int64 {
        Int64((Double(totalBytes) * min(max(fraction, 0), 1)).rounded(.down))
    }

    /// Whether `next` moves the shown progress by a whole percent (or finishes it): smaller steps are not passed on,
    /// so every cover watching the downloads is not drawn again for each piece of a file that comes in.
    public func shows(_ next: Double) -> Bool {
        let clamped = min(max(next, 0), 1)
        return clamped >= 1 ? fraction < 1 : abs(clamped - fraction) >= 0.01
    }

    /// A download of the files of `book` this device lacks: only files that carry chapters and are not here count.
    public static func start(_ book: Book, source: StorageKind, hasLocalFile: (BookFile) -> Bool) -> FileDownload {
        let missing = book.files.filter { $0.visibleCount > 0 && !hasLocalFile($0) }
        return FileDownload(source: source, totalBytes: missing.reduce(Int64(0)) { $0 + Int64(max(0, $1.byteCount)) })
    }
}
