import Library
import Observation
import ReaderCore
import ReaderLayout
import SwiftUI
import WatchLink

enum ShelfLayout: String, CaseIterable, Identifiable {
    case grid, list
    var id: String { rawValue }
}

enum ReaderTheme: String, CaseIterable, Identifiable {
    case system, day, sepia, night
    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: String(localized: "Automatic")
        case .day: String(localized: "Day")
        case .sepia: String(localized: "Sepia")
        case .night: String(localized: "Night")
        }
    }

    var paper: Color {
        self == .system ? Color(light: paperHex(dark: false), dark: paperHex(dark: true)) : Color(hex: paperHex(dark: false))
    }

    var ink: Color {
        self == .system ? Color(light: inkHex(dark: false), dark: inkHex(dark: true)) : Color(hex: inkHex(dark: false))
    }

    /// The paper as 0xRRGGBB, in the light or the dark appearance (only Automatic tells them apart): the pages of
    /// a PDF drawn in the theme's colours take it too.
    func paperHex(dark: Bool) -> UInt32 {
        switch self {
        case .system: dark ? 0x000000 : 0xFBFAF7
        case .day: 0xFBFAF7
        case .sepia: 0xF3E7D0
        case .night: 0x000000
        }
    }

    /// The ink as 0xRRGGBB, in the light or the dark appearance.
    func inkHex(dark: Bool) -> UInt32 {
        switch self {
        case .system: dark ? 0xC9C7C1 : 0x1B1C1E
        case .day: 0x1B1C1E
        case .sepia: 0x3F3223
        case .night: 0xC9C7C1
        }
    }

    /// The theme a "next theme" tap moves to: day, sepia, night, and round again.
    var next: ReaderTheme {
        switch self {
        case .system, .night: .day
        case .day: .sepia
        case .sepia: .night
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .day, .sepia: .light
        case .night: .dark
        }
    }
}

/// How the text moves in the reader. Stored by its raw value, read back with `init(stored:)`, which also reads
/// the values of older builds (`StoredReadingMode`).
enum ReaderMode: String, CaseIterable, Identifiable {
    /// Whole pages that turn; no scrolling.
    case pages
    /// One column per chapter that scrolls; no page turn.
    case scroll
    var id: String { rawValue }

    /// The mode a stored or synced raw value stands for: the removed mode that scrolled and turned reads as
    /// `scroll`; nil only for a value no build wrote.
    init?(stored raw: String?) {
        guard let mode = StoredReadingMode(stored: raw) else { return nil }
        switch mode {
        case .pages: self = .pages
        case .scroll: self = .scroll
        }
    }

    /// The stored form of this mode, as `StoredReadingMode` keeps it.
    var stored: StoredReadingMode {
        switch self {
        case .pages: .pages
        case .scroll: .scroll
        }
    }

    /// The mode of a reader who never chose one. Older builds started in scroll and turn, which reads as scroll
    /// now; the Mac never offered it and started in pages.
    static var standard: ReaderMode {
        #if os(macOS)
        .pages
        #else
        .scroll
        #endif
    }

    var label: String {
        switch self {
        case .pages: String(localized: "Pages")
        case .scroll: String(localized: "Scroll")
        }
    }

    /// The name in the reader's mode menu, where a mode stands without the others beside it to explain it.
    var menuTitle: String {
        switch self {
        case .pages: String(localized: "Pages")
        case .scroll: String(localized: "Scroll")
        }
    }

    var systemImage: String {
        switch self {
        // An open book and lines that move up and down: neither reads as the contents' list.
        case .pages: "book"
        case .scroll: "arrow.up.and.down.text.horizontal"
        }
    }
}

/// How the reader wants the text of a book set; the size is kept beside it as `fontSize`.
nonisolated struct TextStyle: Equatable, Hashable, Codable, Sendable {
    var font: ReaderFont = .newYork
    /// Line height as a multiple of the font size.
    var lineHeight: Double = 1.6
    var justify = false
    var hyphenate = true
    /// Indent the first line of every paragraph.
    var indent = true
    /// Use the fonts the book asks for and carries.
    var bookFonts = false
    /// Use the book's own alignment, indents, margins and relative sizes.
    var bookStyles = true
    /// Remove blank lines and extra spaces.
    var trim = false
    /// Set the lines of a hard-wrapped plain text file as the paragraphs they were cut from.
    var joinLines: JoinLines = .automatic

    static let lineHeightRange: ClosedRange<Double> = 1.2...2.2
    static let lineHeightStep = 0.05
    static let fontSizeRange: ClosedRange<Double> = 10...40

    init() {}

    /// Reads what was saved, keeping the default for anything a saved value does not have yet.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let plain = TextStyle()
        font = ((try? values.decode(ReaderFont.self, forKey: .font)) ?? plain.font).usable
        let height = (try? values.decode(Double.self, forKey: .lineHeight)) ?? plain.lineHeight
        lineHeight = min(max(height, Self.lineHeightRange.lowerBound), Self.lineHeightRange.upperBound)
        justify = (try? values.decode(Bool.self, forKey: .justify)) ?? plain.justify
        hyphenate = (try? values.decode(Bool.self, forKey: .hyphenate)) ?? plain.hyphenate
        indent = (try? values.decode(Bool.self, forKey: .indent)) ?? plain.indent
        bookFonts = (try? values.decode(Bool.self, forKey: .bookFonts)) ?? plain.bookFonts
        bookStyles = (try? values.decode(Bool.self, forKey: .bookStyles)) ?? plain.bookStyles
        trim = (try? values.decode(Bool.self, forKey: .trim)) ?? plain.trim
        joinLines = (try? values.decode(JoinLines.self, forKey: .joinLines)) ?? plain.joinLines
    }
}

/// What the quiet line at the bottom of the reader shows.
enum StatusLineItem: String, CaseIterable, Identifiable {
    case chapter, chapterNumber, page, percent, time, battery
    var id: String { rawValue }

    /// The items builds from before the page number know; the synced `reader.statusLine` holds only these
    /// (`OlderBuildList`).
    nonisolated static let olderBuilds: Set<String> = ["chapter", "chapterNumber", "percent", "time", "battery"]

    var label: String {
        switch self {
        case .chapter: String(localized: "Chapter title")
        case .chapterNumber: String(localized: "Chapter number")
        case .page: String(localized: "Page number")
        case .percent: String(localized: "Percent read")
        case .time: String(localized: "Clock")
        case .battery: String(localized: "Battery")
        }
    }
}

