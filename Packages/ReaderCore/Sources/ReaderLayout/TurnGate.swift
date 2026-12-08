/// Holds a committed geometry while a page is being turned: the pages are laid
/// out again only once the curl or slide has landed, once, with the newest geometry. A turn never lands on pages
/// cut for another size, and a size settled during it is never lost.
public struct TurnGate<Value: Equatable & Sendable>: Sendable {
    /// The newest geometry that came while a turn was in flight.
    public private(set) var held: Value?
    public private(set) var isTurning = false

    public init() {}

    /// A geometry was committed: the value to lay out now, or nil while a turn holds it.
    public mutating func offer(_ value: Value) -> Value? {
        guard isTurning else {
            held = nil
            return value
        }
        held = value
        return nil
    }

    /// A turn started or landed. When it lands, the geometry held meanwhile (if any) is the one to lay out.
    public mutating func setTurning(_ turning: Bool) -> Value? {
        isTurning = turning
        guard !turning, let value = held else { return nil }
        held = nil
        return value
    }
}
