import CoreGraphics
import Foundation
import ReaderCore
import Synchronization

/// Draws the pages of a book for the screen and keeps what it drew. Pictures are kept up to a number of bytes,
/// the least recently used going first; the same picture asked for twice while it is being drawn is drawn once;
/// a picture nobody waits for any more stops drawing. Only a few pages draw at a time, so the page on screen is
/// not held up by pages drawn ahead, and small pictures (thumbnails, margin probes) have lanes of their own.
public final class PageRenderer: Sendable {
    /// What a picture is: a page, or a part of it, at a size in pixels.
    public struct Key: Hashable, Sendable {
        public var page: Int
        public var width: Int
        public var height: Int
        /// The part of the page in whole page points, nil for the whole page.
        public var region: [Int]?

        public init(_ request: PageRenderRequest) {
            page = request.page
            width = request.pixelWidth
            height = request.pixelHeight
            if let rect = PageRenderRequest.sanitized(request.region),
               let x = Self.coordinate(rect.origin.x), let y = Self.coordinate(rect.origin.y),
               let w = Self.coordinate(rect.size.width), let h = Self.coordinate(rect.size.height) {
                region = [x, y, w, h]
            } else {
                region = nil
            }
        }

        fileprivate init(sentinel: Int) {
            page = sentinel
            width = 0
            height = 0
            region = nil
        }

        private static func coordinate(_ value: CGFloat) -> Int? {
            guard value.isFinite else { return nil }
            let rounded = value.rounded()
            if rounded <= CGFloat(Int.min / 2) { return Int.min / 2 }
            if rounded >= CGFloat(Int.max / 2) { return Int.max / 2 }
            return Int(rounded)
        }
    }

    /// Which line a picture waits in.
    public enum Lane: Int, Sendable, CaseIterable {
        /// Pages on screen and the ones next to them.
        case page
        /// Small pictures of pages: thumbnails and the probes margins are measured on.
        case small
    }

    private struct Flight {
        let id: Int
        let task: Task<CGImage, Error>
        var waiters: Int
    }

    private struct State {
        var flights: [Key: Flight] = [:]
        var nextFlight = 0
    }

    private static let trimSentinelKey = Key(sentinel: Int.min)
    private static let trimSentinelImage: CGImage? = ComicImage.blank(width: 1, height: 1)

    public let book: any PageBook
    public let byteLimit: Int
    private let cache: CostCache<Key, CGImage>
    private let state = Mutex(State())
    private let gates: [RenderGate]

    /// `byteLimit` bounds the pictures kept; `pagesAtOnce` and `smallAtOnce` how many pictures of each lane draw
    /// at the same time.
    public init(book: any PageBook, byteLimit: Int, pagesAtOnce: Int = 3, smallAtOnce: Int = 2) {
        self.book = book
        self.byteLimit = max(byteLimit, 0)
        cache = CostCache(limit: self.byteLimit)
        gates = [RenderGate(width: pagesAtOnce), RenderGate(width: smallAtOnce)]
    }

    /// How many bytes the kept pictures take.
    public var byteCount: Int { cache.cost }
    /// How many pictures are kept.
    public var count: Int { cache.count }
    /// How many pictures are being drawn or wait to be.
    public var drawing: Int { state.withLock { $0.flights.count } }

    /// A picture already drawn, if there is one; it counts as just used.
    public func cached(_ request: PageRenderRequest) -> CGImage? {
        cache.value(for: Key(request))
    }

    /// The largest picture kept of a page, or of the same part of it, whatever its size; for a stand-in while the
    /// right size is drawn.
    public func anyImage(ofPage page: Int, region: CGRect? = nil) -> CGImage? {
        let part = Key(PageRenderRequest(page: page, pixelSize: CGSize(width: 1, height: 1), region: region)).region
        guard let best = cache.keys.filter({ $0.width > 0 && $0.page == page && $0.region == part })
            .max(by: { $0.width < $1.width }) else {
            return nil
        }
        return cache.value(for: best)
    }