/// The look of the app outside the reader: the system's, or always light or dark.
enum AppLook: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: String(localized: "Automatic")
        case .light: String(localized: "Light")
        case .dark: String(localized: "Dark")
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    /// The sign of the look: day, night, or half of each for the system's.
    var symbol: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max"
        case .dark: "moon"
        }
    }
}

/// Where the library is synced (book maps, places, bookmarks, statuses, statistics, settings): iCloud, a folder
/// on an SMB share, a WebDAV server, or nowhere.
enum LibrarySync: String, CaseIterable, Identifiable {
    case iCloud, smb, webDAV, off
    var id: String { rawValue }
}

/// Which iCloud folder holds the library: the app's own "Just Read" folder in iCloud Drive, or a folder the user
/// picked (iCloud Drive where the app's own folder can't be used, or any other synced folder).
enum ICloudPlace: String {
    case container, folder
}

/// Where the book files are kept: with the library, on an SMB share or a WebDAV server of their own, or only on
/// the devices (other devices then get the books being read through the library).
enum BookFiles: String, CaseIterable, Identifiable {
    case library, smb, webDAV, devices
    var id: String { rawValue }
}

/// Which book files stay on this device once they are in the sync folder.
enum KeepFiles: String, CaseIterable, Identifiable {
    case all, recent
    var id: String { rawValue }
    /// How far back "recent" reaches.
    static let recentDays = 30
}

/// User preferences, kept in UserDefaults. The synced part travels as one blob (see `SyncedSettings`).
@Observable
final class AppSettings {
    /// The standard store; a UI test run has one of its own (`UITestMode`).
    private let defaults = UITestMode.defaults

    var accent: Accent { didSet { defaults.set(accent.storageValue, forKey: "accent") } }
    var shelfLayout: ShelfLayout { didSet { defaults.set(shelfLayout.rawValue, forKey: "shelf.layout") } }
    var coverWidth: Double { didSet { defaults.set(coverWidth, forKey: "shelf.coverWidth") } }
    var query: ShelfQuery {
        didSet { if let data = try? JSONEncoder().encode(query) { defaults.set(data, forKey: "shelf.query") } }
    }
    /// nil until the reader answers the first "same book" question.
    var grouping: Bool? {
        didSet { defaults.set(grouping.map { $0 ? 1 : 0 } ?? -1, forKey: "library.grouping") }
    }
    var readerTheme: ReaderTheme { didSet { defaults.set(readerTheme.rawValue, forKey: "reader.theme") } }
    /// The reading mode of a situation that has none of its own yet (`LayoutProfile.mode`): the last one chosen
    /// anywhere, and the one older builds read and sync.
    var generalMode: ReaderMode { didSet { defaults.set(generalMode.rawValue, forKey: "reader.mode") } }
    /// The reading mode of the situation the reader is in now: each situation keeps its own, and a choice is
    /// kept for this situation and becomes the general one. Two columns turn pages whatever it is.
    var readerMode: ReaderMode {
        get { profile.mode.flatMap(ReaderMode.init(rawValue:)) ?? generalMode }
        set {
            if profile.mode != newValue.rawValue { profile.mode = newValue.rawValue }
            if generalMode != newValue { generalMode = newValue }
        }
    }
    /// The reading mode of the situation of `profile`.
    func readerMode(for profile: LayoutProfile) -> ReaderMode {
        profile.mode.flatMap(ReaderMode.init(rawValue:)) ?? generalMode
    }
    /// Chooses the reading mode for the situation `key` (one window's own, which need not be `layoutKey` when two
    /// windows are open) and makes it the general one, as `readerMode` does for the situation in front.
    func setReaderMode(_ mode: ReaderMode, for key: LayoutKey) {
        var kept = profile(for: key)
        if kept.mode != mode.rawValue {
            kept.mode = mode.rawValue
            layouts[key.storageKey] = kept
        }
        if generalMode != mode { generalMode = mode }
    }
    /// The reading mode as stored and synced: an older build's value that still reads as the mode in use (the
    /// removed scroll-and-turn mode, read as scroll) is kept, so the update alone is not sent as a choice made on
    /// this device. It changes once a mode is chosen here or taken from another device.
    var readerModeRaw: String {
        StoredReadingMode.raw(for: generalMode.stored, keeping: defaults.string(forKey: "reader.mode"))
    }
    /// No reading mode was ever chosen here or taken from another device, and no book was read yet (`readBefore`):
    /// the first book opened asks "Pages" or "Scroll" (`ModeQuestion`). Answering stores the mode, so it is asked once.
    func asksReadingMode(readBefore: Bool) -> Bool {
        StoredReadingMode.asksOnFirstOpen(stored: defaults.string(forKey: "reader.mode"), readBefore: readBefore)
    }

    /// Takes the reading mode another device synced, by its raw value: the mode it reads as, keeping an older
    /// build's value when it still reads as the mode in use, so the next sync does not send it back as a new edit.
    func takeReaderMode(raw: String) {
        guard let mode = ReaderMode(stored: raw) else { return }
        // The general mode only: each situation keeps the mode it has (`LayoutProfile.mode`, synced with it).
        if mode != generalMode { generalMode = mode }
        let kept = StoredReadingMode.raw(for: mode.stored, keeping: raw)
        if defaults.string(forKey: "reader.mode") != kept { defaults.set(kept, forKey: "reader.mode") }
    }
    /// A short name under the symbol of each button of the reader's row, the player, the shelf's Select bar and
    /// the Mac's reader toolbar, the same on every device. On by default, so a new reader need not guess; this
    /// device only.
    var buttonLabels: Bool { didSet { defaults.set(buttonLabels, forKey: "controls.buttonLabels") } }
    /// The margins and columns chosen for each situation the reader meets (`LayoutKey.storageKey`); a situation
    /// not here uses `LayoutProfile.standard(for:)`.
    var layouts: [String: LayoutProfile] {
        didSet { defaults.set(try? JSONEncoder().encode(layouts), forKey: "reader.layouts.v1") }
    }
    /// The situation the reader is in now: set by the reader from its window (`enter(_:)`), never saved.
    private(set) var layoutKey: LayoutKey
    /// The reader has told its situation since launch, so `layoutKey` is one it showed.
    @ObservationIgnored private var situationShown = false

