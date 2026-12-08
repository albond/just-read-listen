import Foundation
import ReaderCore

// Continue from another device: what the reader does feeds the reading rule (`RealReading`), and after switching
// devices one choice lists each other device's newer real place, like a merge conflict. Nothing moves by itself.

/// One row of the choice after switching devices: another device's place, with what the reader needs to decide.
public struct ContinueOption: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable {
        /// This book, another device's place behind the one here.
        case behind
        /// This book, another device's place ahead.
        case ahead
        /// Another book that the device switched from was reading last; asked on the shelf only.
        case otherBook
        /// This book, another device's newer place that the reading rule keeps quiet (a short reading, under its
        /// time or pages): told quietly, so this device does not seem to have missed it; taken only when chosen.
        case brief(ahead: Bool)
        /// The other device reached the end of this book: the next book of its series, when the shelf has one.
        case finished(next: Book.ID?)
        /// The other device reads this book aloud right now: "Listen here" pauses it there and goes on here from
        /// the same place.
        case listening

        /// A row of another device's real place (ahead, behind, finished, another book), silenced by its session.
        var isPlace: Bool {
            switch self {
            case .ahead, .behind, .finished, .otherBook: true
            case .brief, .listening: false
            }
        }
    }

    public var kind: Kind
    public var book: Book.ID
    public var device: String
    public var deviceName: String
    public var deviceKind: String
    /// When that place was reached there.
    public var at: Date
    public var position: ReadingPosition
    public var fraction: Double
    /// The chapter title and the first words of the paragraph there, as the other device saw them; empty when the
    /// paragraph there has no words (a row of dots or asterisks between scenes).
    public var chapter: String
    public var words: String
    /// What "Stay here" silences: that device's session there.
    var silence: String

    /// Whether taking the row starts the voice here.
    public var listens: Bool { kind == .listening }

    /// A row made outside the engine (a test run's shelf): it silences nothing when answered.
    public init(kind: Kind, book: Book.ID, device: String, deviceName: String, deviceKind: String, at: Date,
                position: ReadingPosition, fraction: Double, chapter: String, words: String) {
        self.init(kind: kind, book: book, device: device, deviceName: deviceName, deviceKind: deviceKind, at: at,
                  position: position, fraction: fraction, chapter: chapter, words: words, silence: "test|\(device)")
    }

    init(kind: Kind, book: Book.ID, device: String, deviceName: String, deviceKind: String, at: Date,
         position: ReadingPosition, fraction: Double, chapter: String, words: String, silence: String) {
        self.kind = kind
        self.book = book
        self.device = device
        self.deviceName = deviceName
        self.deviceKind = deviceKind
        self.at = at
        self.position = position
        self.fraction = fraction
        self.chapter = chapter
        self.words = words
        self.silence = silence
    }

    public var id: String { "\(device)|\(book.uuidString)|\(silence)" }
}

/// The choice after switching devices; never empty ("Stay here" is the view's own).
public struct ContinueChoice: Sendable, Hashable {
    /// The book the question is about: the one open here, or the one this device read last.
    public var book: Book.ID?
    /// Newest first.
    public var options: [ContinueOption]

    public init(book: Book.ID?, options: [ContinueOption]) {
        self.book = book
        self.options = options
    }
}

extension SyncEngine {
    // MARK: Reading here

    /// The book opened, the app came back to it, or another device's place was taken (`tookPlace`): a session
    /// carries on or begins (the reading rule).
    public func readingBegan(_ book: Book, tookPlace: Bool = false) async {
        let now = clock()
        let shown = book.position.flatMap { Projection.filePos($0, lastRead: now, in: book.files) }
        let since = readings[book.id]?.activity ?? now
        var reading = readings[book.id] ?? RealReading(start: now)
        if tookPlace {
            reading.restart(at: now)
            if let shown { reading.shown = RealReading.Spot(pos: shown, at: now) }
            readings[book.id] = reading
            return
        }
        // The session carries on or begins before anything is awaited, so a page noted while the other devices are
        // looked at counts from now and is never written over.
        reading.resume(at: now, place: shown, othersNewer: false, rule: continueRule)
        readings[book.id] = reading
        guard await othersReadSince(since, in: book.id), var again = readings[book.id], again.start < now else { return }
        // Another device read on meanwhile: a new session, from a page noted since if there was one.
        let noted = again.activity != reading.activity
        let spot = again.shown
        again.restart(at: now)
        if noted { again.shown = spot }
        readings[book.id] = again
    }

