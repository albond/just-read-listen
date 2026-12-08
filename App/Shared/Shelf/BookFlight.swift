import ReaderCore
import ReaderLayout
import SwiftUI

/// A book on its way between the shelf and the reader.
struct BookFlight {
    var book: Book
    /// Where the cover sits on the shelf, in screen coordinates.
    var from: CGRect
    /// 0 closed on the shelf, 1 open with the page filling the window.
    var progress: CGFloat
    var opacity: Double
    /// The page the reader will show (or was showing), drawn from the book's real text.
    var page: Image?
    /// Whether `page` is a spread of two columns: the film then ends on both open pages, one per half of the window.
    var spread = false
    #if os(tvOS)
    var selectedOnShelf: Book.ID?
    #endif
}

/// Where each cover is on screen, kept outside view state so scrolling the shelf redraws nothing.
final class CoverFrames {
    var rects: [Book.ID: CGRect] = [:]
    var window: CGSize = .zero
    var topInset: CGFloat = 0
    var bottomInset: CGFloat = 0
    /// The fold of an open foldable across the window, as the shelf measured it: the picture of a spread is split
    /// at it as the reader splits it.
    var fold: Fold?
}

/// Animated transition between the shelf and the reader: the book lifts off the shelf, opens and zooms into the
/// reader. Closing runs it backwards.
struct BookFlightView: View, Animatable {
    let book: Book
    let from: CGRect
    var progress: CGFloat
    let paper: Color
    let ink: Color
    let page: Image?
    var spread = false

    nonisolated var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    /// The book's proportions, as parts of the page width: how far the boards stand out past the pages (top,
    /// bottom and fore-edge), the thickness of the whole block of pages, and the thickness of a board.
    private static let overhang: CGFloat = 0.045
    private static let thickness: CGFloat = 0.075
    private static let boardEdge: CGFloat = 0.014
    /// The most sheets drawn for the pages already read.
    private static let sheetCount = 5

    private static func ease(_ x: CGFloat) -> CGFloat {
        let t = min(max(x, 0), 1)
        return t * t * (3 - 2 * t)
    }

    private static func clamp(_ x: CGFloat) -> CGFloat { min(max(x, 0), 1) }

    private static func mix(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
        CGRect(x: a.minX + (b.minX - a.minX) * t, y: a.minY + (b.minY - a.minY) * t,
               width: a.width + (b.width - a.width) * t, height: a.height + (b.height - a.height) * t)
    }

    /// A leaf of the book turned `angle` degrees on the spine, as a projection of the leaf's own frame (its spine at
    /// x = 0) onto the window. The leaf turns about the vertical line `spine` and is seen in perspective by a camera
    /// `depth` points over `camera`: a flat leaf (0° or 180°) keeps its exact size, and its spine edge never moves.
    static func hinge(angle: Double, spine: CGFloat, top: CGFloat, camera: CGPoint, depth: CGFloat) -> ProjectionTransform {
        let radians = angle * .pi / 180
        let s = CGFloat(sin(radians)), c = CGFloat(cos(radians))
        let d = max(depth, 1)
        var t = ProjectionTransform()
        t.m11 = c - camera.x * s / d
        t.m12 = -camera.y * s / d
        t.m13 = -s / d
        t.m21 = 0
        t.m22 = 1
        t.m23 = 0
        t.m31 = spine
        t.m32 = top
        t.m33 = 1
        return t
    }

