import Foundation

/// A thread-safe cache limited by the bytes its values hold: the least recently used values go first once the
/// limit is passed, and a memory warning empties it. Values that are pinned (the chapters around the place being
/// read) never count against the limit and are never dropped; everything else is a value that can be made again.
public final class CostCache<Key: Hashable & Sendable, Value>: @unchecked Sendable {
    private struct Slot {
        var value: Value
        var cost: Int
        var used: UInt64
    }

    private let lock = NSLock()
    private var slots: [Key: Slot] = [:]
    private var pinned: Set<Key> = []
    private var clock: UInt64 = 0
    private var registration: MemoryPressure.Registration?
    private var _cost = 0
    public let limit: Int
    private var _hits = 0
    private var _misses = 0

    /// Bytes held by the values that are not pinned.
    public var cost: Int { lock.withLock { _cost } }
    /// How often a lookup found its value, and how often it did not; for the memory tests.
    public var hits: Int { lock.withLock { _hits } }
    public var misses: Int { lock.withLock { _misses } }

    /// - Parameters:
    ///   - limit: Bytes the values that are not pinned may hold together.
    ///   - purgesOnPressure: Whether a memory warning empties the cache (all but the pinned values).
    public init(limit: Int, purgesOnPressure: Bool = true) {
        self.limit = max(limit, 0)
        if purgesOnPressure {
            registration = MemoryPressure.shared.register { [weak self] in self?.purge() }
        }
    }

    public subscript(key: Key) -> Value? { value(for: key) }

    public func value(for key: Key) -> Value? {
        lock.withLock {
            guard var slot = slots[key] else {
                _misses += 1
                return nil
            }
            _hits += 1
            clock += 1
            slot.used = clock
            slots[key] = slot
            return slot.value
        }
    }

    /// Whether a value is held, without counting it as used.
    public func contains(_ key: Key) -> Bool {
        lock.withLock { slots[key] != nil }
    }

    public func set(_ value: Value, for key: Key, cost: Int) {
        lock.withLock {
            clock += 1
            if let old = slots[key], !pinned.contains(key) { _cost -= old.cost }
            let clampedCost = max(cost, 0)
            slots[key] = Slot(value: value, cost: clampedCost, used: clock)
            if !pinned.contains(key) { _cost += clampedCost }
            trim()
        }
    }

    public func remove(_ key: Key) {
        lock.withLock {
            if let old = slots.removeValue(forKey: key), !pinned.contains(key) { _cost -= old.cost }
        }
    }

    /// Keeps exactly these keys pinned: they stay whatever the limit or the memory says. Keys let go become
    /// ordinary values again, the least recently used first to be dropped.
    public func pin(_ keys: Set<Key>) {
        lock.withLock {
            for key in pinned.subtracting(keys) { if let slot = slots[key] { _cost += slot.cost } }
            for key in keys.subtracting(pinned) { if let slot = slots[key] { _cost -= slot.cost } }
            pinned = keys
            trim()
        }
    }

    /// Drops every value that is not pinned.
    public func purge() {
        lock.withLock {
            slots = slots.filter { pinned.contains($0.key) }
            _cost = 0
        }
    }

    public func removeAll() {
        lock.withLock {
            slots = [:]
            _cost = 0
        }
    }

    public var count: Int {
        lock.withLock { slots.count }
    }

    public var keys: [Key] {
        lock.withLock { Array(slots.keys) }
    }

    private func trim() {
        guard _cost > limit else { return }
        let order = slots.filter { !pinned.contains($0.key) }.sorted { $0.value.used < $1.value.used }
        for (key, slot) in order {
            guard _cost > limit else { break }
            slots[key] = nil
            _cost -= slot.cost
        }
    }
}
