import Formats
import ReaderCore
import SwiftUI

/// One page as it is shown: its picture drawn for the size on screen, a sharper picture of the part in sight
/// while it is zoomed, and the marks on its text. Drawing starts when the tile appears and stops when it goes.
struct PageTile: View {
    let pager: PageReaderModel
    let item: ScreenGeometry.Item
    /// The size the page is shown at now, zoom included.
    let shown: CGSize
    /// The part of the tile in sight while zoomed, as a share of it; nil when the whole picture is sharp enough.
    var detail: CGRect?
    /// How much the whole screen is zoomed over `shown`, for the sharp picture of the part in sight.
    var zoom: CGFloat = 1
    var marks: [PageMark] = []

    @Environment(\.displayScale) private var displayScale
    @Environment(AppSettings.self) private var settings
    @State private var image: CGImage?
    @State private var sharp: (share: CGRect, image: CGImage)?
    @State private var failed = false

    private var request: PageRenderRequest {
        pager.request(page: item.page, region: item.region, size: item.size, scale: displayScale)
    }

    /// The theme's colours the page is shown in ("Match theme"), nil for its own.
    private var tone: PageTone? { pager.tone }

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Paper while the picture is drawn, so the page is never a hole. White here: in the theme's colours the
            // whole page is turned, paper with it.
            Rectangle().fill(Color.white)
            if let shownImage = image ?? pager.renderer.cached(request) ?? pager.renderer.anyImage(ofPage: item.page, region: request.region) {
                Image(decorative: shownImage, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .antialiased(true)
            }
            if let sharp {
                Image(decorative: sharp.image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: sharp.share.width * shown.width, height: sharp.share.height * shown.height)
                    .offset(x: sharp.share.minX * shown.width, y: sharp.share.minY * shown.height)
            }
        }
        .frame(width: shown.width, height: shown.height)
        #if os(iOS) || os(macOS)
        // The translation is part of the page: it takes the theme's colours with it and zooms and moves with it.
        .overlay { translationLayer(.patches) }
        #endif
        .modifier(PageToneEffect(tone: tone))
        #if os(iOS) || os(macOS)
        // The veils over blocks being translated glow in their own colours on a page in the theme's colours too.
        .overlay { translationLayer(.fog) }
        #endif
        .overlay {
            if failed, image == nil {
                Image(systemName: "exclamationmark.triangle").font(.title2).foregroundStyle(.secondary)
                    .accessibilityLabel("This page could not be drawn")
            }
        }
        .overlay { if !marks.isEmpty { markLayer } }
        .clipped()
        // Drawing waits for the margins to be measured: when they come out as the whole page the request stays the
        // same, so being ready is part of the key, or the page would never be drawn.
        .task(id: DrawKey(request: request, ready: pager.cropReady(item.page))) { await draw(request) }
        .task(id: DetailKey(share: detail, size: CGSize(width: shown.width * zoom, height: shown.height * zoom))) { await drawDetail() }
        .accessibilityElement()
        .accessibilityLabel(accessibilityName)
        // What the page shows is what VoiceOver and Speak Screen read: its translation when one is drawn over it, else its
        // own text when it has one; a comic page is a picture.
        .accessibilityValue(translatedText.isEmpty ? pager.texts[item.page]?.string ?? "" : translatedText)
        .accessibilityAddTraits(pager.isComic || pager.texts[item.page] == nil ? .isImage : [])
    }

    #if os(iOS) || os(macOS)
    @ViewBuilder private func translationLayer(_ part: PageTranslationLayer.Part) -> some View {
        if let shown = shownTranslation, !shown.blocks.isEmpty {
            PageTranslationLayer(blocks: shown.blocks, arriving: shown.arriving, pageSize: pager.sizes[safe: item.page] ?? .zero,
                                 shownRegion: item.region, part: part, tone: tone)
        }
    }

    /// The translated blocks of the part of the page shown: on one half of a wide page read split, only those whose
    /// middle lies on it, so no bubble of the other half is pushed onto its edge.
    private var shownTranslation: (blocks: [TranslatedRegion], arriving: Bool)? {
        guard let shown = pager.translation?.blocks(on: item.page) else { return nil }
        let size = pager.sizes[safe: item.page] ?? .zero
        let region = item.region
        guard size.width > 0, size.height > 0, region.width > 0, region.height > 0 else { return shown }
        // The whole page shown: every block on it.
        if abs(region.width - size.width) < 0.5, abs(region.height - size.height) < 0.5 { return shown }
        let blocks = shown.blocks.filter { region.contains(CGPoint(x: $0.box.midX * size.width, y: $0.box.midY * size.height)) }
        return (blocks, shown.arriving)
    }
    #endif

    /// "Page 4". On the Mac the UI tests can't read the value, so in a test run the translation travels in the label.
    private var accessibilityName: String {
        let name = String(localized: "Page \(pager.name(of: item.page))")
        return UITestMode.isOn && !translatedText.isEmpty ? UITestMode.carried(translatedText, in: name) : name
    }

    /// The translation of the page's text when it is shown, for VoiceOver.
    private var translatedText: String {
        #if os(iOS) || os(macOS)
        shownTranslation.map { $0.arriving ? "" : $0.blocks.map(\.translation).joined(separator: "\n") } ?? ""
        #else
        ""
        #endif
    }

    private struct DrawKey: Equatable {
        var request: PageRenderRequest
        var ready: Bool
    }

    private struct DetailKey: Hashable {
        var share: CGRect?
        var size: CGSize
        func hash(into hasher: inout Hasher) {
            hasher.combine(share.map { [$0.minX, $0.minY, $0.width, $0.height] })
            hasher.combine(size.width)
            hasher.combine(size.height)
        }
    }

    private func draw(_ request: PageRenderRequest) async {
        guard pager.cropReady(item.page) else { return }
        if let kept = pager.renderer.cached(request) {
            image = kept
            return
        }
        do {
            let drawn = try await pager.renderer.image(request)
            guard !Task.isCancelled else { return }
            image = drawn
            failed = false
        } catch is CancellationError {
        } catch {
            failed = true
        }
    }

    /// Zoomed in, the part on screen is drawn again at the screen's resolution, once the hand rests.
    private func drawDetail() async {
        guard let detail, detail.width > 0, detail.height > 0, item.region.width > 0 else {
            sharp = nil
            return
        }
        // The fitted picture is sharp enough until the page is zoomed noticeably past it.
        guard shown.width * zoom > item.size.width * 1.2 else {
            sharp = nil
            return
        }
        try? await Task.sleep(for: .milliseconds(140))
        guard !Task.isCancelled else { return }
        // A little more than what is in sight, so a small move does not show the soft picture at the edge.
        let grown = detail.insetBy(dx: -detail.width * 0.15, dy: -detail.height * 0.15)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        let region = CGRect(x: item.region.minX + grown.minX * item.region.width, y: item.region.minY + grown.minY * item.region.height,
                            width: grown.width * item.region.width, height: grown.height * item.region.height)
        let points = CGSize(width: grown.width * shown.width * zoom, height: grown.height * shown.height * zoom)
        let request = PageRenderRequest(page: item.page, pixelSize: PageLayout.pixels(for: points, scale: displayScale, limit: 12_000_000),
                                        region: region)
        guard let drawn = try? await pager.renderer.image(request), !Task.isCancelled else { return }
        sharp = (grown, drawn)
    }

    /// Highlights, finds and the sentence being read, drawn over the page in its own coordinates.
    private var markLayer: some View {
        Canvas { context, size in
            let region = item.region
            guard region.width > 0, region.height > 0 else { return }
            let sx = size.width / region.width, sy = size.height / region.height
            for mark in marks {
                let rect = CGRect(x: (mark.rect.minX - region.minX) * sx, y: (mark.rect.minY - region.minY) * sy,
                                  width: mark.rect.width * sx, height: mark.rect.height * sy).insetBy(dx: -1.5, dy: -1)
                let path = Path(roundedRect: rect, cornerRadius: 2.5)
                switch mark.kind {
                case .highlight(let colour, let selected):
                    context.fill(path, with: .color(HighlightColour.color(colour).opacity(selected ? 0.55 : 0.38)))
                    if selected { context.stroke(path, with: .color(HighlightColour.color(colour)), lineWidth: 1.5) }
                case .find(let current):
                    context.fill(path, with: .color(Color.orange.opacity(current ? 0.5 : 0.25)))
                    if current { context.stroke(path, with: .color(.orange), lineWidth: 1.5) }
                case .spoken:
                    context.fill(path, with: .color(settings.accent.color.opacity(0.32)))
                }
            }
        }
        .blendMode(tone?.isDark == true ? .screen : .multiply)
        .allowsHitTesting(false)
    }
}