    /// A place on screen while reading: a page turned, a scroll that settled, a place the voice reached, or the
    /// target of a jump.
    public func readingNoted(_ book: Book, at place: ReadingPosition, voice: Bool = false, image: Bool = false,
                             jump: Bool = false, spokenWord: Bool = false) {
        let now = clock()
        guard let pos = Projection.filePos(place, lastRead: now, in: book.files) else { return }
        if jump {
            readings[book.id, default: RealReading(start: now)].jump(to: pos, at: now, rule: continueRule)
        } else {
            readings[book.id, default: RealReading(start: now)].note(
                pos, at: now, voice: voice, image: image, spokenWord: spokenWord, rule: continueRule, clock: HLC.text(of:)
            )
        }
    }

    /// Reading stopped in the book (it closed, the app left, the screen locked): the page on screen counts now.
    public func readingSettled(_ book: Book.ID) {
        readings[book]?.settle(at: clock(), rule: continueRule, clock: HLC.text(of:))
    }

    /// The reader moved the text by hand and then stopped. Keep the exact local anchor.
    public func confirmManualStop(in id: Book.ID) {
        guard let book = store.book(id), let position = book.position else { return }
        let now = clock()
        guard let place = Projection.filePos(position, lastRead: now, in: book.files) else { return }
        var reading = readings[id] ?? RealReading(start: now)
        reading.settle(at: now, rule: continueRule, clock: HLC.text(of:))
        reading.confirm(place, at: now, clock: HLC.text(of:))
        reading.shown = nil
        reading.activity = now
        readings[id] = reading
        placesDue.insert(id)
        PendingReadingStops(folder: v2Folder).keep(reading, for: id)
    }

    /// The voice was started, or the reader touched a sentence while it read.
    public func voiceTouched(in book: Book.ID) {
        readings[book]?.voiceTouched(at: clock())
    }

    /// The last audio callback has been saved. Settle it before applying the sleep margin. Nothing heard while
    /// the voice is paused counts towards the next listening session.
    public func voiceStopped(in book: Book.ID, bySleep: Bool, publish: Bool = true) {
        let heard = aloudBooks[book] != nil && readings[book]?.shown?.voice == true
        readings[book]?.settle(at: clock(), rule: continueRule, confirmedVoice: heard && !bySleep, clock: HLC.text(of:))
        if bySleep { sleepTimerEnded(in: book) }
        readings[book]?.shown = nil
        aloudBooks[book] = nil
        if publish, heard, let reading = readings[book] {
            placesDue.insert(book)
            PendingReadingStops(folder: v2Folder).keep(reading, for: book)
        }
    }

    public func sleepTimerEnded(in book: Book.ID) {
        readings[book]?.sleepEnded(rule: continueRule)
    }

    /// Whether another device reached a real place of the book after `date`.
    func othersReadSince(_ date: Date, in book: Book.ID) async -> Bool {
        guard let session = v2 else { return false }
        let me = await session.replica.me
        return await session.replica.state.places(in: book).contains { $0.dev != me && $0.pos.isReal && $0.pos.realAt > date }
    }

    // MARK: The choice after switching devices