    var body: some View {
        GeometryReader { proxy in
            let origin = proxy.frame(in: .global).origin
            let window = proxy.size
            let start = from.offsetBy(dx: -origin.x, dy: -origin.y)
            let p = Self.clamp(progress)
            let overhangs = 2 * Self.overhang + Self.thickness
            let across = 1 + Self.overhang + Self.thickness

            // Three stations of the right-hand page. On the shelf the cover is the front board: the page under it
            // starts at the spine, an overhang below the board's top. Open, the two boards lie side by side with the
            // spine on the window's centre line. At the end the page is the window (its right half for a spread).
            let shelfWidth = max(start.width / across, 1)
            let shelfPage = CGRect(x: start.minX, y: start.minY + Self.overhang * shelfWidth, width: shelfWidth,
                                   height: max(start.height - overhangs * shelfWidth, shelfWidth))
            let tall = shelfPage.height / shelfPage.width
            let openWidth = min(window.width * 0.46 / across, window.height * 0.62 / (tall + overhangs))
            let openPage = CGRect(x: window.width / 2,
                                  y: (window.height - openWidth * (tall + overhangs)) / 2 + Self.overhang * openWidth,
                                  width: openWidth, height: openWidth * tall)
            let finalPage = spread
                ? CGRect(x: window.width / 2, y: 0, width: window.width / 2, height: window.height)
                : CGRect(origin: .zero, size: window)
            let zoom = Self.ease((p - 0.48) / 0.52)
            let pageRect = Self.mix(Self.mix(shelfPage, openPage, Self.ease(p / 0.46)), finalPage, zoom)

            let w = pageRect.width, h = pageRect.height
            let spine = pageRect.minX
            let overhang = Self.overhang * w, thickness = Self.thickness * w, edge = max(Self.boardEdge * w, 1)
            let board = CGRect(x: spine, y: pageRect.minY - overhang, width: w + thickness + overhang,
                               height: h + thickness + 2 * overhang)
            let camera = CGPoint(x: spine, y: board.midY)
            let depth = board.width * 14

            // The cover first, then the sheets for the pages already read, one after another.
            let read = Self.clamp(book.progress)
            let count = read < 0.01 ? (spread ? 1 : 0) : max(1, Int((read * CGFloat(Self.sheetCount)).rounded()))
            let coverAngle = 180 * Double(Self.ease((p - 0.05) / 0.37))
            let angles = (0..<count).map { 180 * Double(Self.ease((p - 0.25 - 0.045 * CGFloat($0)) / 0.34)) }
            // The sheets carry the read part of the block from the right to the left.
            let gone = count == 0 ? 0 : angles.reduce(0) { $0 + Self.clamp(CGFloat($1) / 90) } / CGFloat(count)
            let arrived = count == 0 ? 0 : angles.reduce(0) { $0 + Self.clamp(CGFloat($1 - 90) / 90) } / CGFloat(count)
            let rightDepth = thickness * max(1 - read * gone, 0.06)
            let leftDepth = thickness * read * arrived

            let colour = CoverArt(seed: book.coverSeed, title: book.title).palette.background
            let rim = colour.mix(with: .black, by: 0.4)
            let lift = Self.ease(p / 0.3) * (1 - zoom)
            // How far the front board reaches past the spine as seen from above.
            let opened = CGFloat(max(0, -cos(coverAngle * .pi / 180)))
            let gutter = 1 - Self.ease((p - 0.62) / 0.34)
            let landed = (0..<count).filter { angles[$0] >= 90 }
            let standing = (0..<count).reversed().filter { angles[$0] < 90 }

            ZStack(alignment: .topLeading) {
                // The shelf falls back as the book comes forward.
                Color.black.opacity(0.28 * Double(Self.ease(p / 0.4)))

                // The book's shadow on what it lay on: tight on the shelf, wider and softer as it lifts.
                UnevenRoundedRectangle(cornerRadii: .init(topLeading: overhang, bottomLeading: overhang,
                                                          bottomTrailing: overhang, topTrailing: overhang))
                    .fill(Color.black.opacity(0.36 * Double(1 - zoom)))
                    .frame(width: board.width * (1 + opened), height: board.height)
                    .blur(radius: 1.5 + 0.07 * board.width * lift)
                    .offset(x: spine - board.width * opened + 0.02 * board.width * lift,
                            y: board.minY + 1 + 0.05 * board.height * lift)

                // The back board, and on it the block of pages still to read with the page the reader shows.
                slab(board, mirrored: false, colour: colour, rim: rim, edge: edge, overhang: overhang, visible: 1)
                BlockEdge(paper: paper, depth: rightDepth, mirrored: false)
                    .frame(width: w + rightDepth, height: h + rightDepth)
                    .offset(x: spine, y: pageRect.minY)
                pageFace(width: w, height: h, right: true)
                    .overlay(alignment: .leading) { gutterShade(width: w, strength: gutter, leading: true) }
                    .offset(x: spine, y: pageRect.minY)

                // The left half: the front board lying inside up, the pages already read on it.
                if coverAngle >= 90 {
                    slab(board.offsetBy(dx: -board.width, dy: 0), mirrored: true, colour: colour, rim: rim, edge: edge,
                         overhang: overhang, visible: Self.clamp(CGFloat(coverAngle - 160) / 20), rimOnly: true)
                    turning(angle: coverAngle, rect: board, camera: camera, depth: depth) {
                        coverFront(width: board.width, height: board.height, rim: rim)
                    } back: {
                        coverInside(width: board.width, height: board.height, colour: colour, overhang: overhang,
                                    gutter: gutter)
                    }
                }
                if leftDepth > 0.3 {
                    BlockEdge(paper: paper, depth: leftDepth, mirrored: true)
                        .frame(width: w + leftDepth, height: h + leftDepth)
                        .offset(x: spine - w - leftDepth, y: pageRect.minY)
                }
                // What has landed lies in the order it landed; what still stands on the right keeps the first to go on top.
                ForEach(landed, id: \.self) { order in
                    sheet(order, of: count, angle: angles[order], rect: pageRect, camera: camera, depth: depth, gutter: gutter)
                }
                ForEach(standing, id: \.self) { order in
                    sheet(order, of: count, angle: angles[order], rect: pageRect, camera: camera, depth: depth, gutter: gutter)
                }
                if coverAngle < 90 {
                    turning(angle: coverAngle, rect: board, camera: camera, depth: depth) {
                        coverFront(width: board.width, height: board.height, rim: rim)
                    } back: {
                        coverInside(width: board.width, height: board.height, colour: colour, overhang: overhang,
                                    gutter: gutter)
                    }
                }
            }
        }
        .ignoresSafeArea()
        // One picture, so it dissolves into the reader as a whole instead of layer by layer.
        .compositingGroup()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// A board lying flat with its edge showing below and to the outside; `rimOnly` draws just the edge, for the front
    /// board whose face is the turning leaf itself.
    @ViewBuilder
    private func slab(_ rect: CGRect, mirrored: Bool, colour: Color, rim: Color, edge: CGFloat, overhang: CGFloat,
                      visible: CGFloat, rimOnly: Bool = false) -> some View {
        let radius = overhang * 0.6
        let shape = UnevenRoundedRectangle(cornerRadii: .init(topLeading: mirrored ? radius : 0,
                                                              bottomLeading: mirrored ? radius : 0,
                                                              bottomTrailing: mirrored ? 0 : radius,
                                                              topTrailing: mirrored ? 0 : radius))
        shape.fill(rim)
            .frame(width: rect.width, height: rect.height)
            .offset(x: rect.minX + (mirrored ? -edge : edge), y: rect.minY + edge)
            .opacity(Double(visible))
        if !rimOnly {
            shape.fill(colour)
                .frame(width: rect.width, height: rect.height)
                .offset(x: rect.minX, y: rect.minY)
        }
    }

    /// One leaf on the hinge with the shadow it casts on what lies under it: `front` while it is on the right,
    /// `back` (drawn as it looks once landed on the left) after it passes upright.
    @ViewBuilder
    private func turning(angle: Double, rect: CGRect, camera: CGPoint, depth: CGFloat,
                         @ViewBuilder front: () -> some View, @ViewBuilder back: () -> some View) -> some View {
        let s = sin(angle * .pi / 180)
        let onRight = angle < 90
        // The shadow lies from the spine to just past the leaf's own edge as seen from above, darkest at the spine.
        let reach = min(rect.width * CGFloat(abs(cos(angle * .pi / 180)) + 0.32 * s), rect.width)
        if s > 0.01 {
            LinearGradient(stops: [.init(color: .black.opacity(0.30 * s), location: 0),
                                   .init(color: .black.opacity(0.12 * s), location: 0.65),
                                   .init(color: .clear, location: 1)],
                           startPoint: onRight ? .leading : .trailing, endPoint: onRight ? .trailing : .leading)
                .frame(width: max(reach, 1), height: rect.height)
                .offset(x: onRight ? rect.minX : rect.minX - reach, y: rect.minY)
        }
        Group {
            if onRight {
                front().overlay(Color.black.opacity(0.18 * s))
            } else {
                back().overlay(Color.black.opacity(0.22 * s)).scaleEffect(x: -1, y: 1)
            }
        }
        .frame(width: rect.width, height: rect.height)
        .projectionEffect(Self.hinge(angle: angle, spine: rect.minX, top: rect.minY, camera: camera, depth: depth))
    }

    /// One of the sheets that stand for the pages already read. The last to land is the left page of a spread.
    private func sheet(_ order: Int, of count: Int, angle: Double, rect: CGRect, camera: CGPoint, depth: CGFloat,
                       gutter: CGFloat) -> some View {
        turning(angle: angle, rect: rect, camera: camera, depth: depth) {
            TextLines(ink: ink, seed: order).background(paper)
                .overlay(alignment: .leading) { gutterShade(width: rect.width, strength: gutter, leading: true) }
        } back: {
            Group {
                if spread, order == count - 1, page != nil {
                    pageFace(width: rect.width, height: rect.height, right: false)
                } else {
                    TextLines(ink: ink, seed: order + 7).background(paper)
                }
            }
            .overlay(alignment: .trailing) { gutterShade(width: rect.width, strength: gutter, leading: false) }
        }
    }

    /// The front board: the cover, with the groove of the hinge near the spine and a thin edge round it.
    private func coverFront(width: CGFloat, height: CGFloat, rim: Color) -> some View {
        CoverView(book: book)
            .frame(width: width, height: height)
            .overlay(alignment: .leading) {
                LinearGradient(colors: [.black.opacity(0.22), .white.opacity(0.10), .black.opacity(0.14), .clear],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: width * 0.075)
            }
            .overlay { Rectangle().strokeBorder(rim.opacity(0.55), lineWidth: max(width * 0.006, 0.5)) }
    }

    /// The inside of the front board as it looks lying on the left: the cloth turned in round a pasted-down endpaper.
    private func coverInside(width: CGFloat, height: CGFloat, colour: Color, overhang: CGFloat, gutter: CGFloat) -> some View {
        let turnIn = overhang * 0.7
        return ZStack(alignment: .topTrailing) {
            colour
            colour.mix(with: .white, by: 0.78)
                .frame(width: width - turnIn, height: height - 2 * turnIn)
                .offset(y: turnIn)
                .overlay(alignment: .trailing) { gutterShade(width: width, strength: gutter, leading: false) }
        }
        .frame(width: width, height: height)
    }

    /// The page the reader shows: the real text when it is ready, drawn lines until then. A spread is cut in two:
    /// its right half on the right page, its left half on the last sheet to land on the left.
    @ViewBuilder
    private func pageFace(width: CGFloat, height: CGFloat, right: Bool) -> some View {
        if let page {
            if spread {
                page.resizable().aspectRatio(contentMode: .fill)
                    .frame(width: width * 2, height: height, alignment: .top).clipped()
                    .frame(width: width, height: height, alignment: right ? .trailing : .leading).clipped()
            } else {
                page.resizable().aspectRatio(contentMode: .fill)
                    .frame(width: width, height: height, alignment: .top).clipped()
            }
        } else {
            TextLines(ink: ink, seed: 3).background(paper).frame(width: width, height: height)
        }
    }

    /// The shade where a page bends down into the spine.
    private func gutterShade(width: CGFloat, strength: CGFloat, leading: Bool) -> some View {
        LinearGradient(colors: [.black.opacity(0.26), .black.opacity(0.07), .clear],
                       startPoint: leading ? .leading : .trailing, endPoint: leading ? .trailing : .leading)
            .frame(width: width * 0.14)
            .opacity(Double(strength))
            .allowsHitTesting(false)
    }
}

/// The block of pages seen from above at a slant: the top page fills the frame less `depth` on the right and at the
/// bottom, and the edges of the sheets under it show there (on the left and at the bottom when `mirrored`), as many
/// as the block is thick.
struct BlockEdge: View {
    let paper: Color
    let depth: CGFloat
    let mirrored: Bool

