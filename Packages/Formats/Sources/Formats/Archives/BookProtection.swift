import Foundation
import ReaderCore

/// Tells books locked with DRM from books that are only damaged, so an import can say why it refused one.
public enum BookProtection {
    /// Encryption an EPUB may carry without being locked: the obfuscation of embedded fonts.
    static let fontObfuscation: Set<String> = ["http://www.idpf.org/2008/embedding", "http://ns.adobe.com/pdf/enc#RC"]
    nonisolated(unsafe) private static let algorithmPattern = /Algorithm\s*=\s*["']([^"']+)["']/
    nonisolated(unsafe) private static let encryptionMethodPattern = /<(?:[A-Za-z0-9_]+:)?EncryptionMethod[^>]*Algorithm\s*=\s*["']([^"']+)["']/

    /// Whether the file is locked with DRM, as far as its container tells without reading the text.
    public static func isProtected(url: URL, format: BookFormat) -> Bool {
        switch format {
        case .epub:
            guard let archive = try? ZipArchive(url: url) else { return false }
            return isProtected(epub: archive)
        default:
            return false
        }
    }

    /// An EPUB is locked when it carries Adobe's or Apple's rights files, or encrypts more than its fonts.
    static func isProtected(epub archive: ZipArchive) -> Bool {
        if archive.contains("META-INF/rights.xml") || archive.contains("META-INF/sinf.xml") { return true }
        guard archive.contains("META-INF/encryption.xml"), let data = try? archive.read("META-INF/encryption.xml") else { return false }
        let text = String(decoding: data, as: UTF8.self)
        let algorithms = text.matches(of: algorithmPattern).map { String($0.1) }
        // Key transport and digest methods name algorithms too; only the data's own method counts.
        let methods = text.matches(of: encryptionMethodPattern).map { String($0.1) }
        let used = methods.isEmpty ? algorithms : methods
        return used.contains { !fontObfuscation.contains($0) }
    }

    /// Whether an error a reader threw means the book is locked, not broken.
    public static func isProtection(_ error: Error) -> Bool {
        if let error = error as? MOBIError, error == .protected { return true }
        if error is ProtectedBookError { return true }
        if let error = error as? PageBookError, error == .protected { return true }
        return false
    }
}

/// A book locked with DRM to someone's device or account.
public struct ProtectedBookError: Error, Equatable, Sendable, LocalizedError {
    public init() {}

    public var errorDescription: String? {
        String(localized: "This book is protected with DRM, so it can only be read in the app it was bought for.", bundle: .main)
    }
}