    /// What to ask after switching devices, or nil when there is nothing to choose: for `book` (open here) or, on
    /// the shelf, for the book this device read last; and, on the shelf only, the other book the device switched
    /// from was reading. An open reader is asked about its own book alone. No question for the same place, when
    /// the newest reading was here, for a stray touch (never real), or for a row already answered ("Stay here").
    /// A newer short reading on another device (not real yet) comes as a quiet `.brief` row; it never moves a place.
    public func continueChoice(for open: Book? = nil) async -> ContinueChoice? {
        guard let session = v2 else { return nil }
        let replica = session.replica
        let state = await replica.state
        let me = await replica.me
        let devices = await replica.devices
        let silenced = session.memory.silenced
        let rule = continueRule
        let mine = session.memory.lastReading
        let target = open ?? mine.flatMap { store.book($0.b) ?? store.book(state.resolve($0.b)) }
        var options: [ContinueOption] = []

        func silenceKey(_ dev: Dev, _ pos: FilePos) -> String {
            "\(dev.text)|\(pos.ss ?? pos.rt ?? String(Int64(pos.lr.timeIntervalSince1970 * 1000)))"
        }
        // A row taken stays quiet until its device reaches a real place after the one answered, in the same session
        // too: a place taken here, then read on there, is asked again. "Stay here" quiets the rest of that session.
        func quiet(_ key: String, _ pos: FilePos) -> Bool {
            silenced[key].map { pos.realAt <= $0 } ?? false
        }
        func option(_ kind: ContinueOption.Kind, _ book: Book, _ dev: Dev, _ pos: FilePos) -> ContinueOption {
            let head = devices[dev]
            return ContinueOption(kind: kind, book: book.id, device: dev.text, deviceName: head?.shownName ?? "", deviceKind: head?.kind ?? "",
                                  at: pos.realAt, position: Projection.position(pos, in: book.files), fraction: pos.bf,
                                  chapter: pos.ct, words: ContinuedFrom.hasWords(pos.sn) ? pos.sn : "", silence: silenceKey(dev, pos))
        }

        // Another device reads a book aloud right now (its voice started recently and it was heard since).
        let heard = await replica.heard
        let now = clock()
        // An open reader needs its own book's places only; the shelf needs every book's, grouped in one pass.
        let byBook = open.map { [$0.id: state.places(in: $0.id)] } ?? state.placesByBook()
        var listening: Set<String> = []
        for (id, places) in byBook {
            for place in places where place.dev != me {
                // The voice's place is the unreal one while its session has not passed yet: how fresh it is goes
                // by the newer of the two, not by a real place left long ago.
                let heardAt = max(place.pos.lr, place.pos.u?.lr ?? .distantPast)
                // An open reader is asked about its own book only.
                if let open, id != open.id { continue }
                guard let started = place.pos.al, let book = store.book(id) ?? store.book(state.resolve(id)),
                      now.timeIntervalSince(heardAt) < Self.listeningFresh,
                      now.timeIntervalSince(heard[place.dev] ?? devices[place.dev]?.at ?? .distantPast) < Self.listeningFresh else { continue }
                let live = place.pos.u ?? place.pos
                var row = option(.listening, book, place.dev, live)
                row.at = heardAt
                row.silence = "\(place.dev.text)|al|\(started)"
                guard silenced[row.silence] == nil else { continue }
                options.append(row)
                listening.insert("\(place.dev.text)|\(book.id.uuidString)")
            }
        }

        if let book = target {
            let own = readings[book.id]?.own
                ?? state.value(SyncKey.position(book.id, me)).flatMap(FilePos.init(json:)).flatMap { $0.isReal ? $0.plain : nil }
            let ownAt = own?.realAt ?? .distantPast
            let here = book.position.flatMap { Projection.filePos($0, lastRead: ownAt, in: book.files) }
            let bookPlaces = byBook[book.id] ?? []
            for place in bookPlaces where place.dev != me && place.pos.isReal {
                guard !listening.contains("\(place.dev.text)|\(book.id.uuidString)") else { continue }
                let pos = place.pos
                guard pos.realAt > ownAt, !quiet(silenceKey(place.dev, pos), pos) else { continue }
                if let here, !Self.far(pos, from: here, rule: rule) { continue }
                let kind: ContinueOption.Kind
                if pos.bf >= 0.995 {
                    kind = .finished(next: nextInSeries(after: book))
                } else {
                    kind = (here.map { pos.bf < $0.bf } ?? false) ? .behind : .ahead
                }
                options.append(option(kind, book, place.dev, pos))
            }
            // A newer short reading elsewhere: the rule keeps it from being a place to continue from, but this device
            // says it exists (a quiet row), so a short session there does not look lost here. Newer than anything
            // this device read of the book, far from here, and once per session there.
            let mineLatest = state.value(SyncKey.position(book.id, me)).flatMap(FilePos.init(json:))
                .map { max($0.lr, $0.u?.lr ?? .distantPast) } ?? .distantPast
            for place in bookPlaces where place.dev != me {
                guard !listening.contains("\(place.dev.text)|\(book.id.uuidString)"),
                      let short = place.pos.u ?? (place.pos.isReal ? nil : place.pos) else { continue }
                guard short.lr > max(ownAt, mineLatest), short.lr > (place.pos.isReal ? place.pos.realAt : .distantPast),
                      Self.recent(short.lr, now: now, rule: rule) else { continue }
                if let older = options.firstIndex(where: { $0.device == place.dev.text && $0.book == book.id }) {
                    guard short.bf < place.pos.bf, Self.far(short, from: place.pos, rule: rule) else { continue }
                    options.remove(at: older)
                }
                if let here, !Self.far(short, from: here, rule: rule) { continue }
                let key = "\(place.dev.text)|u|\(book.id.uuidString)"
                // "Stay here" quiets that device's short reading for as long as it goes on as one session.
                if let quiet = silenced[key], short.lr.timeIntervalSince(quiet) < rule.sessionGap { continue }
                var row = option(.brief(ahead: here.map { short.bf >= $0.bf } ?? true), book, place.dev, short)
                row.at = short.lr
                row.silence = key
                options.append(row)
            }
        }

        // The device switched from: its newest real reading, of another book, newer than this device's last one.
        // Asked on the shelf only: over an open book it would read as a place in that book. A reading older than
        // the session gap (G, `ContinueRule.sessionGap`) is a session that ended there, not a switch: not asked.
        let mineAt = mine?.pos.realAt ?? .distantPast
        let from = devices.filter { $0.key != me && open == nil }
            .compactMap { dev, head in head.last.map { (dev: dev, last: $0) } }
            .filter { $0.last.pos.isReal && $0.last.pos.realAt > mineAt && Self.recent($0.last.pos.realAt, now: now, rule: rule) }
            .max { $0.last.pos.realAt < $1.last.pos.realAt }
        if let from, let book = store.book(from.last.b) ?? store.book(state.resolve(from.last.b)), book.id != target?.id,
           !listening.contains("\(from.dev.text)|\(book.id.uuidString)"),
           !quiet(silenceKey(from.dev, from.last.pos), from.last.pos) {
            options.append(option(.otherBook, book, from.dev, from.last.pos))
        }
        guard !options.isEmpty else { return nil }
        return ContinueChoice(book: target?.id, options: options.sorted { $0.at > $1.at })
    }

