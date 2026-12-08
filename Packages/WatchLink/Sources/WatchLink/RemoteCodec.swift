import Foundation

/// Puts states and commands into the property lists WatchConnectivity carries, and takes them out again.
/// Each payload is JSON under one key with a format number, so a newer phone and an older watch never misread
/// each other: a payload of another format is ignored.
public enum RemoteCodec {
    public static let version = 1
    static let versionKey = "v"
    static let stateKey = "state"
    static let commandKey = "command"

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    public static func payload(_ state: RemoteState) -> [String: Any] {
        guard let data = try? encoder().encode(state) else { return [:] }
        return [versionKey: version, stateKey: data]
    }

    public static func state(from payload: [String: Any]) -> RemoteState? {
        guard payload[versionKey] as? Int == version, let data = payload[stateKey] as? Data else { return nil }
        return try? decoder().decode(RemoteState.self, from: data)
    }

    public static func payload(_ command: CommandEnvelope) -> [String: Any] {
        guard let data = try? encoder().encode(command) else { return [:] }
        return [versionKey: version, commandKey: data]
    }

    public static func command(from payload: [String: Any]) -> CommandEnvelope? {
        guard payload[versionKey] as? Int == version, let data = payload[commandKey] as? Data else { return nil }
        return try? decoder().decode(CommandEnvelope.self, from: data)
    }

    static let ackKey = "ack"
    /// Beside the state, outside its JSON: how long the watch waits for an answer to a command. A watch from before
    /// ignores the key.
    public static let commandWindowKey = "commandWindow"

    /// The phone's answer to a command: its id, so the watch knows which one arrived.
    public static func ack(_ id: UUID) -> [String: Any] {
        [versionKey: version, ackKey: id.uuidString]
    }

    public static func ackID(from payload: [String: Any]) -> UUID? {
        guard payload[versionKey] as? Int == version, let text = payload[ackKey] as? String else { return nil }
        return UUID(uuidString: text)
    }

    /// A state payload with the command window beside it.
    public static func withCommandWindow(_ payload: [String: Any], _ seconds: TimeInterval) -> [String: Any] {
        guard !payload.isEmpty else { return payload }
        var payload = payload
        payload[commandWindowKey] = CommandWindow.clamp(seconds)
        return payload
    }

    /// A command payload with the window the watch waits for its answer beside it, outside its JSON, so the phone
    /// drops a copy that arrives after the watch said "no answer". A phone from before ignores the key.
    public static func payload(_ command: CommandEnvelope, window: TimeInterval) -> [String: Any] {
        var payload = payload(command)
        guard !payload.isEmpty else { return payload }
        payload[commandWindowKey] = CommandWindow.clamp(window)
        return payload
    }

    /// The command window a state or command payload carries; nil from a phone or a watch that sends none.
    public static func commandWindow(from payload: [String: Any]) -> TimeInterval? {
        guard payload[versionKey] as? Int == version, let seconds = payload[commandWindowKey] as? Double else { return nil }
        return CommandWindow.clamp(seconds)
    }

    /// The state as bytes, for the file the watch's complications read.
    public static func data(_ state: RemoteState) -> Data? { try? encoder().encode(state) }

    public static func state(from data: Data) -> RemoteState? { try? decoder().decode(RemoteState.self, from: data) }

    /// The command as bytes, for a pending command kept in the shared container.
    public static func data(_ command: CommandEnvelope) -> Data? { try? encoder().encode(command) }

    public static func command(from data: Data) -> CommandEnvelope? { try? decoder().decode(CommandEnvelope.self, from: data) }

    /// The size of a payload as it travels; WatchConnectivity refuses large ones.
    public static func size(of payload: [String: Any]) -> Int {
        (try? PropertyListSerialization.data(fromPropertyList: payload, format: .binary, options: 0).count) ?? .max
    }

    /// The most a state may weigh. Messages may be up to 64 KB; the rest is left for the system.
    public static let maxPayload = 48 * 1024

    /// The state, made lighter until it fits: first the covers of the other books go, then the book's own.
    public static func fitting(_ state: RemoteState) -> [String: Any] {
        var state = state
        var payload = payload(state)
        if size(of: payload) <= maxPayload { return payload }
        state.recent = state.recent.map { book in
            var book = book
            book.cover = nil
            return book
        }
        payload = self.payload(state)
        if size(of: payload) <= maxPayload { return payload }
        return self.payload(state.light)
    }
}