/// A page shown in the theme's paper and ink ("Match theme", `PageTone`): white paper takes the theme's paper and
/// black print its ink, and on a dark theme light and dark turn round first, keeping the hues of pictures. It is done
/// as the page is shown, with the system's colour filters on the graphics card: the picture of the page is drawn and
/// kept in its own colours, so no theme costs a page more drawing or memory, and a change of theme draws nothing again.
struct PageToneEffect: ViewModifier {
    let tone: PageTone?

    func body(content: Content) -> some View {
        if let tone {
            // Each channel v in 0...1 goes to low + v × (high - low), with multiplications and inversions only (no
            // blending, so nothing behind the page shows through): v × a, inverted, × b, inverted again gives
            // 1 - b + a × b × v, where b = 1 - low and a = (high - low) / (1 - low).
            let (low, high) = tone.ends
            content
                .modifier(LightnessTurn(on: tone.isDark))
                .colorMultiply(Self.colour(low, high) { low, high in low < 1 ? max(high - low, 0) / (1 - low) : 1 })
                // Black paper (Night) needs no lift: the inversions would cancel out.
                .modifier(Lift(by: low))
        } else {
            content
        }
    }

    private static func colour(_ low: PageTone.RGB, _ high: PageTone.RGB, _ channel: (Double, Double) -> Double) -> Color {
        let l = low.components, h = high.components
        return Color(.sRGB, red: channel(l.red, h.red), green: channel(l.green, h.green), blue: channel(l.blue, h.blue))
    }
}