    var body: some View {
        Canvas { context, size in
            let d = min(depth, size.width, size.height)
            guard d > 0.2 else { return }
            let w = size.width - d, h = size.height - d
            if mirrored {
                context.translateBy(x: size.width, y: 0)
                context.scaleBy(x: -1, y: 1)
            }
            var outline = Path()
            outline.move(to: CGPoint(x: w, y: 0))
            outline.addLine(to: CGPoint(x: w + d, y: d))
            outline.addLine(to: CGPoint(x: w + d, y: h + d))
            outline.addLine(to: CGPoint(x: 0, y: h + d))
            outline.addLine(to: CGPoint(x: 0, y: h))
            outline.addLine(to: CGPoint(x: w, y: h))
            outline.closeSubpath()
            context.fill(outline, with: .color(paper))
            context.fill(outline, with: .color(.black.opacity(0.07)))
            var lines = Path()
            var step: CGFloat = 1.6
            while step < d {
                lines.move(to: CGPoint(x: w + step, y: step))
                lines.addLine(to: CGPoint(x: w + step, y: h + step))
                lines.addLine(to: CGPoint(x: 0, y: h + step))
                step += 1.6
            }
            context.stroke(lines, with: .color(.black.opacity(0.13)), lineWidth: 0.5)
            context.stroke(outline, with: .color(.black.opacity(0.22)), lineWidth: 0.6)
        }
    }
}

/// A page of text seen from a distance: lines and paragraphs, no letters. Used for sheets whose text is not on show.
struct TextLines: View {
    let ink: Color
    let seed: Int

