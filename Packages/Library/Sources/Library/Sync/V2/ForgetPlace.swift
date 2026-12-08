import Foundation
import ReaderCore

// "Forget" on another device's place in a book: a wrong place, left by a test or a stray reading,
// goes on every device of the library. Its registers, the place and the furthest place of that device in the book
// and in books merged into it, become null: every build of format 2 already skips a null place, so no device,
// older ones included, offers it or opens the book there again. The place comes back only when that device reads
// the book again and publishes a new one. Nothing else of the book changes, and no device's book moves by itself.

extension ReplicaState {
    /// The books whose registers hold a place or a furthest place of a device, by device, for book `b`: `b` itself
    /// and the books merged into it.
    func placeBooks(in b: UUID) -> [Dev: Set<UUID>] {
        let index = Index(self)
        var out: [Dev: Set<UUID>] = [:]
        for source in [index.positions, index.furthest] {
            for (book, byDev) in source where resolve(book, index) == b {
                for d in byDev.keys { out[d, default: []].insert(book) }
            }
        }
        return out
    }
}

extension SyncReplica {
    /// Forgets the places and furthest places of `devs` in book `b` (and in books merged into it): each register
    /// that holds one becomes null. Returns the ops recorded, published with the next push; none for this device.
    @discardableResult
    public func forgetPlaces(of devs: Set<Dev>, in b: UUID) throws -> [Op] {
        let books = replica.state.placeBooks(in: b)
        var edits: [(key: String, value: JSONValue)] = []
        for dev in devs.sorted() where dev != me {
            for book in (books[dev] ?? []).sorted(by: { $0.uuidString < $1.uuidString }) {
                for key in [SyncKey.position(book, dev), SyncKey.furthest(book, dev)] {
                    guard let reg = replica.state.regs[key], !reg.v.isNull else { continue }
                    edits.append((key, .null))
                }
            }
        }
        guard !edits.isEmpty else { return [] }
        let ops = try record(edits)
        try save()
        return ops
    }
}

extension SyncEngine {
    /// "Forget" on another device's place in `book`: gone on every device; the other devices' places stay.
    public func forgetPlace(of device: String, in book: Book.ID) async throws {
        guard let session = v2, let dev = Dev(device) else { return }
        try await session.replica.forgetPlaces(of: [dev], in: book)
    }

    /// "Keep only this place": every other device's place in `book` is forgotten; this device's stays.
    public func keepOnlyThisPlace(in book: Book.ID) async throws {
        guard let session = v2 else { return }
        let replica = session.replica
        let me = await replica.me
        let others = Set(await replica.state.placeBooks(in: book).keys).subtracting([me])
        try await replica.forgetPlaces(of: others, in: book)
    }
}
