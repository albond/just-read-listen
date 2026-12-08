import GameController
import Observation
import ReaderLayout
import SwiftUI
#if os(macOS)
import AppKit
#endif

// MARK: The key map kept

/// The reader's keyboard shortcuts and what the media keys' Next and Previous step by. A key map is kept for each
/// kind of screen (a Mac, an iPad, a phone with a keyboard), because their keyboards and menus differ; the one in
/// use is the map of this device's kind. It is its own settings group: kept on this device, and carried to the
/// other devices with "Settings and reader toolbar" (`syncedKeys`, `apply(syncedKeys:)`).
@Observable
final class KeySettings {
    static let shared = KeySettings()

    private let defaults: UserDefaults
    static let mapsKey = "keys.maps.v1"
    static let mediaSkipKey = "keys.mediaSkip"

    /// The maps of every kind of screen, by `DeviceClass` name.
    private(set) var maps: [String: KeyMap] {
        didSet {
            if let data = try? JSONEncoder().encode(maps) { defaults.set(data, forKey: Self.mapsKey) }
        }
    }

    /// How far Next and Previous go on a keyboard, a headset or in Now Playing.
    var mediaSkip: MediaSkip {
        didSet { defaults.set(mediaSkip.rawValue, forKey: Self.mediaSkipKey) }
    }

    /// The kind of screen this device's map is kept for. A foldable phone keeps the phone's.
    var deviceClass: String {
        let device = DeviceShape.shared.device
        return (device == .duo ? DeviceClass.phone : device).rawValue
    }

    /// The shortcuts in use here.
    var map: KeyMap {
        get { maps[deviceClass] ?? .standard }
        set { maps[deviceClass] = newValue }
    }

    init(defaults: UserDefaults = UITestMode.defaults) {
        self.defaults = defaults
        maps = defaults.data(forKey: Self.mapsKey).flatMap { try? JSONDecoder().decode([String: KeyMap].self, from: $0) } ?? [:]
        mediaSkip = MediaSkip(rawValue: defaults.string(forKey: Self.mediaSkipKey) ?? "") ?? .sentence
    }

    /// Puts every shortcut of this kind of screen back, and Next and Previous to a sentence.
    func restoreDefaults() {
        maps[deviceClass] = nil
        mediaSkip = .sentence
    }

    /// Forgets the maps of every kind of screen ("Delete all settings").
    func reset() {
        maps = [:]
        mediaSkip = .sentence
        defaults.removeObject(forKey: Self.mapsKey)
        defaults.removeObject(forKey: Self.mediaSkipKey)
    }

    // MARK: Sync

    /// What the synced settings carry: each kind of screen's map as text, and the media step.
    nonisolated struct Synced: Codable, Equatable, Sendable {
        var maps: [String: KeyMap]
        var mediaSkip: String
    }

    var syncedKeys: Synced { Synced(maps: maps, mediaSkip: mediaSkip.rawValue) }

    /// Takes another device's maps: each kind of screen it has a map for gets that map; the rest stay.
    func apply(syncedKeys incoming: Synced) {
        var merged = maps
        for (name, map) in incoming.maps where DeviceClass(rawValue: name) != nil { merged[name] = map }
        if merged != maps { maps = merged }
        if let skip = MediaSkip(rawValue: incoming.mediaSkip), skip != mediaSkip { mediaSkip = skip }
    }
}

/// Whether a hardware keyboard is connected: a Mac's, a Magic Keyboard, any keyboard paired with an iPad or a
/// phone. Settings › Keys shows while there is one; nothing about it asks what kind of device this is.
@Observable
final class HardwareKeyboard {
    static let shared = HardwareKeyboard()

    private(set) var isConnected: Bool
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {
        isConnected = Self.present
        let center = NotificationCenter.default
        for name in [Notification.Name.GCKeyboardDidConnect, .GCKeyboardDidDisconnect] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { HardwareKeyboard.shared.isConnected = Self.present }
            })
        }
    }

    private static var present: Bool {
        #if os(macOS)
        // A Mac is driven with a keyboard; the game controller framework reports it only once a key is pressed.
        true
        #else
        GCKeyboard.coalesced != nil
        #endif
    }
}

// MARK: Shortcuts in SwiftUI

