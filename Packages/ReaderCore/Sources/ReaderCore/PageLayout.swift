import CoreGraphics
import Foundation

/// The arithmetic of a reader of fixed pages: which pages share a screen, how a page is fitted, where a zoomed
/// page may be moved, which pages to draw ahead, and where a place is in a long column of pages. Kept apart from
/// the views so it can be tested on its own.
public enum PageLayout {
    // MARK: Screens

    /// The pages of the book grouped into screens, in reading order: one page each, or two side by side.
    /// With `double`, pages pair up in order; the cover stands alone when `coverAlone` is on, and a page that is
    /// a spread in itself (`isSpread`) always stands alone, so the pages after it pair up as printed again.
    public static func screens(pageCount: Int, double: Bool, coverAlone: Bool, isSpread: (Int) -> Bool) -> [[Int]] {
        guard pageCount > 0 else { return [] }
        guard double else { return (0..<pageCount).map { [$0] } }
        var screens: [[Int]] = []
        var page = 0
        if coverAlone {
            screens.append([0])
            page = 1
        }
        while page < pageCount {
            if isSpread(page) || page + 1 >= pageCount || isSpread(page + 1) {
                screens.append([page])
                page += 1
            } else {
                screens.append([page, page + 1])
                page += 2
            }
        }
        return screens
    }

