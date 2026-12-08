import Foundation

/// One thing a few letters do together between the covers. Each activity is its own small type; a new one is
/// added by writing the type and listing it in `ShelfActivities.all`.
public protocol ShelfActivity {
    /// The activity's name, for tests and for looking at it in the debugger.
    static var name: String { get }

    /// A new run with letters picked from `free` (ids of letters with nothing to do, in or out of their books),
    /// or nil when the shelf cannot host it now (too few letters, no cover in sight).
    static func begin(free: [Int], letters: [ShelfLetter], scene: ShelfScene, random: inout ShelfRandom) -> Self?

    /// The letters it took.
    var cast: [Int] { get }

    /// Moves the activity on by `dt` seconds: sets the goals, speeds and poses of its cast. False once it is over;
    /// the world then frees the cast.
    mutating func step(_ letters: inout [ShelfLetter], scene: ShelfScene, dt: Double, random: inout ShelfRandom) -> Bool
}

/// Every activity the letters pick from at random.
public enum ShelfActivities {
    public static var all: [any ShelfActivity.Type] {
        [Wander.self, GatherWord.self, Queue.self, Tag.self, SitOnEdge.self, Climb.self, Doze.self]
    }
}

private func pick(_ free: [Int], _ range: ClosedRange<Int>, _ random: inout ShelfRandom) -> [Int]? {
    guard free.count >= range.lowerBound else { return nil }
    let count = min(free.count, random.count(range))
    return Array(free.shuffled(using: &random).prefix(count))
}

private func arrived(_ letter: ShelfLetter, _ scene: ShelfScene, within: Double = 0.4) -> Bool {
    guard let goal = letter.goal else { return true }
    return (letter.position - goal).length < scene.unit * within
}

// MARK: Wandering

/// A few letters drift along a slowly turning field, like leaves on water.
public struct Wander: ShelfActivity {
    public static let name = "wander"
    public let cast: [Int]
    var left: Double

    public static func begin(free: [Int], letters: [ShelfLetter], scene: ShelfScene, random: inout ShelfRandom) -> Self? {
        guard let cast = pick(free, 1...5, &random) else { return nil }
        return Self(cast: cast, left: random.number(4...8))
    }

    public mutating func step(_ letters: inout [ShelfLetter], scene: ShelfScene, dt: Double, random: inout ShelfRandom) -> Bool {
        left -= dt
        for id in cast {
            let p = letters[id].position
            letters[id].goal = scene.keepIn(p + scene.flow(at: p) * 2 * scene.unit)
            letters[id].speed = 2.2 * scene.unit
        }
        return left > 0
    }
}

// MARK: Gathering into a word

/// The letters of one book run to an open spot, stand in a row and spell their word, then do a little wave.
public struct GatherWord: ShelfActivity {
    public static let name = "word"
    public let cast: [Int]
    let spot: Vec
    var gathered = false
    var hold: Double
    var age: Double = 0

    public static func begin(free: [Int], letters: [ShelfLetter], scene: ShelfScene, random: inout ShelfRandom) -> Self? {
        let freeSet = Set(free)
        let visible = Set(scene.visibleHomes)
        let words = Dictionary(grouping: letters, by: \.home)
            .filter { home, members in visible.contains(home) && members.count >= 3 && members.allSatisfy { freeSet.contains($0.id) } }
        guard let (_, members) = words.randomElement(using: &random) else { return nil }
        let width = Double(members.count) * 0.8 * scene.unit
        guard width + 2 * scene.unit < Double(scene.bounds.width) else { return nil }
        let spot = scene.spot(&random, margin: max(width / 2 + scene.unit, 2 * scene.unit))
        return Self(cast: members.map(\.id).sorted(), spot: spot, hold: random.number(2.5...3.5))
    }

    /// Where the `index`th letter of the word stands.
    func place(_ index: Int, _ scene: ShelfScene) -> Vec {
        spot + Vec((Double(index) - Double(cast.count - 1) / 2) * 0.8 * scene.unit, 0)
    }

    public mutating func step(_ letters: inout [ShelfLetter], scene: ShelfScene, dt: Double, random: inout ShelfRandom) -> Bool {
        age += dt
        for (index, id) in cast.enumerated() {
            letters[id].goal = place(index, scene)
            letters[id].speed = 5 * scene.unit
            letters[id].lift = gathered ? abs(sin(scene.time * 5 - Double(index) * 0.6)) * 0.3 : 0
        }
        if !gathered, cast.allSatisfy({ arrived(letters[$0], scene, within: 0.3) }) { gathered = true }
        if gathered { hold -= dt }
        return hold > 0 && age < 14
    }
}

// MARK: Queueing to another cover

/// A line forms at the foot of someone else's cover; one by one they pop inside for a look and come out the other side.
public struct Queue: ShelfActivity {
    public static let name = "queue"
    public let cast: [Int]
    let target: Int
    var line: [Int]
    var visitor: Int?
    var visit: Double = 0
    var wait: Double = 0.6
    var age: Double = 0

