import Foundation

/// The modifier keys of a shortcut.
public struct KeyModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let control = KeyModifiers(rawValue: 1 << 0)
    public static let option = KeyModifiers(rawValue: 1 << 1)
    public static let shift = KeyModifiers(rawValue: 1 << 2)
    public static let command = KeyModifiers(rawValue: 1 << 3)
}

/// A key on the keyboard, apart from its modifiers.
public enum KeyName: Hashable, Sendable {
    /// A key that types a character; kept lowercased.
    case character(Character)
    case leftArrow, rightArrow, upArrow, downArrow, pageUp, pageDown, home, end, space, tab, enter, escape, delete

    public static func character(_ text: String) -> KeyName? {
        guard let first = text.lowercased().first, text.count == 1 else { return nil }
        return .character(first)
    }

    fileprivate static let named: [(KeyName, String, String)] = [
        (.leftArrow, "left", "←"), (.rightArrow, "right", "→"), (.upArrow, "up", "↑"), (.downArrow, "down", "↓"),
        (.pageUp, "pageup", "⇞"), (.pageDown, "pagedown", "⇟"), (.home, "home", "↖"), (.end, "end", "↘"),
        (.space, "space", "Space"), (.tab, "tab", "⇥"), (.enter, "return", "↩"), (.escape, "escape", "⎋"), (.delete, "delete", "⌫"),
    ]

    fileprivate var storageValue: String {
        if case .character(let character) = self { return String(character) }
        return Self.named.first { $0.0 == self }!.1
    }

    fileprivate init?(storageValue: String) {
        if let found = Self.named.first(where: { $0.1 == storageValue }) {
            self = found.0
        } else if let character = KeyName.character(storageValue) {
            self = character
        } else {
            return nil
        }
    }

    /// How the key is printed in a menu or a list: ← → Space, or the character in capitals.
    public var symbol: String {
        if case .character(let character) = self { return String(character).uppercased() }
        return Self.named.first { $0.0 == self }!.2
    }
}

/// One shortcut: a key with its modifiers. It is stored as a short text, such as "cmd+shift+[" or "left", so the
/// key map reads the same on every device and in every build.
public struct KeyChord: Hashable, Sendable, Codable, CustomStringConvertible {
    public var key: KeyName
    public var modifiers: KeyModifiers

    public init(_ key: KeyName, _ modifiers: KeyModifiers = []) {
        self.key = key
        self.modifiers = modifiers
    }

    /// A shortcut of a character with modifiers: `KeyChord("[", .command)`.
    public init(_ character: Character, _ modifiers: KeyModifiers = []) {
        self.init(.character(Character(character.lowercased())), modifiers)
    }

    private static let prefixes: [(KeyModifiers, String, String)] = [
        (.control, "ctrl+", "⌃"), (.option, "opt+", "⌥"), (.shift, "shift+", "⇧"), (.command, "cmd+", "⌘"),
    ]

    public var storageValue: String {
        Self.prefixes.filter { modifiers.contains($0.0) }.map(\.1).joined() + key.storageValue
    }

    public init?(storageValue: String) {
        var rest = Substring(storageValue)
        var modifiers: KeyModifiers = []
        var stripped = true
        while stripped, rest.count > 1 {
            stripped = false
            for (modifier, prefix, _) in Self.prefixes where rest.hasPrefix(prefix) && rest.count > prefix.count {
                modifiers.insert(modifier)
                rest = rest.dropFirst(prefix.count)
                stripped = true
            }
        }
        guard let key = KeyName(storageValue: String(rest)) else { return nil }
        self.init(key, modifiers)
    }

    /// The shortcut as the Mac prints it: ⌃⌥⇧⌘ in that order, then the key.
    public var symbol: String {
        Self.prefixes.filter { modifiers.contains($0.0) }.map(\.2).joined() + key.symbol
    }

    public var description: String { symbol }

    /// A shortcut without ⌘ or ⌃ is also what a key types into a field (an arrow, Space, ⌥ with a letter). It
    /// belongs to the text only while the text has the focus, never to a search field, the side panel or a sheet.
    public var needsTextFocus: Bool { !modifiers.contains(.command) && !modifiers.contains(.control) }

    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let chord = KeyChord(storageValue: text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not a key: \(text)"))
        }
        self = chord
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(storageValue)
    }
}

/// The menu of the menu bar an action is listed in.
public enum KeyMenu: String, CaseIterable, Sendable {
    case reader, view, listen
}

/// Everything in the reader a shortcut can do. Each is also an item of the Reader, View or Listen menu.
public enum KeyCommand: String, CaseIterable, Codable, Sendable, Identifiable {
    case nextPage, previousPage, lineDown, lineUp, chapterStart, chapterEnd, jumpBack, jumpForward
    case contents, allPages, bookmark, search, library
    case listen, nextSentence, previousSentence
    case textSettings, twoColumns, nextTheme, autoScroll, autoScrollFaster, autoScrollSlower, fontBigger, fontSmaller, fullScreen