    /// The reader is in `key` now. The situation it leaves and the one it comes to keep the reading mode they
    /// showed, so a mode chosen later elsewhere does not change them: switching back brings back each one's.
    func enter(_ key: LayoutKey) {
        if key != layoutKey {
            if situationShown { keepMode(of: layoutKey) }
            layoutKey = key
        }
        situationShown = true
        keepMode(of: key)
    }

    /// Gives a situation the general mode as its own, if it has none yet. Not while the first book's question of
    /// pages or scroll is still to be answered: the answer is the mode.
    private func keepMode(of key: LayoutKey) {
        guard defaults.string(forKey: "reader.mode") != nil, profile(for: key).mode == nil else { return }
        var kept = profile(for: key)
        kept.mode = generalMode.rawValue
        // The app works it out, the reader did not choose it: no change of the reader's to send.
        if let appChanges { appChanges { self.layouts[key.storageKey] = kept } } else { layouts[key.storageKey] = kept }
    }
    /// Runs a change of the synced settings that the app makes by itself, so it is not taken as the reader's change
    /// (`SyncCenter`, `SyncOptions.settingChanges`); nil runs it as it is.
    @ObservationIgnored var appChanges: ((() -> Void) -> Void)?

    /// The longest line of one column in the situation of `profile`, in points, for the reader's font and size;
    /// nil without a limit.
    func maxLineWidth(for profile: LayoutProfile) -> CGFloat? {
        let face = text.font.usable
        let cacheKey = "\(face.rawValue)/\(shownFontSize)"
        let width: CGFloat
        if let known = characterWidths[cacheKey] {
            width = known
        } else {
            width = LineLength.characterWidth(of: face.font(size: CGFloat(shownFontSize)))
            characterWidths[cacheKey] = width
        }
        return LineLength.maxWidth(characters: profile.lineLength, characterWidth: width)
    }
    @ObservationIgnored private var characterWidths: [String: CGFloat] = [:]

    /// The longest line of the situation the reader is in now, in characters; 0 for no limit.
    var lineLength: Int {
        get { profile.lineLength ?? LineLength.standard }
        set { profile.lineLength = newValue <= 0 ? 0 : newValue }
    }
    /// Whether two columns fit the reader's window at the current size of the text; set with `layoutKey`.
    var twoColumnsFit = true
    /// A light tap in the hand when a turned page settles (iPhone).
    var turnHaptics: Bool { didSet { defaults.set(turnHaptics, forKey: "reader.turnHaptics") } }
    /// A column's width is floored to a few points (`WidthSnap`), so a window resized a little keeps its lines; off,
    /// the text takes every point the border leaves. Kept on this device.
    var widthSnap: Bool { didSet { defaults.set(widthSnap, forKey: "reader.widthSnap") } }
    /// The step a column's width is floored to.
    var widthStep: CGFloat { widthSnap ? WidthSnap.standardStep : 1 }
    /// Lines laid out are kept on this device (Caches, never synced), so chapters and books open on lines
    /// already set. Off, nothing is kept or set in the background. Kept on this device.
    var lineIndex: Bool { didSet { defaults.set(lineIndex, forKey: "reader.lineIndex"); LineIndex.shared.poke() } }
    /// The background pass sets every book of the library, not only the open one.
    var indexAllBooks: Bool { didSet { defaults.set(indexAllBooks, forKey: "reader.indexAllBooks"); LineIndex.shared.poke() } }
    var fontSize: Double { didSet { defaults.set(fontSize, forKey: "reader.fontSize") } }
    /// The size the text is drawn at here. Apple TV is read from across the room, so there the same size setting,
    /// which the devices share, draws the text twice as large: large print with nothing else to set.
    var shownFontSize: Double { fontSize * Self.distanceScale }
    #if os(tvOS)
    static let distanceScale: Double = 2
    #else
    static let distanceScale: Double = 1
    #endif
    /// Font, line height and the other choices of "Text and layout".
    var text: TextStyle {
        didSet { defaults.set(try? JSONEncoder().encode(text), forKey: "reader.text") }
    }
    /// The profile of a situation, as chosen or by default.
    func profile(for key: LayoutKey) -> LayoutProfile {
        layouts[key.storageKey] ?? LayoutProfile.standard(for: key)
    }

    /// The margins and columns of the situation the reader is in now; a change is kept for this situation only.
    var profile: LayoutProfile {
        get { profile(for: layoutKey) }
        set { layouts[layoutKey.storageKey] = newValue }
    }

    var margins: TextMargins {
        get { profile.margins }
        set { profile.margins = newValue.clamped }
    }

    /// The columns chosen for the situation the reader is in now, 1 or 2; two show only where they fit.
    var columns: Int {
        get { profile.columns }
        set { profile.columns = newValue }
    }

