import ReaderLayout
import SwiftUI

/// What the open reader lets the menu bar do. The reader in the key window publishes it, and the items of the
/// Reader, View and Listen menus work on that reader, each with its shortcut from Settings › Keys.
struct ReaderCommandActions {
    var run: (KeyCommand) -> Void
    var isEnabled: (KeyCommand) -> Bool
    /// For the actions that are switched on or off (two columns, auto-scroll): whether it is on.
    var isOn: (KeyCommand) -> Bool
    /// The text has the keys: no sheet, side panel or search field has the focus. Shortcuts without ⌘ or ⌃
    /// (arrows, Space) are menu shortcuts only then, so they never take a key a field is typing.
    var textHasKeys: Bool
    /// The voice is reading and not paused, for the name of Listen or Pause.
    var playing: Bool
    /// The book's text can be searched: the system's Find Previous then keeps its keys (`KeyMap.withoutTextSearch`).
    var textSearch: Bool
    /// Steps to the next (1) or previous (-1) find while a search's finds are marked: Find Next and Find Previous.
    /// Nil otherwise.
    var findStep: ((Int) -> Void)?
}

extension FocusedValues {
    @Entry var readerCommands: ReaderCommandActions?
}

// Apple TV has no menu bar and no keyboard shortcuts.
#if !os(tvOS)
/// The Reader, View and Listen menus of the menu bar, on the Mac and on an iPad with a keyboard. Every action of
/// the reader is here with its shortcut, as Settings › Keys sets it.
struct ReaderMenu: Commands {
    @FocusedValue(\.readerCommands) private var reader

    var body: some Commands {
        CommandMenu(KeyMenu.reader.title) { items(.reader) }
        // Into the system's View menu, above its toolbar and sidebar items.
        CommandGroup(before: .toolbar) {
            items(.view)
            Divider()
        }
        CommandMenu(KeyMenu.listen.title) { items(.listen) }
    }

    @ViewBuilder
    private func items(_ menu: KeyMenu) -> some View {
        let keys = KeySettings.shared.map
        ForEach(KeyCommand.listed(in: menu)) { command in
            if shown(command, keys: keys) {
                ReaderMenuItem(command: command, chord: keys.chords(for: command, textSearch: reader?.textSearch ?? true).first,
                               reader: reader)
                if command == .search { findItems(keys: keys) }
                if command == .chapterEnd || command == .jumpForward || command == .search || command == .nextTheme
                    || command == .autoScrollSlower {
                    Divider()
                }
            }
        }
    }

    /// Find Next and Find Previous step through the finds wherever the strip is, with the system's ⌘G and ⇧⌘G. A
    /// shortcut one of the reader's actions holds stays that action's: in a book whose text cannot be searched, ⇧⌘G
    /// is All Pages (`KeyMap.withoutTextSearch`).
    @ViewBuilder
    private func findItems(keys: KeyMap) -> some View {
        let textSearch = reader?.textSearch ?? true
        let next = KeyChord("g", .command)
        let previous = KeyChord("g", [.shift, .command])
        Button("Find Next") { reader?.findStep?(1) }
            .disabled(reader?.findStep == nil)
            .modifier(MenuShortcut(chord: keys.command(for: next, textSearch: textSearch) == nil ? next : nil))
        Button("Find Previous") { reader?.findStep?(-1) }
            .disabled(reader?.findStep == nil)
            .modifier(MenuShortcut(chord: keys.command(for: previous, textSearch: textSearch) == nil ? previous : nil))
    }

    private func shown(_ command: KeyCommand, keys: KeyMap) -> Bool {
        #if os(macOS)
        // The window's own Enter Full Screen item has ⌃⌘F; ours is listed only once its shortcut is changed.
        if command == .fullScreen, keys.isStandard(.fullScreen) { return false }
        #endif
        return true
    }
}

/// One action in a menu, with its shortcut where it may have it.
private struct ReaderMenuItem: View {
    let command: KeyCommand
    let chord: KeyChord?
    let reader: ReaderCommandActions?

    var body: some View {
        let enabled = reader?.isEnabled(command) ?? false
        Group {
            if command == .twoColumns || command == .autoScroll {
                Toggle(command.title, isOn: Binding(get: { reader?.isOn(command) ?? false }, set: { _ in reader?.run(command) }))
            } else {
                Button(title) { reader?.run(command) }
            }
        }
        .disabled(!enabled)
        .modifier(MenuShortcut(chord: usable))
    }

    private var title: String {
        guard command == .listen, let reader else { return command.title }
        return reader.playing ? String(localized: "Pause Reading") : String(localized: "Listen from Here")
    }

    /// A shortcut a field could be typing belongs to the menu only while the text has the keys.
    private var usable: KeyChord? {
        guard let chord else { return nil }
        if chord.needsTextFocus, reader?.textHasKeys != true { return nil }
        return chord
    }
}

private struct MenuShortcut: ViewModifier {
    let chord: KeyChord?

    func body(content: Content) -> some View {
        if let chord { content.keyboardShortcut(chord.shortcut) } else { content }
    }
}
#endif