/// Black lifted to `low`, white kept: inverted, multiplied by 1 - low, inverted again. Nothing for black.
private struct Lift: ViewModifier {
    let by: PageTone.RGB

    func body(content: Content) -> some View {
        if by == PageTone.RGB(hex: 0) {
            content
        } else {
            let low = by.components
            content
                .colorInvert()
                .colorMultiply(Color(.sRGB, red: 1 - low.red, green: 1 - low.green, blue: 1 - low.blue))
                .colorInvert()
        }
    }
}

/// Light and dark turned round, hues kept: colours inverted, then the hue turned half round.
private struct LightnessTurn: ViewModifier {
    let on: Bool

    func body(content: Content) -> some View {
        if on {
            content.colorInvert().hueRotation(.degrees(180))
        } else {
            content
        }
    }
}

/// A small picture of a page, for the grid of pages.
struct PageThumbnail: View {
    let pager: PageReaderModel
    let page: Int
    /// The longest side of the thumbnail in points.
    var side: CGFloat = 120

    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?

    private var size: CGSize {
        let page = pager.sizes[safe: page] ?? CGSize(width: 2, height: 3)
        return PageRenderRequest.fitted(page, in: CGSize(width: side, height: side))
    }

    private var request: PageRenderRequest {
        PageRenderRequest(page: page, pixelSize: PageLayout.pixels(for: size, scale: displayScale, step: 16))
    }

    var body: some View {
        ZStack {
            Rectangle().fill(Color.white)
            if let image = image ?? pager.renderer.cached(request) {
                Image(decorative: image, scale: 1).resizable().interpolation(.medium)
            }
        }
        .frame(width: size.width, height: size.height)
        // Small pictures take the theme's colours with the pages, so the grid is not a wall of white at night.
        .modifier(PageToneEffect(tone: pager.tone))
        .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
        .task(id: request) {
            if let kept = pager.renderer.cached(request) {
                image = kept
                return
            }
            image = try? await pager.renderer.image(request, lane: .small, priority: .utility)
        }
    }
}