    /// Two columns are on screen now: chosen for this situation and fitting the window.
    var showsTwoColumns: Bool { columns == 2 && twoColumnsFit }
    var statusLine: Set<StatusLineItem> {
        didSet { defaults.set(statusLine.map(\.rawValue).sorted(), forKey: "reader.statusLine") }
    }
    /// Actions pinned to the reader's toolbar, in the order they show; the rest are in More.
    var pins: [ReaderAction] {
        didSet { defaults.set(PinnedActions.encode(pins), forKey: "reader.pins") }
    }
    /// The edge the reader's side panel (contents, bookmarks, pictures) slides in from, as chosen; nil until the
    /// reader chooses, which is the side of the Contents and bookmark buttons (`PanelSide.standard`). Only a choice
    /// is synced, so a device that never chose does not send its default over another device's choice.
    var panelSideChosen: PanelSide? {
        didSet { defaults.set(panelSideChosen?.rawValue, forKey: "reader.panelSide") }
    }
    /// The edge the side panel slides in from.
    var panelSide: PanelSide {
        get { panelSideChosen ?? .standard }
        set { panelSideChosen = newValue }
    }
    /// What a tap does in each of the nine zones of the page.
    var tapZones: TapZones {
        didSet { defaults.set(try? JSONEncoder().encode(tapZones), forKey: "reader.tapZones") }
    }
    /// Keeps the reader in the orientation it was locked in (iPhone).
    var rotationLocked: Bool { didSet { defaults.set(rotationLocked, forKey: "reader.rotationLocked") } }
    /// The language the text of comics and manga is translated into, as a BCP-47 code; empty for the app's own
    /// language. One choice for every book, on this device.
    var translateTo: String { didSet { defaults.set(translateTo, forKey: "reader.translateTo") } }
    /// The colour the last highlight was given; the next one starts in it.
    var highlightColour: Int { didSet { defaults.set(highlightColour, forKey: "reader.highlightColour") } }
    /// Reading aloud: the language ("" picks the book's own), the voice ("" picks the best one for it), the
    /// speed as a multiple of the usual one, the pitch in steps from -5 to 5, and the pause between sentences.
    var speechLanguage: String { didSet { defaults.set(speechLanguage, forKey: "speech.language") } }
    var speechVoice: String { didSet { defaults.set(speechVoice, forKey: "speech.voice") } }
    var speechSpeed: Double { didSet { defaults.set(speechSpeed, forKey: "speech.speed") } }
    var speechPitch: Int { didSet { defaults.set(speechPitch, forKey: "speech.pitch") } }
    var speechPause: Int { didSet { defaults.set(speechPause, forKey: "speech.pause") } }
    /// How much is read at a time: phrases, sentences or paragraphs.
    var speechUnit: SpeechUnit { didSet { defaults.set(speechUnit.rawValue, forKey: "speech.unit") } }
    /// True: in a book of pages (PDF, DjVu) the voice passes over the running heads, running feet and page numbers
    /// printed on every page; the pages themselves are shown as they are. Kept on this device.
    var speechSkipsPageLines: Bool { didSet { defaults.set(speechSkipsPageLines, forKey: "speech.skipPageLines") } }
    /// Silence after the last piece of a paragraph, in milliseconds; the pause between pieces is `speechPause`.
    var speechParagraphPause: Int { didSet { defaults.set(speechParagraphPause, forKey: "speech.paragraphPause") } }
    /// How the words being read are shown in the text.
    var spokenMark: SpokenMark { didSet { defaults.set(spokenMark.rawValue, forKey: "speech.mark") } }
    /// What other apps' sound does while the book is read: paused, made quieter, or left playing. Kept on this
    /// device only. The older on/off key is still written (`OtherSounds.legacyKey`), so an older build on this
    /// device keeps the nearest choice.
    var speechOtherSounds: OtherSounds {
        didSet {
            defaults.set(speechOtherSounds.rawValue, forKey: OtherSounds.key)
            defaults.set(speechOtherSounds.legacyLowersOthers, forKey: OtherSounds.legacyKey)
        }
    }
    /// True: the sleep timer pauses the reading, so it goes on with a tap. False: it stops it.
    var sleepPauses: Bool { didSet { defaults.set(sleepPauses, forKey: "speech.sleepPauses") } }
    /// How long the watch keeps sending a command before it says the phone did not answer, in seconds
    /// (`CommandWindow`). Kept on this device; the watch is told beside the state.
    var watchCommandWindow: Double { didSet { defaults.set(watchCommandWindow, forKey: "watch.commandWindow") } }
    /// True: while the book is read aloud, a Live Activity shows the player on the Lock Screen, in the Dynamic Island
    /// and in the watch's Smart Stack, and the watch keeps its reading widget at the top. Kept on this device.
    var keepPlayer: Bool { didSet { defaults.set(keepPlayer, forKey: "speech.keepPlayer") } }
    /// True: while the book is read aloud, the voice's strip carries a lock that makes the page ignore every touch.
    var listenLockShown: Bool { didSet { defaults.set(listenLockShown, forKey: "speech.lockButton") } }
    /// True: while the voice reads, only the voice moves the text. Swipes, scrolls and turning taps do nothing, and
    /// a tap on a sentence reads from there. False: the text moves under the reader's hand as it does otherwise.
    var listenHoldsText: Bool { didSet { defaults.set(listenHoldsText, forKey: "speech.holdsText") } }
    /// In the scroll layout, the lines of text kept above the sentence the voice reads when the text has to move
    /// to keep up with it (0 to 5): the eyes that follow the voice keep what came just before.
    var listenLinesAbove: Int { didSet { defaults.set(listenLinesAbove, forKey: "speech.linesAbove") } }
    /// The last custom sleep timer, offered after 15 and 30 minutes and the end of the chapter in the app and on the
    /// watch, and synced with the voice settings; nil before one was ever chosen. An earlier build kept its last
    /// choice of any kind under the same key; a preset kept there is simply not offered twice.
    var sleepLast: SleepChoice? { didSet { defaults.set(sleepLast?.text, forKey: "speech.sleepLast") } }
    /// Speed of auto-scroll, 1 to 9; the next auto-scroll starts at the one last used.
    var autoSpeed: Int { didSet { defaults.set(autoSpeed, forKey: "reader.autoSpeed") } }

    /// The look of the shelf and the settings; the reader keeps its own theme.
    var appLook: AppLook { didSet { defaults.set(appLook.rawValue, forKey: "app.look") } }
    /// The status a newly imported book starts with.
    var newBookStatus: ReadingStatus { didSet { defaults.set(newBookStatus.rawValue, forKey: "library.newStatus") } }
    /// Off: the statuses hidden on the shelf are shown again at each launch.
    var rememberFilters: Bool { didSet { defaults.set(rememberFilters, forKey: "shelf.rememberFilters") } }
    /// Letters come out of the books and play between the covers while the shelf is left alone (a prototype).
    var livingShelf: Bool { didSet { defaults.set(livingShelf, forKey: "shelf.living") } }
    /// How long removed books stay in Recently Deleted, with the value it replaced. Synced with the library
    /// (`SyncedSettings.trash`) once it was changed; library data, so "Delete All Settings" leaves it.
    var trashRetention: TrashRetention {
        didSet { defaults.set(try? JSONEncoder().encode(trashRetention), forKey: "library.trashRetention") }
    }
    /// On the Mac a click on a row of the list shows the book's card and a double-click opens it; off (the default),
    /// a click opens it, as a tap on a cover does.
    var listClickShowsCard: Bool { didSet { defaults.set(listClickShowsCard, forKey: "shelf.listClickShowsCard") } }
    /// Reading time is counted only while this is on.
    var keepStats: Bool { didSet { defaults.set(keepStats, forKey: "stats.keep") } }
    /// The app asks for Face ID, Touch ID or the passcode before it shows anything.
    var lockEnabled: Bool { didSet { defaults.set(lockEnabled, forKey: "lock.enabled") } }
    /// Seconds in the background before the lock closes the app again: 0, 60 or 300.
    var lockAfter: Int { didSet { defaults.set(lockAfter, forKey: "lock.after") } }
    static let lockAfterChoices = [0, 60, 300]
    /// Covers the app's window in the app switcher while the lock is on.
    var hideInSwitcher: Bool { didSet { defaults.set(hideInSwitcher, forKey: "lock.hideInSwitcher") } }