    public static func begin(free: [Int], letters: [ShelfLetter], scene: ShelfScene, random: inout ShelfRandom) -> Self? {
        guard let cast = pick(free, 3...6, &random) else { return nil }
        let own = Set(cast.map { letters[$0].home })
        guard let target = scene.visibleHomes.filter({ !own.contains($0) }).randomElement(using: &random) else { return nil }
        return Self(cast: cast, target: target, line: cast)
    }

    public mutating func step(_ letters: inout [ShelfLetter], scene: ShelfScene, dt: Double, random: inout ShelfRandom) -> Bool {
        age += dt
        let rect = scene.homes[target]
        let u = scene.unit
        let front = Vec(Double(rect.midX), Double(rect.maxY) - 0.55 * u)
        for (k, id) in line.enumerated() {
            letters[id].goal = front - Vec(Double(k + (visitor == nil ? 0 : 1)) * 0.85 * u, 0)
            letters[id].speed = 4 * u
            letters[id].tiltGoal = 0
        }
        if let id = visitor {
            visit += dt
            switch visit {
            case ..<0.5:
                letters[id].goal = rect.at(0.5, 0.75)
                letters[id].speed = 3 * u
            case ..<1.6:
                letters[id].scaleGoal = 0
            default:
                // Out the other side, a little surprised.
                letters[id].scaleGoal = 1
                letters[id].goal = Vec(Double(rect.maxX) + 0.6 * u, Double(rect.maxY) - 0.55 * u)
                letters[id].lift = 0.4
                visitor = nil
                wait = 0.5
            }
        } else if let first = line.first {
            if arrived(letters[first], scene) { wait -= dt }
            if wait <= 0 {
                visitor = line.removeFirst()
                visit = 0
            }
        } else {
            wait -= dt
        }
        for id in cast where !line.contains(id) && id != visitor { letters[id].lift = max(0, letters[id].lift - dt) }
        return (visitor != nil || !line.isEmpty || wait > 0) && age < 25
    }
}

// MARK: Tag

/// One letter is "it" and chases the nearest; the rest scatter. Whoever is caught is "it" next.
public struct Tag: ShelfActivity {
    public static let name = "tag"
    public let cast: [Int]
    var it: Int
    var left: Double
    var cooldown: Double = 0.8

    public static func begin(free: [Int], letters: [ShelfLetter], scene: ShelfScene, random: inout ShelfRandom) -> Self? {
        guard let cast = pick(free, 3...6, &random) else { return nil }
        return Self(cast: cast, it: cast[0], left: random.number(6...9))
    }

    public mutating func step(_ letters: inout [ShelfLetter], scene: ShelfScene, dt: Double, random: inout ShelfRandom) -> Bool {
        left -= dt
        cooldown -= dt
        let u = scene.unit
        let chaser = letters[it].position
        let others = cast.filter { $0 != it }
        let nearest = others.min { (letters[$0].position - chaser).length < (letters[$1].position - chaser).length }
        for id in others {
            let p = letters[id].position
            let away = p - chaser
            letters[id].marked = false
            if away.length < 5 * u {
                letters[id].goal = scene.keepIn(p + away.direction * 3 * u + scene.flow(at: p) * u)
                letters[id].speed = 5.5 * u
            } else {
                letters[id].goal = scene.keepIn(p + scene.flow(at: p) * 1.5 * u)
                letters[id].speed = 2 * u
            }
        }
        letters[it].marked = true
        letters[it].lift = 0
        if let nearest {
            letters[it].goal = letters[nearest].position
            letters[it].speed = 6 * u
            if cooldown <= 0, (letters[nearest].position - chaser).length < 0.7 * u {
                letters[it].marked = false
                it = nearest
                cooldown = 1
                letters[it].lift = 0.5
            }
        }
        if left <= 0 { for id in cast { letters[id].marked = false } }
        return left > 0
    }
}

// MARK: Sitting on a cover's edge

/// A few letters climb onto the top of a cover and sit along it, swinging their legs.
public struct SitOnEdge: ShelfActivity {
    public static let name = "sit"
    public let cast: [Int]
    let home: Int
    var sat = false
    var left: Double
    var age: Double = 0

    public static func begin(free: [Int], letters: [ShelfLetter], scene: ShelfScene, random: inout ShelfRandom) -> Self? {
        let homes = scene.visibleHomes.filter { Double(scene.homes[$0].minY) > Double(scene.bounds.minY) + scene.unit }
        guard let home = homes.randomElement(using: &random) else { return nil }
        let room = max(1, Int(Double(scene.homes[home].width) / (0.8 * scene.unit)) - 1)
        guard let cast = pick(free, 2...min(5, max(2, room)), &random) else { return nil }
        return Self(cast: cast, home: home, left: random.number(6...10))
    }

    public mutating func step(_ letters: inout [ShelfLetter], scene: ShelfScene, dt: Double, random: inout ShelfRandom) -> Bool {
        age += dt
        let rect = scene.homes[home]
        for (index, id) in cast.enumerated() {
            let fx = Double(index + 1) / Double(cast.count + 1)
            letters[id].goal = Vec(rect.at(fx, 0).x, Double(rect.minY) - 0.45 * scene.unit)
            letters[id].speed = 4 * scene.unit
            letters[id].tiltGoal = sat ? sin(scene.time * 2 + Double(index)) * 0.15 : 0
        }
        if !sat, cast.allSatisfy({ arrived(letters[$0], scene) }) { sat = true }
        if sat { left -= dt }
        return left > 0 && age < 16
    }
}

