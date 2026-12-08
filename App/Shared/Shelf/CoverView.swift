import ImageIO
import Library
import ReaderCore
import SwiftUI

/// Decoded covers, kept while there is memory for them. Each size of a cover is its own file and its own entry.
final class CoverCache {
    static let shared = CoverCache()
    private let images: NSCache<NSURL, CGImage> = {
        let cache = NSCache<NSURL, CGImage>()
        // About a hundred medium covers; the system may empty it sooner when memory is short.
        cache.totalCostLimit = 96 << 20
        return cache
    }()

    func cached(_ url: URL) -> CGImage? { images.object(forKey: url as NSURL) }

    /// Likenesses drawn from ThumbHashes, by the hash: a few kilobytes each.
    private let likenesses: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 500
        return cache
    }()

    /// The blurred likeness of a cover from its ThumbHash, made once.
    func likeness(_ thumb: String) -> CGImage? {
        if let image = likenesses.object(forKey: thumb as NSString) { return image }
        guard let image = ThumbHash.image(thumb) else { return nil }
        likenesses.setObject(image, forKey: thumb as NSString)
        return image
    }

    /// The cover in this size, read off the main actor. `url` is where that size lives, `large` the book's
    /// cover file it is made from when an older cover has no smaller files yet.
    func load(_ url: URL, size: CoverSize, ofCover large: URL) async -> CGImage? {
        if let image = cached(url) { return image }
        let image = await Task.detached(priority: .utility) { () -> CGImage? in
            if let file = LibraryStore.preparedThumbnail(size, ofCover: large),
               let source = CGImageSourceCreateWithURL(file as CFURL, nil) {
                // The file is already the size it is shown at: decoded as it is, not shrunk again.
                return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            }
            // The smaller file could not be made: shrink the large one here instead.
            guard let source = CGImageSourceCreateWithURL(large as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                            kCGImageSourceThumbnailMaxPixelSize: size.pixels,
                                            kCGImageSourceShouldCacheImmediately: true]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }.value
        if let image { images.setObject(image, forKey: url as NSURL, cost: image.bytesPerRow * image.height) }
        return image
    }
}

extension CoverSize {
    /// The smallest stored size that stays sharp at this many pixels across. Apple TV, short of memory, stops at
    /// the medium size: a shelf cover on a 4K screen is about 660 pixels across, close to its 600.
    static func fitting(pixelWidth: CGFloat) -> CoverSize {
        #if os(tvOS)
        pixelWidth <= 130 ? .small : .medium
        #else
        pixelWidth <= 130 ? .small : pixelWidth <= 400 ? .medium : .large
        #endif
    }
}

extension Book {
    /// A title taken from the file name is set in the interface font, so it reads as a file name.
    var titleDesign: Font.Design { untitled ? .default : .serif }

    /// "Series, book 3", or the series alone; nil when the book is in none.
    var seriesLine: String? {
        guard let number = seriesNumber, let name = series?.trimmingCharacters(in: .whitespacesAndNewlines) else { return seriesLabel }
        return String(localized: "\(name), book \(number)")
    }

    /// The title with the book's number in its series, for the reader: "Lantern Road, book 2".
    var numberedTitle: String { seriesNumber.map { String(localized: "\(title), book \($0)") } ?? title }

    /// The shelf's percent: the furthest place any device reached, which never goes down. After going back the
    /// reader's footer shows a smaller one (the place now): the shelf then names its figure.
    func shelfPercent(furthest: Double) -> String {
        guard ReadPercent.furthestDiffers(furthest: furthest, current: progress) else { return ReadPercent.text(furthest) }
        return String(localized: "Furthest \(ReadPercent.text(furthest))")
    }

    /// What tells a book apart from another of the same title and author: how many chapters (or pages) it has.
    var sizeLine: String { isPaged ? String(localized: "\(chapterCount) pages") : String(localized: "\(chapterCount) chapters") }
}

