import Formats
import Library
import ReaderCore
import ReaderLayout
import SwiftUI

/// Keeps the book's settings for its series, and says so once they are kept.
struct PageSeriesButton: View {
    let pager: PageReaderModel

    var body: some View {
        if let series = pager.seriesName {
            if pager.seriesUsesTheseSettings {
                Button("Used for every book of “\(series)”", systemImage: "checkmark") {}
                    .disabled(true)
            } else {
                Button("Use these settings for “\(series)”", systemImage: "books.vertical") { pager.applyToSeries() }
            }
        }
    }
}

/// The settings of a book's pages as a form, for the reader's Text button and the book card: mode, direction,
/// pages on screen, the cover alone, wide pages, margins, and keeping them for the series.
struct PageSettingsForm: View {
    let book: Book
    let store: LibraryStore
    var defaults: PageDefaults = .shared
    /// The direction the file gives itself, shown as what Automatic means.
    var hint: PageDirection?
    /// The language of the book's text, for the direction Automatic means.
    var language: String?
    /// What Automatic means for the mode, when the book is open (it depends on the shape of its pages); nil says
    /// only "Automatic".
    var automaticMode: PageMode?
    /// What Automatic means for cutting margins and matching the theme, when the book is open; nil says only
    /// "Automatic".
    var automaticCrop: Bool?
    var automaticMatch: Bool?

    var body: some View {
        let own = book.pageSettings ?? PageSettings()
        let resolved = defaults.resolved(for: book, hint: hint, language: language)
        let chosen = own.current
        Section {
            Picker("Reading mode", selection: Binding(get: { chosen.mode }, set: { value in edit { $0.choose(mode: value) } })) {
                Text(automaticMode.map { String(localized: "Automatic (\($0.label))") } ?? String(localized: "Automatic")).tag(PageMode?.none)
                ForEach(PageMode.allCases, id: \.self) { Text($0.label).tag(PageMode?.some($0)) }
            }
            Picker("Reading direction", selection: Binding(get: { chosen.direction }, set: { value in edit { $0.choose(direction: value) } })) {
                Text("Automatic (\((resolvedWithout(\.direction).direction == .rightToLeft ? PageDirection.rightToLeft : .leftToRight).label))")
                    .tag(PageDirection?.none)
                ForEach(PageDirection.reading, id: \.self) { Text($0.label).tag(PageDirection?.some($0)) }
            }
            Picker("Pages on screen", selection: binding(\.spread, own)) {
                Text("Automatic").tag(PageSpread?.none)
                ForEach([PageSpread.single, .double], id: \.self) { Text($0.label).tag(PageSpread?.some($0)) }
            }
            Toggle("Cover alone in a spread", isOn: Binding(get: { resolved.coverAlone ?? true }, set: { value in
                edit { $0.coverAlone = value }
            }))
            Toggle("Split wide pages", isOn: Binding(get: { resolved.split ?? true }, set: { value in edit { $0.split = value } }))
            Picker("Cut white margins", selection: binding(\.cropMargins, own)) {
                Text(PageSwitch.automatic(automaticCrop)).tag(Bool?.none)
                Text(PageSwitch.on).tag(Bool?.some(true))
                Text(PageSwitch.off).tag(Bool?.some(false))
            }
            if !book.isComic {
                Picker("Match theme", selection: binding(\.matchTheme, own)) {
                    Text(PageSwitch.automatic(automaticMatch)).tag(Bool?.none)
                    Text(PageSwitch.on).tag(Bool?.some(true))
                    Text(PageSwitch.off).tag(Bool?.some(false))
                }
            }
        } header: {
            Text("Pages")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if !book.isComic {
                    Text("Match theme draws white paper and black print in the theme’s colours. Automatic: on for pages of text, off for scans.")
                }
                if let series = book.series, !series.isEmpty {
                    Text("Settings chosen here are this book's own. Keep them for every book of “\(series)” with the button below.")
                }
            }
        }
        if let series = book.series, !series.isEmpty {
            Section {
                Button("Use for the whole series", systemImage: "books.vertical") {
                    defaults.setSettings(PageSettings.forSeries(shown: resolved, own: book.pageSettings,
                                                                series: defaults.settings(forSeries: series)), forSeries: series)
                }
                if defaults.settings(forSeries: series) != nil {
                    Button("Forget the series settings", systemImage: "arrow.uturn.backward") {
                        defaults.setSettings(nil, forSeries: series)
                    }
                }
            }
        }
    }

    /// What a setting would be if the book did not choose it itself.
    private func resolvedWithout<T>(_ key: WritableKeyPath<PageSettings, T?>) -> PageSettings {
        var own = (book.pageSettings ?? PageSettings()).current
        own[keyPath: key] = nil
        return PageSettings.resolved(book: own, series: defaults.settings(forSeries: book.series), hint: hint, language: language,
                                     app: defaults.app)
    }

    private func binding<T>(_ key: WritableKeyPath<PageSettings, T?>, _ own: PageSettings) -> Binding<T?> {
        Binding(get: { own[keyPath: key] }, set: { value in edit { $0[keyPath: key] = value } })
    }

    private func edit(_ change: (inout PageSettings) -> Void) {
        var own = book.pageSettings ?? PageSettings()
        change(&own)
        store.setPageSettings(own, for: book.id)
    }
}