    /// The screen that shows a page.
    public static func screen(holding page: Int, in screens: [[Int]]) -> Int {
        guard !screens.isEmpty else { return 0 }
        // Screens are in page order, so the last one starting at or before the page holds it.
        var low = 0, high = screens.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if (screens[middle].first ?? 0) <= page { low = middle } else { high = middle - 1 }
        }
        return low
    }

    /// The pages of a screen as they stand from left to right: in reading order, or the other way round for a
    /// book read from right to left, whose earlier page is on the right.
    public static func leftToRight(_ pages: [Int], direction: PageDirection) -> [Int] {
        direction == .rightToLeft ? pages.reversed() : pages
    }

    /// The window width from which two pages fit side by side.
    public static let spreadWidth: CGFloat = 700

    /// Whether two pages share the screen: always, never, or on a screen that is wide and wider than tall.
    public static func showsTwo(_ spread: PageSpread, in viewport: CGSize) -> Bool {
        switch spread {
        case .single: false
        case .double: true
        case .automatic: viewport.width >= spreadWidth && viewport.width > viewport.height
        }
    }

    /// The size of the pages of a screen laid side by side at one height: each page keeps its proportions and all
    /// are as tall as the tallest of them, so a spread reads as one sheet.
    public static func joined(_ sizes: [CGSize]) -> (size: CGSize, widths: [CGFloat]) {
        let height = sizes.map(\.height).max() ?? 0
        guard height > 0 else { return (.zero, sizes.map { _ in 0 }) }
        let widths = sizes.map { $0.height > 0 ? $0.width * height / $0.height : 0 }
        return (CGSize(width: widths.reduce(0, +), height: height), widths)
    }

    // MARK: Fitting and zoom

    /// The size a page of `size` is shown at before any zoom: whole on the screen, as wide as it, or as tall.
    public static func fitted(_ size: CGSize, in viewport: CGSize, fit: PageFit) -> CGSize {
        guard size.width > 0, size.height > 0, viewport.width > 0, viewport.height > 0 else { return .zero }
        let scale = switch fit {
        case .page: min(viewport.width / size.width, viewport.height / size.height)
        case .width: viewport.width / size.width
        case .height: viewport.height / size.height
        }
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    /// The zoom a reader can reach: from the fitted page to six times it.
    public static let zoomRange: ClosedRange<CGFloat> = 1...6

    /// How far a picture of `content` may be moved from the centre of `viewport`: half of what sticks out each way,
    /// nothing in a direction it fits.
    public static func panLimit(content: CGSize, viewport: CGSize) -> CGSize {
        CGSize(width: max((content.width - viewport.width) / 2, 0), height: max((content.height - viewport.height) / 2, 0))
    }

    /// A move of the picture kept inside its limit. A picture taller than the screen may come down `topInset`
    /// further, so its top can stand below the sensor housing.
    public static func clampPan(_ pan: CGSize, content: CGSize, viewport: CGSize, topInset: CGFloat = 0) -> CGSize {
        let limit = panLimit(content: content, viewport: viewport)
        let extra = limit.height > 0 ? max(topInset, 0) : 0
        return CGSize(width: min(max(pan.width, -limit.width), limit.width),
                      height: min(max(pan.height, -limit.height), limit.height + extra))
    }

    /// The move that keeps the point under `anchor` (in viewport coordinates, from its centre) in place when the
    /// zoom changes from `old` to `new`.
    public static func pan(keeping anchor: CGPoint, pan: CGSize, from old: CGFloat, to new: CGFloat) -> CGSize {
        guard old > 0 else { return pan }
        let ratio = new / old
        return CGSize(width: anchor.x - (anchor.x - pan.width) * ratio, height: anchor.y - (anchor.y - pan.height) * ratio)
    }

    /// The move that shows the top of a picture taller than the screen (a page fitted to the width starts at its
    /// head), and its middle otherwise.
    public static func startPan(content: CGSize, viewport: CGSize, rightToLeft: Bool = false, topInset: CGFloat = 0) -> CGSize {
        let limit = panLimit(content: content, viewport: viewport)
        // A wide page read from right to left starts at its right edge; a tall one below the sensor housing.
        return CGSize(width: rightToLeft ? -limit.width : limit.width, height: limit.height + (limit.height > 0 ? max(topInset, 0) : 0))
    }

    /// The part of a picture shown, as a share of it each way (origin at its top left), for a picture of
    /// `content` moved by `pan` from the centre of `viewport`.
    public static func visibleShare(content: CGSize, pan: CGSize, viewport: CGSize) -> CGRect {
        guard content.width > 0, content.height > 0 else { return .zero }
        let left = (content.width - viewport.width) / 2 - pan.width
        let top = (content.height - viewport.height) / 2 - pan.height
        let shown = CGRect(x: left / content.width, y: top / content.height, width: viewport.width / content.width,
                           height: viewport.height / content.height)
        return shown.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    /// The point of a screen's content (its pages side by side at their fitted size) under a point of the
    /// viewport, for content of `content` points shown at `zoom` and moved by `pan` from the centre.
    public static func contentPoint(_ point: CGPoint, content: CGSize, zoom: CGFloat, pan: CGSize, viewport: CGSize) -> CGPoint {
        let zoom = max(zoom, 0.01)
        let left = (viewport.width - content.width * zoom) / 2 + pan.width
        let top = (viewport.height - content.height * zoom) / 2 + pan.height
        return CGPoint(x: (point.x - left) / zoom, y: (point.y - top) / zoom)
    }

    /// The move that brings `rect` (in content points before zoom) into sight: the same move when it is in sight
    /// already, else the rect centred on the axis it is out of sight on, as far as the content can move.
    public static func pan(revealing rect: CGRect, content: CGSize, zoom: CGFloat, pan: CGSize, viewport: CGSize,
                           topInset: CGFloat = 0) -> CGSize {
        let shown = CGSize(width: content.width * zoom, height: content.height * zoom)
        let left = (viewport.width - shown.width) / 2 + pan.width
        let top = (viewport.height - shown.height) / 2 + pan.height
        let onScreen = CGRect(x: left + rect.minX * zoom, y: top + rect.minY * zoom, width: rect.width * zoom, height: rect.height * zoom)
        var moved = pan
        if onScreen.minX < 0 || onScreen.maxX > viewport.width { moved.width = shown.width / 2 - rect.midX * zoom }
        if onScreen.minY < topInset || onScreen.maxY > viewport.height { moved.height = shown.height / 2 - rect.midY * zoom }
        return clampPan(moved, content: shown, viewport: viewport, topInset: topInset)
    }

    // MARK: Margins

    /// A share of a page (0...1 each way, origin at the top left) in page points.
    public static func rect(_ share: CGRect, of size: CGSize) -> CGRect {
        CGRect(x: share.minX * size.width, y: share.minY * size.height, width: share.width * size.width, height: share.height * size.height)
    }

    /// The printed parts of the pages of one screen made alike, given left to right: two facing pages are cut at
    /// the same height, so their lines stay level, and as wide as the wider of the two, so they keep one size.
    public static func matched(_ crops: [CGRect]) -> [CGRect] {
        guard crops.count > 1 else { return crops }
        let top = crops.map(\.minY).min() ?? 0, bottom = crops.map(\.maxY).max() ?? 1
        let width = crops.map(\.width).max() ?? 1
        return crops.enumerated().map { index, crop in
            // Each page keeps its edge at the fold and grows outward, so the two pages still meet in the middle.
            let first = index == 0
            var x = first ? crop.maxX - width : crop.minX
            x = min(max(x, 0), 1 - width)
            return CGRect(x: x, y: top, width: width, height: bottom - top)
        }
    }

    // MARK: Drawing ahead

    /// The screens to draw besides the one shown, nearest first: `ahead` in reading order, `behind` before it.
    public static func prefetch(around screen: Int, count: Int, ahead: Int = 2, behind: Int = 1) -> [Int] {
        var wanted: [Int] = []
        for step in 1...max(ahead, behind, 1) {
            if step <= ahead, screen + step < count { wanted.append(screen + step) }
            if step <= behind, screen - step >= 0 { wanted.append(screen - step) }
        }
        return wanted
    }

    /// A picture size in whole pixels rounded up to a step, so a page drawn for nearly the same size is drawn once,
    /// and kept under `limit` pixels in all (the proportions stay).
    public static func pixels(for points: CGSize, scale: CGFloat, step: CGFloat = 32, limit: CGFloat = 16_000_000) -> CGSize {
        guard points.width > 0, points.height > 0, scale > 0,
              points.width.isFinite, points.height.isFinite, scale.isFinite
        else { return CGSize(width: 1, height: 1) }
        let step = step.isFinite && step > 0 ? step : 32
        let limit = limit.isFinite && limit > 0 ? limit : 16_000_000
        var width = points.width * scale, height = points.height * scale
        guard width.isFinite, height.isFinite else { return CGSize(width: 1, height: 1) }
        let area = width * height
        if area > limit {
            if area.isFinite {
                let shrink = (limit / area).squareRoot()
                width *= shrink
                height *= shrink
            } else {
                let ratio = (points.width / points.height).squareRoot()
                guard ratio.isFinite, ratio > 0 else { return CGSize(width: 1, height: 1) }
                width = limit.squareRoot() * ratio
                height = limit.squareRoot() / ratio
            }
        }
        guard width > 0, width.isFinite, height > 0, height.isFinite else { return CGSize(width: 1, height: 1) }
        let roundedWidth = max((width / step).rounded(.up) * step, step)
        let roundedHeight = max((height * (roundedWidth / width)).rounded(), 1)
        let maxIntPixel = CGFloat(Int.max / 2)
        guard roundedWidth.isFinite, roundedHeight.isFinite,
              roundedWidth <= maxIntPixel, roundedHeight <= maxIntPixel
        else { return CGSize(width: 1, height: 1) }
        return CGSize(width: roundedWidth, height: roundedHeight)
    }
}

/// Pages one under another in a long column, as a webtoon is read: where each page starts, and back from a
/// distance down the column to a page and how far down it.
public struct PageStrip: Sendable, Equatable {
    /// Where each page starts, with the column's whole height last.
    public let starts: [CGFloat]
    public let gap: CGFloat

    public init(heights: [CGFloat], gap: CGFloat = 0) {
        var starts: [CGFloat] = [0]
        starts.reserveCapacity(heights.count + 1)
        for (index, height) in heights.enumerated() {
            starts.append(starts[starts.count - 1] + max(height, 0) + (index < heights.count - 1 ? gap : 0))
        }
        self.starts = starts
        self.gap = gap
    }

    public var count: Int { starts.count - 1 }
    public var height: CGFloat { starts.last ?? 0 }

    public func height(of page: Int) -> CGFloat {
        guard page >= 0, page < count else { return 0 }
        return starts[page + 1] - starts[page] - (page < count - 1 ? gap : 0)
    }

    /// The distance from the top of the column to a place: a page and how far down it, 0...1.
    public func offset(page: Int, within: Double) -> CGFloat {
        guard count > 0 else { return 0 }
        let page = min(max(page, 0), count - 1)
        return starts[page] + height(of: page) * CGFloat(within.unitClamped)
    }

    /// The page at a distance down the column and the distance down that page, in column points; nil in a gap
    /// between pages or outside the column.
    public func locate(_ offset: CGFloat) -> (page: Int, y: CGFloat)? {
        guard count > 0, offset >= 0, offset < height else { return nil }
        let page = place(at: offset).page
        let y = offset - starts[page]
        guard y <= height(of: page) else { return nil }
        return (page, y)
    }

    /// The page at a distance down the column and how far down it that distance is. In the gap after a page the
    /// place is at the end of that page.
    public func place(at offset: CGFloat) -> (page: Int, within: Double) {
        guard count > 0 else { return (0, 0) }
        var low = 0, high = count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= offset { low = middle } else { high = middle - 1 }
        }
        let height = height(of: low)
        guard height > 0 else { return (low, 0) }
        return (low, Double(((offset - starts[low]) / height).unitClamped))
    }
}

