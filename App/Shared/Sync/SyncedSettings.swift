import Foundation
import Library
import ReaderCore
import ReaderLayout
import WatchLink

/// The part of the settings that follows the library to other devices. Each group is optional: a device
/// sends only what it syncs, and takes only what it syncs. Keys, the lock, watched folders and the sync
/// setup itself stay on the device.
nonisolated struct SyncedSettings: Codable, Equatable, Sendable {
    /// "Settings and reader toolbar".
    struct Reader: Codable, Equatable, Sendable {
        var accent: String
        var appLook: String
        var theme: String
        var mode: String
        var fontSize: Double
        var text: TextStyle
        var margins: TextMarginsValue
        /// The status line as builds from before the page number hold it; the whole one is `statusLineAll`.
        var statusLine: [String]
        /// The pinned row as builds from before Contents, Bookmark this page and Reading mode could be
        /// pinned hold it; the whole row is `pinsAll`.
        var pins: [String]
        var tapZones: [String]
        /// Read by builds from before the margins and columns were kept per situation: the margins of this
        /// device held upright, and whether it shows two columns now.
        var twoPages: Bool
        /// The margins and columns of every situation (`LayoutKey.storageKey`). The names say the kind of screen, so
        /// a phone never takes a Mac's margins. Missing from older builds. Only the margins and columns of the
        /// situations older builds know (`LayoutProfile.forOlderBuilds`); the full profiles are `layoutsAll`.
        var layouts: [String: LayoutProfile]?
        /// The edge the side panel slides in from (`PanelSide`), once a reader chose it; missing from older builds
        /// and from a device that never chose.
        var panelSide: String?
        /// The whole status line, the whole pinned row and the full profiles of every situation, with what older
        /// builds cannot hold. Missing from older builds, which pass them back as they came; read first
        /// (`OlderBuildList`, `LayoutProfile.merged(_:withAll:older:)`).
        var statusLineAll: [String]?
        /// The row with only the actions build 5ed301a0 knows: that build drops any other name from it and sends the
        /// shorter row back. The whole row is `pinsV2`, which it passes back as it came
        /// (`PinnedActions.taken(older:all:every:)`).
        var pinsAll: [String]?
        var layoutsAll: [String: LayoutProfile]?
        var pinsV2: [String]?
    }

    /// "Voice presets": how the book is read aloud.
    struct Speech: Codable, Equatable, Sendable {
        var unit: String
        var pause: Int
        var paragraphPause: Int
        var speed: Double
        var pitch: Int
        /// The last custom sleep timer ("minutes:60"), offered after the presets on every device. Missing from older
        /// builds, which ignore it and send it back as it came (`SyncEngine.settingsToSend`); left out while none
        /// was chosen, so the blob stays the same bytes as before.
        var sleepCustom: SleepChoice?

        init(unit: String, pause: Int, paragraphPause: Int, speed: Double, pitch: Int, sleepCustom: SleepChoice?) {
            self.unit = unit
            self.pause = pause
            self.paragraphPause = paragraphPause
            self.speed = speed
            self.pitch = pitch
            self.sleepCustom = sleepCustom
        }

        private enum CodingKeys: String, CodingKey { case unit, pause, paragraphPause, speed, pitch, sleepCustom }

        // A timer of a kind a newer build knows and this one does not leaves only that field open.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            unit = try c.decode(String.self, forKey: .unit)
            pause = try c.decode(Int.self, forKey: .pause)
            paragraphPause = try c.decode(Int.self, forKey: .paragraphPause)
            speed = try c.decode(Double.self, forKey: .speed)
            pitch = try c.decode(Int.self, forKey: .pitch)
            sleepCustom = try? c.decodeIfPresent(SleepChoice.self, forKey: .sleepCustom)
        }
    }

    /// "Statuses and shelf filters": the statuses hidden on the shelf and its order.
    struct Shelf: Codable, Equatable, Sendable {
        var hidden: [String]
        var sort: String
    }

    /// With "Settings and reader toolbar": how books of pages are shown where a book does not say, the settings
    /// kept for each series. `darkAtNight` is written for older builds only ("Dark pages in Night theme", which
    /// "Match theme" replaced) and never read.
    struct Pages: Codable, Equatable, Sendable {
        var app: PageSettings
        var series: [String: PageSettings]
        /// The fields of each series build 5ed301a0 does not know, each series under a name of its own right under
        /// `pages` (`SeriesPageSettings`): that build writes `series` back without them, and passes these back as
        /// they came.
        var seriesNewer: [String: [SeriesPageSettings.Entry]]
        var darkAtNight: Bool

        init(app: PageSettings, series: [String: PageSettings], darkAtNight: Bool) {
            self.app = app
            self.series = SeriesPageSettings.forOlderBuilds(series)
            seriesNewer = SeriesPageSettings.newer(series)
            self.darkAtNight = darkAtNight
        }

        /// The series settings both carry together.
        var allSeries: [String: PageSettings] { SeriesPageSettings.taken(older: series, newer: seriesNewer) }

        private enum CodingKeys: String, CodingKey { case app, series, darkAtNight }

        private struct Name: CodingKey {
            var stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Name.self)
            try c.encode(app, forKey: Name(stringValue: CodingKeys.app.stringValue))
            try c.encode(series, forKey: Name(stringValue: CodingKeys.series.stringValue))
            try c.encode(darkAtNight, forKey: Name(stringValue: CodingKeys.darkAtNight.stringValue))
            for (key, entries) in seriesNewer { try c.encode(entries, forKey: Name(stringValue: key)) }
        }

        // A value a newer version knows and this one does not leaves that field open, never the rest: page
        // settings are read field by field, and the series one by one.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            app = (try? c.decode(PageSettings.self, forKey: .app)) ?? PageSettings()
            var series: [String: PageSettings] = [:]
            if let entries = try? c.nestedContainer(keyedBy: Name.self, forKey: .series) {
                for key in entries.allKeys {
                    if let settings = try? entries.decode(PageSettings.self, forKey: key) { series[key.stringValue] = settings }
                }
            }
            self.series = series
            var newer: [String: [SeriesPageSettings.Entry]] = [:]
            let named = try decoder.container(keyedBy: Name.self)
            for key in named.allKeys where key.stringValue.hasPrefix(SeriesPageSettings.keyPrefix) {
                if let entries = try? named.decode([SeriesPageSettings.Entry].self, forKey: key) { newer[key.stringValue] = entries }
            }
            seriesNewer = newer
            darkAtNight = (try? c.decode(Bool.self, forKey: .darkAtNight)) ?? false
        }
    }

    var reader: Reader?
    var speech: Speech?
    var shelf: Shelf?
    var pages: Pages?
    /// The key map of each kind of device (Mac, iPad, phone); a sync replaces only the kinds it carries.
    var keys: KeySettings.Synced?
    /// How long removed books stay in Recently Deleted, for the whole library whatever groups a device syncs. Sent
    /// only once it was changed, so the settings of a library that never changed it keep their bytes; older builds
    /// pass it back as it came.
    var trash: TrashRetention?
    /// The thresholds of "Continue from another device", for the whole library like `trash`: sent only once
    /// changed, the later change winning. Older builds pass it back as it came.
    var continueRule: ContinueRule?

    /// The margins as plain numbers, so the blob does not depend on how `TextMargins` is coded.
    struct TextMarginsValue: Codable, Equatable, Sendable {
        var left, right, top, bottom: Double

        init(_ left: Double, _ right: Double, _ top: Double, _ bottom: Double) {
            self.left = left
            self.right = right
            self.top = top
            self.bottom = bottom
        }
    }

    static func encode(_ value: SyncedSettings) -> Data? {
        let encoder = JSONEncoder()
        // Sorted keys keep the same settings the same bytes, so an unchanged blob is not sent again.
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(value)
    }
}