/// The page settings opened from the reader's Text button.
struct PageSettingsSheet: View {
    let pager: PageReaderModel
    let store: LibraryStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if let book = pager.reader.book {
                    PageSettingsForm(book: book, store: store, defaults: pager.defaults, hint: pager.pages.direction,
                                     language: pager.language, automaticMode: pager.automaticMode, automaticCrop: pager.automaticCropping, automaticMatch: pager.automaticMatch)
                }
                PageAppDefaultsSection(defaults: pager.defaults)
            }
            .formStyle(.grouped)
            .sheetWidth()
            .sheetTitle("Pages")
            #if os(iOS) || os(visionOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.sheetBarButton(confirms: true) } }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 420)
        #endif
    }
}

/// The words of a setting that is on, off, or left to the app.
enum PageSwitch {
    static var on: String { String(localized: "On") }
    static var off: String { String(localized: "Off") }

    /// "Automatic", with what it means now when that is known: "Automatic (On)".
    static func automatic(_ now: Bool?) -> String {
        guard let now else { return String(localized: "Automatic") }
        return String(localized: "Automatic (\(now ? on : off))")
    }
}

/// What Automatic means for every book of pages that does not choose for itself: cutting margins and matching the
/// theme. Kept with the app's page settings, so it goes to the reader's other devices with them.
struct PageAppDefaultsSection: View {
    let defaults: PageDefaults

    var body: some View {
        Section {
            Picker("Cut white margins", selection: binding(\.cropMargins)) {
                Text("Pages of text on narrow screens").tag(Bool?.none)
                Text("Every book").tag(Bool?.some(true))
                Text("No book").tag(Bool?.some(false))
            }
            Picker("Match theme", selection: binding(\.matchTheme)) {
                Text("Pages of text").tag(Bool?.none)
                Text("Pages of text and scans").tag(Bool?.some(true))
                Text("No book").tag(Bool?.some(false))
            }
            @Bindable var defaults = defaults
            Toggle(isOn: $defaults.scatteredText) {
                Text("Adapted: text over drawings")
                Text("In a scan, words read off a drawing or a table are set as text. Off, such a page stays a picture.")
            }
            .accessibilityIdentifier("pages.scatteredText")
        } header: {
            Text("Every book of pages")
        } footer: {
            Text("Used where a book or its series does not choose. Comics always keep their own colours.")
        }
    }

    private func binding(_ key: WritableKeyPath<PageSettings, Bool?>) -> Binding<Bool?> {
        Binding(get: { defaults.app[keyPath: key] }, set: { value in defaults.app[keyPath: key] = value })
    }
}
