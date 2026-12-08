import Foundation

// "Forget device": a device retired for good no longer holds anything up. Its head is removed and
// `s.forgot.<dev>` names the op number it had reached, so on every device its head, presence, requests and places
// stop counting: it is not a janitor or snapshot candidate, it no longer keeps tombstones from being purged, and
// it offers nothing to continue. Its ops already taken in stay. A device that was only away and publishes again,
// past that number, counts again from then on.

/// `s.forgot.<dev>`.
public struct ForgottenDevice: Sendable, Hashable {
    /// The last op number of the device that was forgotten.
    public var seq: UInt64
    /// Its name then, for the settings to show.
    public var name: String
    public var at: Date

    public init(seq: UInt64, name: String, at: Date) {
        self.seq = seq
        self.name = name
        self.at = at
    }

    public var json: JSONValue { .object(["seq": .seq(seq), "n": .string(name), "at": .date(at)]) }

    public init?(json: JSONValue) {
        guard let seq = json["seq"]?.int, seq >= 0 else { return nil }
        self.seq = UInt64(seq)
        name = json["n"]?.string ?? ""
        at = json["at"]?.int.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? .distantPast
    }
}

extension SyncReplica {
    /// The devices forgotten in the library's settings.
    var forgotten: [Dev: ForgottenDevice] { replica.state.forgottenDevices }

    /// Forgets another device: records `s.forgot.<dev>` with the newest op number of it known here, drops its head
    /// here and removes it from the library. The op is published with the next push.
    @discardableResult
    public func forget(_ dev: Dev) async throws -> Op {
        guard dev != me else { throw SyncError.other("This device cannot forget itself.") }
        let head = peers[dev]?.head
        let seq = max(head?.seq ?? 0, replica.state.vv[dev, default: 0], forgotten[dev]?.seq ?? 0)
        let value = ForgottenDevice(seq: seq, name: head?.shownName ?? forgotten[dev]?.name ?? "", at: env.now())
        let op = try record(SyncKey.forgot(dev), value.json)
        dropForgottenHeads()
        try await library.remove(Pusher.headPath(dev))
        try save()
        return op
    }

    /// Lets go of the heads of forgotten devices that did not publish since. The listing's signature stays, so
    /// the same old file is not read again on every pull.
    @discardableResult
    func dropForgottenHeads() -> Bool {
        // A look-up per known device, not a scan of every register: this runs on every pull.
        var dropped = false
        for (dev, peer) in peers {
            guard let head = peer.head, let reg = replica.state.regs[SyncKey.forgot(dev)],
                  let value = ForgottenDevice(json: reg.v), head.seq <= value.seq else { continue }
            peers[dev]?.head = nil
            peers[dev]?.heard = nil
            files[dev] = nil
            dropped = true
        }
        return dropped
    }

    /// The devices forgotten in the library, for the settings.
    public var forgottenDevices: [Dev: ForgottenDevice] { forgotten }
}

extension SyncEngine {
    /// "Forget device": the device no longer counts on any device of the library, and its accelerator key goes.
    /// Takes effect here at once; the other devices follow with the next push.
    public func forget(device: String) async throws {
        guard let session = v2, let dev = Dev(device) else { return }
        let replica = session.replica
        guard dev != (await replica.me) else { return }
        try await replica.forget(dev)
        placeStore?.set(nil, forKey: AcceleratedPlaces.key(dev))
        try await replica.push()
    }
}
