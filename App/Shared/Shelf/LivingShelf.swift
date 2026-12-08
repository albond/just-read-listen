import Combine
import LivingShelf
import ReaderCore
import SwiftUI

extension View {
    /// The living shelf over a shelf's scroll view: after the shelf is left alone a while, letters from the book
    /// titles come out of the covers and go about their business. A touch anywhere sends them home; a flick of
    /// the shelf puffs them away. `books` are the books shown as covers (none in the list layout).
    func livingShelf(frames: CoverFrames, books: [Book]) -> some View {
        modifier(LivingShelfModifier(frames: frames, books: books))
    }
}

private struct LivingShelfModifier: ViewModifier {
    let frames: CoverFrames
    let books: [Book]
    @Environment(AppSettings.self) private var settings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var director = LivingShelfDirector()
    @State private var visible = false
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    private var gate: LivingShelfGate {
        LivingShelfGate(enabled: settings.livingShelf, lowPower: lowPower, reduceMotion: reduceMotion,
                        active: scenePhase == .active, visible: visible, books: books.count)
    }

    // The same views whether it is on or off, so turning it on or off never rebuilds the shelf under it.
    func body(content: Content) -> some View {
        content
            .overlay { LivingShelfLayer(director: director) }
            .onScrollGeometryChange(for: ScrollReading.self) {
                ScrollReading(offset: $0.contentOffset.y, viewport: $0.containerSize.height)
            } action: { _, now in
                if settings.livingShelf { director.scrolled(to: now.offset, viewport: now.viewport) }
            }
            .background {
                if settings.livingShelf {
                    LivingShelfTouches { director.touched() }.allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .onAppear {
                director.frames = frames
                visible = true
            }
            .onDisappear { visible = false }
            // Posted on a background queue; the state is read on the main one.
            .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).receive(on: DispatchQueue.main)) { _ in
                lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            }
            .onChange(of: settings.livingShelf ? books.map(\.id) : [], initial: true) { _, _ in
                director.cast = settings.livingShelf ? books.map { ($0.id, $0.title) } : []
            }
            .onChange(of: gate, initial: true) { _, gate in director.gate = gate }
    }
}

private struct ScrollReading: Equatable {
    var offset: CGFloat
    var viewport: CGFloat
}

/// Decides when the letters play and keeps their world; the layer draws it.
@Observable
final class LivingShelfDirector {
    /// The letters are on screen and the layer redraws every frame.
    private(set) var running = false
    @ObservationIgnored var frames: CoverFrames?
    @ObservationIgnored var cast: [(id: Book.ID, title: String)] = []
    /// Where the drawing layer is, in screen points, and its size.
    @ObservationIgnored var layer: CGRect = .zero
    @ObservationIgnored private(set) var world: ShelfWorld?
    /// Every glyph the letters use, and the z's of the sleepers.
    @ObservationIgnored private(set) var alphabet: [Character] = []
    @ObservationIgnored private var homes: [Book.ID] = []
    @ObservationIgnored private var lastFrame: Date?
    @ObservationIgnored private var lastBump = Date()
    @ObservationIgnored private var sleeper: Task<Void, Never>?
    @ObservationIgnored private var speedometer = ScrollSpeedometer()
    @ObservationIgnored var gate = LivingShelfGate(enabled: false, lowPower: false, reduceMotion: false, active: false, visible: false, books: 0) {
        didSet {
            guard gate != oldValue else { return }
            if gate.allowsPlay { bump() } else { stop() }
        }
    }

    /// A touch anywhere in the app: everyone runs home.
    func touched() {
        bump()
        if running { world?.recall() }
    }

    /// The shelf scrolled: a flick puffs the letters away, a slow scroll sends them home.
    func scrolled(to offset: CGFloat, viewport: CGFloat) {
        let speed = speedometer.add(offset: offset, time: ProcessInfo.processInfo.systemUptime)
        bump()
        guard running else { return }
        if ScrollSpeedometer.isSharp(speed: speed, viewport: viewport) { world?.puff() } else { world?.recall() }
    }

    /// One frame: the covers' places, a step of the world, and what to draw.
    func frame(at date: Date) -> (sprites: [ShelfSprite], puffs: [ShelfPuff], unit: Double) {
        guard var world else { return ([], [], 0) }
        let dt = lastFrame.map { date.timeIntervalSince($0) } ?? 0
        lastFrame = date
        let (rects, bounds) = places()
        world.move(homes: rects, bounds: bounds)
        world.step(dt)
        self.world = world
        if world.isSettled {
            // Everyone is home or gone: stop drawing, and wait for the next quiet spell.
            Task { @MainActor in self.finish() }
        }
        return (world.sprites, world.puffs, world.scene.unit)
    }

    // MARK: Waiting for a quiet shelf

    private func bump() {
        lastBump = Date()
        guard gate.allowsPlay, sleeper == nil else { return }
        sleeper = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                let wait = LivingShelfGate.idleDelay - Date().timeIntervalSince(self.lastBump)
                if wait <= 0 {
                    self.sleeper = nil
                    self.wake()
                    return
                }
                try? await Task.sleep(for: .seconds(wait))
            }
        }
    }

    private func wake() {
        guard gate.allowsPlay, !running else { return }
        let (rects, bounds) = places(all: true)
        let shown = rects.keys.sorted()
        guard !shown.isEmpty, bounds.width > 0, bounds.height > 0 else { return bump() }
        // A letter is about a sixth of a cover wide.
        let widths = shown.compactMap { rects[$0]?.width }.sorted()
        let unit = Double(widths[widths.count / 2]) * 0.17
        // Room for about one letter per eight letter-squares of shelf, never a swarm.
        let room = Int(Double(bounds.width * bounds.height) / (unit * unit * 8))
        // Only books in sight send letters out.
        let titles = homes.indices.map { index in rects[index] == nil ? "" : cast.first { $0.id == homes[index] }?.title ?? "" }
        let glyphs = ShelfCasting.glyphs(titles: titles, limit: min(max(room, 6), 48))
        var homeRects = homes.indices.map { rects[$0] ?? .null }
        for i in homeRects.indices where homeRects[i].isNull { homeRects[i] = CGRect(x: -10_000, y: -10_000, width: 0, height: 0) }
        world = ShelfWorld(glyphs: glyphs, homes: homeRects, bounds: bounds, unit: unit, seed: UInt64.random(in: 0...UInt64.max))
        alphabet = Array(Set(glyphs.joined())).sorted() + ["z"]
        lastFrame = nil
        running = true
    }

    private func finish() {
        guard running, world?.isSettled != false else { return }
        stop()
        bump()
    }

    private func stop() {
        sleeper?.cancel()
        sleeper = nil
        running = false
        world = nil
        lastFrame = nil
    }

    /// The covers in sight, in the layer's points, by their index among the homes. `all` starts the list of
    /// homes over from the books shown now.
    private func places(all: Bool = false) -> (rects: [Int: CGRect], bounds: CGRect) {
        let bounds = CGRect(origin: .zero, size: layer.size)
        if all { homes = cast.map(\.id) }
        var rects: [Int: CGRect] = [:]
        guard let frames else { return (rects, bounds) }
        for (index, id) in homes.enumerated() {
            guard let rect = frames.rects[id] else { continue }
            let local = rect.offsetBy(dx: -layer.minX, dy: -layer.minY)
            // A cover far off screen keeps its last place; at the start only covers in sight count.
            if !all || local.intersects(bounds) { rects[index] = local }
        }
        return (rects, bounds)
    }
}