/// How the watch keeps the newest state from what arrives, in whatever order it arrives.
public enum StateMerge {
    /// The state to keep when `incoming` arrives over `current`; nil when `incoming` is older and is dropped.
    /// A live message carries no covers: the cover the watch already has for the same book is kept, and so is
    /// the chapter list while the chapter is the same.
    public static func merge(_ incoming: RemoteState, over current: RemoteState?) -> RemoteState? {
        guard let current else { return incoming }
        if incoming.sentAt < current.sentAt { return nil }
        if incoming.sentAt == current.sentAt, incoming.sequence < current.sequence { return nil }
        var merged = incoming
        if var reading = merged.reading, reading.cover == nil, let old = current.reading, old.bookID == reading.bookID {
            reading.cover = old.cover
            merged.reading = reading
        }
        if var reading = merged.reading, reading.chapters == nil, let old = current.reading, old.bookID == reading.bookID,
           old.chapter == reading.chapter {
            reading.chapters = old.chapters
            merged.reading = reading
        }
        let oldCovers = Dictionary(current.recent.map { ($0.id, $0.cover) }, uniquingKeysWith: { first, _ in first })
        merged.recent = merged.recent.map { book in
            guard book.cover == nil, let cover = oldCovers[book.id] ?? nil else { return book }
            var book = book
            book.cover = cover
            return book
        }
        return merged
    }

    /// True when `merged` shows nothing that `shown` does not: they differ only in when they were sent or in the
    /// sentence, which no watch shows, and `shown` is still live. Such a state only says the phone is still there,
    /// and the watch need not draw anything for it.
    public static func repeats(_ merged: RemoteState, shown: RemoteState, now: Date = .now) -> Bool {
        var merged = merged
        merged.reading?.sentence = shown.reading?.sentence ?? ""
        return merged.sameContent(as: shown) && Freshness.of(shown, now: now) == .live
    }
}

/// How much the watch can trust a state it holds. Being reachable says only that the iPhone is near, not that the
/// app on it is running, so the age of the state decides: while the watch app is open the phone repeats its
/// state every `keepAlive` seconds, and a state older than `staleAfter` means the phone has gone quiet.
public enum Freshness: Equatable, Sendable {
    /// The state is recent: it is what the phone is doing now.
    case live
    /// The phone has said nothing for a while; the state shows what was last known.
    case lastKnown(since: Date)

    /// How often the phone repeats an unchanged state while the watch app is open.
    public static let keepAlive: TimeInterval = 20
    /// After this long without a word, the state is only what was last known and a "playing" is not believed.
    public static let staleAfter: TimeInterval = 60
    /// The same for the complications, which hear from the phone only on changes worth their daily budget (a
    /// whole percent, a chapter, play or pause): a voice that reads on is not that quiet for this long.
    public static let complicationStaleAfter: TimeInterval = 30 * 60

    public static func of(_ state: RemoteState, now: Date = .now, staleAfter: TimeInterval = staleAfter) -> Freshness {
        now.timeIntervalSince(state.sentAt) < staleAfter ? .live : .lastKnown(since: state.sentAt)
    }

    /// The reading as the watch should show it: a stale "playing" becomes paused, a sleep timer that has run
    /// out is off.
    public static func shown(_ state: RemoteState, now: Date = .now, staleAfter: TimeInterval = staleAfter) -> NowReading? {
        guard var reading = state.reading else { return nil }
        if let ends = reading.sleepEnds, ends <= now {
            reading.sleepEnds = nil
            reading.sleep = .off
            reading.sleepTimer = nil
        }
        if case .lastKnown = of(state, now: now, staleAfter: staleAfter), reading.playing {
            reading.paused = true
        }
        return reading
    }

    /// The moments after `now` when `shown` changes on its own, for a complication's timeline.
    public static func changes(of state: RemoteState, after now: Date = .now, staleAfter: TimeInterval = staleAfter) -> [Date] {
        guard let reading = state.reading else { return [] }
        var dates: [Date] = []
        if let ends = reading.sleepEnds { dates.append(ends) }
        if reading.playing { dates.append(state.sentAt.addingTimeInterval(staleAfter)) }
        return Array(Set(dates.filter { $0 > now })).sorted()
    }
}
