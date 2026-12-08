import Foundation

/// What a folder picked for the library or for the book files holds, so the picker can ask before it is used
///: a folder with another library's owner marker, or a library of the older format, is
/// never taken silently.
public enum PickedFolderContents: Sendable, Equatable {
    /// Nothing in it yet.
    case empty
    /// This library's own: its `library.json`, or its owner marker on a files store.
    case thisLibrary
    /// A library of the current format, another one or not known yet; the library joins it.
    case library(UUID?)
    /// A library of the older format (format 1): it is converted when the library syncs there.
    case oldLibrary
    /// The book files of another library: its owner marker `jrl-store.json` names it.
    case anotherLibrarysFiles(UUID)
    /// Files of the reader's own, and no library.
    case otherFiles
}

public enum PickedFolder {
    /// Looks at a picked folder. `library` is this library's id, nil when it is not known yet (then any owner marker
    /// counts as another library's, so the reader is asked). Reads only; nothing in the folder changes.
    public static func inspect(_ backend: any SyncBackend, library: UUID?) async throws -> PickedFolderContents {
        if try await backend.stat(StoreMarker.path) != nil {
            if let data = try? await backend.read(StoreMarker.path), let marker = StoreMarker(data: data) {
                return marker.library == library ? .thisLibrary : .anotherLibrarysFiles(marker.library)
            }
            return .otherFiles
        }
        if try await backend.stat("library.json") != nil {
            guard let data = try? await backend.read("library.json"), let json = try? JSONValue(parsing: data),
                  let format = json["format"]?.int else { return .otherFiles }
            if format <= 1 { return .oldLibrary }
            let id = json["library"]?.string.flatMap(UUID.init(uuidString:))
            return id != nil && id == library ? .thisLibrary : .library(id)
        }
        func entries(_ folder: String) async throws -> [RemoteItem] {
            do { return try await backend.list(folder) } catch SyncError.notFound { return [] }
        }
        // Without `library.json`: heads of the current format (its pointer still on its way), or book maps of the
        // older one.
        let heads = try await entries("heads"), log = try await entries("log")
        if heads.contains(where: { $0.name.hasSuffix(".jrh") }) || !log.isEmpty { return .library(nil) }
        if try await entries("books").contains(where: { SyncReplica.isLegacyName($0.name, in: "books") }) { return .oldLibrary }
        let visible = try await entries("").filter { !$0.name.hasPrefix(".") }
        return visible.isEmpty ? .empty : .otherFiles
    }
}
