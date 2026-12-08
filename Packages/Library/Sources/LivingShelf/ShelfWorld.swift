import CoreGraphics
import Foundation

/// A puff of smoke left where a letter vanished.
public struct ShelfPuff: Sendable {
    public internal(set) var position: Vec
    var velocity: Vec
    var age: Double = 0
    let life: Double
    /// Radius at the end, in points.
    let size: Double

    /// 0 when it appears, 1 when it is gone.
    public var progress: Double { min(1, age / life) }
    public var radius: Double { size * (0.35 + 0.65 * progress) }
    public var opacity: Double { (1 - progress) * 0.55 }
}

/// What is drawn of one letter in one frame.
public struct ShelfSprite: Sendable, Identifiable {
    public let id: Int
    public let glyph: Character
    public let position: CGPoint
    public let tilt: Double
    public let scale: Double
    public let marked: Bool
    public let dozing: Bool
}

/// The letters of the shelf and everything they do: a small crowd simulation, stepped once a frame.
/// Pure logic in the drawing view's points; nothing here knows about SwiftUI.
public struct ShelfWorld {
    public enum State: Sendable, Equatable {
        /// Letters come out and go about their business.
        case playing
        /// Everyone runs back into their books.
        case recalling
        /// Everyone vanished in smoke.
        case puffed
    }

    public private(set) var letters: [ShelfLetter]
    public private(set) var puffs: [ShelfPuff] = []
    public private(set) var scene: ShelfScene
    public private(set) var state: State = .playing
    /// How many runs of each activity have ended, by name.
    public private(set) var finished: [String: Int] = [:]
    let catalogue: [any ShelfActivity.Type]
    var activities: [any ShelfActivity] = []
    var random: ShelfRandom
    var nextPick: Double = 0.5

    /// - Parameters:
    ///   - glyphs: the letters of each book, in the order of `homes`.
    ///   - homes: where each book's cover is.
    ///   - unit: the size of a letter, in points.
    public init(glyphs: [[Character]], homes: [CGRect], bounds: CGRect, unit: Double, seed: UInt64,
                catalogue: [any ShelfActivity.Type] = ShelfActivities.all) {
        var letters: [ShelfLetter] = []
        for (home, word) in glyphs.enumerated() where home < homes.count {
            for glyph in word { letters.append(ShelfLetter(id: letters.count, glyph: glyph, home: home)) }
        }
        self.letters = letters
        scene = ShelfScene(homes: homes, bounds: bounds, unit: max(unit, 1), time: 0)
        random = ShelfRandom(seed: seed)
        self.catalogue = catalogue
        for i in letters.indices { self.letters[i].position = scene.door(of: letters[i]) }
    }

    /// The covers moved (a scroll, a new window size). Homes not given keep their last place.
    public mutating func move(homes: [Int: CGRect], bounds: CGRect) {
        for (home, rect) in homes where home < scene.homes.count { scene.homes[home] = rect }
        scene.bounds = bounds
    }

    /// Nothing out and no smoke left: the shelf can stop drawing.
    public var isSettled: Bool {
        state != .playing && puffs.isEmpty && !letters.contains { $0.mode == .out || $0.mode == .returning }
    }

    /// The letters to draw now.
    public var sprites: [ShelfSprite] {
        letters.compactMap { letter in
            guard letter.mode == .out || letter.mode == .returning else { return nil }
            let size = letter.appear * letter.scale
            guard size > 0.01 else { return nil }
            // A little bob while walking.
            let pace = min(1, letter.velocity.length / (2 * scene.unit))
            let bob = abs(sin(scene.time * 14 + Double(letter.id))) * 0.15 * pace
            let lifted = letter.position - Vec(0, (letter.lift + bob) * scene.unit)
            return ShelfSprite(id: letter.id, glyph: letter.glyph, position: lifted.cgPoint, tilt: letter.tilt, scale: size,
                               marked: letter.marked, dozing: letter.dozing)
        }
    }

    // MARK: Being told

    /// Everyone runs back fast, each into their own book.
    public mutating func recall() {
        guard state == .playing else { return }
        state = .recalling
        activities = []
        for i in letters.indices where letters[i].mode == .out || letters[i].mode == .returning {
            goHome(i, fast: true)
        }
    }

    /// Everyone out vanishes in a quick puff of smoke.
    public mutating func puff() {
        guard state != .puffed else { return }
        state = .puffed
        activities = []
        let u = scene.unit
        for i in letters.indices where letters[i].mode == .out || letters[i].mode == .returning {
            if letters[i].appear * letters[i].scale > 0.05 {
                for _ in 0..<6 {
                    let angle = random.number(0...(2 * .pi))
                    let push = random.number(1.5...4) * u
                    puffs.append(ShelfPuff(position: letters[i].position + Vec(cos(angle), sin(angle)) * 0.2 * u,
                                           velocity: Vec(cos(angle) * push, sin(angle) * push - u),
                                           life: random.number(0.35...0.55), size: random.number(0.45...0.8) * u))
                }
            }
            letters[i].mode = .gone
            letters[i].velocity = .zero
        }
    }