    var body: some View {
        Canvas { context, size in
            var state = UInt64(truncatingIfNeeded: seed &* 7919 &+ 17)
            func next() -> CGFloat {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return CGFloat(state >> 40) / CGFloat(1 << 24)
            }
            let margin = size.width * 0.11
            let pitch = max(size.height / 30, 3)
            var y = size.height * 0.09
            var left = 4 + Int(next() * 5)
            while y < size.height * 0.92 {
                let last = left == 0
                let width = (size.width - margin * 2) * (last ? 0.35 + next() * 0.4 : 0.94 + next() * 0.06)
                context.fill(Path(roundedRect: CGRect(x: margin, y: y, width: width, height: pitch * 0.34), cornerRadius: pitch * 0.17),
                             with: .color(ink.opacity(0.22)))
                y += pitch
                if last {
                    y += pitch * 0.6
                    left = 3 + Int(next() * 6)
                } else {
                    left -= 1
                }
            }
        }
    }
}

/// Draws the screen the reader shows for a book, from the same layout the reader itself uses: the text area comes
/// from the reader's one layout (`ReaderGeometry.plan`), for the situation a window of this size settles in, with
/// the strip kept clear at the top of this window's shape and the shelf's fold.
enum ReaderSnapshot {
    /// The reader's layout of a window of `window`, as its pages or its column will have it.
    private struct Screen {
        var profile: LayoutProfile
        var plan: ReaderGeometry.Plan
        /// The strip above the text, where the picture's text area begins.
        var top: CGFloat
        /// Pages (a spread, or the situation reads in pages); a scrolling column otherwise.
        var pages: Bool
    }