extension AppSettings {
    /// The synced subset as it is now, for the groups this device syncs; nil when it syncs none.
    func syncedSettings() -> SyncedSettings? {
        var value = SyncedSettings()
        if syncSettings {
            let upright = profile(for: LayoutKey(device: DeviceShape.shared.device, orientation: .portrait,
                                                 posture: DeviceShape.shared.posture)).margins
            let line = statusLine.map(\.rawValue).sorted()
            let olderLayouts = LayoutProfile.forOlderBuilds(layouts)
            value.reader = .init(accent: accent.storageValue, appLook: appLook.rawValue, theme: readerTheme.rawValue,
                                 mode: readerModeRaw, fontSize: fontSize, text: text,
                                 margins: .init(upright.left, upright.right, upright.top, upright.bottom),
                                 statusLine: OlderBuildList.forOlderBuilds(line, known: StatusLineItem.olderBuilds),
                                 pins: PinnedActions.forOlderBuilds(pins),
                                 tapZones: tapZones.actions.map(\.rawValue), twoPages: showsTwoColumns,
                                 layouts: olderLayouts.isEmpty ? nil : olderLayouts, panelSide: panelSideChosen?.rawValue,
                                 statusLineAll: line, pinsAll: PinnedActions.forWholeRowBuilds(pins),
                                 layoutsAll: layouts.isEmpty ? nil : layouts, pinsV2: PinnedActions.encode(pins))
            let pageDefaults = PageDefaults.shared
            value.pages = .init(app: pageDefaults.app, series: pageDefaults.seriesSettings, darkAtNight: pageDefaults.app.matchTheme != false)
            value.keys = KeySettings.shared.syncedKeys
        }
        if syncVoices {
            value.speech = .init(unit: speechUnit.rawValue, pause: speechPause, paragraphPause: speechParagraphPause,
                                 speed: speechSpeed, pitch: speechPitch,
                                 sleepCustom: sleepLast.flatMap { $0.isPreset ? nil : $0 })
        }
        if syncStatuses, rememberFilters {
            value.shelf = .init(hidden: query.hidden.map(\.rawValue).sorted(), sort: query.sort.rawValue)
        }
        if trashRetention.since != nil { value.trash = trashRetention }
        if continueRule.since != nil { value.continueRule = continueRule }
        return value.reader == nil && value.speech == nil && value.shelf == nil && value.trash == nil && value.continueRule == nil ? nil : value
    }

