import Foundation
import Synchronization

/// A block of a book: its chapter and its number in the chapter.
public struct BlockRef: Hashable, Comparable, Sendable, CustomStringConvertible {
    public var chapter: Int
    public var block: Int

    public init(chapter: Int, block: Int) {
        self.chapter = chapter
        self.block = block
    }

    public static func < (left: BlockRef, right: BlockRef) -> Bool {
        (left.chapter, left.block) < (right.chapter, right.block)
    }

    public var description: String { "\(chapter):\(block)" }
}

/// Where the reader and the voice are, for the translated layer to know what to translate first.
public struct TranslationFocus: Sendable, Hashable {
    /// The first and the last block on screen.
    public var first: BlockRef
    public var last: BlockRef
    /// The block the voice reads, when it reads.
    public var voice: BlockRef?
    /// UTF-16 units of text the voice reads in a second at its rate; 0 when it is silent.
    public var voiceRate: Double

    public init(first: BlockRef, last: BlockRef? = nil, voice: BlockRef? = nil, voiceRate: Double = 0) {
        self.first = first
        self.last = max(last ?? first, first)
        self.voice = voice
        self.voiceRate = max(voiceRate, 0)
    }
}

/// Blocks (or a chapter's title) that are done: their translation has come in, or the translator gave nothing and
/// they keep their original for good. Either way nothing waits for them any more.
public struct TranslationUpdate: Sendable, Hashable {
    public var chapter: Int
    public var blocks: [Int]
    public var title: Bool

    public init(chapter: Int, blocks: [Int], title: Bool = false) {
        self.chapter = chapter
        self.blocks = blocks
        self.title = title
    }
}

/// Hands every update to everyone listening.
final class TranslationUpdates: Sendable {
    private let listeners = Mutex<[UUID: AsyncStream<TranslationUpdate>.Continuation]>([:])

    func stream() -> AsyncStream<TranslationUpdate> {
        let (stream, continuation) = AsyncStream<TranslationUpdate>.makeStream(bufferingPolicy: .bufferingNewest(512))
        let id = UUID()
        listeners.withLock { $0[id] = continuation }
        continuation.onTermination = { [weak self] _ in self?.listeners.withLock { _ = $0.removeValue(forKey: id) } }
        return stream
    }

    func send(_ update: TranslationUpdate) {
        for continuation in listeners.withLock({ Array($0.values) }) { continuation.yield(update) }
    }

    func finish() {
        for continuation in listeners.withLock({ Array($0.values) }) { continuation.finish() }
    }
}

/// What to translate in which order around the reader and the voice. Pure, for the tests.
enum TranslationPlanner {
    /// The blocks wanted, most wanted first: those on screen; the voice's paragraph and a little after it; a little
    /// ahead of the screen in the direction of reading; the rest of the voice's step ahead and of the reader's, each
    /// as long as the reader's speed or the voice's rate covers in the horizon; a little behind the screen.
    /// `speed` is in UTF-16 units a second, negative when the reader goes back.
    static func plan(_ focus: TranslationFocus, speed: Double, tuning: TranslationTuning, chapterCount: Int,
                     source: (Int) -> SourceChapter?) -> [BlockRef] {
        var out: [BlockRef] = []
        var seen = Set<BlockRef>()
        func add(_ refs: [BlockRef]) {
            for ref in refs where seen.insert(ref).inserted { out.append(ref) }
        }
        add(span(from: focus.first, to: focus.last, chapterCount: chapterCount, source: source))
        let voice = focus.voice.map { voice -> (near: [BlockRef], far: [BlockRef]) in
            let budget = max(Double(tuning.minimumVoiceAhead), focus.voiceRate * tuning.horizon)
            let walked = [voice] + walk(from: voice, forward: true, budget: Int(budget), chapterCount: chapterCount, source: source)
            return split(walked, at: tuning.minimumVoiceAhead, source: source)
        }
        let forward = speed >= 0
        let budget = min(Double(tuning.minimumAhead) + abs(speed) * tuning.horizon, Double(tuning.maximumAhead))
        let ahead = split(walk(from: forward ? focus.last : focus.first, forward: forward, budget: Int(budget), chapterCount: chapterCount,
                               source: source), at: tuning.minimumAhead, source: source)
        add(voice?.near ?? [])
        add(ahead.near)
        add(voice?.far ?? [])
        add(ahead.far)
        add(walk(from: forward ? focus.first : focus.last, forward: !forward, budget: tuning.behind, chapterCount: chapterCount, source: source))
        return out
    }