    /// The picture for a request: kept, or drawn now. Throws `CancellationError` when the task asking is
    /// cancelled, or what the book throws when the page cannot be drawn.
    public func image(_ request: PageRenderRequest, lane: Lane = .page, priority: TaskPriority = .userInitiated) async throws -> CGImage {
        if let image = cached(request) { return image }
        try Task.checkCancellation()
        let key = Key(request)
        let flight: Flight = state.withLock { state in
            if var known = state.flights[key] {
                known.waiters += 1
                state.flights[key] = known
                return known
            }
            state.nextFlight += 1
            let id = state.nextFlight
            let gate = gates[lane.rawValue]
            // Pictures for the screen go before pictures drawn ahead in the line.
            let urgent = priority >= .userInitiated
            let task = Task.detached(priority: priority) { [book] () throws -> CGImage in
                try await gate.enter(urgent: urgent)
                defer { Task { await gate.leave() } }
                try Task.checkCancellation()
                return try book.render(request)
            }
            let made = Flight(id: id, task: task, waiters: 1)
            state.flights[key] = made
            return made
        }
        do {
            let image = try await withTaskCancellationHandler {
                try await flight.task.value
            } onCancel: {
                self.leave(key, flight: flight.id)
            }
            finish(key, flight: flight.id, image: image)
            return image
        } catch {
            state.withLock { state in
                if state.flights[key]?.id == flight.id, flight.task.isCancelled || !(error is CancellationError) {
                    state.flights[key] = nil
                }
            }
            throw error
        }
    }

    /// Draws pictures ahead in the caller's task, one after another; they are kept for when they are asked for.
    /// Cancelling the caller stops the picture being drawn and the rest, and they wait behind pictures for the
    /// screen.
    public func drawAhead(_ requests: [PageRenderRequest], lane: Lane = .page) async {
        for request in requests {
            guard !Task.isCancelled else { return }
            _ = try? await image(request, lane: lane, priority: .utility)
        }
    }

    /// Draws pictures ahead without the caller waiting; cancelling the task returned stops them.
    public func prefetch(_ requests: [PageRenderRequest], lane: Lane = .page) -> Task<Void, Never> {
        Task.detached(priority: .utility) { [self] in await drawAhead(requests, lane: lane) }
    }

    /// Lets go of pictures: all of them, or only enough to come under `fraction` of the limit, the least recently
    /// used first. For memory warnings and the app going to the background.
    public func purge(keeping fraction: Double = 0) {
        guard fraction.isFinite, fraction > 0 else {
            cache.purge()
            return
        }
        guard fraction < 1, byteLimit > 0 else { return }
        let target = max(Int((Double(byteLimit) * fraction).rounded(.down)), 0)
        guard cache.cost > target, let sentinel = Self.trimSentinelImage else {
            if target == 0 { cache.purge() }
            return
        }
        state.withLock { _ in
            let wedge = byteLimit - target
            cache.set(sentinel, for: Self.trimSentinelKey, cost: wedge)
            cache.remove(Self.trimSentinelKey)
        }
    }

    /// Drops every picture of pages not in `pages`; the pages around the one on screen stay.
    public func keepOnly(pages: Set<Int>) {
        for key in cache.keys where key.width > 0 && !pages.contains(key.page) {
            cache.remove(key)
        }
    }

    private func finish(_ key: Key, flight id: Int, image: CGImage) {
        state.withLock { state in
            if state.flights[key]?.id == id { state.flights[key] = nil }
        }
        guard !cache.contains(key) else { return }
        let bytes = image.bytesPerRow * image.height
        // A picture larger than the whole limit is handed over but not kept.
        guard bytes <= byteLimit else { return }
        cache.set(image, for: key, cost: bytes)
    }

    /// One waiter gave up; with nobody left the drawing stops.
    private func leave(_ key: Key, flight id: Int) {
        let cancel: Task<CGImage, Error>? = state.withLock { state in
            guard var flight = state.flights[key], flight.id == id else { return nil }
            flight.waiters -= 1
            if flight.waiters > 0 {
                state.flights[key] = flight
                return nil
            }
            state.flights[key] = nil
            return flight.task
        }
        cancel?.cancel()
    }
}

/// Lets only so many drawings run at once; the others wait their turn, urgent ones (pictures for the screen) before
/// the rest, each kind in order. A waiter that is cancelled leaves the line at once.
actor RenderGate {
    private struct Waiter {
        let id: Int
        let urgent: Bool
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let width: Int
    private var running = 0
    private var waiting: [Waiter] = []
    private var nextID = 0

    init(width: Int) {
        self.width = max(width, 1)
    }

    /// How many wait for a place.
    var queued: Int { waiting.count }

    func enter(urgent: Bool = true) async throws {
        if running < width, waiting.isEmpty {
            running += 1
            return
        }
        nextID += 1
        let id = nextID
        let granted = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    waiting.append(Waiter(id: id, urgent: urgent, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
        // A place handed over by `leave` is already counted as running.
        guard granted else { throw CancellationError() }
        if Task.isCancelled {
            leave()
            throw CancellationError()
        }
    }

    func leave() {
        guard !waiting.isEmpty else {
            running = max(running - 1, 0)
            return
        }
        let next = waiting.firstIndex { $0.urgent } ?? 0
        waiting.remove(at: next).continuation.resume(returning: true)
    }

    private func cancel(_ id: Int) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(returning: false)
    }
}