    // MARK: Time

    /// Moves everything on by `dt` seconds (a long frame counts as a short one, so a stall never teleports).
    public mutating func step(_ dt: Double) {
        let dt = min(max(dt, 0), 1.0 / 20)
        scene.time += dt
        stepPuffs(dt)
        if state == .playing {
            nextPick -= dt
            if nextPick <= 0 {
                startActivity()
                nextPick = random.number(0.8...2.4)
            }
            for index in activities.indices.reversed() where !activities[index].step(&letters, scene: scene, dt: dt, random: &random) {
                let over = activities.remove(at: index)
                finished[type(of: over).name, default: 0] += 1
                for id in over.cast { release(id) }
            }
            // Letters with nothing to do hang about for a while, then go home.
            for i in letters.indices where letters[i].mode == .out && !letters[i].busy {
                letters[i].idle += dt
                letters[i].goal = nil
                if letters[i].idle > 3 + Double(letters[i].id % 5) { goHome(i, fast: false) }
            }
        }
        move(dt)
    }

    mutating func startActivity() {
        let free = letters.filter { !$0.busy && ($0.mode == .inside || $0.mode == .out) }.map(\.id)
        guard !free.isEmpty, activities.count < max(2, letters.count / 6), !scene.visibleHomes.isEmpty else { return }
        for kind in catalogue.shuffled(using: &random) {
            guard let activity = kind.begin(free: free, letters: letters, scene: scene, random: &random) else { continue }
            for id in activity.cast {
                if letters[id].mode == .inside {
                    // Out of the book it comes.
                    letters[id].position = scene.door(of: letters[id])
                    letters[id].velocity = .zero
                    letters[id].appear = 0
                    letters[id].mode = .out
                }
                letters[id].busy = true
                letters[id].idle = 0
            }
            activities.append(activity)
            return
        }
    }

    mutating func release(_ id: Int) {
        letters[id].busy = false
        letters[id].marked = false
        letters[id].dozing = false
        letters[id].tiltGoal = 0
        letters[id].scaleGoal = 1
        letters[id].lift = 0
        letters[id].goal = nil
        letters[id].idle = 0
    }

    mutating func goHome(_ id: Int, fast: Bool) {
        release(id)
        letters[id].mode = .returning
        letters[id].speed = (fast ? 24 : 3.5) * scene.unit
    }

    mutating func stepPuffs(_ dt: Double) {
        for i in puffs.indices {
            puffs[i].age += dt
            puffs[i].position += puffs[i].velocity * dt
            puffs[i].velocity *= exp(-4 * dt)
        }
        puffs.removeAll { $0.age >= $0.life }
    }

    /// Steering: each letter heads for its goal, slowing as it arrives, and keeps a little apart from the others.
    mutating func move(_ dt: Double) {
        let u = scene.unit
        let crowd = letters.indices.filter { letters[$0].mode == .out }
        for i in letters.indices {
            switch letters[i].mode {
            case .inside:
                letters[i].position = scene.door(of: letters[i])
                continue
            case .gone:
                continue
            case .out, .returning:
                break
            }
            let returning = letters[i].mode == .returning
            if returning { letters[i].goal = scene.door(of: letters[i]) }
            let speed = letters[i].speed
            var desired = Vec.zero
            if let goal = letters[i].goal {
                let d = goal - letters[i].position
                desired = d.direction * speed * min(1, d.length / (1.5 * u))
            }
            if !returning {
                var push = Vec.zero
                for j in crowd where j != i {
                    let away = letters[i].position - letters[j].position
                    let distance = away.length
                    if distance < 0.75 * u { push += away.direction * (0.75 * u - distance) / (0.75 * u) }
                }
                desired += push * 3 * u
            }
            let agility: Double = returning ? 12 : 6
            var velocity = letters[i].velocity + (desired - letters[i].velocity) * min(1, agility * dt)
            velocity = velocity.limited(max(speed, u) * 1.3)
            letters[i].velocity = velocity
            letters[i].position += velocity * dt
            if !returning { letters[i].position = scene.keepIn(letters[i].position) }
            let lean = min(max(velocity.x / (12 * u), -0.3), 0.3)
            letters[i].tilt += (letters[i].tiltGoal + lean - letters[i].tilt) * min(1, 8 * dt)
            letters[i].scale += (letters[i].scaleGoal - letters[i].scale) * min(1, 6 * dt)
            if returning {
                if (letters[i].position - scene.door(of: letters[i])).length < 0.5 * u {
                    letters[i].appear -= dt * 5
                    if letters[i].appear <= 0 {
                        letters[i].appear = 0
                        letters[i].mode = .inside
                        letters[i].velocity = .zero
                        letters[i].tilt = 0
                        letters[i].scale = 1
                    }
                }
            } else {
                letters[i].appear = min(1, letters[i].appear + dt * 3)
            }
        }
    }
}
