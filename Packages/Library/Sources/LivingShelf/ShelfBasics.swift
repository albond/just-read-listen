import CoreGraphics
import Foundation

/// A point or a direction on the shelf, in the points of the view that draws the letters.
public typealias Vec = SIMD2<Double>

extension SIMD2 where Scalar == Double {
    init(_ point: CGPoint) { self.init(Double(point.x), Double(point.y)) }

    var length: Double { (x * x + y * y).squareRoot() }

    /// The same direction, one long; zero stays zero.
    var direction: Self {
        let l = length
        return l > 1e-9 ? self / l : .zero
    }

    /// No longer than `limit`.
    func limited(_ limit: Double) -> Self {
        let l = length
        return l > limit && l > 0 ? self * (limit / l) : self
    }

    var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}

extension CGRect {
    /// The point at fractions `fx`, `fy` of the rectangle, from its top left corner.
    func at(_ fx: Double, _ fy: Double) -> Vec {
        Vec(Double(minX) + Double(width) * fx, Double(minY) + Double(height) * fy)
    }

    /// The point moved inside the rectangle; a rectangle too small to hold it gives its centre on that axis.
    func clamp(_ p: Vec) -> Vec {
        let x = width > 0 ? min(max(p.x, Double(minX)), Double(maxX)) : Double(midX)
        let y = height > 0 ? min(max(p.y, Double(minY)), Double(maxY)) : Double(midY)
        return Vec(x, y)
    }
}

/// A small, fast generator with a seed, so a run of the shelf can be repeated in tests.
public struct ShelfRandom: RandomNumberGenerator, Sendable {
    private var state: UInt64

    public init(seed: UInt64) { state = seed }

    public mutating func next() -> UInt64 {
        // SplitMix64.
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func number(_ range: ClosedRange<Double>) -> Double { Double.random(in: range, using: &self) }
    mutating func count(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &self) }
    mutating func chance(_ p: Double) -> Bool { Double.random(in: 0..<1, using: &self) < p }
}

/// One letter that lives in a book on the shelf.
public struct ShelfLetter: Sendable, Identifiable {
    public enum Mode: Sendable, Equatable {
        /// In its book, not drawn.
        case inside
        /// Out between the covers.
        case out
        /// On its way back into its book.
        case returning
        /// Gone in a puff of smoke until the shelf starts again.
        case gone
    }

    public let id: Int
    public let glyph: Character
    /// The index of its book among the scene's homes.
    public let home: Int
    public internal(set) var mode: Mode = .inside
    public internal(set) var position: Vec = .zero
    public internal(set) var velocity: Vec = .zero
    /// Where it heads; nil stands still.
    public var goal: Vec?
    /// Top speed, in points per second.
    public var speed: Double = 0
    /// Lean in radians: the letter turns towards it smoothly.
    public var tiltGoal: Double = 0
    public internal(set) var tilt: Double = 0
    /// Size against its normal size: it grows or shrinks towards it smoothly.
    public var scaleGoal: Double = 1
    public internal(set) var scale: Double = 1
    /// Height above its place, in letter sizes, drawn as is (a hop, a wave).
    public var lift: Double = 0
    /// How far out of the book it has come, 0 to 1.
    public internal(set) var appear: Double = 0
    /// The one who is "it" in a game of tag.
    public var marked = false
    /// Asleep: drawn lying with little z's over it.
    public var dozing = false
    /// Taken by an activity.
    public internal(set) var busy = false
    /// Seconds spent out with nothing to do.
    var idle: Double = 0

    init(id: Int, glyph: Character, home: Int) {
        self.id = id
        self.glyph = glyph
        self.home = home
    }
}

/// What the activities see of the shelf at one moment.
public struct ShelfScene: Sendable {
    /// Where each book is, in the drawing view's points; a book scrolled away keeps the last place it was seen.
    public var homes: [CGRect]
    /// The part of the view the letters may walk in.
    public var bounds: CGRect
    /// The size of one letter, in points; every distance and speed is measured in it.
    public var unit: Double
    /// Seconds since the shelf came alive.
    public var time: Double

    /// The homes whose cover is on screen, with room around them.
    var visibleHomes: [Int] {
        homes.indices.filter { bounds.insetBy(dx: unit, dy: unit).intersects(homes[$0]) && homes[$0].width > unit }
    }

    /// The point inside a book a letter goes in and comes out at: low on the cover, a little to one side.
    func door(of letter: ShelfLetter) -> Vec {
        let rect = homes[letter.home]
        let side = Double((letter.id * 37) % 7) / 6 - 0.5
        return Vec(Double(rect.midX) + side * Double(rect.width) * 0.5, Double(rect.maxY) - unit * 0.6)
    }

    /// A random point well inside the walking area.
    func spot(_ random: inout ShelfRandom, margin: Double) -> Vec {
        let inner = bounds.insetBy(dx: min(margin, bounds.width / 2), dy: min(margin, bounds.height / 2))
        return Vec(random.number(Double(inner.minX)...Double(inner.maxX)), random.number(Double(inner.minY)...Double(inner.maxY)))
    }

    /// A slowly changing field of directions the wanderers drift along.
    func flow(at p: Vec) -> Vec {
        let s = 1 / (6 * unit)
        let angle = sin(p.x * s + time * 0.4) * 2 + cos(p.y * s * 1.3 - time * 0.3) * 2
        return Vec(cos(angle), sin(angle))
    }

    /// The point moved into the walking area, half a letter from its edges.
    func keepIn(_ p: Vec) -> Vec { bounds.insetBy(dx: unit / 2, dy: unit / 2).clamp(p) }
}