    public var id: String { rawValue }

    /// The step through the text this command is, if it is one.
    public var step: ReaderStep? {
        switch self {
        case .nextPage: .nextPage
        case .previousPage: .previousPage
        case .lineDown: .lineDown
        case .lineUp: .lineUp
        case .chapterStart: .chapterStart
        case .chapterEnd: .chapterEnd
        default: nil
        }
    }

    public var menu: KeyMenu {
        switch self {
        case .nextPage, .previousPage, .lineDown, .lineUp, .chapterStart, .chapterEnd, .jumpBack, .jumpForward, .contents,
             .allPages, .bookmark, .search, .library:
            .reader
        case .listen, .nextSentence, .previousSentence: .listen
        case .textSettings, .twoColumns, .nextTheme, .autoScroll, .autoScrollFaster, .autoScrollSlower, .fontBigger, .fontSmaller,
             .fullScreen:
            .view
        }
    }
}

/// Why a shortcut cannot simply be taken.
public enum KeyConflict: Hashable, Sendable {
    /// Another of the reader's actions has it.
    case command(KeyCommand)
    /// The system or the app's own menus use it; the text names what for.
    case system(String)
}

/// The reader's keyboard shortcuts: one or more for each action. The defaults are the Mac's usual reading keys;
/// every shortcut can be changed, conflicts are reported, and the defaults can be put back.
public struct KeyMap: Equatable, Sendable, Codable {
    public private(set) var bindings: [KeyCommand: [KeyChord]]

    public init(bindings: [KeyCommand: [KeyChord]]) {
        self.bindings = bindings
    }

    /// The defaults.
    public static let standard = KeyMap(bindings: [
        .nextPage: [KeyChord(.rightArrow), KeyChord(.pageDown), KeyChord(.space)],
        .previousPage: [KeyChord(.leftArrow), KeyChord(.pageUp), KeyChord(.space, .shift)],
        .lineDown: [KeyChord(.downArrow)],
        .lineUp: [KeyChord(.upArrow)],
        .chapterStart: [KeyChord(.home)],
        .chapterEnd: [KeyChord(.end)],
        .jumpBack: [KeyChord("[", .command)],
        .jumpForward: [KeyChord("]", .command)],
        // The system's shortcut for showing and hiding a sidebar.
        .contents: [KeyChord("s", [.control, .command])],
        .bookmark: [KeyChord("d", .command)],
        .search: [KeyChord("f", .command)],
        .library: [KeyChord(.upArrow, .command)],
        .listen: [KeyChord(.space, .option)],
        .nextSentence: [KeyChord(.rightArrow, .option)],
        .previousSentence: [KeyChord(.leftArrow, .option)],
        .textSettings: [KeyChord("t", .command)],
        .twoColumns: [KeyChord("2", [.option, .command])],
        .nextTheme: [KeyChord("t", [.shift, .command])],
        .autoScroll: [KeyChord("s", [.option, .command])],
        .autoScrollFaster: [KeyChord("=", [.option, .command])],
        .autoScrollSlower: [KeyChord("-", [.option, .command])],
        .fontBigger: [KeyChord("=", .command)],
        .fontSmaller: [KeyChord("-", .command)],
        .fullScreen: [KeyChord("f", [.control, .command])],
    ])

    /// Shortcuts the system and the app's own menus already use, with what they do. Taking one is flagged.
    public static let reserved: [KeyChord: String] = [
        KeyChord("q", .command): "Quit", KeyChord("w", .command): "Close Window", KeyChord("h", .command): "Hide",
        KeyChord("h", [.option, .command]): "Hide Others", KeyChord("m", .command): "Minimize", KeyChord(",", .command): "Settings",
        KeyChord("n", .command): "New Window", KeyChord("o", .command): "Open", KeyChord("p", .command): "Print",
        KeyChord("c", .command): "Copy", KeyChord("v", .command): "Paste", KeyChord("x", .command): "Cut",
        KeyChord("a", .command): "Select All", KeyChord("z", .command): "Undo", KeyChord("z", [.shift, .command]): "Redo",
        KeyChord("g", .command): "Find Next", KeyChord("g", [.shift, .command]): "Find Previous",
        KeyChord(.tab, .command): "Switch Apps", KeyChord(.space, .command): "Spotlight", KeyChord(.space, .control): "Input Sources",
        KeyChord("`", .command): "Cycle Windows", KeyChord(.escape, [.option, .command]): "Force Quit",
        KeyChord("q", [.control, .command]): "Lock Screen", KeyChord("0", .command): "Actual Size",
        KeyChord(.tab): "Next Control", KeyChord(.escape): "Cancel", KeyChord(.enter): "Default Button",
    ]

