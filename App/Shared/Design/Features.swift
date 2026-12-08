import Foundation
import Observation
import ReaderCore
import Voices

/// The groups the parts of the app that can be switched off are listed in.
nonisolated enum FeatureGroup: String, CaseIterable, Identifiable {
    case formats, sync, voices, watch, statistics, search
    var id: String { rawValue }
}

/// One part of the app that can be switched off: a book format, a sync backend, a voice service, the watch
/// link or the statistics. All the code ships with the app; a part that is off is hidden and never made.
nonisolated enum Feature: Hashable, Identifiable, Sendable {
    case pdf, djvu, comics
    /// Archives of books: RAR and 7z (a ZIP of books is always read).
    case archives
    /// CHM, MOBI and the older Kindle files, UMD, DOCX, ODT and RTF.
    case legacyFormats
    /// The text on the pictures of comics, manga and scans shown translated, all on the device. Only
    /// where Apple's translator is: iPhone, iPad and Mac.
    case pageTranslation
    /// The text of a book read in another language, translated on the device, and read aloud in it.
    /// Only where Apple's translator is: iPhone, iPad and Mac.
    case textTranslation
    case iCloudFolder, cloudKit, webDAV, smb
    /// A voice service, LiveKit Inference, a server of the user's (`.server`) or the models on the device (`.local`).
    case voice(EngineKind)
    case watchLink
    case statistics
    /// The shelf's search through the text of every book, and the books' texts kept for it.
    case textSearch

    /// Every part this device has, in the order Settings lists them.
    static let all: [Feature] = ([.pdf, .djvu, .comics, .archives, .legacyFormats, .pageTranslation, .textTranslation, .iCloudFolder, .cloudKit, .webDAV, .smb]
        + ([EngineKind.local] + EngineRegistry.services + [EngineKind.server]).map(Feature.voice) + [.watchLink, .statistics, .textSearch])
        .filter(\.isAvailable)

    /// False for a part this kind of device cannot have: on visionOS there is no runtime for the models on the
    /// device and no paired watch; Apple TV has neither of them and no Files to choose a share in either, and no shelf search to search the books' text from.
    /// Apple's translator is on iPhone, iPad and Mac only.
    var isAvailable: Bool {
        #if os(visionOS)
        self != .voice(.local) && self != .watchLink && self != .pageTranslation && self != .textTranslation
        #elseif os(tvOS)
        self != .smb && self != .voice(.local) && self != .watchLink && self != .textSearch && self != .pageTranslation
            && self != .textTranslation
        #else
        true
        #endif
    }

    var id: String { key }

    /// The name of its UserDefaults entry, after "feature.".
    var key: String {
        switch self {
        case .pdf: "pdf"
        case .djvu: "djvu"
        case .comics: "comics"
        case .archives: "archives"
        case .legacyFormats: "legacyFormats"
        case .pageTranslation: "pageTranslation"
        case .textTranslation: "textTranslation"
        case .iCloudFolder: "iCloudFolder"
        case .cloudKit: "cloudKit"
        case .webDAV: "webDAV"
        case .smb: "smb"
        case .voice(let kind): "voice." + kind.rawValue
        case .watchLink: "watchLink"
        case .statistics: "statistics"
        case .textSearch: "textSearch"
        }
    }

    var group: FeatureGroup {
        switch self {
        case .pdf, .djvu, .comics, .archives, .legacyFormats, .pageTranslation, .textTranslation: .formats
        case .iCloudFolder, .cloudKit, .webDAV, .smb: .sync
        case .voice: .voices
        case .watchLink: .watch
        case .statistics: .statistics
        case .textSearch: .search
        }
    }

    /// The book formats this part reads.
    var formats: Set<BookFormat> {
        switch self {
        case .pdf: [.pdf]
        case .djvu: [.djvu]
        case .comics: [.cbz, .cbr, .cb7]
        case .legacyFormats: [.chm, .mobi, .azw3, .umd, .docx, .odt, .rtf]
        default: []
        }
    }

    /// The archive file name extensions this part opens.
    var archiveExtensions: Set<String> {
        self == .archives ? ["rar", "7z"] : []
    }
}

/// Which parts of the app are on, and the lazy factories that build them.
/// Everything is on by default; the state is kept in UserDefaults, one entry per part, on this device only.
@Observable
final class Features {
    static let shared = Features()

    /// The parts that are off.
    private(set) var off: Set<Feature> = []

    @ObservationIgnored let registry = LazyRegistry<Feature>(name: "feature")
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let engines: EngineRegistry