    /// Sync. The WebDAV password is in the Keychain (`SyncCenter.passwordAccount`), never here.
    var librarySync: LibrarySync { didSet { defaults.set(librarySync.rawValue, forKey: "sync.library") } }
    var iCloudPlace: ICloudPlace { didSet { defaults.set(iCloudPlace.rawValue, forKey: "sync.iCloudPlace") } }
    var bookFiles: BookFiles { didSet { defaults.set(bookFiles.rawValue, forKey: "sync.bookFiles") } }
    /// The books being read are kept in the library too while the book files are elsewhere.
    var currentInLibrary: Bool { didSet { defaults.set(currentInLibrary, forKey: "sync.currentBooks") } }
    /// The statuses of the books kept in the library storage for every device: all but finished and dropped at first.
    var storedStatuses: Set<ReadingStatus> {
        didSet { defaults.set(storedStatuses.map(\.rawValue).sorted(), forKey: "sync.storedStatuses") }
    }
    /// Only books read in this many last days are kept there; 0 is no limit.
    var storedDays: Int { didSet { defaults.set(storedDays, forKey: "sync.storedDays") } }
    static let storedDayChoices = [0, 7, 30, 90]
    /// The files rule (Settings › Sync › Book files): which books go to storage and after how
    /// many days without reading a copy may leave it (`FileRule.freeAfterChoices`; 0 is never). Read from the older
    /// settings until first changed (`SyncRuleSettings.swift`); the older keys are still written for the nearest
    /// meaning, so an older build on this device keeps working.
    var filesWhich: FileRule.Which { didSet { defaults.set(filesWhich.rawValue, forKey: "sync.files.which") } }
    var filesFreeAfter: Int { didSet { defaults.set(filesFreeAfter, forKey: "sync.files.freeAfter") } }
    /// The place chosen in the new Settings; nil before, while it is read from `bookFiles` and `currentInLibrary`.
    var filesPlaceChoice: FileRule.Place? { didSet { defaults.set(filesPlaceChoice?.rawValue, forKey: "sync.files.place") } }
    /// How many days "Free space for books not opened in" reaches on this device (`keepDayChoices`).
    var keepDays: Int { didSet { defaults.set(keepDays, forKey: "sync.keepDays") } }
    static let keepDayChoices = [30, 90]
    /// What the move to the new Sync settings changed for this device, said once (`SyncMigrationNote`); empty once
    /// read.
    var syncNote: [String] { didSet { defaults.set(syncNote, forKey: "sync.migrationNote") } }
    /// The name of the chosen sync folder, to show; the folder itself is a bookmark kept by `SyncCenter`.
    var syncFolderName: String { didSet { defaults.set(syncFolderName, forKey: "sync.folderName") } }
    /// The SMB server and share, such as smb://nas.local/books; used to connect to it again on the Mac.
    var smbAddress: String { didSet { defaults.set(smbAddress, forKey: "sync.smb.address") } }
    /// The name of the folder chosen on the SMB share.
    var smbFolderName: String { didSet { defaults.set(smbFolderName, forKey: "sync.smb.folderName") } }
    var webDAVAddress: String { didSet { defaults.set(webDAVAddress, forKey: "sync.webDAV.address") } }
    var webDAVFolder: String { didSet { defaults.set(webDAVFolder, forKey: "sync.webDAV.folder") } }
    var webDAVUser: String { didSet { defaults.set(webDAVUser, forKey: "sync.webDAV.user") } }
    /// "What to sync".
    var syncPositions: Bool { didSet { defaults.set(syncPositions, forKey: "sync.positions") } }
    var syncStatuses: Bool { didSet { defaults.set(syncStatuses, forKey: "sync.statuses") } }
    var syncSettings: Bool { didSet { defaults.set(syncSettings, forKey: "sync.settings") } }
    var syncVoices: Bool { didSet { defaults.set(syncVoices, forKey: "sync.voices") } }
    var keepFiles: KeepFiles { didSet { defaults.set(keepFiles.rawValue, forKey: "sync.keepFiles") } }
    /// Download the files of Reading and To read books ahead while on Wi-Fi. This device only.
    var prefetchOnWiFi: Bool { didSet { defaults.set(prefetchOnWiFi, forKey: "sync.prefetch") } }
    /// How many seconds the page rests before the place in the book goes to the other devices while it stays open
    /// (`ReadingStops.idleChoices`). This device only.
    var placePause: Int { didSet { defaults.set(placePause, forKey: "sync.placePause") } }
    /// How many seconds apart the place goes to the other devices while the voice reads without stopping
    /// (`ReadingStops.idleChoices`), so "Listen here" there goes on from the same sentence. This device only.
    var voicePlacePause: Int { didSet { defaults.set(voicePlacePause, forKey: "sync.voicePlacePause") } }
    /// The thresholds of "Continue from another device": when reading here makes a place real, worth offering on
    /// the other devices. One value for the library, synced once changed (`SyncedSettings.continueRule`), the later
    /// change winning; like Recently Deleted, "Delete All Settings" leaves it.
    var continueRule: ContinueRule {
        didSet { defaults.set(try? JSONEncoder().encode(continueRule), forKey: "sync.continueRule") }
    }
    /// The name the user gave this device in Settings › Devices; empty for the system's name. It reaches the other
    /// devices with this device's head (`nm`).
    var deviceName: String { didSet { defaults.set(deviceName, forKey: "sync.deviceName") } }

    /// Where the book files are as this device is set up: `.library` also when they are on the same kind of place
    /// as the library (the SMB share or the WebDAV server that holds it).
    var filesPlace: BookFiles {
        switch (librarySync, bookFiles) {
        case (.smb, .smb), (.webDAV, .webDAV): .library
        default: bookFiles
        }
    }

    /// Whether this device talks to an SMB share, for the library or for the book files.
    var usesSMB: Bool { librarySync == .smb || (librarySync != .off && filesPlace == .smb) }
    var usesWebDAV: Bool { librarySync == .webDAV || (librarySync != .off && filesPlace == .webDAV) }

    /// Pinned actions that work here and apply to a book of `content`, in order, no more than the row holds. One
    /// list of pins for every kind of book; what does not apply to this one takes no place.
    func shownPins(for content: ReaderCapabilities) -> [ReaderAction] {
        PinnedActions.shown(pins) { $0.isAvailable && $0.applies(to: content) }
    }

