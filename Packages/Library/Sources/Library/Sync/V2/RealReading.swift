import Foundation

// The reading rule of "Continue from another device": a place becomes real, and goes to the other devices as a
// place to continue from, only after real reading here. A glance, a stray turn in a pocket or minutes listened
// past the sleep timer stay in the tentative position `u`.

/// The thresholds of the reading rule. One synced group, so every device decides alike; the later change wins.
public struct ContinueRule: Codable, Sendable, Hashable {
    /// T: counted seconds of reading before a session's place is real.
    public var readingTime: Double = 90
    /// A: advance in standard pages (1800 characters, or 2 counted screens each).
    public var advance: Double = 1
    /// G: a pause or lock shorter than this carries the session on.
    public var sessionGap: Double = 30 * 60
    /// PD: seconds a page stays on screen before it counts (image pages half of it).
    public var pageDwell: Double = 4
    /// D: the least distance, in standard pages, between two places worth asking about.
    public var distance: Double = 1
    /// B: going back behind this device's real place needs B times the reading time and advance.
    public var backward: Double = 3
    /// SM: when the sleep timer ends the voice, the real place is the last touch plus at most this much speech.
    public var sleepMargin: Double = 5 * 60
    /// When it was last changed here (seconds since 1970); nil while never changed, so the value is not sent.
    public var since: Double?

    /// Characters in a standard page.
    public static let standardPage = 1800.0

    public static let readingTimeRange: ClosedRange<Double> = 30...300
    public static let advanceRange: ClosedRange<Double> = 0.5...5
    public static let sessionGapRange: ClosedRange<Double> = 120...7200
    public static let pageDwellRange: ClosedRange<Double> = 0...15
    public static let distanceRange: ClosedRange<Double> = 0.5...10
    public static let backwardRange: ClosedRange<Double> = 1...10
    public static let sleepMarginRange: ClosedRange<Double> = 0...1800

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case readingTime, advance, sessionGap, pageDwell, distance, backward, sleepMargin, since
    }

    // A field a newer build adds, or one that cannot be read, leaves only that field at its default.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value(_ key: CodingKeys, _ fallback: Double, _ range: ClosedRange<Double>) -> Double {
            guard let v = try? c.decodeIfPresent(Double.self, forKey: key), v.isFinite else { return fallback }
            return min(max(v, range.lowerBound), range.upperBound)
        }
        let d = ContinueRule()
        readingTime = value(.readingTime, d.readingTime, Self.readingTimeRange)
        advance = value(.advance, d.advance, Self.advanceRange)
        sessionGap = value(.sessionGap, d.sessionGap, Self.sessionGapRange)
        pageDwell = value(.pageDwell, d.pageDwell, Self.pageDwellRange)
        distance = value(.distance, d.distance, Self.distanceRange)
        backward = value(.backward, d.backward, Self.backwardRange)
        sleepMargin = value(.sleepMargin, d.sleepMargin, Self.sleepMarginRange)
        since = try? c.decodeIfPresent(Double.self, forKey: .since)
    }

    /// The same thresholds, whenever they were changed.
    public func sameRule(as other: ContinueRule) -> Bool {
        var a = self, b = other
        a.since = nil
        b.since = nil
        return a == b
    }
}

/// One book's reading on this device by the reading rule: the session under way and the device's real place.
public struct RealReading: Sendable, Hashable {
    /// A place shown, since when, and how.
    public struct Spot: Sendable, Hashable {
        public var pos: FilePos
        public var at: Date
        /// The voice was reading it: its time counts whatever the dwell.
        public var voice: Bool
        /// A page that is mostly a picture (a book of pages: PDF, comics): half the dwell counts it, and the page
        /// counts as a standard page of advance.
        public var image: Bool
        /// Its stay already counted when reading stopped (`settle`): its advance counts when it is left, whatever
        /// the dwell since.
        public var settled: Bool

        public init(pos: FilePos, at: Date, voice: Bool = false, image: Bool = false, settled: Bool = false) {
            self.pos = pos
            self.at = at
            self.voice = voice
            self.image = image
            self.settled = settled
        }
    }

    /// When the session began.
    public var start: Date
    /// The place on screen now and since when.
    public var shown: Spot?
    /// The last reader move, page or voice.
    public var activity: Date
    /// Counted seconds and advance since the session began (or since it went back behind the real place).
    public var counted: Double = 0
    public var chars: Double = 0
    public var screens: Int = 0
    /// 1, or the backward factor while the session reads behind this device's real place.
    public var factor: Double = 1
    /// The session began with a jump: its place is published as one once it is real.
    public var jumped = false
    /// The real place this session reached; nil until it passes.
    public var real: FilePos?
    /// This device's last real place of the book, across sessions: the reference of the backward bar.
    public var own: FilePos?
    /// The latest explicit acceptance of another device's place on this device.
    var acceptedAt: Date?

