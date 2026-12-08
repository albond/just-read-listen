import Foundation

// The identity of the library's store: the library id, and the store instance holding it.

extension SyncEngine {
    /// The instance of the library's store as it stands: the marker's `instance`, "" for a store without a marker
    /// (or one of another library), nil when it cannot be told now (not downloaded yet, out of reach).
    func storeInstance(_ backend: any SyncBackend, library: UUID, session: EngineSession) async -> String? {
        if backend is CloudKitLibraryBackend { return "ck:" + CloudKitNaming.recordZone(library) }
        let known = session.storeMarkerRead.flatMap { $0.address == backend.address ? $0 : nil }
        let result: ReadResult
        do {
            result = try await backend.read(StoreMarker.path, ifNot: known?.tag)
        } catch SyncError.notFound {
            result = .missing
        } catch {
            return nil
        }
        switch result {
        case .missing:
            session.storeMarkerRead = nil
            return ""
        case .unchanged:
            return known?.instance
        case .pending:
            return nil
        case .data(let data, let tag):
            guard let marker = StoreMarker(data: data) else { return nil }
            let instance = marker.library == library ? marker.instance : ""
            if let tag, let address = backend.address { session.storeMarkerRead = (address, tag, instance) } else { session.storeMarkerRead = nil }
            return instance
        }
    }

    /// Looks at the instance of the library's store and starts this device's publication over when it is another
    /// one than the store it last published to. A marker written where there was none (the janitor claimed the
    /// store) is the same store; a marker gone, or another one, is not.
    func checkStoreInstance(_ backend: any SyncBackend, library: UUID, session: EngineSession) async throws {
        guard let now = await storeInstance(backend, library: library, session: session) else { return }
        let before = session.memory.storeInstance
        guard before != now else { return }
        session.memory.storeInstance = now
        if let before, Self.isAnotherStore(before: before, now: now) {
            try await session.replica.reseal()
        }
        try session.save()
    }

    /// Whether a store whose instance was `before` and is `now` is another store.
    nonisolated static func isAnotherStore(before: String, now: String) -> Bool {
        guard before != now else { return false }
        // A marker written where there was none: the same store, claimed.
        return !before.isEmpty
    }
}