    /// Every block from `first` to `last`.
    static func span(from first: BlockRef, to last: BlockRef, chapterCount: Int, source: (Int) -> SourceChapter?) -> [BlockRef] {
        var out: [BlockRef] = []
        var chapter = first.chapter
        while chapter <= last.chapter, chapter < chapterCount, out.count < 20_000 {
            if let blocks = source(chapter)?.blocks.count, blocks > 0 {
                let low = chapter == first.chapter ? min(max(first.block, 0), blocks - 1) : 0
                let high = chapter == last.chapter ? min(max(last.block, low), blocks - 1) : blocks - 1
                out += (low...high).map { BlockRef(chapter: chapter, block: $0) }
            }
            chapter += 1
        }
        return out
    }

    /// The blocks after (or before) `start`, not counting it, until `budget` UTF-16 units of text are passed.
    static func walk(from start: BlockRef, forward: Bool, budget: Int, chapterCount: Int, source: (Int) -> SourceChapter?) -> [BlockRef] {
        var out: [BlockRef] = []
        var left = budget
        var chapter = start.chapter
        var block = start.block
        var current = source(chapter)
        var steps = 0
        while left > 0, steps < 50_000 {
            steps += 1
            block += forward ? 1 : -1
            if current == nil || block < 0 || block >= current!.blocks.count {
                chapter += forward ? 1 : -1
                guard chapter >= 0, chapter < chapterCount else { break }
                current = source(chapter)
                guard let current, !current.blocks.isEmpty else {
                    block = forward ? -1 : 0
                    continue
                }
                block = forward ? 0 : current.blocks.count - 1
            }
            guard let current else { continue }
            out.append(BlockRef(chapter: chapter, block: block))
            left -= current.length(block)
        }
        return out
    }

    /// The blocks within the first `characters` of text, and the rest.
    static func split(_ refs: [BlockRef], at characters: Int, source: (Int) -> SourceChapter?) -> (near: [BlockRef], far: [BlockRef]) {
        var passed = 0
        var index = 0
        while index < refs.count, passed < characters {
            passed += source(refs[index].chapter)?.length(refs[index].block) ?? 0
            index += 1
        }
        return (Array(refs[..<index]), Array(refs[index...]))
    }
}