    func supersedes(_ stop: RealReading) -> Bool {
        guard let acceptedAt else { return false }
        return acceptedAt >= stop.activity && acceptedAt > (stop.acceptedAt ?? .distantPast)
    }
    /// When the voice was last started or touched, and the places it read since, for the sleep-timer margin.
    public var touched: Date?
    public var trail: [Spot] = []

    /// How many voice places the trail keeps.
    static let trailLength = 400

    public init(start: Date, own: FilePos? = nil) {
        self.start = start
        self.activity = start
        self.own = own
    }

    /// Whether the session's place is real now.
    public var passed: Bool { real != nil }

    /// A new session: at opening after a long pause, after taking another device's place, after a jump.
    public mutating func restart(at now: Date, jump: Bool = false) {
        start = now
        activity = now
        shown = nil
        counted = 0
        chars = 0
        screens = 0
        factor = 1
        jumped = jump
        real = nil
        touched = nil
        trail = []
    }

    /// The book opened or the app came back. The session carries on when the pause was shorter than G, the place
    /// on screen is where it stopped and no other device reached a newer real place meanwhile; otherwise a new
    /// one begins. The pause itself never counts.
    public mutating func resume(at now: Date, place: FilePos?, othersNewer: Bool, rule: ContinueRule) {
        let samePlace = place.map { p in shown.map { $0.pos.sameSpot(p) } ?? false } ?? false
        if now.timeIntervalSince(activity) >= rule.sessionGap || othersNewer || !samePlace {
            restart(at: now)
        } else if var spot = shown {
            spot.at = now
            shown = spot
        }
    }

    /// A jump (contents, search, a bookmark, another device's place chosen): a new session from the target. One
    /// behind this device's real place by more than 1% needs the backward factor.
    public mutating func jump(to pos: FilePos, at now: Date, rule: ContinueRule) {
        restart(at: now, jump: true)
        if let own, pos.bf < own.bf - 0.01 { factor = rule.backward }
        shown = Spot(pos: pos, at: now)
    }

    /// The voice was started or touched at a place: the sleep-timer margin counts from here.
    public mutating func voiceTouched(at now: Date) {
        touched = now
        trail = []
    }

    /// A place on screen (a page turned, a scroll that settled, a place the voice reached). The page left counts
    /// when it stayed long enough, or when the voice read it.
    public mutating func note(_ pos: FilePos, at now: Date, voice: Bool = false, image: Bool = false, spokenWord: Bool = false, rule: ContinueRule,
                              clock: (Date) -> String) {
        if now.timeIntervalSince(activity) >= rule.sessionGap { restart(at: now) }
        if let left = shown {
            let dwell = max(0, now.timeIntervalSince(left.at))
            let needed = left.image ? rule.pageDwell / 2 : rule.pageDwell
            let moved = !left.pos.sameSpot(pos)
            // The same place told again (a save on leaving, a layout, a scroll that stays within the screen) is one
            // stay on the page: it counts whole when the page is left, so pieces of it are never lost.
            if !moved, left.voice == voice, !left.voice {
                activity = now
                return
            }
            if left.voice || dwell >= needed || left.settled {
                counted += dwell
                // A book of pages (PDF, comics) counts each page of the book as a standard page.
                // A word callback within the same chapter contributes its characters. It is not another screen.
                if moved, !spokenWord || left.pos.c != pos.c || left.pos.f != pos.f { screens += left.image ? 2 : 1 }
                if left.pos.f == pos.f, left.pos.c == pos.c, let a = left.pos.ci, let b = pos.ci, b > a { chars += Double(b - a) }
                if passed || passes(rule) {
                    var place = left.pos.plain
                    place.rs = Int(counted.rounded())
                    place.rt = clock(left.at)
                    place.ss = clock(start)
                    real = place
                    own = place
                }
            }
        }
        // Behind the real place by more than 1%: a look back to check a name passes only at B times the reading.
        if factor == 1, let own, pos.bf < own.bf - 0.01 {
            factor = rule.backward
            counted = 0
            chars = 0
            screens = 0
            real = nil
        }
        shown = Spot(pos: pos, at: now, voice: voice, image: image)
        activity = now
        if voice {
            trail.append(shown!)
            if trail.count > Self.trailLength {
                // Keep the last place before the sleep margin even after hours of word callbacks.
                let keepFirst = touched.map {
                    let cutoff = $0.addingTimeInterval(rule.sleepMargin)
                    return trail[0].at <= cutoff && trail[1].at > cutoff
                } ?? false
                trail.remove(at: keepFirst ? 1 : 0)
            }
        }
    }

