/// How much of the reader's own moving of the text is let through while the book is read aloud.
public enum ListenHold: Equatable, Sendable {
    /// Nothing holds the text: every move works.
    case free
    /// The voice is reading and holds the text: only the voice moves it. Swipes, scrolls, wheels, turning taps and
    /// the steps through the text do nothing; a tap on a sentence reads from there.
    case voice
    /// The lock is closed: the page ignores every touch, and of the commands only those of the voice work.
    case locked

    /// `holdsText` is the reader's choice that the voice holds the text while it reads; a pause lets go of it,
    /// a closed lock does not.
    public init(locked: Bool, holdsText: Bool, speaking: Bool, paused: Bool) {
        if locked {
            self = .locked
        } else if holdsText, speaking, !paused {
            self = .voice
        } else {
            self = .free
        }
    }

    /// The text moves only with the voice.
    public var holdsText: Bool { self != .free }

    /// Whether a key or menu command may run. With `fullScreenWorks` (the Mac, where full screen is the
    /// window's) full screen also works behind a closed lock.
    public func allows(_ command: KeyCommand, fullScreenWorks: Bool) -> Bool {
        switch self {
        case .free:
            true
        case .voice:
            command.step == nil
        case .locked:
            switch command {
            case .listen, .nextSentence, .previousSentence: true
            case .fullScreen: fullScreenWorks
            default: false
            }
        }
    }
}

/// What a tap on the text does while the voice holds it. The zone that shows the controls wins over the sentence
/// under the finger: otherwise nearly every tap in the middle of the text lands on a sentence and only moves the
/// voice, and the controls Listen put away could not be brought back while it reads. A tap on a sentence elsewhere
/// reads from there; a turning zone off the text does nothing, since only the voice moves the text.
public enum VoiceTap: Equatable, Sendable {
    /// The controls come up (on the Mac a second click puts them away).
    case controls
    /// The voice reads from the sentence under the finger.
    case readFrom
    /// The zone's own action that is neither a turn nor the controls (the contents, a bookmark).
    case zone
    /// Nothing: a turning zone off the text.
    case nothing

    public init(zoneShowsControls: Bool, zoneTurns: Bool, onSentence: Bool) {
        if zoneShowsControls {
            self = .controls
        } else if onSentence {
            self = .readFrom
        } else if zoneTurns {
            self = .nothing
        } else {
            self = .zone
        }
    }
}