public extension PageMode {
    /// The mode `automatic(widePages:of:)` gives once the pages measured so far decide it whatever the others turn
    /// out to be: `wide` of them wide and `tall` not, of `count` in the book. Nil while it could still go either way.
    static func automatic(wide: Int, tall: Int, of count: Int) -> PageMode? {
        guard count > 0 else { return .scroll }
        if wide * 2 > count { return .pages }
        // Even were every page not measured yet wide, they would not be most.
        if (count - tall) * 2 <= count { return .scroll }
        return nil
    }
}

public extension PageSettings {
    /// The settings for a book: its own over its series', the file's `hint`, the `language` and the app's.
    static func resolved(book: PageSettings?, series: PageSettings?, hint: PageDirection?, language: String? = nil,
                         app: PageSettings = .standard) -> PageSettings {
        var kept = (series ?? PageSettings()).current
        let weak = kept.direction == .leftToRight ? PageSettings(direction: .leftToRight) : PageSettings()
        if kept.direction == .leftToRight { kept.direction = nil }
        let fromFile = PageSettings(direction: hint == .vertical ? nil : hint, mode: hint == .vertical ? .scroll : nil)
        let fromLanguage = PageSettings(direction: PageDirection.reading(language: language))
        return (book ?? PageSettings()).current.over(kept).over(fromFile).over(fromLanguage).over(weak).over(app.current).over(.standard)
    }