extension KeyChord {
    #if !os(tvOS)
    /// The shortcut for a menu item or a button.
    var shortcut: KeyboardShortcut {
        KeyboardShortcut(key.equivalent, modifiers: modifiers.eventModifiers)
    }
    #endif

    /// The shortcut of a key pressed in a view.
    init?(_ press: KeyPress) {
        guard let key = KeyName(press.key) else { return nil }
        self.init(key, KeyModifiers(press.modifiers))
    }

    #if os(macOS)
    /// The shortcut of a key pressed on the Mac, as the recorder catches it.
    init?(event: NSEvent) {
        let modifiers = KeyModifiers(event.modifierFlags)
        let key: KeyName?
        switch event.specialKey {
        case .leftArrow?: key = .leftArrow
        case .rightArrow?: key = .rightArrow
        case .upArrow?: key = .upArrow
        case .downArrow?: key = .downArrow
        case .pageUp?: key = .pageUp
        case .pageDown?: key = .pageDown
        case .home?: key = .home
        case .end?: key = .end
        case .tab?, .backTab?: key = .tab
        case .carriageReturn?, .enter?, .newline?: key = .enter
        case .delete?, .backspace?, .deleteForward?: key = .delete
        default:
            if event.keyCode == 53 {
                key = .escape
            } else if event.keyCode == 49 {
                key = .space
            } else {
                // The key's own character, as if no modifier were held: ⇧⌘[ is shift, command and "[".
                key = (event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers).flatMap(KeyName.character)
            }
        }
        guard let key else { return nil }
        self.init(key, modifiers)
    }
    #endif
}

extension KeyName {
    var equivalent: KeyEquivalent {
        switch self {
        case .character(let character): KeyEquivalent(character)
        case .leftArrow: .leftArrow
        case .rightArrow: .rightArrow
        case .upArrow: .upArrow
        case .downArrow: .downArrow
        case .pageUp: .pageUp
        case .pageDown: .pageDown
        case .home: .home
        case .end: .end
        case .space: .space
        case .tab: .tab
        case .enter: .return
        case .escape: .escape
        case .delete: .delete
        }
    }

    init?(_ equivalent: KeyEquivalent) {
        switch equivalent {
        case .leftArrow: self = .leftArrow
        case .rightArrow: self = .rightArrow
        case .upArrow: self = .upArrow
        case .downArrow: self = .downArrow
        case .pageUp: self = .pageUp
        case .pageDown: self = .pageDown
        case .home: self = .home
        case .end: self = .end
        case .space: self = .space
        case .tab: self = .tab
        case .return: self = .enter
        case .escape: self = .escape
        case .delete, .deleteForward: self = .delete
        default:
            let character = equivalent.character
            // Keys with no character of their own (function keys) are private-use characters: not shortcuts here.
            guard let scalar = character.unicodeScalars.first, !(0xF700...0xF8FF).contains(scalar.value),
                  !character.isWhitespace || character == " " else { return nil }
            if character == " " { self = .space } else { self = .character(Character(character.lowercased())) }
        }
    }
}

extension KeyModifiers {
    var eventModifiers: EventModifiers {
        var result: EventModifiers = []
        if contains(.command) { result.insert(.command) }
        if contains(.shift) { result.insert(.shift) }
        if contains(.option) { result.insert(.option) }
        if contains(.control) { result.insert(.control) }
        return result
    }

    /// Only the four modifiers a shortcut has; Caps Lock, the keypad and fn are left out.
    init(_ modifiers: EventModifiers) {
        var result: KeyModifiers = []
        if modifiers.contains(.command) { result.insert(.command) }
        if modifiers.contains(.shift) { result.insert(.shift) }
        if modifiers.contains(.option) { result.insert(.option) }
        if modifiers.contains(.control) { result.insert(.control) }
        self = result
    }

    #if os(macOS)
    init(_ flags: NSEvent.ModifierFlags) {
        var result: KeyModifiers = []
        if flags.contains(.command) { result.insert(.command) }
        if flags.contains(.shift) { result.insert(.shift) }
        if flags.contains(.option) { result.insert(.option) }
        if flags.contains(.control) { result.insert(.control) }
        self = result
    }
    #endif
}