    /// Reading stopped (the book closed, the app left, the screen locked): the page on screen counts as if it were
    /// left now, when it stayed long enough or the voice read it, so a session's last page is never lost. Its stay
    /// starts over, so it is never counted twice; its advance counts when the page is left, however soon.
    public mutating func settle(at now: Date, rule: ContinueRule, confirmedVoice: Bool = false, clock: (Date) -> String) {
        guard let left = shown, now.timeIntervalSince(activity) < rule.sessionGap else { return }
        let dwell = max(0, now.timeIntervalSince(left.at))
        let needed = left.image ? rule.pageDwell / 2 : rule.pageDwell
        guard left.voice || dwell >= needed else { return }
        counted += dwell
        if passed || passes(rule) || (confirmedVoice && left.voice) {
            confirm(left.pos, at: left.at, clock: clock)
        }
        shown?.at = now
        shown?.settled = true
    }

    mutating func confirm(_ final: FilePos, at date: Date, clock: (Date) -> String) {
        var place = final.plain
        place.rs = Int(counted.rounded())
        place.rt = clock(date)
        place.ss = clock(start)
        real = place
        own = place
    }

    /// Whether the counted reading reaches T and A (each times the factor).
    func passes(_ rule: ContinueRule) -> Bool {
        let time = rule.readingTime * factor
        let pages = rule.advance * factor
        return counted >= time && (chars >= pages * ContinueRule.standardPage || Double(screens) >= (2 * pages).rounded(.up))
    }

    /// The sleep timer ended the voice: the real place is the place at the last touch plus at most SM of speech;
    /// what was read after it is an unreal place ("listened, possibly asleep").
    public mutating func sleepEnded(rule: ContinueRule) {
        guard let touched, let real else { return }
        let cutoff = touched.addingTimeInterval(rule.sleepMargin)
        guard let realAt = real.rt.flatMap(HLC.init(text:)).map({ Date(timeIntervalSince1970: Double($0.ms) / 1000) }),
              realAt > cutoff else { return }
        guard let last = trail.last(where: { $0.at <= cutoff }) else { return }
        var place = last.pos.plain
        place.rs = real.rs
        place.rt = HLC.text(of: last.at)
        place.ss = real.ss
        self.real = place
        own = place
    }

    // MARK: Stored in the engine's memory

    public var json: JSONValue {
        var o: [String: JSONValue] = ["start": .date(start), "activity": .date(activity), "counted": .double(counted),
                                      "chars": .double(chars), "screens": .int(Int64(screens)), "factor": .double(factor),
                                      "jumped": .bool(jumped)]
        if let shown, let pos = shown.pos.jsonOrNil {
            var spot: [String: JSONValue] = ["pos": pos, "at": .date(shown.at), "voice": .bool(shown.voice), "image": .bool(shown.image)]
            if shown.settled { spot["settled"] = .bool(true) }
            o["shown"] = .object(spot)
        }
        if let real, let value = real.jsonOrNil { o["real"] = value }
        if let own, let value = own.jsonOrNil { o["own"] = value }
        if let acceptedAt { o["accepted"] = .date(acceptedAt) }
        if let touched { o["touched"] = .date(touched) }
        return .object(o)
    }

    public init?(json: JSONValue) {
        guard case .object(let o) = json, let start = Self.date(o["start"]), let activity = Self.date(o["activity"]) else { return nil }
        self.init(start: start)
        self.activity = activity
        counted = o["counted"]?.double ?? 0
        chars = o["chars"]?.double ?? 0
        screens = Int(o["screens"]?.int ?? 0)
        factor = o["factor"]?.double ?? 1
        jumped = o["jumped"]?.bool ?? false
        if case .object(let s)? = o["shown"], let posValue = s["pos"], let pos = FilePos(json: posValue), let at = Self.date(s["at"]) {
            shown = Spot(pos: pos, at: at, voice: s["voice"]?.bool ?? false, image: s["image"]?.bool ?? false,
                         settled: s["settled"]?.bool ?? false)
        }
        real = o["real"].flatMap(FilePos.init(json:))
        own = o["own"].flatMap(FilePos.init(json:))
        acceptedAt = Self.date(o["accepted"])
        touched = Self.date(o["touched"])
    }

    private static func date(_ value: JSONValue?) -> Date? {
        guard case .int(let ms)? = value else { return nil }
        return Date(timeIntervalSince1970: Double(ms) / 1000)
    }
}

extension HLC {
    /// The clock text of a moment, for `FilePos.rt` and `ss`.
    static func text(of date: Date) -> String {
        HLC(ms: UInt64(max(0, (date.timeIntervalSince1970 * 1000).rounded())), counter: 0).text
    }
}