    /// Actions that work here, apply to a book of `content` and are not on its row: what More offers.
    func unpinned(for content: ReaderCapabilities) -> [ReaderAction] {
        PinnedActions.unpinned(pins) { $0.isAvailable && $0.applies(to: content) }
    }

    /// Pins an action or takes it off the toolbar, counting the pins that show for a book of `content` (nil: any
    /// book). Returns false when that toolbar is already full.
    @discardableResult
    func togglePin(_ action: ReaderAction, for content: ReaderCapabilities? = nil) -> Bool {
        let shows = { (action: ReaderAction) in action.isAvailable && (content.map(action.applies(to:)) ?? true) }
        guard let toggled = PinnedActions.toggled(action, in: pins, shown: shows) else { return false }
        pins = toggled
        return true
    }

    init() {
        accent = defaults.string(forKey: "accent").map(Accent.init(storageValue:)) ?? .standard
        shelfLayout = ShelfLayout(rawValue: defaults.string(forKey: "shelf.layout") ?? "") ?? .grid
        coverWidth = defaults.object(forKey: "shelf.coverWidth") as? Double ?? 132
        var saved = ShelfQuery()
        if let data = defaults.data(forKey: "shelf.query"), let decoded = try? JSONDecoder().decode(ShelfQuery.self, from: data) {
            saved = decoded
            saved.search = ""
        }
        let remember = defaults.object(forKey: "shelf.rememberFilters") as? Bool ?? true
        rememberFilters = remember
        livingShelf = defaults.object(forKey: "shelf.living") as? Bool ?? false
        trashRetention = defaults.data(forKey: "library.trashRetention").flatMap { try? JSONDecoder().decode(TrashRetention.self, from: $0) }
            ?? .standard
        listClickShowsCard = defaults.object(forKey: "shelf.listClickShowsCard") as? Bool ?? false
        #if DEBUG
        // For looking at it without going to Settings; not kept.
        if ProcessInfo.processInfo.arguments.contains("-livingShelf") { livingShelf = true }
        #endif
        if !remember { saved.hidden = [] }
        query = saved
        switch defaults.object(forKey: "library.grouping") as? Int {
        case 1: grouping = true
        case 0: grouping = false
        default: grouping = nil
        }
        readerTheme = ReaderTheme(rawValue: defaults.string(forKey: "reader.theme") ?? "") ?? .system
        generalMode = ReaderMode(stored: defaults.string(forKey: "reader.mode")) ?? .standard
        buttonLabels = defaults.object(forKey: "controls.buttonLabels") as? Bool ?? true
        turnHaptics = defaults.object(forKey: "reader.turnHaptics") as? Bool ?? true
        widthSnap = defaults.object(forKey: "reader.widthSnap") as? Bool ?? true
        lineIndex = defaults.object(forKey: "reader.lineIndex") as? Bool ?? true
        indexAllBooks = defaults.object(forKey: "reader.indexAllBooks") as? Bool ?? true
        let size = defaults.object(forKey: "reader.fontSize") as? Double ?? 19
        fontSize = min(max(size, TextStyle.fontSizeRange.lowerBound), TextStyle.fontSizeRange.upperBound)
        text = defaults.data(forKey: "reader.text").flatMap { try? JSONDecoder().decode(TextStyle.self, from: $0) } ?? TextStyle()
        layoutKey = LayoutKey(device: DeviceShape.idiom, orientation: .portrait)
        if let data = defaults.data(forKey: "reader.layouts.v1"),
           let saved = try? JSONDecoder().decode([String: LayoutProfile].self, from: data) {
            layouts = saved
        } else {
            // From the days of one border and one "two pages" switch for everything.
            let margins = defaults.data(forKey: "reader.margins").flatMap { try? JSONDecoder().decode(TextMargins.self, from: $0) }
            layouts = LayoutProfile.migrated(margins: margins, twoPages: defaults.object(forKey: "reader.twoPages") as? Bool,
                                             device: DeviceShape.idiom)
        }
        if let names = defaults.stringArray(forKey: "reader.statusLine") {
            statusLine = Set(names.compactMap(StatusLineItem.init(rawValue:)))
        } else {
            // The page number shows while the text turns as pages: of the whole book once the page index has it.
            statusLine = [.chapter, .page, .percent, .time]
        }
        let storedPins = defaults.stringArray(forKey: "reader.pins")
        var row = PinnedActions.decode(storedPins)
        // The reading-mode button had a switch of its own beside the row ("reader.modeButton", this device only);
        // it is a pin like the others now, set in Edit toolbar alone. Once, the row takes what that switch showed.
        if !defaults.bool(forKey: "reader.modeButtonFolded") {
            let folded = PinnedActions.foldingModeButton(stored: storedPins,
                                                         shown: defaults.object(forKey: "reader.modeButton") as? Bool ?? true)
            if folded != row {
                row = folded
                defaults.set(PinnedActions.encode(folded), forKey: "reader.pins")
            }
            defaults.set(true, forKey: "reader.modeButtonFolded")
        }
        pins = row
        panelSideChosen = defaults.string(forKey: "reader.panelSide").flatMap(PanelSide.init(rawValue:))
        let zones = defaults.data(forKey: "reader.tapZones").flatMap { try? JSONDecoder().decode(TapZones.self, from: $0) }
        tapZones = zones?.actions.count == 9 ? zones! : TapZones()
        rotationLocked = defaults.object(forKey: "reader.rotationLocked") as? Bool ?? false
        translateTo = defaults.string(forKey: "reader.translateTo") ?? ""
        highlightColour = min(max(defaults.integer(forKey: "reader.highlightColour"), 0), Highlight.colourCount - 1)
        speechLanguage = defaults.string(forKey: "speech.language") ?? ""
        speechVoice = defaults.string(forKey: "speech.voice") ?? ""
        speechSpeed = min(max(defaults.object(forKey: "speech.speed") as? Double ?? 1, 0.5), 3)
        speechPitch = min(max(defaults.integer(forKey: "speech.pitch"), -5), 5)
        speechPause = min(max(defaults.object(forKey: "speech.pause") as? Int ?? 200, 0), 2000)
        speechUnit = SpeechUnit(rawValue: defaults.string(forKey: "speech.unit") ?? "") ?? .sentence
        speechParagraphPause = min(max(defaults.object(forKey: "speech.paragraphPause") as? Int ?? 600, 0), 3000)
        speechSkipsPageLines = defaults.object(forKey: "speech.skipPageLines") as? Bool ?? true
        spokenMark = SpokenMark(rawValue: defaults.string(forKey: "speech.mark") ?? "") ?? .fill
        speechOtherSounds = OtherSounds(stored: defaults.string(forKey: OtherSounds.key),
                                        legacyLowersOthers: defaults.bool(forKey: OtherSounds.legacyKey))
        sleepPauses = defaults.bool(forKey: "speech.sleepPauses")
        watchCommandWindow = CommandWindow.clamp(defaults.object(forKey: "watch.commandWindow") as? Double ?? CommandWindow.standard)
        keepPlayer = defaults.object(forKey: "speech.keepPlayer") as? Bool ?? true
        listenLockShown = defaults.object(forKey: "speech.lockButton") as? Bool ?? true
        listenHoldsText = defaults.object(forKey: "speech.holdsText") as? Bool ?? true
        listenLinesAbove = min(max(defaults.object(forKey: "speech.linesAbove") as? Int ?? 2, 0), 5)
        sleepLast = defaults.string(forKey: "speech.sleepLast").flatMap(SleepChoice.init(text:))
        autoSpeed = min(max(defaults.object(forKey: "reader.autoSpeed") as? Int ?? 3, 1), 9)
        appLook = AppLook(rawValue: defaults.string(forKey: "app.look") ?? "") ?? .system
        newBookStatus = ReadingStatus(rawValue: defaults.string(forKey: "library.newStatus") ?? "") ?? .toRead
        keepStats = defaults.object(forKey: "stats.keep") as? Bool ?? true
        lockEnabled = defaults.bool(forKey: "lock.enabled")
        let after = defaults.integer(forKey: "lock.after")
        lockAfter = Self.lockAfterChoices.contains(after) ? after : 0
        hideInSwitcher = defaults.object(forKey: "lock.hideInSwitcher") as? Bool ?? true
        if let saved = LibrarySync(rawValue: defaults.string(forKey: "sync.library") ?? "") {
            librarySync = saved
            iCloudPlace = ICloudPlace(rawValue: defaults.string(forKey: "sync.iCloudPlace") ?? "") ?? .container
            bookFiles = BookFiles(rawValue: defaults.string(forKey: "sync.bookFiles") ?? "") ?? .library
        } else if let old = defaults.string(forKey: "sync.mode") {
            // Settings from before the library and its files were set apart: everything stays where it was.
            switch old {
            case "folder": librarySync = .iCloud
            case "smb": librarySync = .smb
            case "webDAV": librarySync = .webDAV
            default: librarySync = .off
            }
            iCloudPlace = old == "folder" ? .folder : .container
            // Book files that were not synced stay on the devices.
            bookFiles = defaults.object(forKey: "sync.files") as? Bool == false ? .devices : .library
        } else {
            // A new setup: the library in the app's iCloud folder, the heavy book files on the devices, the books
            // being read in iCloud with the library.
            librarySync = .iCloud
            iCloudPlace = .container
            bookFiles = .devices
        }
        currentInLibrary = defaults.object(forKey: "sync.currentBooks") as? Bool ?? true
        storedStatuses = (defaults.stringArray(forKey: "sync.storedStatuses")).map { Set($0.compactMap(ReadingStatus.init(rawValue:))) }
            ?? SyncEngine.currentStatuses
        let days = defaults.integer(forKey: "sync.storedDays")
        storedDays = Self.storedDayChoices.contains(days) ? days : 0
        syncFolderName = defaults.string(forKey: "sync.folderName") ?? ""
        smbAddress = defaults.string(forKey: "sync.smb.address") ?? ""
        smbFolderName = defaults.string(forKey: "sync.smb.folderName") ?? ""
        webDAVAddress = defaults.string(forKey: "sync.webDAV.address") ?? ""
        webDAVFolder = defaults.string(forKey: "sync.webDAV.folder") ?? "JustRead"
        webDAVUser = defaults.string(forKey: "sync.webDAV.user") ?? ""
        syncPositions = defaults.object(forKey: "sync.positions") as? Bool ?? true
        syncStatuses = defaults.object(forKey: "sync.statuses") as? Bool ?? true
        syncSettings = defaults.object(forKey: "sync.settings") as? Bool ?? true
        syncVoices = defaults.object(forKey: "sync.voices") as? Bool ?? true
        keepFiles = KeepFiles(rawValue: defaults.string(forKey: "sync.keepFiles") ?? "") ?? .all
        prefetchOnWiFi = defaults.object(forKey: "sync.prefetch") as? Bool ?? true
        let pause = defaults.integer(forKey: "sync.placePause")
        placePause = ReadingStops.idleChoices.contains(pause) ? pause : Int(ReadingStops.idleStop)
        let voicePause = defaults.integer(forKey: "sync.voicePlacePause")
        voicePlacePause = ReadingStops.idleChoices.contains(voicePause) ? voicePause : Int(ReadingStops.voiceStop)
        continueRule = defaults.data(forKey: "sync.continueRule").flatMap { try? JSONDecoder().decode(ContinueRule.self, from: $0) }
            ?? ContinueRule()
        deviceName = DeviceInfo.normalized(defaults.string(forKey: "sync.deviceName")) ?? ""
        let keep = defaults.integer(forKey: "sync.keepDays")
        keepDays = Self.keepDayChoices.contains(keep) ? keep : KeepFiles.recentDays
        filesPlaceChoice = defaults.string(forKey: "sync.files.place").flatMap(FileRule.Place.init(rawValue:))
        syncNote = defaults.stringArray(forKey: "sync.migrationNote") ?? []
        filesWhich = .current
        filesFreeAfter = 0
        // Settings from before the library and its files were set apart are kept in their new form.
        if defaults.string(forKey: "sync.library") == nil, defaults.string(forKey: "sync.mode") != nil {
            defaults.set(librarySync.rawValue, forKey: "sync.library")
            defaults.set(iCloudPlace.rawValue, forKey: "sync.iCloudPlace")
            defaults.set(bookFiles.rawValue, forKey: "sync.bookFiles")
        }
        // The files rule: the new keys once written, else read from the older settings, once, with a note of what
        // that changed.
        if let which = defaults.string(forKey: "sync.files.which").flatMap(FileRule.Which.init(rawValue:)) {
            filesWhich = which
            filesFreeAfter = FileRule(place: .library, which: which, freeAfter: defaults.integer(forKey: "sync.files.freeAfter")).freeAfter
        } else {
            let migrated = SyncMigration.rule(bookFiles: bookFiles, currentInLibrary: currentInLibrary, storedDays: storedDays)
            filesWhich = migrated.which
            filesFreeAfter = migrated.freeAfter
            let upgrading = defaults.string(forKey: "sync.library") != nil || defaults.string(forKey: "sync.mode") != nil
            if upgrading {
                let note = SyncMigration.note(bookFiles: bookFiles, currentInLibrary: currentInLibrary, storedDays: storedDays,
                                              storedStatuses: storedStatuses,
                                              off: [syncPositions, syncStatuses, syncSettings, syncVoices].contains(false))
                if !note.isEmpty { syncNote = note }
            }
            defaults.set(filesWhich.rawValue, forKey: "sync.files.which")
            defaults.set(filesFreeAfter, forKey: "sync.files.freeAfter")
        }
    }