/// Keeps the translation ahead of the reader and the voice: the window around them is translated first, the work
/// for places left behind is dropped, and at most `tuning.concurrency` translator calls run at once.
public actor TranslationScheduler {
    let sources: TranslationSources
    let store: TranslationStore
    let updates: TranslationUpdates
    let translator: any ParagraphTranslator
    let tuning: TranslationTuning

    private struct Running {
        var keys: Set<UnitKey>
        var task: Task<Void, Never>
        /// The job's translator call while it runs.
        var calls: CallGauge
    }

    private var queue: [UnitKey] = []
    private var running: [UUID: Running] = [:]
    /// Stopped jobs whose translator call has not ended yet: each keeps its place in the limit until the call ends,
    /// or until the timeout gives it up, so jumps never pile calls up. The timer of each.
    private var draining: [UUID: Task<Void, Never>] = [:]
    private var inflight: Set<UnitKey> = []
    private var planned: Set<BlockRef> = []
    private var stopped = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// Notes outside the text being translated: the digests of their blocks, and the work.
    private var noteWork: Set<UInt64> = []
    private var noteTasks: [UUID: Task<Void, Never>] = [:]

    /// The reader's speed through the text, in UTF-16 units a second, from the screen's moves.
    private(set) var speed: Double = 0
    private var lastPlace: (time: ContinuousClock.Instant, chapter: Int, char: Int)?

    init(sources: TranslationSources, store: TranslationStore, updates: TranslationUpdates, translator: any ParagraphTranslator,
         tuning: TranslationTuning) {
        self.sources = sources
        self.store = store
        self.updates = updates
        self.translator = translator
        self.tuning = tuning
    }

    // MARK: Focus

    /// The screen or the voice moved: the window is planned again around them. Work for blocks no longer in it is
    /// dropped, and a translator call whose blocks all left it is stopped.
    public func focus(_ focus: TranslationFocus, at time: ContinuousClock.Instant = .now) {
        guard !stopped else { return }
        let jumped = !planned.isEmpty && !planned.contains(focus.first)
        measure(focus.first, at: time, jumped: jumped)
        let chapterCount = sources.chapterCount
        var near: Set<Int> = [focus.first.chapter, focus.last.chapter]
        if let voice = focus.voice { near.insert(voice.chapter) }
        sources.pin(near)
        store.pin(near)
        let refs = TranslationPlanner.plan(focus, speed: speed, tuning: tuning, chapterCount: chapterCount) { [sources] in
            sources.chapterIfAny($0)
        }
        planned = Set(refs)
        var keys: [UnitKey] = []
        var seen = Set<UnitKey>()
        var chapters: [Int] = []
        for ref in refs {
            if chapters.last != ref.chapter, !chapters.contains(ref.chapter) { chapters.append(ref.chapter) }
            guard let source = sources.chapterIfAny(ref.chapter), source.blocks.indices.contains(ref.block),
                  source.digests[ref.block] != nil
            else { continue }
            let group = source.groups[source.groupOf[ref.block]]
            let key = UnitKey.group(chapter: ref.chapter, first: group.lowerBound)
            guard seen.insert(key).inserted, !inflight.contains(key), !isDone(group, chapter: ref.chapter, source: source) else { continue }
            keys.append(key)
        }
        // The contents speak the target language too: the titles of the chapters in the window, last.
        for chapter in chapters {
            let key = UnitKey.title(chapter: chapter)
            guard !inflight.contains(key), !titleDone(chapter) else { continue }
            keys.append(key)
        }
        let wanted = Set(keys).union(inflight.filter { stillWanted($0, chapters: chapters) })
        for (id, job) in running where job.keys.isDisjoint(with: wanted) {
            drop(id, job)
        }
        queue = keys
        pump()
    }

    /// Whether work under way is still inside the window just planned.
    private func stillWanted(_ key: UnitKey, chapters: [Int]) -> Bool {
        switch key {
        case .group(let chapter, let first):
            guard let source = sources.chapterIfAny(chapter), source.groupOf.indices.contains(first) else { return false }
            return source.groups[source.groupOf[first]].contains { planned.contains(BlockRef(chapter: chapter, block: $0)) }
        case .title(let chapter):
            return chapters.contains(chapter)
        }
    }

    /// The reader's speed from where the screen was and where it is now. A jump is no speed: it starts afresh.
    private func measure(_ first: BlockRef, at time: ContinuousClock.Instant, jumped: Bool) {
        guard let source = sources.chapterIfAny(first.chapter) else { return }
        let char = source.starts[min(max(first.block, 0), source.starts.count - 1)]
        defer { lastPlace = (time, first.chapter, char) }
        guard let last = lastPlace, !jumped else {
            speed = 0
            return
        }
        let seconds = Double((time - last.time).components.attoseconds) / 1e18 + Double((time - last.time).components.seconds)
        guard seconds > 0 else { return }
        var moved: Int?
        if first.chapter == last.chapter {
            moved = char - last.char
        } else if first.chapter == last.chapter + 1, let previous = sources.chapterIfAny(last.chapter) {
            moved = previous.total - last.char + char
        } else if first.chapter == last.chapter - 1 {
            moved = -(last.char + source.total - char)
        }
        guard let moved else {
            speed = 0
            return
        }
        let now = Double(moved) / seconds
        // Smoothed over about a second; after a long pause the new speed stands alone.
        let weight = min(seconds, 1)
        speed = speed * (1 - weight) + now * weight
    }

    private func isDone(_ group: Range<Int>, chapter: Int, source: SourceChapter) -> Bool {
        let known = store.chapter(chapter) { source.digests }
        return group.allSatisfy { block in
            source.digests[block] == nil || known.blocks[block] != nil || store.gaveUp(chapter: chapter, block: block)
        }
    }

    private func titleDone(_ chapter: Int) -> Bool {
        guard chapter >= 0, chapter < sources.chapterCount else { return true }
        let title = sources.chapters[chapter].title
        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        return store.title(chapter, digest: TextDigest.of(title)) != nil || store.gaveUp(chapter: chapter, block: -1)
    }

    // MARK: Work

    private func pump() {
        while !stopped, running.count + draining.count < tuning.concurrency, !queue.isEmpty {
            var batch: [TranslationUnit] = []
            var characters = 0
            while let key = queue.first, batch.count < tuning.batchItems {
                guard let unit = prepare(key) else {
                    queue.removeFirst()
                    continue
                }
                if !batch.isEmpty, characters + unit.characters > tuning.batchCharacters { break }
                queue.removeFirst()
                batch.append(unit)
                characters += unit.characters
            }
            guard !batch.isEmpty else { break }
            start(batch)
        }
        if running.isEmpty, queue.isEmpty {
            let resumed = waiters
            waiters = []
            for waiter in resumed { waiter.resume() }
        }
    }

    private func prepare(_ key: UnitKey) -> TranslationUnit? {
        guard !inflight.contains(key) else { return nil }
        switch key {
        case .group(let chapter, let first):
            guard let source = sources.chapterIfAny(chapter), source.blocks.indices.contains(first) else { return nil }
            let group = source.groups[source.groupOf[first]]
            guard !isDone(group, chapter: chapter, source: source) else { return nil }
            return TranslationUnit(chapter: chapter, group: group, source: source, chunkLimit: tuning.chunkCharacters)
        case .title(let chapter):
            guard !titleDone(chapter) else { return nil }
            return TranslationUnit(chapter: chapter, title: sources.chapters[chapter].title)
        }
    }

    private func start(_ batch: [TranslationUnit]) {
        let id = UUID()
        let keys = Set(batch.map(\.key))
        inflight.formUnion(keys)
        let calls = CallGauge()
        let task = Task { [translator, store, updates, tuning] in
            await Self.run(batch, translator: translator, store: store, updates: updates, timeout: tuning.timeout, calls: calls)
            self.finished(id, keys: keys)
        }
        running[id] = Running(keys: keys, task: task, calls: calls)
    }

    /// Stops a job; while its translator call still runs, it keeps its place in the limit.
    private func drop(_ id: UUID, _ job: Running) {
        job.task.cancel()
        running[id] = nil
        inflight.subtract(job.keys)
        let waits = job.calls.whenIdle { [weak self] in
            Task { await self?.drained(id) }
        }
        guard waits else { return }
        let limit = tuning.timeout
        draining[id] = Task { [weak self] in
            do { try await Task.sleep(for: limit) } catch { return }
            await self?.drained(id)
        }
    }

    private func drained(_ id: UUID) {
        guard let timer = draining.removeValue(forKey: id) else { return }
        timer.cancel()
        pump()
    }

    private func finished(_ id: UUID, keys: Set<UnitKey>) {
        if running.removeValue(forKey: id) != nil { inflight.subtract(keys) }
        pump()
    }

    /// Blocks wanted now, outside the window (the body of a note opened over the text): put first in the queue,
    /// and kept from being dropped until the window is planned again.
    public func request(_ refs: [BlockRef]) {
        guard !stopped else { return }
        var keys: [UnitKey] = []
        for ref in refs {
            guard let source = sources.chapterIfAny(ref.chapter), source.blocks.indices.contains(ref.block),
                  source.digests[ref.block] != nil
            else { continue }
            let group = source.groups[source.groupOf[ref.block]]
            let key = UnitKey.group(chapter: ref.chapter, first: group.lowerBound)
            guard !keys.contains(key), !inflight.contains(key), !isDone(group, chapter: ref.chapter, source: source) else { continue }
            keys.append(key)
            for block in group { planned.insert(BlockRef(chapter: ref.chapter, block: block)) }
        }
        guard !keys.isEmpty else { return }
        queue = keys + queue.filter { !keys.contains($0) }
        pump()
    }

    /// The body of a note the text does not hold (an EPUB file left out of the spine): translated at once, apart from
    /// the chapters and their window, and kept by the digest of each block's words.
    public func requestNote(_ body: [Block]) {
        guard !stopped else { return }
        let source = SourceChapter(blocks: body, lines: 1, joins: { _, _ in false })
        var digests: Set<UInt64> = []
        let units = source.groups.compactMap { group -> TranslationUnit? in
            guard let digest = source.digests[group.lowerBound], !noteWork.contains(digest), store.note(digest) == nil,
                  !store.noteGaveUp(digest), digests.insert(digest).inserted else { return nil }
            return TranslationUnit(chapter: -1, group: group, source: source, chunkLimit: tuning.chunkCharacters)
        }
        guard !units.isEmpty else { return }
        noteWork.formUnion(digests)
        let id = UUID()
        noteTasks[id] = Task { [translator, store, tuning] in
            await Self.run(units, translator: translator, timeout: tuning.timeout) { unit, results in
                for made in unit.finish(results).blocks.values { store.putNote(made) }
            }
            self.noteDone(id, digests)
        }
    }

    private func noteDone(_ id: UUID, _ digests: Set<UInt64>) {
        noteTasks[id] = nil
        noteWork.subtract(digests)
    }

    /// Returns once nothing is queued or under way.
    public func settled() async {
        if running.isEmpty, queue.isEmpty { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// Nothing more is started, and the work under way is stopped.
    public func stop() {
        stopped = true
        queue = []
        for job in running.values { job.task.cancel() }
        running = [:]
        for timer in draining.values { timer.cancel() }
        draining = [:]
        for task in noteTasks.values { task.cancel() }
        noteTasks = [:]
        inflight = []
        let resumed = waiters
        waiters = []
        for waiter in resumed { waiter.resume() }
    }

    /// For the tests: how many translator calls run now, and what waits.
    var runningCount: Int { running.count }
    var queued: [UnitKey] { queue }

    // MARK: One call

    /// Translates a batch of units. Each unit is kept as soon as all its texts are in. When the call fails, each text
    /// still missing is asked for alone once; a unit still missing a text then keeps its original. Nothing of this
    /// waits for a unit the translator never answers: the timeout gives it up.
    static func run(_ units: [TranslationUnit], translator: any ParagraphTranslator, store: TranslationStore, updates: TranslationUpdates,
                    timeout: Duration, calls: CallGauge? = nil) async {
        await run(units, translator: translator, timeout: timeout, calls: calls) { unit, results in
            Self.keep(unit, results: results, store: store, updates: updates)
        }
    }

    /// The same, handing each unit's translations (nil where there is none) to `done` once.
    static func run(_ units: [TranslationUnit], translator: any ParagraphTranslator, timeout: Duration, calls: CallGauge? = nil,
                    done: @escaping @Sendable (TranslationUnit, [String?]) -> Void) async {
        let texts = units.flatMap(\.texts)
        let unitOf = units.enumerated().flatMap { Array(repeating: $0.offset, count: $0.element.texts.count) }
        let box = ResultBox(units: units, unitOf: unitOf)
        let keep: @Sendable (Int, String) -> Void = { index, text in
            guard let (unit, results) = box.set(index, text) else { return }
            done(units[unit], results)
        }
        do {
            try await withTimeout(timeout, calls: calls) { try await translator.translate(texts) { index, text in keep(index, text) } }
        } catch {
            if Task.isCancelled { return }
        }
        for index in box.missing() {
            if Task.isCancelled { return }
            do {
                try await withTimeout(timeout, calls: calls) { try await translator.translate([texts[index]]) { _, text in keep(index, text) } }
            } catch {
                if Task.isCancelled { return }
            }
        }
        for unit in box.unfinished() {
            done(units[unit], Array(repeating: nil, count: units[unit].texts.count))
        }
    }

    private static func keep(_ unit: TranslationUnit, results: [String?], store: TranslationStore, updates: TranslationUpdates) {
        let made = unit.finish(results)
        switch unit.key {
        case .title(let chapter):
            if let title = made.title {
                store.putTitle(title, chapter: chapter)
                updates.send(TranslationUpdate(chapter: chapter, blocks: [], title: true))
            } else {
                store.giveUp(chapter: chapter, block: -1)
            }
        case .group(let chapter, _):
            store.put(chapter: chapter, blocks: made.blocks)
            // Failed blocks are announced too: the voice and the page waiting for them go on in the original.
            let done = made.blocks.keys.sorted()
            if !done.isEmpty { updates.send(TranslationUpdate(chapter: chapter, blocks: done)) }
        }
    }
}

/// The translations of one call's texts as they come in, and which units they complete.
private final class ResultBox: Sendable {
    private struct State {
        var results: [String?]
        var remaining: [Int]
        var done: [Bool]
    }

    private let state: Mutex<State>
    private let unitOf: [Int]
    private let ranges: [Range<Int>]

    init(units: [TranslationUnit], unitOf: [Int]) {
        self.unitOf = unitOf
        var ranges: [Range<Int>] = []
        var start = 0
        for unit in units {
            ranges.append(start..<(start + unit.texts.count))
            start += unit.texts.count
        }
        self.ranges = ranges
        state = Mutex(State(results: Array(repeating: nil, count: unitOf.count), remaining: units.map(\.texts.count),
                            done: Array(repeating: false, count: units.count)))
    }

    /// Keeps a translation; returns its unit and the unit's translations when this was its last one.
    func set(_ index: Int, _ text: String) -> (Int, [String?])? {
        guard unitOf.indices.contains(index) else { return nil }
        let unit = unitOf[index]
        return state.withLock { state in
            guard state.results[index] == nil else { return nil }
            state.results[index] = text
            state.remaining[unit] -= 1
            guard state.remaining[unit] == 0, !state.done[unit] else { return nil }
            state.done[unit] = true
            return (unit, Array(state.results[ranges[unit]]))
        }
    }

    /// Texts with no translation yet.
    func missing() -> [Int] {
        state.withLock { state in state.results.indices.filter { state.results[$0] == nil } }
    }

    /// Units still missing a translation; they are counted as done from now on.
    func unfinished() -> [Int] {
        state.withLock { state in
            let left = state.done.indices.filter { !state.done[$0] }
            for unit in left { state.done[unit] = true }
            return left
        }
    }
}

struct TranslationTimeout: Error {}

/// How many translator calls of one job run now, and what to do once none does.
final class CallGauge: Sendable {
    private struct State {
        var live = 0
        var idle: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())

    func enter() {
        state.withLock { $0.live += 1 }
    }

    func leave() {
        let idle = state.withLock { state -> (@Sendable () -> Void)? in
            state.live -= 1
            guard state.live == 0 else { return nil }
            defer { state.idle = nil }
            return state.idle
        }
        idle?()
    }

    /// Calls `idle` once no call runs; false, without calling it, when none runs now.
    func whenIdle(_ idle: @escaping @Sendable () -> Void) -> Bool {
        state.withLock { state in
            guard state.live > 0 else { return false }
            state.idle = idle
            return true
        }
    }
}

/// Runs `operation`, but returns (throwing `TranslationTimeout`) once `limit` has passed, and at once when the task
/// is cancelled, without waiting for an operation that can't be stopped: its later results still arrive through
/// its own callbacks. `calls` counts the operation from its start to its real end.
func withTimeout(_ limit: Duration, calls: CallGauge? = nil, _ operation: @escaping @Sendable () async throws -> Void) async throws {
    let gate = Mutex<CheckedContinuation<Void, any Error>?>(nil)
    let work = Mutex<Task<Void, Never>?>(nil)
    let clock = Mutex<Task<Void, Never>?>(nil)
    @Sendable func finish(_ error: (any Error)?) {
        guard let continuation = gate.withLock({ value -> CheckedContinuation<Void, any Error>? in
            defer { value = nil }
            return value
        }) else { return }
        clock.withLock { $0?.cancel() }
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
    }
    try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            gate.withLock { $0 = continuation }
            guard !Task.isCancelled else {
                finish(CancellationError())
                return
            }
            calls?.enter()
            let task = Task {
                do {
                    try await operation()
                    finish(nil)
                } catch {
                    finish(error)
                }
                calls?.leave()
            }
            work.withLock { $0 = task }
            let timer = Task {
                do { try await Task.sleep(for: limit) } catch { return }
                finish(TranslationTimeout())
                task.cancel()
            }
            clock.withLock { $0 = timer }
        }
    } onCancel: {
        finish(CancellationError())
        work.withLock { $0?.cancel() }
    }
}