    /// The settings kept for a series from a book (`shown`, what it shows now): the direction and the mode only as
    /// the book or the series chose them, never what Automatic gives this one book (the file's, the language's, the
    /// app's, the shape of its pages). A mode of Scroll with no direction keeps the vertical direction older builds
    /// read as their column.
    static func forSeries(shown: PageSettings, own: PageSettings?, series: PageSettings?) -> PageSettings {
        var kept = shown
        let own = own?.current, old = series?.current
        kept.direction = own?.direction ?? old?.direction
        kept.mode = own?.mode ?? old?.mode
        if kept.mode == .scroll, kept.direction == nil { kept.direction = .vertical }
        // Original or Adapted is the book's own choice, never the series'.
        kept.layout = nil
        return kept
    }

    /// The name a series is kept under: case, spacing and a leading article do not make it another series.
    static func seriesKey(_ series: String) -> String {
        let words = series.lowercased().split(whereSeparator: { $0.isWhitespace || $0.isPunctuation })
        let trimmed = words.first.map { ["the", "a", "an"].contains(String($0)) } == true && words.count > 1 ? words.dropFirst() : words[...]
        return trimmed.joined(separator: " ")
    }
}

public extension Book {
    /// Every file of the book is a book of fixed pages (PDF, DjVu, a comic), so it is read page by page.
    var isPaged: Bool { !files.isEmpty && files.allSatisfy(\.format.isPaged) }

    /// Every file of the book is a comic: pictures with no text behind them.
    var isComic: Bool { !files.isEmpty && files.allSatisfy(\.format.isComic) }

    /// The kinds of the book's files; a book is of one kind, unless older versions joined files of several.
    var kinds: Set<BookKind> { Set(files.map(\.format.kind)) }

    /// A file of this kind can join the book and be read with it.
    func takes(_ kind: BookKind) -> Bool { kinds.isEmpty || kinds == [kind] }
}

/// A page as it stands in the reader turning pages: a whole page, or one half of a wide page cut down its middle.
public struct PagePiece: Hashable, Sendable {
    public enum Part: Hashable, Sendable {
        case whole
        /// The left half of a wide page.
        case left
        /// The right half of a wide page.
        case right
    }

    public var page: Int
    public var part: Part

    public init(page: Int, part: Part = .whole) {
        self.page = page
        self.part = part
    }

    /// The part of the page shown, as a share of it (0...1 each way, origin at its top left), of the part `printed`
    /// that is kept once blank margins are cut. A wide page is cut at exactly half its width, whatever is printed
    /// there; each half keeps what is printed on its side.
    public func share(of printed: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) -> CGRect {
        let half: CGRect
        switch part {
        case .whole: return printed
        case .left: half = CGRect(x: 0, y: 0, width: 0.5, height: 1)
        case .right: half = CGRect(x: 0.5, y: 0, width: 0.5, height: 1)
        }
        let kept = half.intersection(printed)
        return kept.isNull || kept.width <= 0 || kept.height <= 0 ? CGRect(x: half.minX, y: printed.minY, width: 0.5, height: printed.height) : kept
    }