    /// The strip kept clear above the text in a picture of the whole window: on iOS the status bar and sensor
    /// housing as remembered for this window's shape (never the navigation bar, which floats over the text); on
    /// the Mac the toolbar the reader's view lies under.
    private static func layoutTop(_ topInset: CGFloat) -> CGFloat {
        #if os(macOS)
        topInset
        #else
        LayoutMemory.shared.frontTopInset
        #endif
    }

    /// The height of the status line under one column, which grows with the text size as the reader's does.
    private static func statusLineHeight(_ environment: EnvironmentValues) -> CGFloat {
        #if os(iOS)
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(environment.dynamicTypeSize))
        return UIFontMetrics(forTextStyle: .caption1).scaledValue(for: StatusLine.height, compatibleWith: traits)
        #else
        StatusLine.height
        #endif
    }

    private static func screen(settings: AppSettings, environment: EnvironmentValues, window: CGSize, topInset: CGFloat,
                               bottomInset: CGFloat, fold: Fold?) -> Screen {
        // The situation the reader's window will settle in: near square, the one the last window of this kind settled on.
        let key = DeviceShape.shared.key(for: window, previous: LayoutMemory.shared.previousSituation(kind: .of(size: window)))
        let profile = settings.profile(for: key)
        let two = profile.columns == 2
            && ColumnPlan.fitsTwo(width: window.width, margins: profile.margins, fontSize: settings.shownFontSize, fold: fold)
        let statusLine: CGFloat = two ? ColumnFooters.height : settings.statusLine.isEmpty ? 0 : statusLineHeight(environment)
        let plan = ReaderGeometry.plan(settings.geometryInputs(size: window, topInset: layoutTop(topInset), bottomInset: bottomInset,
                                                               statusLine: statusLine, profile: profile, columns: two ? 2 : 1,
                                                               exact: true, fold: fold))
        return Screen(profile: profile, plan: plan, top: layoutTop(topInset), pages: two || settings.readerMode(for: profile) == .pages)
    }

    /// Whether the reader shows two columns side by side in a window this size, and so the snapshot is a spread.
    static func showsSpread(settings: AppSettings, environment: EnvironmentValues, window: CGSize, fold: Fold?) -> Bool {
        screen(settings: settings, environment: environment, window: window, topInset: 0, bottomInset: 0, fold: fold).plan.spread
    }