    /// Shortcuts an action takes only in a book without text search, while it has none of its own and no other
    /// action has them: there the system's Find Previous has nothing to find, and a book of pictures shows all its
    /// pages with it. Where the text can be searched, Find Previous keeps it.
    public static let withoutTextSearch: [KeyCommand: KeyChord] = [.allPages: KeyChord("g", [.shift, .command])]

    /// The shortcuts of one action, the first shown in its menu item.
    public func chords(for command: KeyCommand) -> [KeyChord] { bindings[command] ?? [] }

    /// The shortcuts of one action in a book whose text can be searched (`textSearch`) or not.
    public func chords(for command: KeyCommand, textSearch: Bool) -> [KeyChord] {
        let own = chords(for: command)
        guard own.isEmpty, !textSearch, let chord = Self.withoutTextSearch[command], self.command(for: chord) == nil else { return own }
        return [chord]
    }

    /// The action a shortcut does, if any.
    public func command(for chord: KeyChord) -> KeyCommand? {
        KeyCommand.allCases.first { bindings[$0]?.contains(chord) == true }
    }

    /// The action a shortcut does in a book whose text can be searched (`textSearch`) or not.
    public func command(for chord: KeyChord, textSearch: Bool) -> KeyCommand? {
        if let command = command(for: chord) { return command }
        guard !textSearch else { return nil }
        return KeyCommand.allCases.first { Self.withoutTextSearch[$0] == chord && chords(for: $0).isEmpty }
    }

    /// What taking a shortcut for an action would clash with: another action that has it, or the system.
    public func conflicts(for chord: KeyChord, assigningTo command: KeyCommand) -> [KeyConflict] {
        var found: [KeyConflict] = KeyCommand.allCases.filter { $0 != command && bindings[$0]?.contains(chord) == true }.map { .command($0) }
        if let name = Self.reserved[chord] { found.append(.system(name)) }
        return found
    }

    /// Every clash in the map as it is: shortcuts held by two actions, and those the system uses.
    public var conflicts: [KeyCommand: [KeyConflict]] {
        var all: [KeyCommand: [KeyConflict]] = [:]
        for command in KeyCommand.allCases {
            let clashes = chords(for: command).flatMap { conflicts(for: $0, assigningTo: command) }
            if !clashes.isEmpty { all[command] = Array(Set(clashes)).sorted { "\($0)" < "\($1)" } }
        }
        return all
    }

    /// Gives an action a shortcut. With `replacing`, the shortcut at that place in the action's list is changed;
    /// otherwise it is added. Another action that had the shortcut loses it: one key does one thing.
    public mutating func assign(_ chord: KeyChord, to command: KeyCommand, replacing index: Int? = nil) {
        for other in KeyCommand.allCases where other != command {
            if let list = bindings[other], list.contains(chord) { bindings[other] = list.filter { $0 != chord } }
        }
        var list = chords(for: command)
        if let index, list.indices.contains(index) {
            list[index] = chord
        } else if !list.contains(chord) {
            list.append(chord)
        }
        // A shortcut twice in one list counts once.
        var seen = Set<KeyChord>()
        bindings[command] = list.filter { seen.insert($0).inserted }
    }

    /// Takes a shortcut away from an action.
    public mutating func remove(_ chord: KeyChord, from command: KeyCommand) {
        bindings[command] = chords(for: command).filter { $0 != chord }
    }

    /// Puts one action's shortcuts back to the defaults, taking them from any action that took them meanwhile.
    public mutating func restore(_ command: KeyCommand) {
        let standard = Self.standard.chords(for: command)
        bindings[command] = []
        for chord in standard { assign(chord, to: command) }
    }

    /// Puts every shortcut back to the defaults.
    public mutating func restoreDefaults() {
        self = .standard
    }

    public var isStandard: Bool { self == .standard }

    public func isStandard(_ command: KeyCommand) -> Bool { chords(for: command) == Self.standard.chords(for: command) }

    public static func == (lhs: KeyMap, rhs: KeyMap) -> Bool {
        KeyCommand.allCases.allSatisfy { lhs.chords(for: $0) == rhs.chords(for: $0) }
    }

    // Stored as action names and shortcut texts. An action this build does not know is skipped; one the stored map
    // does not have (added by a newer build) gets its defaults.
    public init(from decoder: Decoder) throws {
        let stored = try decoder.singleValueContainer().decode([String: [String]].self)
        var bindings = Self.standard.bindings
        for (name, chords) in stored {
            guard let command = KeyCommand(rawValue: name) else { continue }
            bindings[command] = chords.compactMap(KeyChord.init(storageValue:))
        }
        self.bindings = bindings
    }

    public func encode(to encoder: Encoder) throws {
        var stored: [String: [String]] = [:]
        for command in KeyCommand.allCases { stored[command.rawValue] = chords(for: command).map(\.storageValue) }
        var container = encoder.singleValueContainer()
        try container.encode(stored)
    }
}