    /// Touches only user-editable synced setting fields for `withObservationTracking`, avoiding transient screen or
    /// hinge geometry (`DeviceShape.shared.posture`, `layoutKey`, `twoColumnsFit`) that should never schedule a sync.
    func trackSyncedFields() {
        _ = trashRetention
        _ = continueRule
        _ = syncSettings
        _ = syncVoices
        _ = syncStatuses
        _ = rememberFilters
        if syncSettings {
            _ = accent
            _ = appLook
            _ = readerTheme
            _ = generalMode
            _ = fontSize
            _ = text
            _ = layouts
            _ = statusLine
            _ = pins
            _ = panelSideChosen
            _ = tapZones
            let pageDefaults = PageDefaults.shared
            _ = pageDefaults.app
            _ = pageDefaults.seriesSettings
            _ = KeySettings.shared.syncedKeys
        }
        if syncVoices {
            _ = speechUnit
            _ = speechPause
            _ = speechParagraphPause
            _ = speechSpeed
            _ = speechPitch
            _ = sleepLast
        }
        if syncStatuses, rememberFilters {
            _ = query.hidden
            _ = query.sort
        }
    }

    /// Takes the groups of another device's settings that this device syncs. Values this build does not know
    /// are skipped; a property is set only when it differs, so nothing is written for nothing.
    func apply(_ incoming: SyncedSettings) {
        // One value for the library: the later change wins, and a retention that was never changed here is taken.
        if let trash = incoming.trash, trash != trashRetention, (trash.since ?? 0) >= (trashRetention.since ?? 0) {
            trashRetention = trash
        }
        if let rule = incoming.continueRule, rule != continueRule, (rule.since ?? 0) >= (continueRule.since ?? 0) {
            continueRule = rule
        }
        if syncSettings, let reader = incoming.reader {
            let accent = Accent(storageValue: reader.accent)
            if accent != self.accent { self.accent = accent }
            if let look = AppLook(rawValue: reader.appLook), look != appLook { appLook = look }
            if let theme = ReaderTheme(rawValue: reader.theme), theme != readerTheme { readerTheme = theme }
            // An older build may still send the removed scroll-and-turn mode: it reads as scroll, and its value is
            // kept, so it is not sent back as a new edit (`readerModeRaw`).
            takeReaderMode(raw: reader.mode)
            let size = min(max(reader.fontSize, TextStyle.fontSizeRange.lowerBound), TextStyle.fontSizeRange.upperBound)
            if size != fontSize { fontSize = size }
            if reader.text != text { text = reader.text }
            // The margins and columns of an older build, kept for everything at once, are not taken: they would
            // overwrite the choices made for each situation here.
            // The whole values first; what an older build changed since in the shorter ones wins, without losing
            // what it cannot hold.
            let merged = LayoutProfile.merged(layouts, withAll: reader.layoutsAll, older: reader.layouts)
            if merged != layouts { layouts = merged }
            let names = OlderBuildList.taken(older: reader.statusLine, all: reader.statusLineAll, known: StatusLineItem.olderBuilds)
            let line = Set(names.compactMap(StatusLineItem.init(rawValue:)))
            if line != statusLine { statusLine = line }
            let pins = PinnedActions.taken(older: reader.pins, all: reader.pinsAll, every: reader.pinsV2)
            if pins != self.pins { self.pins = pins }
            if let side = reader.panelSide.flatMap(PanelSide.init(rawValue:)), side != panelSideChosen { panelSideChosen = side }
            let zones = reader.tapZones.compactMap(TapAction.init(rawValue:))
            if zones.count == 9, zones != tapZones.actions { tapZones = TapZones(actions: zones) }
        }
        if syncSettings, let pages = incoming.pages {
            let pageDefaults = PageDefaults.shared
            if pages.app != pageDefaults.app { pageDefaults.app = pages.app }
            let series = pages.allSeries
            if series != pageDefaults.seriesSettings { pageDefaults.seriesSettings = series }
        }
        if syncSettings, let keys = incoming.keys { KeySettings.shared.apply(syncedKeys: keys) }
        if syncVoices, let speech = incoming.speech {
            if let unit = SpeechUnit(rawValue: speech.unit), unit != speechUnit { speechUnit = unit }
            let pause = min(max(speech.pause, 0), 2000)
            if pause != speechPause { speechPause = pause }
            let paragraph = min(max(speech.paragraphPause, 0), 3000)
            if paragraph != speechParagraphPause { speechParagraphPause = paragraph }
            let speed = min(max(speech.speed, 0.5), 3)
            if speed != speechSpeed { speechSpeed = speed }
            let pitch = min(max(speech.pitch, -5), 5)
            if pitch != speechPitch { speechPitch = pitch }
            // Missing from an older build: the custom choice here stays.
            if let custom = speech.sleepCustom?.clamped, !custom.isPreset, custom != sleepLast { sleepLast = custom }
        }
        if syncStatuses, rememberFilters, let shelf = incoming.shelf {
            let hidden = Set(shelf.hidden.compactMap(ReadingStatus.init(rawValue:)))
            if hidden != query.hidden { query.hidden = hidden }
            if let sort = ShelfSort(rawValue: shelf.sort), sort != query.sort { query.sort = sort }
        }
    }
}