    /// Opening snapshot: paginates or lays out off `@MainActor` so the opening animation never stutters.
    static func openingImage(model: ReaderModel, block: Int, settings: AppSettings, environment: EnvironmentValues,
                             window: CGSize, topInset: CGFloat, bottomInset: CGFloat = 0, fold: Fold? = nil) async -> Image? {
        // A book of fixed pages shown Original flies as its cover, as a comic does: its blocks are the text layer behind
        // the pictures, which set in a text font would show a page the book never looks like.
        guard window.width > 40, window.height > 40, !model.blocks.isEmpty, model.content?.pageBook == nil else { return nil }
        let screen = screen(settings: settings, environment: environment, window: window, topInset: topInset,
                            bottomInset: bottomInset, fold: fold)
        if screen.pages {
            return await openingPages(model: model, block: block, settings: settings, environment: environment, screen: screen,
                                      window: window)
        }
        let theme = settings.readerTheme
        var scheme = environment
        if let forced = theme.colorScheme { scheme.colorScheme = forced }
        let ink = theme.ink.resolve(in: scheme).cgColor
        let margins = screen.plan.columns.margins
        let width = screen.plan.textSize.width
        let top = screen.top, lead = margins.top
        let first = min(max(block, 0), model.blocks.count - 1)
        let typography = settings.typography(ink: ink, language: model.content?.metadata.language)
        let offset = block == model.currentBlock ? model.currentOffset : 0
        let scale = environment.displayScale
        let blocks = model.blocks, fonts = model.fonts, chapter = model.chapter
        let shelved = model.layouts[ChapterLayoutKey(chapter: chapter, width: width, typography: typography, scale: scale)] as? FlowLayout
        let prepared: (layout: FlowLayout, top: CGFloat) = await Task.detached(priority: .userInitiated) {
            // The whole chapter, as the column lays it out: never a part of it, whose lines could break otherwise.
            let layout = shelved ?? {
                let segments = Paginator.segments(blocks: blocks, range: nil, typography: typography, fonts: fonts)
                return FlowLayout(segments: segments, blockCount: blocks.count, width: width, typography: typography,
                                  scale: scale, lazyPictures: true)
            }()
            let at: CGFloat
            if first > 0 || offset > 0 {
                at = layout.top(block: first, offset: offset) - (top + lead)
            } else {
                at = -(top + lead)
            }
            layout.decodePictures(top: at, height: window.height)
            return (layout, at)
        }.value
        guard !Task.isCancelled else { return nil }
        return renderFlow(layout: prepared.layout, top: prepared.top, model: model, theme: theme, scheme: scheme,
                          margins: margins, window: window, topInset: top,
                          centerX: window.width / 2 + (margins.left - margins.right) / 2)
    }

    /// Closing snapshot: reuses the live or shelved `FlowLayout` (`lazyPictures: true`) without re-typesetting or
    /// synchronously decoding images on `@MainActor`; only when neither fits is the page set again, pictures and all.
    static func closingImage(model: ReaderModel, block: Int, viewTop: CGFloat?, cachedLayout: FlowLayout?,
                             settings: AppSettings, environment: EnvironmentValues, window: CGSize, topInset: CGFloat,
                             bottomInset: CGFloat = 0, fold: Fold? = nil) -> Image? {
        // A book of fixed pages shown Original lands as its cover (`openingImage`).
        guard window.width > 40, window.height > 40, !model.blocks.isEmpty, model.content?.pageBook == nil else { return nil }
        let screen = screen(settings: settings, environment: environment, window: window, topInset: topInset,
                            bottomInset: bottomInset, fold: fold)
        if screen.pages {
            return closingPages(model: model, block: block, settings: settings, environment: environment, screen: screen,
                                window: window)
        }
        let theme = settings.readerTheme
        var scheme = environment
        if let forced = theme.colorScheme { scheme.colorScheme = forced }
        let ink = theme.ink.resolve(in: scheme).cgColor
        let margins = screen.plan.columns.margins
        let width = screen.plan.textSize.width
        let top = screen.top, lead = margins.top
        let typography = settings.typography(ink: ink, language: model.content?.metadata.language)
        let scale = environment.displayScale
        let reused: FlowLayout? = {
            if let cachedLayout, abs(cachedLayout.width - width) < 1, cachedLayout.typography == typography {
                return cachedLayout
            }
            let key = ChapterLayoutKey(chapter: model.chapter, width: width, typography: typography, scale: scale)
            return model.layouts[key] as? FlowLayout
        }()
        let first = min(max(block, 0), model.blocks.count - 1)
        let layout = reused ?? {
            let range = viewTop == nil ? first..<min(first + 60, model.blocks.count) : nil
            let segments = Paginator.segments(blocks: model.blocks, range: range, typography: typography, fonts: model.fonts)
            // A layout made here has frames the picture cache has never seen, so it decodes the pictures of the
            // page it draws; only the reused layouts can count on the ones the reader just showed.
            return FlowLayout(segments: segments, blockCount: model.blocks.count, width: width, typography: typography,
                              scale: scale, lazyPictures: false)
        }()
        let at: CGFloat
        if let viewTop {
            at = viewTop
        } else if first > 0 || model.currentOffset > 0 {
            at = layout.top(block: first, offset: block == model.currentBlock ? model.currentOffset : 0) - (top + lead)
        } else {
            at = -(top + lead)
        }
        let centerX = viewTop == nil ? window.width / 2 + (margins.left - margins.right) / 2 : model.viewCenterX
        return renderFlow(layout: layout, top: at, model: model, theme: theme, scheme: scheme, margins: margins,
                          window: window, topInset: top, centerX: centerX)
    }