    init(defaults: UserDefaults = .standard, engines: EngineRegistry = .shared) {
        self.defaults = defaults
        self.engines = engines
        off = Set(Feature.all.filter { defaults.object(forKey: Self.defaultsKey($0)) as? Bool == false })
        for kind in EngineRegistry.services {
            registry.register(Feature.voice(kind)) { () -> (any CloudEngine)? in engines.cloud(kind) }
        }
        let parts = off
        for feature in parts { registry.setEnabled(false, for: feature) }
        // The engines of services that are off are never built. Nothing is built yet, so nothing is closed.
        Task {
            for case .voice(let kind) in parts where kind != .local && kind != .server { await engines.setEnabled(false, for: kind) }
        }
    }

    nonisolated static func defaultsKey(_ feature: Feature) -> String { "feature." + feature.key }

    func isOn(_ feature: Feature) -> Bool { feature.isAvailable && !off.contains(feature) }

    /// Switches a part on or off. Off hides it, lets go of what it built and keeps it from being built again.
    func set(_ feature: Feature, on: Bool) {
        guard isOn(feature) != on else { return }
        if on {
            off.remove(feature)
            defaults.removeObject(forKey: Self.defaultsKey(feature))
        } else {
            off.insert(feature)
            defaults.set(false, forKey: Self.defaultsKey(feature))
        }
        registry.setEnabled(on, for: feature)
        switch feature {
        case .voice(let kind):
            if kind == .local || kind == .server {
                if !on { VoiceLibrary.shared.featureTurnedOff(kind) }
            } else {
                let engines = engines
                Task {
                    if !on { await VoiceLibrary.shared.closeSessions(of: kind) }
                    await engines.setEnabled(on, for: kind)
                }
            }
        case .cloudKit:
            SyncCenter.current?.setCloudKit(enabled: on)
        case .watchLink:
            if !UITestMode.isOn {
                if on { WatchBridge.shared.resumeIfConfigured() } else { WatchBridge.shared.stop() }
            }
        case .statistics:
            if !on { ReadingClock.stopAll() }
        case .textSearch:
            TextIndex.shared.featureChanged(on: on)
        default:
            break
        }
    }

    // MARK: Factories

    /// Keeps the factory of a part: it runs the first time the part is asked for, never while the part is off.
    func register<Value: Sendable>(_ feature: Feature, _ factory: @escaping @Sendable () -> Value?) {
        registry.register(feature, factory)
    }

    /// The part's engine, built now when it was not; nil while the part is off or has no factory.
    func module<Value>(_ feature: Feature, as type: Value.Type = Value.self) -> Value? {
        registry.value(feature, as: type)
    }

    // MARK: Formats

    /// True when books of this format can be added and opened. Formats no part covers (EPUB, FB2, TXT, HTML,
    /// Markdown) are always on.
    func allows(_ format: BookFormat) -> Bool {
        Self.owner(of: format).map(isOn) ?? true
    }

    /// True when an archive with this file name extension ("zip", "rar", "7z") can be opened.
    func allowsArchive(extension ext: String) -> Bool {
        Self.archiveAllowed(ext.lowercased(), isOn: isOn)
    }

    /// The file name extensions of the books and archives that can be added now, as for a file picker.
    func fileExtensions(from all: [String]) -> [String] {
        all.filter { ext in
            if let format = BookFormat(fileName: "a." + ext) { return allows(format) }
            return allowsArchive(extension: ext)
        }
    }

    nonisolated static func owner(of format: BookFormat) -> Feature? {
        Feature.all.first { $0.formats.contains(format) }
    }

    private static func archiveAllowed(_ ext: String, isOn: (Feature) -> Bool) -> Bool {
        guard Feature.archives.archiveExtensions.contains(ext) else { return true }
        return isOn(.archives)
    }

    /// The same as `allows(_:)` from any thread, as a book is opened off the main actor: read from UserDefaults.
    nonisolated static func formatAllowed(_ format: BookFormat) -> Bool {
        guard let owner = owner(of: format) else { return true }
        return UserDefaults.standard.object(forKey: defaultsKey(owner)) as? Bool != false
    }

    /// The same as `isOn(_:)` from any thread.
    nonisolated static func isOn(_ feature: Feature) -> Bool {
        feature.isAvailable && UserDefaults.standard.object(forKey: defaultsKey(feature)) as? Bool != false
    }

    // MARK: Lists

    /// The parts of a group, in the order Settings lists them.
    static func features(in group: FeatureGroup) -> [Feature] { Feature.all.filter { $0.group == group } }

    /// The voice services that are on, in the order they are listed.
    func voiceServices(_ kinds: [EngineKind]) -> [EngineKind] { kinds.filter { isOn(.voice($0)) } }

    /// The parts built so far, by "registry.key", for a debug look at what launch made.
    static var debugBuilt: [String: Int] { DebugCounter.snapshot }
}