// MARK: Climbing

/// Up the side of a cover, a look around from the top corner, and a jump back down.
public struct Climb: ShelfActivity {
    enum Stage { case approach, climbing, top, jump, done }
    public static let name = "climb"
    public let cast: [Int]
    let home: Int
    let left: Bool
    var stages: [Stage]
    var heights: [Double]
    var clocks: [Double]

    public static func begin(free: [Int], letters: [ShelfLetter], scene: ShelfScene, random: inout ShelfRandom) -> Self? {
        guard let home = scene.visibleHomes.randomElement(using: &random),
              let cast = pick(free, 1...3, &random) else { return nil }
        return Self(cast: cast, home: home, left: random.chance(0.5),
                    stages: cast.map { _ in .approach }, heights: cast.map { _ in 0 }, clocks: cast.map { _ in 0 })
    }

    public mutating func step(_ letters: inout [ShelfLetter], scene: ShelfScene, dt: Double, random: inout ShelfRandom) -> Bool {
        let rect = scene.homes[home]
        let u = scene.unit
        let outward: Double = left ? -1 : 1
        let edge = (left ? Double(rect.minX) : Double(rect.maxX)) + outward * 0.4 * u
        let bottom = Double(rect.maxY) - 0.5 * u
        let top = Double(rect.minY) - 0.45 * u
        for (index, id) in cast.enumerated() {
            clocks[index] += dt
            switch stages[index] {
            case .approach:
                // The second climber starts a step behind the first.
                letters[id].goal = Vec(edge + outward * Double(index) * 0.2 * u, bottom)
                letters[id].speed = 4 * u
                if arrived(letters[id], scene), clocks[index] > Double(index) * 0.8 {
                    stages[index] = .climbing
                }
            case .climbing:
                heights[index] += dt * 1.4 * u
                letters[id].goal = Vec(edge, bottom - heights[index])
                letters[id].speed = 2.5 * u
                letters[id].tiltGoal = -outward * 0.35
                if bottom - heights[index] <= top {
                    stages[index] = .top
                    clocks[index] = 0
                }
            case .top:
                letters[id].goal = Vec(edge - outward * 0.8 * u, top)
                letters[id].speed = 2 * u
                letters[id].tiltGoal = sin(clocks[index] * 4) * 0.2
                if clocks[index] > 1.5 {
                    stages[index] = .jump
                    clocks[index] = 0
                }
            case .jump:
                let t = min(1, clocks[index] / 0.7)
                letters[id].goal = Vec(edge + outward * 1.5 * u, bottom)
                letters[id].speed = 9 * u
                letters[id].tiltGoal = outward * t * .pi * 2
                letters[id].lift = sin(t * .pi) * 1.2
                if t >= 1 {
                    stages[index] = .done
                    letters[id].tiltGoal = 0
                    letters[id].lift = 0
                }
            case .done:
                break
            }
        }
        return stages.contains { $0 != .done } && clocks.allSatisfy { $0 < 20 }
    }
}

// MARK: Dozing

/// A letter or two walk to a quiet spot under a cover, lie down and snore little z's.
public struct Doze: ShelfActivity {
    public static let name = "doze"
    public let cast: [Int]
    let spot: Vec
    let side: Double
    var asleep = false
    var left: Double
    var age: Double = 0

    public static func begin(free: [Int], letters: [ShelfLetter], scene: ShelfScene, random: inout ShelfRandom) -> Self? {
        guard let home = scene.visibleHomes.randomElement(using: &random),
              let cast = pick(free, 1...2, &random) else { return nil }
        let rect = scene.homes[home]
        let spot = scene.keepIn(Vec(rect.at(random.number(0.2...0.8), 1).x, Double(rect.maxY) + 0.5 * scene.unit))
        return Self(cast: cast, spot: spot, side: random.chance(0.5) ? 1 : -1, left: random.number(6...12))
    }

    public mutating func step(_ letters: inout [ShelfLetter], scene: ShelfScene, dt: Double, random: inout ShelfRandom) -> Bool {
        age += dt
        for (index, id) in cast.enumerated() {
            letters[id].goal = spot + Vec(Double(index) * 1.1 * scene.unit, 0)
            letters[id].speed = 2 * scene.unit
            letters[id].dozing = asleep && left > 0.5
            letters[id].tiltGoal = asleep && left > 0.5 ? side * .pi / 2 * 0.9 : 0
            letters[id].lift = asleep && left <= 0.5 ? sin((0.5 - left) / 0.5 * .pi) * 0.5 : 0
        }
        if !asleep, cast.allSatisfy({ arrived(letters[$0], scene) }) { asleep = true }
        if asleep { left -= dt }
        return left > 0 && age < 25
    }
}
