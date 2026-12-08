import Foundation

/// Whether the app's own folder in iCloud Drive ("Just Read") can be used on this device.
enum ICloudState: Equatable {
    /// Not looked up yet.
    case unknown
    case available
    /// No iCloud account, or iCloud Drive is off.
    case signedOut
    /// Signed in, but this copy of the app can't use its folder: iCloud Drive is off for the app, or the app is
    /// a build without iCloud (the Mac app while it's developed).
    case unavailable
}

/// Finds the app's iCloud folder. Finding it can take a while, so it runs away from the main actor.
enum ICloudFolder {
    nonisolated struct Found: Sendable {
        /// The container's Documents folder: what iCloud Drive shows as "Just Read".
        var documents: URL?
        /// The iCloud account as an archived identity token, to tell one account from another; nil when signed out.
        var identity: Data?
    }

    nonisolated static func look() async -> Found {
        await Task.detached(priority: .utility) { lookNow() }.value
    }

    nonisolated private static func lookNow() -> Found {
        let manager = FileManager.default
        guard let token = manager.ubiquityIdentityToken else { return Found(documents: nil, identity: nil) }
        let identity = try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: false)
        guard let root = manager.url(forUbiquityContainerIdentifier: nil) else { return Found(documents: nil, identity: identity) }
        let documents = root.appendingPathComponent("Documents", isDirectory: true)
        try? manager.createDirectory(at: documents, withIntermediateDirectories: true)
        return Found(documents: documents, identity: identity)
    }

    /// Whether two archived identity tokens are the same iCloud account.
    nonisolated static func sameAccount(_ a: Data, _ b: Data) -> Bool {
        if a == b { return true }
        func token(_ data: Data) -> NSObject? {
            guard let reader = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
            reader.requiresSecureCoding = false
            defer { reader.finishDecoding() }
            return reader.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as? NSObject
        }
        guard let x = token(a), let y = token(b) else { return false }
        return x.isEqual(y)
    }
}