    /// The test mark of the face: "4" for a whole page (counted from 1), "4L" or "4R" for a half.
    public var mark: String {
        switch part {
        case .whole: "\(page + 1)"
        case .left: "\(page + 1)L"
        case .right: "\(page + 1)R"
        }
    }
}

/// The pages of a book laid out for turning: faces in reading order, one or two per screen.
public struct PageFaces: Equatable, Sendable {
    public let faces: [PagePiece?]
    /// 1 or 2.
    public let columns: Int
    /// For every page, the place of its first face.
    private let starts: [Int]

    public init(pageCount: Int, columns: Int, split: Bool, coverAlone: Bool, rightToLeft: Bool, isWide: (Int) -> Bool) {
        let columns = columns == 2 ? 2 : 1
        var faces: [PagePiece?] = []
        var starts: [Int] = []
        faces.reserveCapacity(pageCount + pageCount / 2)
        starts.reserveCapacity(pageCount)
        for page in 0..<max(pageCount, 0) {
            // In two columns the halves of a wide page always stand side by side, which shows the page as printed.
            if split || columns == 2, isWide(page) {
                if columns == 2, faces.count % 2 == 1 { faces.append(nil) }
                starts.append(faces.count)
                faces += rightToLeft ? [PagePiece(page: page, part: .right), PagePiece(page: page, part: .left)]
                    : [PagePiece(page: page, part: .left), PagePiece(page: page, part: .right)]
            } else {
                if columns == 2, page == 0, coverAlone { faces.append(nil) }
                starts.append(faces.count)
                faces.append(PagePiece(page: page))
            }
        }
        if columns == 2, faces.count % 2 == 1 { faces.append(nil) }
        self.faces = faces
        self.columns = columns
        self.starts = starts
    }

    public var count: Int { faces.count }
    /// How many faces one screen shows.
    public var step: Int { columns }
    /// How many screens there are.
    public var screens: Int { (faces.count + columns - 1) / columns }

    public func face(at index: Int) -> PagePiece? { faces.indices.contains(index) ? faces[index] : nil }

    /// The first face of the screen that shows face `index`.
    public func screenStart(_ index: Int) -> Int {
        guard !faces.isEmpty else { return 0 }
        let index = min(max(index, 0), faces.count - 1)
        return index - index % columns
    }

    /// The faces of the screen starting at `start`, in reading order, blanks left out.
    public func shown(from start: Int) -> [PagePiece] {
        (start..<(start + columns)).compactMap { face(at: $0) }
    }

    /// The pages the screen starting at `start` shows, in reading order, each once.
    public func pages(from start: Int) -> [Int] {
        var seen: [Int] = []
        for face in shown(from: start) where !seen.contains(face.page) { seen.append(face.page) }
        return seen
    }

    /// The face a place stands on: the page's first face, or in one column its second half when the place is at
    /// least half way into a page read split (`place(of:)` writes one half for it).
    public func index(page: Int, within: Double) -> Int {
        guard !starts.isEmpty else { return 0 }
        let page = min(max(page, 0), starts.count - 1)
        let first = starts[page]
        if columns == 1, within >= 0.5, let next = face(at: first + 1), next.page == page { return first + 1 }
        return first
    }

    /// The screen a place stands on: the first face of it.
    public func screen(page: Int, within: Double) -> Int { screenStart(index(page: page, within: within)) }

    /// Whether the screen starting at `start` shows the end of the last page on it: false only on the first half of a
    /// wide page read split in one column, whose other half has a screen of its own. A place saved there as the end
    /// of its page would come back on the other half.
    public func showsEnd(ofScreen start: Int) -> Bool {
        let begin = screenStart(start)
        guard let last = shown(from: begin).last else { return true }
        return face(at: begin + columns)?.page != last.page
    }

    /// The place a screen keeps: the first page it shows, and one half when it starts on the second half of a page
    /// read split, so the same half comes back.
    public func place(of start: Int) -> (page: Int, within: Double) {
        let shown = shown(from: screenStart(start))
        guard let first = shown.first else { return (0, 0) }
        let second = faces.indices.contains(screenStart(start) - 1) && face(at: screenStart(start) - 1)?.page == first.page
            && columns == 1
        return (first.page, second ? 0.5 : 0)
    }
}
