import Foundation

/// The kind of storage that keeps a library's book files, as a cover names it: by kind, never by its address.
public enum StorageKind: String, Sendable, CaseIterable {
    /// The app's own iCloud folder or CloudKit.
    case iCloud
    /// A synced folder the reader chose (iCloud Drive, Dropbox, a NAS share mounted as a folder).
    case folder
    case smb
    case webDAV
}

/// The sign at the foot of a cover: where the book's file stands. One sign per state, the same on every device;
/// none of them carries a server address or a device's own name.
public enum CoverSign: Equatable, Sendable {
    /// On this device and in the storage.
    case stored(StorageKind)
    /// In the storage, not downloaded to this device yet.
    case notHere(StorageKind)
    /// Only on another device of the library ("iphone", "ipad", "mac" or another kind).
    case onDevice(kind: String)
    /// Not on this device, and where it is is not known yet.
    case notDownloaded
    /// To go up to the storage with the next sync.
    case queued(StorageKind)
    /// Going up to the storage now.
    case uploading(StorageKind)
    /// Kept on this device alone: the files stay on the devices.
    case onlyHere

    /// The SF Symbol of the sign.
    public var symbol: String {
        switch self {
        case .stored(let kind):
            switch kind {
            case .iCloud: "checkmark.icloud"
            case .folder: "folder"
            case .smb: "externaldrive.connected.to.line.below"
            case .webDAV: "server.rack"
            }
        case .notHere(let kind): kind == .iCloud ? "icloud.and.arrow.down" : "arrow.down.circle"
        case .onDevice(let kind): Self.deviceSymbol(kind)
        case .notDownloaded: "arrow.down.circle"
        case .queued: "clock"
        case .uploading(let kind): kind == .iCloud ? "icloud.and.arrow.up" : "arrow.up.circle"
        case .onlyHere: "internaldrive"
        }
    }

    public static func deviceSymbol(_ kind: String) -> String {
        switch kind {
        case "iphone": "iphone"
        case "ipad": "ipad"
        case "mac": "laptopcomputer"
        case "appletv": "appletv"
        default: "desktopcomputer"
        }
    }

    /// The sign a cover shows for a book, from where its copies are and whether they are uploading; nil when unknown.
    public static func of(notDownloaded: Bool, found: BookWhereabouts?, library: StorageKind, files: StorageKind?,
                          goesUp: @autoclosure () -> Bool, uploading: Bool) -> CoverSign? {
        func kind(_ copy: BookWhereabouts.StoreCopy) -> StorageKind { copy.isLibrary ? library : files ?? library }
        if notDownloaded {
            guard let found else { return .notDownloaded }
            let stores = found.stores.filter { $0.files >= found.files }
            // One this device downloads from, else another device, else any store.
            if let store = stores.first(where: \.reachable) { return .notHere(kind(store)) }
            if let device = found.devices.first(where: { $0.files >= found.files }) { return .onDevice(kind: device.kind) }
            if let store = stores.first { return .notHere(kind(store)) }
            return .notDownloaded
        }
        guard let found else { return nil }
        if let store = found.stores.first(where: { $0.files >= found.files }) { return .stored(kind(store)) }
        let target = files ?? library
        guard goesUp() else { return .onlyHere }
        if uploading { return .uploading(target) }
        return found.known ? .queued(target) : nil
    }
}
