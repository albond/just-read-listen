import Foundation
import Library
import Observation
import ReaderCore

/// How pages are shown where a book does not say: the app's own choices and those kept for a whole series, so
/// every volume of a manga opens right to left once one of them was set so. Kept on this device, and carried to
/// the reader's other devices with the synced settings ("Settings and reader toolbar").
@Observable
final class PageDefaults {
    static let shared = PageDefaults()

    private let defaults: UserDefaults

    /// The app's settings for books of pages, under those of a series and a book.
    var app: PageSettings {
        didSet { store(app, forKey: "pages.app") }
    }

    /// Settings kept for a series, by `PageSettings.seriesKey`.
    private(set) var series: [String: PageSettings] {
        didSet { store(series, forKey: "pages.series") }
    }

    /// Every series' settings at once, as the sync carries them.
    var seriesSettings: [String: PageSettings] {
        get { series }
        set { series = newValue.filter { !$0.key.isEmpty && !$0.value.isEmpty } }
    }

    /// Words a scan's text layer read off a drawing (scattered over a picture, not lines of text) are set as text when
    /// a book is shown Adapted. Off by default: such a page stays its picture. Kept on this device.
    var scatteredText: Bool {
        didSet { defaults.set(scatteredText, forKey: Self.scatteredTextKey) }
    }

    static let scatteredTextKey = "pages.scatteredText"

    /// Where older builds kept "Dark pages in Night theme".
    private static let oldDarkKey = "pages.darkAtNight"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        app = Self.read(PageSettings.self, "pages.app", from: defaults) ?? PageSettings()
        series = Self.read([String: PageSettings].self, "pages.series", from: defaults) ?? [:]
        scatteredText = defaults.bool(forKey: Self.scatteredTextKey)
        // Older builds kept "Dark pages in Night theme" under "pages.darkAtNight"; "Match theme" took its place. A reader
        // who had turned it on keeps theme pages for scans too, as then, unless the app's setting was chosen since.
        // The old key goes, so a later choice of Automatic stays.
        if defaults.object(forKey: Self.oldDarkKey) != nil {
            if defaults.bool(forKey: Self.oldDarkKey), app.matchTheme == nil {
                app.matchTheme = true
                store(app, forKey: "pages.app")
            }
            defaults.removeObject(forKey: Self.oldDarkKey)
        }
        // A UI test run may draw every book of pages but comics in the theme's colours without keeping that.
        if UITestMode.nightPages { app.matchTheme = true }
    }

    /// Forgets the app's and every series' settings for books of pages.
    func reset() {
        app = PageSettings()
        series = [:]
        scatteredText = false
        for key in ["pages.app", "pages.series", Self.scatteredTextKey] { defaults.removeObject(forKey: key) }
    }

    /// The settings kept for a book's series, if it is in one and the series has any.
    func settings(forSeries name: String?) -> PageSettings? {
        guard let name, !name.isEmpty else { return nil }
        return series[PageSettings.seriesKey(name)]
    }

    /// Keeps settings for every book of a series that does not choose for itself; empty settings forget the series.
    func setSettings(_ settings: PageSettings?, forSeries name: String) {
        let key = PageSettings.seriesKey(name)
        guard !key.isEmpty else { return }
        series[key] = settings?.isEmpty == false ? settings : nil
    }

    /// Everything that decides how a book's pages are shown, from the book down to the app.
    func resolved(for book: Book?, hint: PageDirection?, language: String? = nil) -> PageSettings {
        PageSettings.resolved(book: book?.pageSettings, series: settings(forSeries: book?.series), hint: hint, language: language,
                              app: app)
    }

    private func store(_ value: some Encodable, forKey key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }

    private static func read<T: Decodable>(_ type: T.Type, _ key: String, from defaults: UserDefaults) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
}

extension PageDirection {
    var label: String {
        switch self {
        case .leftToRight: String(localized: "Left to right")
        case .rightToLeft: String(localized: "Right to left")
        // Never shown: an older build's column reads as the Scroll mode (`PageSettings.current`).
        case .vertical: String(localized: "Scroll")
        }
    }

    var systemImage: String {
        switch self {
        case .leftToRight: "arrow.right"
        case .rightToLeft: "arrow.left"
        case .vertical: "arrow.down"
        }
    }
}

extension PageMode {
    /// The same words and symbols as the reading modes of a reflowing book.
    var readerMode: ReaderMode { self == .pages ? .pages : .scroll }
    var label: String { readerMode.menuTitle }
    var systemImage: String { readerMode.systemImage }
}

extension PageSpread {
    var label: String {
        switch self {
        case .automatic: String(localized: "Automatic")
        case .single: String(localized: "One page")
        case .double: String(localized: "Two pages")
        }
    }
}
