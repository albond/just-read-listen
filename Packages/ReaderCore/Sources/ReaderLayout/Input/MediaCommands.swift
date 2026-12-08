/// A command from the media keys of a keyboard, a headset's buttons, the Touch Bar or Now Playing.
public enum MediaCommand: String, CaseIterable, Sendable {
    case play, pause, togglePlayPause, nextTrack, previousTrack
}

/// What reading aloud is doing.
public enum NarratorState: Sendable, Equatable {
    /// Not reading.
    case idle
    case playing
    case paused
}

/// How far Next and Previous go.
public enum MediaSkip: String, CaseIterable, Codable, Sendable {
    case sentence, paragraph
}

/// What a media command asks of the reader's voice.
public enum MediaAction: Equatable, Sendable {
    /// Start reading aloud from the place on screen, with the voice as it is set now.
    case startHere
    case pause
    case resume
    case skip(direction: Int, by: MediaSkip)
    case nothing
}

/// The voice of a reader, as the media commands reach it. The app's narrator is one; tests use a fake.
@MainActor public protocol MediaControllable: AnyObject {
    var mediaState: NarratorState { get }
    func startHere()
    func pause()
    func resume()
    func skip(_ direction: Int, by: MediaSkip)
}

/// The rules of the media keys: Play starts reading from the place on screen when nothing is read, and goes on
/// when the voice is paused; Pause pauses; Next and Previous step by a sentence or a paragraph, as chosen.
public enum MediaCommandRouter {
    public static func action(for command: MediaCommand, state: NarratorState, skip: MediaSkip) -> MediaAction {
        switch (command, state) {
        case (.play, .idle), (.togglePlayPause, .idle): .startHere
        case (.play, .paused), (.togglePlayPause, .paused): .resume
        case (.pause, .playing), (.togglePlayPause, .playing): .pause
        case (.nextTrack, .playing), (.nextTrack, .paused): .skip(direction: 1, by: skip)
        case (.previousTrack, .playing), (.previousTrack, .paused): .skip(direction: -1, by: skip)
        default: .nothing
        }
    }

    /// Carries out a command on a reader's voice and says what was done.
    @MainActor @discardableResult
    public static func send(_ command: MediaCommand, to target: MediaControllable, skip: MediaSkip) -> MediaAction {
        let action = action(for: command, state: target.mediaState, skip: skip)
        switch action {
        case .startHere: target.startHere()
        case .pause: target.pause()
        case .resume: target.resume()
        case let .skip(direction, unit): target.skip(direction, by: unit)
        case .nothing: break
        }
        return action
    }
}

/// The places a reader jumped from (the contents, a find, a bookmark, the scroll bar, a link), to go back and
/// forward through, as a browser does. A jump made from the middle of the list forgets the places ahead.
public struct JumpHistory<Place: Equatable & Sendable>: Sendable {
    public private(set) var back: [Place] = []
    public private(set) var forward: [Place] = []
    public let limit: Int

    public init(limit: Int = 50) {
        self.limit = max(limit, 1)
    }

    public var canGoBack: Bool { !back.isEmpty }
    public var canGoForward: Bool { !forward.isEmpty }

    /// The reader jumps away from `place`.
    public mutating func record(leaving place: Place) {
        if back.last != place { back.append(place) }
        if back.count > limit { back.removeFirst(back.count - limit) }
        forward.removeAll()
    }

    /// The place to go back to from `current`, which can then be gone forward to.
    public mutating func goBack(from current: Place) -> Place? {
        guard let target = back.popLast() else { return nil }
        if forward.last != current { forward.append(current) }
        return target
    }

    /// The place to go forward to from `current`, which can then be gone back to.
    public mutating func goForward(from current: Place) -> Place? {
        guard let target = forward.popLast() else { return nil }
        if back.last != current { back.append(current) }
        return target
    }

    public mutating func clear() {
        back.removeAll()
        forward.removeAll()
    }
}
