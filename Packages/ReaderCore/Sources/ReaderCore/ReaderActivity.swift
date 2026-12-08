/// What the reader is doing by itself right now: nothing, reading aloud, or auto-scrolling. Transitions go through `next(_:)`.
public enum ReaderActivity: Hashable, Sendable {
    /// Nothing moves the text by itself.
    case idle
    /// A voice was asked to start and is getting ready (a chapter is cut into sentences, a service is asked how much
    /// it takes). `restore` is the auto-scroll speed it stopped, given back if the voice cannot start; 0 for none.
    case startingVoice(restore: Int)
    /// The voice reads, or waits paused. `locked` is the lock on the voice's strip: it belongs to the voice, stays
    /// closed through a pause, and opens when the voice stops.
    case voice(paused: Bool, locked: Bool)
    /// The text moves by itself at a speed from 1 to 9.
    case autoScroll(speed: Int)

    /// The things that can be on at once, for the rule of what runs beside what.
    public enum Kind: Hashable, Sendable, CaseIterable {
        case voice, autoScroll, listenLock

        /// Whether the two can be on together. The voice and auto-scroll both move the text, so they exclude each
        /// other; the lock only holds the page for the voice.
        public func coexists(with other: Kind) -> Bool {
            if self == other { return true }
            switch Set([self, other]) {
            case [.voice, .listenLock]: return true
            default: return false
            }
        }
    }

    /// What happened, from any source.
    public enum Event: Hashable, Sendable {
        /// Start reading aloud: from the screen, a chapter, another device's place, or again from the sentence.
        case startVoice
        /// The voice that was getting ready is reading.
        case voiceStarted
        /// The voice that was getting ready found nothing to read, or was overtaken.
        case voiceFailedToStart
        case pause
        case resume
        /// Play or Pause as one button: starts when nothing reads, pauses a reading voice, resumes a paused one.
        case toggle
        /// The reader stops the voice.
        case stop
        /// The voice stopped by itself: the book's end, the sleep timer.
        case voiceEnded
        case startAutoScroll(speed: Int)
        case stopAutoScroll
    }

    /// One step to carry out, in the order given.
    public enum Effect: Hashable, Sendable {
        case stopAutoScroll
        case stopVoice
        case openLock
        case startVoice
        case pauseVoice
        case resumeVoice
        /// The voice's player comes up: the controls, the cover and a picked highlight step aside for it.
        case showPlayer
        case startAutoScroll(speed: Int)
        /// The voice could not start: the auto-scroll it stopped goes on at its speed.
        case restoreAutoScroll(speed: Int)
    }

    /// The state an event leads to, and the steps that get there.
    public struct Step: Hashable, Sendable {
        public let state: ReaderActivity
        public let effects: [Effect]

        public init(_ state: ReaderActivity, _ effects: [Effect] = []) {
            self.state = state
            self.effects = effects
        }
    }

    /// What is on in this state.
    public var kinds: Set<Kind> {
        switch self {
        case .idle: []
        // A voice getting ready already holds the place of the voice: auto-scroll waits for it to start or fail.
        case .startingVoice: [.voice]
        case .voice(_, let locked): locked ? [.voice, .listenLock] : [.voice]
        case .autoScroll: [.autoScroll]
        }
    }

    public var isVoice: Bool {
        switch self {
        case .startingVoice, .voice: true
        default: false
        }
    }

    public func next(_ event: Event) -> Step {
        switch (self, event) {
        // A voice that reads starts again elsewhere at once; it keeps its lock and its player comes up.
        case (.voice(_, let locked), .startVoice):
            return Step(.voice(paused: false, locked: locked), [.startVoice, .showPlayer])
        // A newer start takes over one getting ready, and still owes the auto-scroll the first one stopped.
        case (.startingVoice(let restore), .startVoice):
            return Step(.startingVoice(restore: restore), [.startVoice])
        case (_, .startVoice):
            return Step(.startingVoice(restore: autoScrollSpeed), stops(entering: .voice) + [.startVoice])

        case (.startingVoice, .voiceStarted):
            return Step(.voice(paused: false, locked: false), [.showPlayer])
        case (.startingVoice(let restore), .voiceFailedToStart):
            return restore > 0 ? Step(.autoScroll(speed: restore), [.restoreAutoScroll(speed: restore)]) : Step(.idle)

        case (.voice(false, let locked), .pause), (.voice(false, let locked), .toggle):
            return Step(.voice(paused: true, locked: locked), [.pauseVoice])
        case (.voice(true, let locked), .resume), (.voice(true, let locked), .toggle):
            return Step(.voice(paused: false, locked: locked), [.resumeVoice])
        // Play with nothing read starts the voice, as the media keys do.
        case (.idle, .toggle), (.autoScroll, .toggle):
            return next(.startVoice)

        case (.startingVoice, .stop):
            return Step(.idle, [.stopVoice])
        case (.voice(_, let locked), .stop):
            return Step(.idle, locked ? [.stopVoice, .openLock] : [.stopVoice])
        case (.voice(_, let locked), .voiceEnded):
            return Step(.idle, locked ? [.openLock] : [])

        case (_, .startAutoScroll(let speed)):
            return Step(.autoScroll(speed: speed), stops(entering: .autoScroll) + [.startAutoScroll(speed: speed)])
        case (.autoScroll, .stopAutoScroll):
            return Step(.idle, [.stopAutoScroll])

        default:
            return Step(self)
        }
    }

    /// Whether `event` turns on the voice or auto-scroll in this state.
    public func starts(_ event: Event) -> Bool {
        next(event).effects.contains { effect in
            switch effect {
            case .startVoice, .startAutoScroll: true
            default: false
            }
        }
    }

    /// A device moves the text of one book at a time. When `event` starts the voice or auto-scroll of another
    /// book's reader, whose state is `starter`, this reader gives way first with the event returned: its voice,
    /// reading, paused or getting ready, stops, and so does its auto-scroll. Nil when there is nothing to give up.
    public func yielding(to event: Event, from starter: ReaderActivity) -> Event? {
        guard starter.starts(event) else { return nil }
        switch self {
        case .idle: return nil
        case .startingVoice, .voice: return .stop
        case .autoScroll: return .stopAutoScroll
        }
    }

    private var autoScrollSpeed: Int {
        if case .autoScroll(let speed) = self { speed } else { 0 }
    }

    /// The steps that turn off whatever is on and cannot run beside `kind`, in a fixed order: the voice before its lock.
    private func stops(entering kind: Kind) -> [Effect] {
        let on = kinds
        var effects: [Effect] = []
        for other in [Kind.autoScroll, .voice, .listenLock] where on.contains(other) && !other.coexists(with: kind) {
            switch other {
            case .autoScroll: effects.append(.stopAutoScroll)
            case .voice: effects.append(.stopVoice)
            case .listenLock: effects.append(.openLock)
            }
        }
        return effects
    }
}
