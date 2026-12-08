import Foundation

/// The window of pages a reader keeps laid out around the one shown, loaded and dropped through `load` and `drop`.
@MainActor
public final class PageWindow {
    /// Lays out the page at a place, away from the main thread; it stops early when its task is cancelled.
    public typealias Load = @Sendable (Int) async -> Void

    /// The layouts of the pages held, done or under way, by place.
    private var held: [Int: Task<Void, Never>] = [:]
    /// The place shown last, to tell which way the reader moves.
    private var shown: Int?

    public init() {}

    /// The places the window holds around the page shown at `index`, the first of the `step` pages shown at once.
    public nonisolated static func places(around index: Int, step: Int) -> Range<Int> {
        let step = max(step, 1)
        return (index - step)..<(index + 2 * step)
    }

    /// The places held: laid out, or being laid out.
    public var heldPlaces: Set<Int> { Set(held.keys) }

    /// Moves the window to the page shown at `index`. `exists` tells the places that have a page; `drop` lets go of a page
    /// that fell out of the window, its layout cancelled if it was under way; `load` lays out each page newly in it: the
    /// ones shown first, then the side the reader moves toward.
    public func show(_ index: Int, step: Int, exists: (Int) -> Bool, load: @escaping Load, drop: (Int) -> Void) {
        let wanted = Self.places(around: index, step: step).filter(exists)
        for (place, task) in held where !wanted.contains(place) {
            task.cancel()
            held[place] = nil
            drop(place)
        }
        let back = index < (shown ?? index)
        shown = index
        let step = max(step, 1)
        // Shown pages, then the side moved toward, then the other.
        func rank(_ place: Int) -> Int {
            if place >= index, place < index + step { return 0 }
            return (place < index) == back ? 1 : 2
        }
        for place in wanted.sorted(by: { (rank($0), $0) < (rank($1), $1) }) where held[place] == nil {
            held[place] = Task.detached(priority: .userInitiated) { await load(place) }
        }
    }

    /// Waits until the page at a place is laid out, when the window is laying it out.
    public func ready(_ place: Int) async {
        await held[place]?.value
    }

    /// Lets go of the places `which` picks, their layouts cancelled: the reader is about to replace those pages (the
    /// pages of a neighbouring chapter cut again). `drop` lets go of each, as a turn does.
    public func discard(where which: (Int) -> Bool, drop: (Int) -> Void = { _ in }) {
        for (place, task) in held where which(place) {
            task.cancel()
            held[place] = nil
            drop(place)
        }
    }

    /// Lets go of every page held: the pages were cut again.
    public func reset(drop: (Int) -> Void) {
        for (place, task) in held {
            task.cancel()
            drop(place)
        }
        held = [:]
        shown = nil
    }
}