// MARK: Names

extension KeyCommand {
    /// The name in Settings › Keys and in the menu bar.
    var title: String {
        switch self {
        case .nextPage: String(localized: "Next Page")
        case .previousPage: String(localized: "Previous Page")
        case .lineDown: String(localized: "Line Down")
        case .lineUp: String(localized: "Line Up")
        case .chapterStart: String(localized: "Start of Chapter")
        case .chapterEnd: String(localized: "End of Chapter")
        case .jumpBack: String(localized: "Back")
        case .jumpForward: String(localized: "Forward")
        case .contents: String(localized: "Contents")
        case .allPages: String(localized: "All Pages")
        case .bookmark: String(localized: "Add or Remove Bookmark")
        case .search: String(localized: "Search")
        case .library: String(localized: "Back to Library")
        case .listen: String(localized: "Listen or Pause")
        case .nextSentence: String(localized: "Next Sentence")
        case .previousSentence: String(localized: "Previous Sentence")
        case .textSettings: String(localized: "Text and Layout")
        case .twoColumns: String(localized: "Two Columns")
        case .nextTheme: String(localized: "Next Theme")
        case .autoScroll: String(localized: "Auto-Scroll")
        case .autoScrollFaster: String(localized: "Auto-Scroll Faster")
        case .autoScrollSlower: String(localized: "Auto-Scroll Slower")
        case .fontBigger: String(localized: "Bigger Text")
        case .fontSmaller: String(localized: "Smaller Text")
        case .fullScreen: String(localized: "Full Screen")
        }
    }

    /// The commands in the order the menus and Settings list them.
    static func listed(in menu: KeyMenu) -> [KeyCommand] { allCases.filter { $0.menu == menu } }
}

extension KeyMenu {
    var title: String {
        switch self {
        case .reader: String(localized: "Reader")
        case .view: String(localized: "View")
        case .listen: String(localized: "Listen")
        }
    }
}

extension KeyConflict {
    var text: String {
        switch self {
        case .command(let command): String(localized: "Also used for \(command.title)")
        case .system(let name): String(localized: "Used by the system for \(name)")
        }
    }
}

// MARK: Settings › Keys

/// Settings › Keys: every reader action with its shortcuts, a recorder for each, the clashes, and the way back
/// to the defaults; and what the media keys' Next and Previous step by.
struct KeysSettings: View {
    @Bindable private var keys = KeySettings.shared
    /// The action whose shortcut is being recorded, and which of its shortcuts is replaced (nil adds one).
    @State private var recording: Recording?
    /// A shortcut recorded that clashes, waiting for "Use Anyway".
    @State private var pending: Pending?

    struct Recording: Equatable {
        var command: KeyCommand
        var index: Int?
    }

    struct Pending: Identifiable {
        var chord: KeyChord
        var recording: Recording
        var conflicts: [KeyConflict]
        var id: String { chord.storageValue }
    }

    var body: some View {
        Form {
            Section {
                EmptyView()
            } header: {
                SettingsIntro("Shortcuts for the reader. Arrows, Space and keys without ⌘ or ⌃ work while the text has the focus, not in a search field, the side panel or a sheet. Every action is also in the Reader, View and Listen menus.")
            }
            ForEach(KeyMenu.allCases, id: \.self) { menu in
                Section {
                    DisclosureGroup(menu.title) {
                        ForEach(KeyCommand.listed(in: menu)) { command in row(command) }
                    }
                }
            }
            Section {
                Picker("Next and Previous", selection: $keys.mediaSkip) {
                    Text("Sentence").tag(MediaSkip.sentence)
                    Text("Paragraph").tag(MediaSkip.paragraph)
                }
            } header: {
                Text("Media keys")
            } footer: {
                Text("Play/Pause on the keyboard, on headphones and in Now Playing starts reading aloud from the place on screen with the current voice, or pauses it.")
            }
            Section {
                Button("Restore Defaults") { keys.restoreDefaults() }
                    .disabled(keys.map.isStandard && keys.mediaSkip == .sentence)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Keys")
        .confirmationDialog(pending.map { String(localized: "\($0.chord.symbol) is taken") } ?? "", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }), titleVisibility: .visible, presenting: pending) { found in
            Button("Use Anyway") { take(found.chord, for: found.recording) }
            Button("Cancel", role: .cancel) {}
        } message: { found in
            Text(found.conflicts.map(\.text).joined(separator: "\n"))
        }
    }

