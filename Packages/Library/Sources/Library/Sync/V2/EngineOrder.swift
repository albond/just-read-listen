import Foundation
import ReaderCore

// The order of this sync's queues (`SyncPriority`): every queue of the engine takes its books in it.

extension SyncEngine {
    /// The latest reading of each book on any device the state knows of: the newest `lr` of its places.
    nonisolated static func lastReadAnywhere(_ state: ReplicaState) -> [UUID: Date] {
        var out: [UUID: Date] = [:]
        for (key, reg) in state.regs {
            guard key.hasPrefix("b."), case .position(let b, _)? = SyncKey.parse(key), case .int(let ms)? = reg.v["lr"] else { continue }
            let at = Date(timeIntervalSince1970: Double(ms) / 1000)
            if at > out[b] ?? .distantPast { out[b] = at }
        }
        return out
    }

    /// The queue order of this sync: the books open here and the books another device asks for first.
    func syncPriority(asked: Set<UUID> = []) -> SyncPriority {
        SyncPriority(opening: openBooks.union(v2?.cur ?? []).union(asked), visible: visibleBooks)
    }

    /// The shelf in the queue order of this sync. With `state`, a book read later on another device counts as read
    /// then here too.
    func booksInSyncOrder(state: ReplicaState? = nil, asked: Set<UUID> = []) -> [Book] {
        let anywhere = state.map(Self.lastReadAnywhere) ?? [:]
        return syncPriority(asked: asked).sorted(store.books) { book in
            [book.lastRead, anywhere[book.id]].compactMap { $0 }.max()
        }
    }

    /// The rank of each book of the shelf in the queue order of this sync.
    func syncRanks(state: ReplicaState? = nil, asked: Set<UUID> = []) -> [UUID: Int] {
        var out: [UUID: Int] = [:]
        for (i, book) in booksInSyncOrder(state: state, asked: asked).enumerated() where out[book.id] == nil { out[book.id] = i }
        return out
    }

    /// Cover files in the queue order of the books that name them; a cover no book on the shelf names goes last.
    func coversInSyncOrder(_ names: Set<String>) -> [String] {
        guard !names.isEmpty else { return [] }
        var rank: [String: Int] = [:]
        for (i, book) in booksInSyncOrder().enumerated() {
            if let name = book.coverName, names.contains(name), rank[name] == nil { rank[name] = i }
        }
        return names.sorted { (rank[$0] ?? .max, $0) < (rank[$1] ?? .max, $1) }
    }

    /// The books other devices heard from lately ask for files of.
    func askedByOthers(_ replica: SyncReplica, state: ReplicaState) async -> Set<UUID> {
        let me = await replica.me
        var out: Set<UUID> = []
        for (dev, head) in await replica.devices where dev != me {
            for want in head.want { out.insert(state.resolve(want.b)) }
        }
        return out
    }
}