    /// The keys of every setting "Delete all settings" puts back, with those of older builds. The app lock and the
    /// connection to the sync folder or server are not among them: they are how this device reaches the library
    /// and keeps it closed, not how it reads.
    static let resettableKeys = [
        "accent", "app.look", "controls.buttonLabels", "library.grouping", "library.newStatus", "reader.autoSpeed", "reader.fontSize", "reader.highlightColour",
        "reader.indexAllBooks", "reader.layouts.v1", "reader.lineIndex", "reader.margins", "reader.mode", "reader.modeButton", "reader.panelSide", "reader.pins", "reader.rotationLocked", "reader.statusLine", "reader.tapZones", "reader.translateTo",
        "reader.text", "reader.theme", "reader.turnHaptics", "reader.twoPages", "reader.widthSnap", "shelf.coverWidth", "shelf.layout", "shelf.living", "shelf.query",
        "shelf.rememberFilters", "speech.holdsText", "speech.keepPlayer", "speech.language", "speech.linesAbove", "speech.lockButton", "speech.lowersOthers", "speech.mark", "speech.otherSounds", "speech.paragraphPause", "speech.pause",
        "speech.pitch", "speech.skipPageLines", "speech.sleepLast", "speech.sleepPauses", "speech.speed", "speech.unit", "speech.voice", "stats.keep", "sync.currentBooks",
        "sync.keepDays", "sync.keepFiles", "sync.placePause", "sync.prefetch", "sync.positions", "sync.settings", "sync.statuses", "sync.voicePlacePause", "sync.voices", "watch.commandWindow",
        // Kept outside this class.
        "reader.lastSearch", "reader.panel.tab", VoiceLibrary.fallbackKey, VoiceLibrary.cacheLimitKey, "keys.maps.v1", "keys.mediaSkip", TapZoneHint.seenKey,
    ]

