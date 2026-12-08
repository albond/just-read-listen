#if os(iOS) || os(macOS)
import Foundation
import ReaderCore

/// Apple's on-device translator for a book read in translation. It goes through the comics translator
/// (`SystemPageTranslator`): one session for the book's pair of languages, for languages already downloaded,
/// so it works away from the screen and never asks to download. The download prompt stays with the language pickers.
nonisolated struct SystemParagraphTranslator: ParagraphTranslator {
    /// A newer system brings a newer translator: translations cached by an older one are made again.
    let identity: String
    private let system: SystemPageTranslator

    init(source: String, target: String) {
        system = SystemPageTranslator(source: source, target: target)
        identity = "apple-translation/" + ProcessInfo.processInfo.operatingSystemVersionString
    }

    // The package is built without nonisolated(nonsending) by default, so its closures run concurrently.
    @concurrent func translate(_ texts: [String], each: @escaping @Sendable @concurrent (Int, String) async -> Void) async throws {
        try await system.translate(texts) { index, text in await each(index, text) }
    }
}
#endif