    /// "Stay here" (`stayed`), or a row taken: none of these rows is asked again. After a row taken, a place row
    /// comes back once its device reaches a newer real place; after "Stay here", once that device reads on in a new
    /// session (Receiver rule 4). A voice row comes back when the voice starts again there.
    public func answered(_ choice: ContinueChoice, stayed: Bool = false) {
        guard let session = v2 else { return }
        for option in choice.options {
            // A place row's key names its device's session: no date in it is ever newer than the distant future.
            session.memory.silenced[option.silence] = stayed && option.kind.isPlace ? .distantFuture : option.at
        }
        try? session.save()
    }

    /// Keep the explicitly chosen word before the reader opens or downloads the book.
    public func take(_ option: ContinueOption, from choice: ContinueChoice) -> Bool {
        guard choice.options.contains(option), let book = store.book(option.book) else { return false }
        if case .finished(let next) = option.kind {
            guard let next, store.book(next) != nil else { return false }
            answered(choice)
            return true
        }
        let own = (readings[book.id] ?? v2?.memory.readings[book.id])?.own
        if !option.listens, let own, option.at <= own.realAt { return false }
        return acceptContinuation(option.position, in: book, from: option.at, answering: choice)
    }

    /// Adopt one remote anchor before opening the reader. An older local stop can no longer publish over it.
    @discardableResult
    public func acceptContinuation(_ position: ReadingPosition, in book: Book, from date: Date,
                                   answering choice: ContinueChoice? = nil) -> Bool {
        let now = clock()
        guard let place = Projection.filePos(position, lastRead: max(now, date), in: book.files) else { return false }
        let pending = PendingReadingStops(folder: v2Folder)
        let stop = try? pending.load()[book.id]
        var reading = readings[book.id] ?? v2?.memory.readings[book.id] ?? RealReading(start: now)
        reading.restart(at: now)
        reading.acceptedAt = Date(timeIntervalSince1970: Double(HybridClock.wallMs(now)) / 1000)
        reading.own = place
        reading.shown = RealReading.Spot(pos: place, at: now)
        store.savePosition(position, for: book.id)
        readings[book.id] = reading
        if let session = v2, let kept = store.book(book.id) {
            session.memory.readings[book.id] = reading
            session.memory.books[book.id]?.place = Projection.digest(Projection.placeValue(of: kept))
        }
        if let choice { answered(choice) } else { try? v2?.save() }
        if let stop, !reading.supersedes(stop) { return true }
        placesDue.remove(book.id)
        if let stop { pending.recorded([book.id: stop]) }
        return true
    }