    /// Puts every setting back to its default on this device (see `resettableKeys`). Books, places, notes and
    /// statistics are not settings and are not touched.
    func resetToDefaults() {
        for key in Self.resettableKeys { defaults.removeObject(forKey: key) }
        let fresh = AppSettings()
        accent = fresh.accent
        shelfLayout = fresh.shelfLayout
        coverWidth = fresh.coverWidth
        query = fresh.query
        grouping = fresh.grouping
        readerTheme = fresh.readerTheme
        generalMode = fresh.generalMode
        buttonLabels = fresh.buttonLabels
        layouts = fresh.layouts
        turnHaptics = fresh.turnHaptics
        widthSnap = fresh.widthSnap
        lineIndex = fresh.lineIndex
        indexAllBooks = fresh.indexAllBooks
        fontSize = fresh.fontSize
        text = fresh.text
        statusLine = fresh.statusLine
        pins = fresh.pins
        panelSideChosen = fresh.panelSideChosen
        tapZones = fresh.tapZones
        rotationLocked = fresh.rotationLocked
        translateTo = fresh.translateTo
        highlightColour = fresh.highlightColour
        speechLanguage = fresh.speechLanguage
        speechVoice = fresh.speechVoice
        speechSpeed = fresh.speechSpeed
        speechPitch = fresh.speechPitch
        speechPause = fresh.speechPause
        speechUnit = fresh.speechUnit
        speechParagraphPause = fresh.speechParagraphPause
        speechSkipsPageLines = fresh.speechSkipsPageLines
        spokenMark = fresh.spokenMark
        speechOtherSounds = fresh.speechOtherSounds
        sleepPauses = fresh.sleepPauses
        watchCommandWindow = fresh.watchCommandWindow
        keepPlayer = fresh.keepPlayer
        listenLockShown = fresh.listenLockShown
        listenHoldsText = fresh.listenHoldsText
        listenLinesAbove = fresh.listenLinesAbove
        sleepLast = fresh.sleepLast
        autoSpeed = fresh.autoSpeed
        appLook = fresh.appLook
        newBookStatus = fresh.newBookStatus
        rememberFilters = fresh.rememberFilters
        livingShelf = fresh.livingShelf
        listClickShowsCard = fresh.listClickShowsCard
        keepStats = fresh.keepStats
        currentInLibrary = fresh.currentInLibrary
        storedStatuses = fresh.storedStatuses
        storedDays = fresh.storedDays
        syncPositions = fresh.syncPositions
        syncStatuses = fresh.syncStatuses
        syncSettings = fresh.syncSettings
        syncVoices = fresh.syncVoices
        keepFiles = fresh.keepFiles
        prefetchOnWiFi = fresh.prefetchOnWiFi
        keepDays = fresh.keepDays
        voicePlacePause = fresh.voicePlacePause
        placePause = fresh.placePause
    }

    /// Everything the typesetter needs, for a book in `language` drawn in `ink`.
    func typography(ink: CGColor, language: String?) -> Typography {
        Typography(font: text.font.usable, size: CGFloat(shownFontSize), lineHeight: CGFloat(text.lineHeight), justify: text.justify,
                   hyphenate: text.hyphenate, indent: text.indent, bookFonts: text.bookFonts, bookStyles: text.bookStyles,
                   trim: text.trim, joinLines: text.joinLines, language: language, ink: ink)
    }
}

/// How the words being read aloud are shown in the text.
enum SpokenMark: String, CaseIterable, Identifiable {
    case fill, underline, none
    var id: String { rawValue }
    var label: String {
        switch self {
        case .fill: String(localized: "Highlight")
        case .underline: String(localized: "Underline")
        case .none: String(localized: "None")
        }
    }
}