    private static func renderFlow(layout: FlowLayout, top: CGFloat, model: ReaderModel, theme: ReaderTheme,
                                   scheme: EnvironmentValues, margins: TextMargins, window: CGSize, topInset: CGFloat,
                                   centerX: CGFloat?) -> Image? {
        let lead = margins.top
        // As the reader draws them: over the translation where the book is read in one.
        let paint = MarkPaint(marks: model.shownHighlights.filter { $0.chapter == model.chapter }, colours: HighlightColour.cgColors)
        let renderer = ImageRenderer(content: FlowScreen(layout: layout, top: top, size: window, paper: theme.paper,
                                                         centerX: centerX, blankTop: topInset + lead,
                                                         blankBottom: margins.bottom, paint: paint)
            .environment(\.colorScheme, scheme.colorScheme))
        renderer.scale = scheme.displayScale
        return renderer.cgImage.map { Image(decorative: $0, scale: scheme.displayScale) }
    }

    private static func openingPages(model: ReaderModel, block: Int, settings: AppSettings, environment: EnvironmentValues,
                                     screen: Screen, window: CGSize) async -> Image? {
        guard let spec = pageSpec(model: model, block: block, settings: settings, environment: environment, screen: screen) else { return nil }
        let blocks = model.blocks, fonts = model.fonts, endsBook = !model.hasNext, rules = model.pageRules
        let chapter = model.chapter, place = spec.place, atEnd = spec.atEnd, closing = spec.closing
        let textSize = spec.plan.textSize, typography = spec.typography, spread = spec.spread
        let scale = spec.scheme.displayScale
        // The chapter set here is kept by the model: the reader that opens next cuts its pages from it.
        let kept = model.columns, shelf = model.shelf
        let key = OpeningCutKey(load: model.loadToken, chapter: chapter, textSize: textSize, spread: spread,
                                typography: typography, atEnd: atEnd, endsBook: endsBook)
        // The chapter's table the page index keeps for this width: the pages are cut from it and only the lines shown
        // are shaped.
        let stored = await LineIndex.shared.storedTable(model, chapter: chapter, blocks: blocks, width: textSize.width,
                                                        typography: typography)
        let (cut, index, failed) = await Task.detached(priority: .userInitiated) {
            func open(_ stored: LineTable?) -> (ChapterPages, Int) {
                let cut = Paginator.pages(blocks: blocks, size: textSize, typography: typography, fonts: fonts, endsBook: endsBook,
                                          chapter: chapter, spread: spread, atEnd: atEnd, columns: kept, stored: stored, shelf: shelf)
                let index = cut.opening(at: place, spread: spread, atEnd: atEnd, closing: closing)
                let shown = spread ? [index, index + 1] : [index]
                for at in shown {
                    switch cut.pages[safe: at]?.kind {
                    case .image(let picture)?: _ = picture.image(frame: BookImage.frame(of: picture, in: textSize), scale: scale)
                    case .text(let lines)?: _ = lines.all
                    default: break
                    }
                }
                return (cut, index)
            }
            let first = open(stored)
            // A line shaped from the table was not what it says: the chapter is set by a search instead.
            guard let column = first.0.column, column.isGiven, column.checkFailed else { return (first.0, first.1, false) }
            kept.remove(ChapterColumnKey(chapter: chapter, width: textSize.width, typography: typography))
            shelf.tables.remove(ChapterTableKey(chapter: chapter, width: textSize.width, typography: typography))
            let searched = open(nil)
            return (searched.0, searched.1, true)
        }.value
        if failed { LineIndex.shared.checkFailed(model, width: textSize.width, typography: typography) }
        guard !Task.isCancelled else { return nil }
        // The reader's pages are these very ones when its first plan is this one: the book opens on a single cut. Not
        // when replacement rules arrived meanwhile (a sync): those pages show the old words.
        if model.pageRules == rules { model.openingCut.hand(cut, for: key) }
        return renderPages(cut: cut, index: index, model: model, spec: spec, window: window)
    }

