import Foundation

/// The folder the app keeps its own data in: the library, sync state, the viewer's places and received files, voices
/// and language packs.
public enum StorageFolder {
    /// Application Support on most platforms; a folder in Caches on tvOS.
    public static var base: URL {
        #if os(tvOS)
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("AppData", isDirectory: true)
        #else
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #endif
    }
}