    private func row(_ command: KeyCommand) -> some View {
        let chords = keys.map.chords(for: command)
        let clashes = keys.map.conflicts[command] ?? []
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(command.title)
                Spacer(minLength: 8)
                ForEach(Array(chords.enumerated()), id: \.offset) { index, chord in
                    if recording == Recording(command: command, index: index) {
                        recorder
                    } else {
                        chip(chord, command: command, index: index)
                    }
                }
                if recording == Recording(command: command, index: nil) {
                    recorder
                } else {
                    Button("Add Shortcut", systemImage: "plus") { recording = Recording(command: command, index: nil) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
                Menu {
                    Button("Restore Default") { keys.map.restore(command) }
                        .disabled(keys.map.isStandard(command))
                    if !chords.isEmpty {
                        Button("Remove All Shortcuts", role: .destructive) {
                            for chord in chords { keys.map.remove(chord, from: command) }
                        }
                    }
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
                .labelStyle(.iconOnly)
                .menuIndicator(.hidden)
                .buttonStyle(.borderless)
                .fixedSize()
            }
            ForEach(clashes, id: \.self) { clash in
                Label(clash.text, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .accessibilityElement(children: .contain)
        // A chip turns into the recorder and back smoothly.
        .animation(.snappy, value: recording)
    }

    private func chip(_ chord: KeyChord, command: KeyCommand, index: Int) -> some View {
        Button(chord.symbol) { recording = Recording(command: command, index: index) }
            .font(.callout.monospaced())
            .buttonStyle(.bordered)
            .controlSize(.small)
            .contextMenu {
                Button("Remove", role: .destructive) { keys.map.remove(chord, from: command) }
            }
            .accessibilityLabel("\(command.title), \(chord.symbol)")
            .accessibilityHint("Records a new shortcut")
    }

    private var recorder: some View {
        ShortcutRecorder { chord in
            guard let current = recording else { return }
            recording = nil
            guard let chord else { return }
            let clashes = keys.map.conflicts(for: chord, assigningTo: current.command)
            if clashes.isEmpty { take(chord, for: current) } else { pending = Pending(chord: chord, recording: current, conflicts: clashes) }
        }
    }

    private func take(_ chord: KeyChord, for recording: Recording) {
        keys.map.assign(chord, to: recording.command, replacing: recording.index)
    }
}

/// "Type a shortcut": takes the next key pressed with its modifiers. Escape on its own cancels.
private struct ShortcutRecorder: View {
    /// The shortcut typed, or nil when recording was cancelled.
    let done: (KeyChord?) -> Void
    @FocusState private var focused: Bool

    var body: some View {
        Text("Type a shortcut")
            .font(.callout)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.tint.opacity(0.18), in: Capsule())
            .overlay(Capsule().stroke(.tint, lineWidth: 1))
            .focusable()
            .focused($focused)
            .onAppear { focused = true }
            .onChange(of: focused) { _, now in if !now { done(nil) } }
            #if os(macOS)
            .background(KeyEventTap { event in finish(KeyChord(event: event)) })
            #else
            .onKeyPress(phases: .down) { press in
                finish(KeyChord(press))
                return .handled
            }
            #endif
            .accessibilityLabel("Type a shortcut")
    }

    private func finish(_ chord: KeyChord?) {
        if chord == KeyChord(.escape) { done(nil) } else { done(chord) }
    }
}

#if os(macOS)
/// Catches the next key pressed in the window before the menu bar does, so ⌘ shortcuts can be recorded too.
private struct KeyEventTap: NSViewRepresentable {
    let action: (NSEvent) -> Void

    func makeNSView(context: Context) -> TapView {
        let view = TapView()
        view.action = action
        return view
    }

    func updateNSView(_ view: TapView, context: Context) { view.action = action }

    static func dismantleNSView(_ view: TapView, coordinator: ()) { view.stop() }

    final class TapView: NSView {
        var action: ((NSEvent) -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, event.window === self.window else { return event }
                self.action?(event)
                return nil
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
#endif