/// A book cover with the status ribbon. The ribbon's colour is the status; every ribbon is the same neat size,
/// and progress is told by the percent under the cover.
struct CoverView: View {
    let book: Book
    var showsText = true
    var showsRibbon = true
    /// The sign of where the book's file stands (`CoverSign`), while the library syncs.
    var showsCloud = true
    /// Told where the book was found each time the lookup for the cloud finishes, so a caller's own text
    /// (the accessibility label) says the same as the badge.
    var onLookedUp: ((BookWhereabouts?) -> Void)? = nil
    /// Where the picture is kept, by size, when not on the shelf (a book in Recently Deleted).
    var storedCover: ((CoverSize) -> URL?)? = nil

    @Environment(LibraryStore.self) private var store
    /// Nil where nothing is synced (previews).
    @Environment(SyncCenter.self) private var sync: SyncCenter?
    @Environment(AppSettings.self) private var settings
    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?
    /// The stored size that suits the width the cover is laid out at; nil until it is measured.
    /// The size the cover is drawn at; a first guess until it is laid out, so a cached picture shows at once.
    @State private var wanted: CoverSize? = .medium
    @State private var lookedUp: BookWhereabouts?

    var body: some View {
        let url = wanted.flatMap { storedCover?($0) ?? store.shownCoverURL(for: book, size: $0) }
        GeometryReader { proxy in
            let size = proxy.size
            ZStack {
                if let image = url.flatMap(CoverCache.shared.cached) ?? image {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                        .frame(width: size.width, height: size.height).clipped()
                } else if book.coverName != nil, let thumb = book.coverThumb.flatMap(CoverCache.shared.likeness) {
                    // The picture is not here yet: its likeness, which the picture replaces when it lands.
                    Image(decorative: thumb, scale: 1).resizable().scaledToFill()
                        .frame(width: size.width, height: size.height).clipped()
                } else {
                    generated(size)
                }
                // The lit edge of the spine.
                LinearGradient(stops: [.init(color: .black.opacity(0.22), location: 0),
                                       .init(color: .white.opacity(0.14), location: 0.025),
                                       .init(color: .black.opacity(0.08), location: 0.05),
                                       .init(color: .clear, location: 0.09)], startPoint: .leading, endPoint: .trailing)
            }
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: 3, bottomLeadingRadius: 3, bottomTrailingRadius: 6, topTrailingRadius: 6))
            .saturation(book.status == .dropped ? 0.25 : 1)
            .opacity(book.status == .dropped ? 0.7 : 1)
            .background(alignment: .trailing) { if book.files.count > 1 { pages(size) } }
            .shadow(color: .black.opacity(0.28), radius: 7, y: 6)
            .overlay(alignment: .topTrailing) { if showsRibbon { ribbon(size) } }
            .overlay(alignment: .bottomTrailing) {
                if showsCloud, let sync, let sign = sync.coverSign(of: book, found: lookedUp ?? sync.whereabouts[book.id]) {
                    badge(size, sign)
                }
            }
            // The book's files on their way here: a ring that fills in the middle of the cover.
            .overlay {
                if showsCloud, let download = sync?.downloads[book.id] {
                    DownloadRing(fraction: download.fraction)
                        .padding(size.width * 0.05)
                        .background(Circle().fill(.black.opacity(0.42)))
                        .frame(width: size.width * 0.4)
                        .help(download.line)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: sync?.downloads[book.id] == nil)
        }
        .aspectRatio(2 / 3, contentMode: .fit)
        // Where a book's file is, in the storage or elsewhere: looked up lazily, for the covers in sight.
        .task(id: showsCloud && sync?.isOn == true ? "\(book.id)|\(sync?.syncCount ?? 0)" : "") {
            guard showsCloud, let sync, sync.isOn else {
                lookedUp = nil
                return
            }
            lookedUp = sync.whereabouts[book.id]
            let found = await sync.lookUp(book)
            if !Task.isCancelled { lookedUp = found }
        }
        .onChange(of: lookedUp, initial: true) { _, found in onLookedUp?(found) }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            let size = CoverSize.fitting(pixelWidth: width * displayScale)
            if size != wanted { wanted = size }
        }
        // A cover that grows keeps showing its smaller picture until the sharper one is read.
        // A cover whose picture had not arrived (its likeness or its file's stand-in shown meanwhile) is read again
        // when a sync lands covers, and the picture replaces what stood in. A cover already shown does not watch.
        .task(id: CoverLoad(url: url, landings: waitsForPicture ? store.coverLandings : 0)) {
            guard let url, let wanted, let large = storedCover?(.large) ?? store.shownCoverURL(for: book, size: .large) else {
                if book.coverName == nil { image = nil }
                return
            }
            image = await CoverCache.shared.load(url, size: wanted, ofCover: large)
        }
        // A cover scrolled away lets go of its picture, so the cache's limit is the limit: it is read again from the
        // cache, or from its file, when the cover comes back.
        .onDisappear { image = nil }
        .accessibilityHidden(true)
    }

    /// The book names a picture that is not shown yet: not read, or its file's own cover stands in for it.
    private var waitsForPicture: Bool {
        book.coverName != nil && storedCover == nil && (image == nil || store.standInCovers.contains(book.id))
    }

    private func ribbon(_ size: CGSize) -> some View {
        let width = min(max(size.width * 0.09, 7), 14)
        let height = size.height * 0.19
        return Ribbon()
            .fill(book.status.color(accent: settings.accent.color))
            .frame(width: width, height: height)
            .shadow(color: .black.opacity(0.25), radius: 1, y: 1)
            .offset(x: -size.width * 0.13, y: -3)
    }

    /// The sign of where the book's file stands, at the cover's foot: so the reader sees whether a book went up to the
    /// storage (named by its kind, never its address), is on its way, stays here alone, or is to be downloaded.
    /// A cover wide enough says it in a word; a small one shows the sign alone. "Cover Signs" on the shelf explains them.
    private func badge(_ size: CGSize, _ sign: CoverSign) -> some View {
        self.sign(size, symbol: sign.symbol, words: sign.word, help: sign.meaning)
    }

    private func sign(_ size: CGSize, symbol: String, words fullWords: String?, help: String) -> some View {
        let side = min(max(size.width * 0.16, 12), 24)
        let words = size.width >= 96 ? fullWords : nil
        return HStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: side * 0.5, weight: .semibold))
            if let words { Text(words).font(.system(size: 10, weight: .semibold)).lineLimit(1) }
        }
        .foregroundStyle(.white.opacity(0.94))
        .padding(.horizontal, words == nil ? 0 : 6)
        .frame(minWidth: side, minHeight: side)
        .background(Capsule().fill(.black.opacity(0.42)))
        .frame(maxWidth: size.width - 10, alignment: .trailing)
        .padding(min(max(size.width * 0.05, 2), 7))
        .help(help)
    }

    /// Page edges that show the book is made of several files.
    private func pages(_ size: CGSize) -> some View {
        ZStack(alignment: .trailing) {
            RoundedRectangle(cornerRadius: 4).fill(Palette.surface).overlay { RoundedRectangle(cornerRadius: 4).stroke(Palette.ink3, lineWidth: 0.7) }
                .frame(width: size.width, height: size.height - 8).offset(x: 7)
            RoundedRectangle(cornerRadius: 5).fill(Palette.surface).overlay { RoundedRectangle(cornerRadius: 5).stroke(Palette.ink3, lineWidth: 0.7) }
                .frame(width: size.width, height: size.height - 4).offset(x: 3.5)
        }
    }

    /// A drawn cover for books without an image; see `GeneratedCover`.
    private func generated(_ size: CGSize) -> some View {
        GeneratedCover(title: book.title, author: book.author, seed: book.coverSeed, showsText: showsText,
                       untitled: book.untitled)
            .frame(width: size.width, height: size.height)
    }
}

/// What a cover view reads its picture again for: where the picture is, and how many times covers landed while it
/// had none to show.
private struct CoverLoad: Hashable {
    var url: URL?
    var landings: Int
}