    private static func closingPages(model: ReaderModel, block: Int, settings: AppSettings, environment: EnvironmentValues,
                                     screen: Screen, window: CGSize) -> Image? {
        guard let spec = pageSpec(model: model, block: block, settings: settings, environment: environment, screen: screen) else { return nil }
        let cut = Paginator.pages(blocks: model.blocks, size: spec.plan.textSize, typography: spec.typography,
                                  fonts: model.fonts, endsBook: !model.hasNext, chapter: model.chapter,
                                  spread: spec.spread, atEnd: spec.atEnd, columns: model.columns)
        let index = cut.opening(at: spec.place, spread: spec.spread, atEnd: spec.atEnd, closing: spec.closing)
        return renderPages(cut: cut, index: index, model: model, spec: spec, window: window)
    }

    private struct PageSpec {
        var theme: ReaderTheme
        var scheme: EnvironmentValues
        var ink: CGColor
        var top: CGFloat
        var spread: Bool
        var area: CGSize
        var plan: ColumnPlan
        var typography: Typography
        var place: (block: Int, offset: Int)
        /// Cut from the chapter's start and shown as the reader shows them (`PagedChapter.layout()`): the chapter's
        /// last page when it was opened at its end or the place is past its text, the closing page of the book then.
        var atEnd: Bool
        var closing: Bool
    }

    private static func pageSpec(model: ReaderModel, block: Int, settings: AppSettings, environment: EnvironmentValues,
                                 screen: Screen) -> PageSpec? {
        let theme = settings.readerTheme
        var scheme = environment
        if let forced = theme.colorScheme { scheme.colorScheme = forced }
        let ink = theme.ink.resolve(in: scheme).cgColor
        let plan = screen.plan.columns
        guard plan.textSize.width > 40, plan.textSize.height > 40 else { return nil }
        let typography = settings.typography(ink: ink, language: model.content?.metadata.language)
        let place = (block: block, offset: block == model.currentBlock ? model.currentOffset : 0)
        let pastText = model.placeIsPastText
        return PageSpec(theme: theme, scheme: scheme, ink: ink, top: screen.top, spread: screen.plan.spread,
                        area: screen.plan.area, plan: plan, typography: typography, place: place,
                        atEnd: model.openedAtEnd || pastText, closing: pastText && !model.hasNext)
    }

    private static func renderPages(cut: ChapterPages, index: Int, model: ReaderModel, spec: PageSpec, window: CGSize) -> Image? {
        let pages = cut.pages
        guard !pages.isEmpty else { return nil }
        let paint = MarkPaint(marks: model.highlights, colours: HighlightColour.cgColors)
        let pageSize = spec.plan.pageSize, textSize = spec.plan.textSize
        func face(_ at: Int) -> some View {
            PageFace(page: pages[safe: at], textSize: textSize, paper: spec.theme.paper,
                     shift: spec.plan.shift(column: spec.plan.column(ofPage: at)),
                     paint: paint, ink: spec.ink, finish: {})
                .frame(width: pageSize.width, height: pageSize.height)
        }
        let screen = ZStack(alignment: .topLeading) {
            spec.theme.paper
            HStack(spacing: 0) {
                face(index)
                if spec.spread { face(index + 1) }
            }
            .offset(x: spec.plan.pageOrigin, y: spec.top)
            if spec.spread { Palette.line.frame(width: 1, height: spec.area.height).offset(x: spec.plan.spine, y: spec.top) }
        }
        .frame(width: window.width, height: window.height)
        .environment(\.colorScheme, spec.scheme.colorScheme)
        let renderer = ImageRenderer(content: screen)
        renderer.scale = spec.scheme.displayScale
        return renderer.cgImage.map { Image(decorative: $0, scale: spec.scheme.displayScale) }
    }
}
