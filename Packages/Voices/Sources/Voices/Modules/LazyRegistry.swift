import Foundation
import Synchronization

/// Parts of the app that are made only when first asked for, and that can be switched off.
/// Each key has a factory; `value(_:)` builds the part once and keeps it. A key switched off lets go of its part.
public final class LazyRegistry<Key: Hashable & Sendable>: @unchecked Sendable {
    /// Builds a key's part; nil when it cannot be made now, and then nothing is kept or counted.
    public typealias Factory = @Sendable () -> (any Sendable)?

    /// A name for the debug counter, such as "cloud" or "feature".
    public let name: String
    private let lock = NSRecursiveLock()
    private var factories: [Key: Factory] = [:]
    private var built: [Key: any Sendable] = [:]
    private var disabled: Set<Key> = []
    private var builds: [Key: Int] = [:]

    public init(name: String) {
        self.name = name
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// Keeps the factory of a key. A part already built for the key is let go, so the new factory is used.
    public func register<Value: Sendable>(_ key: Key, _ factory: @escaping @Sendable () -> Value?) {
        locked {
            factories[key] = { factory().map { $0 as any Sendable } }
            built[key] = nil
        }
    }

    /// True when the key has a factory.
    public func isRegistered(_ key: Key) -> Bool { locked { factories[key] != nil } }

    /// The part of a key, built now when it was not yet. Nil when the key is off, has no factory, or its part is
    /// not of the type asked for.
    public func value<Value>(_ key: Key, as type: Value.Type = Value.self) -> Value? {
        locked {
            guard !disabled.contains(key) else { return nil }
            if let known = built[key] { return known as? Value }
            guard let factory = factories[key], let made = factory() else { return nil }
            built[key] = made
            builds[key, default: 0] += 1
            DebugCounter.note("\(name).\(key)")
            return made as? Value
        }
    }

    /// The part of a key when it is built, without building it.
    public func existing<Value>(_ key: Key, as type: Value.Type = Value.self) -> Value? {
        locked { built[key] as? Value }
    }

    public func isEnabled(_ key: Key) -> Bool { locked { !disabled.contains(key) } }

    /// Switches a key on or off. Off lets go of its part, which is returned so its owner can close what it holds.
    @discardableResult
    public func setEnabled(_ on: Bool, for key: Key) -> (any Sendable)? {
        locked {
            if on {
                disabled.remove(key)
                return nil
            }
            disabled.insert(key)
            return built.removeValue(forKey: key)
        }
    }

    /// Lets go of a key's part, keeping the key on; the next ask builds it again.
    @discardableResult
    public func release(_ key: Key) -> (any Sendable)? {
        locked { built.removeValue(forKey: key) }
    }

    /// The keys whose parts are built now.
    public var builtKeys: Set<Key> { locked { Set(built.keys) } }

    /// How many parts are built now.
    public var builtCount: Int { locked { built.count } }

    /// How many times a key's factory ran.
    public func buildCount(_ key: Key) -> Int { locked { builds[key, default: 0] } }

    /// How many times any factory ran.
    public var totalBuilds: Int { locked { builds.values.reduce(0, +) } }
}

/// Counts the parts built by every `LazyRegistry`, by "registry.key", so a debug build can tell what was made
/// at launch and after.
public enum DebugCounter {
    private static let counts = Mutex<[String: Int]>([:])

    public static func note(_ what: String) {
        counts.withLock { $0[what, default: 0] += 1 }
    }

    /// Every count, by "registry.key".
    public static var snapshot: [String: Int] { counts.withLock { $0 } }

    /// The parts built so far whose name starts with `prefix` ("cloud.", "stream."), or all of them.
    public static func total(prefix: String = "") -> Int {
        counts.withLock { $0.filter { $0.key.hasPrefix(prefix) }.values.reduce(0, +) }
    }

    public static func reset() { counts.withLock { $0 = [:] } }
}