    /// Whether another device's reading is recent enough to be the one the user switched from: within the session
    /// gap G (`ContinueRule.sessionGap`, 30 min by default: a pause shorter than G carries a
    /// session on). Older, that session ended; its book is on the shelf with its place, nothing to ask.
    nonisolated static func recent(_ at: Date, now: Date, rule: ContinueRule) -> Bool {
        now.timeIntervalSince(at) < rule.sessionGap
    }

    /// How long a place read aloud elsewhere counts as "reading aloud right now": a little longer than the
    /// longest a voice reads without its place going out (`ReadingStops.safetyPublish`).
    static let listeningFresh: TimeInterval = ReadingStops.safetyPublish + 3 * 60

    /// The books read aloud here whose voice another device took over since ("Listen here" there): one voice per
    /// book, so the voice here pauses. Each is told once.
    public func voiceTakenOver() async -> Set<Book.ID> {
        guard let session = v2, !aloudBooks.isEmpty else { return [] }
        let replica = session.replica
        let state = await replica.state
        let me = await replica.me
        var out: Set<Book.ID> = []
        for (id, started) in aloudBooks {
            let mine = UInt64(max(0, (started.timeIntervalSince1970 * 1000).rounded()))
            let newer = state.places(in: id).contains { place in
                guard place.dev != me, let text = place.pos.al, let theirs = HLC(text: text) else { return false }
                return theirs.ms > mine
            }
            if newer { out.insert(id) }
        }
        for id in out { aloudBooks[id] = nil }
        return out
    }

    /// Whether two places are at least the least distance (D) apart.
    nonisolated static func far(_ a: FilePos, from b: FilePos, rule: ContinueRule) -> Bool {
        if a.sameSpot(b) { return false }
        let page = rule.distance * ContinueRule.standardPage
        if a.f == b.f, a.c == b.c, let x = a.ci, let y = b.ci { return Double(abs(x - y)) >= page }
        if a.f == b.f, a.c == b.c { return abs(a.x - b.x) >= 0.02 }
        return true
    }

    /// The next book of the series on the shelf, by its number in the series.
    func nextInSeries(after book: Book) -> Book.ID? {
        guard let series = book.series, !series.isEmpty, let index = book.seriesIndex else { return nil }
        return store.books.filter { $0.series == series && ($0.seriesIndex ?? -1) > index }
            .min { ($0.seriesIndex ?? 0) < ($1.seriesIndex ?? 0) }?.id
    }
}
