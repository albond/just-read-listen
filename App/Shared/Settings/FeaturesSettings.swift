import Library
import ReaderCore
import SwiftUI
import Voices
import WatchLink

/// Settings, Features: which parts of the app are on. A part that is off is hidden and never loads. Turning off
/// a sync backend the library uses asks first, and stops syncing through it on this device.
struct FeaturesSettings: View {
    @Environment(AppSettings.self) private var settings
    @Environment(SyncCenter.self) private var sync
    @Environment(LibraryStore.self) private var store
    /// Books kept only on the server being turned off, while the switch is refused (download them first).
    @State private var notHere: [Book] = []
    /// A sync backend in use, while asked whether to turn it off.
    @State private var confirming: Feature?

    private var features: Features { .shared }

    var body: some View {
        Form {
            // A group this device has no part of (the watch, on visionOS) is not listed.
            ForEach(FeatureGroup.allCases.filter { !Features.features(in: $0).isEmpty }) { group in
                Section {
                    ForEach(Features.features(in: group)) { feature in
                        row(feature)
                        #if os(iOS) || os(visionOS)
                        if feature == .watchLink, features.isOn(.watchLink) { watchWait }
                        #endif
                    }
                } header: {
                    if group == FeatureGroup.allCases.first {
                        VStack(alignment: .leading, spacing: 0) {
                            SettingsIntro("Turn off what you don't use. A part that is off is hidden and doesn't load.")
                            Text(group.title)
                        }
                    } else {
                        Text(group.title)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Features")
        // The watch's own row comes and goes with the watch.
        .animation(.default, value: features.isOn(.watchLink))
        .alert(Text("Books not on this device: \(notHere.count)"), isPresented: Binding(get: { !notHere.isEmpty }, set: { if !$0 { notHere = [] } })) {
            Button("Download All") {
                let books = notHere
                Task { for book in books { try? await sync.download(book) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Their files are kept only in your storage now. Download them to this device first, so no book is left without its file.")
        }
    }

    /// Turning off the SMB or WebDAV server the book files are kept on is refused while a book has no file here.
    private func booksOnlyOnServer(_ feature: Feature) -> [Book] {
        guard feature == .smb || feature == .webDAV, settings.filesPlace != .devices else { return [] }
        return FileSwitchGuard.booksNotHere(in: store)
    }

    #if os(iOS) || os(visionOS)
    /// How long the watch keeps sending a play, a pause or another command before it says iPhone did not answer.
    private var watchWait: some View {
        @Bindable var settings = settings
        return Stepper(value: $settings.watchCommandWindow, in: CommandWindow.range, step: 1) {
            Text("Watch waits \(Int(settings.watchCommandWindow)) s for iPhone").monospacedDigit()
        }
    }
    #endif

    private func row(_ feature: Feature) -> some View {
        Toggle(isOn: Binding(get: { features.isOn(feature) }, set: { on in
            if !on, inUse(feature) {
                let missing = booksOnlyOnServer(feature)
                if missing.isEmpty { confirming = feature } else { notHere = missing }
            } else {
                features.set(feature, on: on)
                if feature == .cloudKit { sync.setCloudKit(enabled: on) }
            }
        })) {
            Text(feature.title)
            Text(feature.summary)
        }
        // The question comes out of the switch that asked it.
        .confirmationDialog(String(localized: "Turn off \(feature.title)?"),
                            isPresented: Binding(get: { confirming == feature }, set: { if !$0 { confirming = nil } }),
                            titleVisibility: .visible) {
            Button("Turn Off", role: .destructive) {
                confirming = nil
                turnOffInUse(feature)
            }
        } message: {
            Text("Your library syncs through it. Sync through it stops on this device.")
        }
    }

    /// True when the library or its book files sync through this backend now.
    private func inUse(_ feature: Feature) -> Bool {
        switch feature {
        case .iCloudFolder: settings.librarySync == .iCloud
        case .cloudKit: settings.librarySync == .iCloud && sync.cloudKit != nil
        case .webDAV: settings.librarySync == .webDAV || settings.filesPlace == .webDAV
        case .smb: settings.librarySync == .smb || settings.filesPlace == .smb
        default: false
        }
    }

    /// Turns a backend in use off and moves the library off it: no sync for the library, book files only on the
    /// devices.
    private func turnOffInUse(_ feature: Feature) {
        features.set(feature, on: false)
        if feature == .cloudKit {
            sync.setCloudKit(enabled: false)
            sync.syncNow()
            return
        }
        let library: LibrarySync? = switch feature {
        case .iCloudFolder: .iCloud
        case .webDAV: .webDAV
        case .smb: .smb
        default: nil
        }
        if let library, settings.librarySync == library {
            settings.librarySync = .off
            sync.stop()
            return
        }
        if (feature == .webDAV && settings.filesPlace == .webDAV) || (feature == .smb && settings.filesPlace == .smb) {
            settings.bookFiles = .devices
        }
        sync.syncNow()
    }
}

extension FeatureGroup {
    var title: String {
        switch self {
        case .formats: String(localized: "Formats")
        case .sync: String(localized: "Sync")
        case .voices: String(localized: "Voices")
        case .watch: "Apple Watch"
        case .statistics: String(localized: "Statistics")
        case .search: String(localized: "Search")
        }
    }
}

extension Feature {
    /// The part's name as Settings lists it.
    var title: String {
        switch self {
        case .pdf: "PDF"
        case .djvu: "DjVu"
        case .comics: String(localized: "Comics")
        case .archives: String(localized: "RAR and 7z archives")
        case .legacyFormats: String(localized: "Older formats")
        case .pageTranslation: String(localized: "Translate comics")
        case .textTranslation: String(localized: "Translate books")
        case .iCloudFolder: String(localized: "iCloud Drive folder")
        case .cloudKit: "CloudKit"
        case .webDAV: "WebDAV"
        case .smb: "SMB"
        case .voice(let kind): EngineKind.title(kind)
        case .watchLink: "Apple Watch"
        case .statistics: String(localized: "Statistics")
        case .textSearch: String(localized: "Search inside books")
        }
    }

    /// One plain line on what it is.
    var summary: String {
        switch self {
        case .pdf: String(localized: "Books and documents with fixed pages")
        case .djvu: String(localized: "Scanned books")
        case .comics: String(localized: "CBZ, CBR and CB7 comic books")
        case .archives: String(localized: "Books packed in RAR or 7z files")
        case .legacyFormats: "CHM, MOBI, UMD, DOCX, ODT, RTF"
        case .pageTranslation: String(localized: "Text on comic and manga pages in your language, translated on this device")
        case .textTranslation: String(localized: "Books in your language, translated on this device and read aloud in it")
        case .iCloudFolder: String(localized: "The library in a folder in iCloud Drive")
        case .cloudKit: String(localized: "Quick updates through iCloud, beside the folder")
        case .webDAV: String(localized: "The library or book files on a WebDAV server")
        case .smb: String(localized: "The library or book files on an SMB share")
        case .voice(let kind): kind.subtitle
        case .watchLink: String(localized: "Reading and listening from your watch")
        case .statistics: String(localized: "Reading time by day, month and year")
        case .textSearch: String(localized: "Find words in the text of every book from the shelf’s search field")
        }
    }
}
