import SwiftUI

/// The sections of Settings, in the order they are listed.
enum SettingsSection: String, CaseIterable, Identifiable, Hashable {
    case voices, sync, library, reading, keys, statistics, lock, appearance, features, about
    var id: String { rawValue }

    /// The sections listed now: Statistics only while it is on in Features, Keys while a keyboard is connected.
    static var visible: [SettingsSection] {
        #if os(tvOS)
        // Apple TV can't prove its owner, so it has no lock, and it is driven with the remote, not with keys.
        let offered = allCases.filter { $0 != .lock && $0 != .keys }
        #else
        let offered = allCases
        #endif
        return offered.filter {
            ($0 != .statistics || Features.shared.isOn(.statistics)) && ($0 != .keys || HardwareKeyboard.shared.isConnected)
        }
    }

    /// Keep the same destinations and order in the sidebar and the compact list.
    static var groups: [[Self]] {
        let sections: [[Self]] = [[.library, .reading, .appearance], [.voices, .sync],
                                  [.keys, .statistics, .lock, .features, .about]]
        let listed = visible
        return sections.map { $0.filter(listed.contains) }.filter { !$0.isEmpty }
    }

    var title: String {
        switch self {
        case .voices: String(localized: "Voices")
        case .sync: String(localized: "Sync")
        case .library: String(localized: "Library")
        case .reading: String(localized: "Reading")
        case .keys: String(localized: "Keys")
        case .statistics: String(localized: "Statistics")
        case .lock: String(localized: "Lock")
        case .appearance: String(localized: "Appearance")
        case .features: String(localized: "Features")
        case .about: String(localized: "About")
        }
    }

    var symbol: String {
        switch self {
        case .voices: "waveform"
        case .sync: "icloud"
        case .library: "books.vertical"
        case .reading: "textformat.size"
        case .keys: "keyboard"
        case .statistics: "chart.bar"
        case .lock: "lock"
        case .appearance: "paintpalette"
        case .features: "switch.2"
        case .about: "info.circle"
        }
    }

    @ViewBuilder var detail: some View {
        switch self {
        case .voices: VoicesSettings()
        case .sync: SyncSettings()
        case .library: LibrarySettings()
        case .reading: ReadingSettings()
        case .keys: KeysSettings()
        case .statistics: StatisticsSettings()
        case .lock:
            #if !os(tvOS)
            LockSettings()
            #endif
        case .appearance: AppearanceSettings()
        case .features: FeaturesSettings()
        case .about: AboutSettings()
        }
    }
}

/// A single selection follows the window as its sidebar collapses into a list.
struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppSettings.self) private var settings
    @State private var selection: SettingsSection?
    @State private var compactColumn: NavigationSplitViewColumn
    /// Both columns from the start on iPad. Done stands at the top right of the sheet, in the detail column, where a
    /// sheet's confirming button belongs; on iPhone, with one column, it is on the list.
    @State private var columns: NavigationSplitViewVisibility = .all
    #if os(iOS) || os(visionOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    #if os(tvOS)
    /// Apple TV's pages over the list: the section asked for (Sync from the sync line) is already open.
    @State private var path: [SettingsSection]
    #endif

    init(initialSection: SettingsSection? = nil) {
        #if os(tvOS)
        _path = State(initialValue: initialSection.map { [$0] } ?? [])
        #endif
        #if os(macOS)
        _selection = State(initialValue: initialSection ?? .voices)
        #else
        _selection = State(initialValue: initialSection)
        #endif
        _compactColumn = State(initialValue: initialSection == nil ? .sidebar : .detail)
    }

    var body: some View {
        #if os(tvOS)
        // Apple TV: the sections as a list, each opening its page; Back goes back to the list, then to the shelf.
        NavigationStack(path: $path) {
            List {
                ForEach(SettingsSection.groups, id: \.self) { group in
                    Section {
                        ForEach(group) { section in
                            // The section's symbols differ in width: each gets the same column, apart from its name.
                            NavigationLink(value: section) {
                                Label {
                                    Text(section.title)
                                } icon: {
                                    Image(systemName: section.symbol).foregroundStyle(settings.accent.tint).frame(width: 64)
                                }
                                .labelStyle(.titleAndIcon)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationDestination(for: SettingsSection.self) { $0.detail }
            .id(LanguagePacks.shared.revision)
        }
        #else
        splitView
        #endif
    }

    private var splitView: some View {
        #if os(macOS)
        // On the Mac the sidebar is always there: a drag cannot fold it away, as no button would bring it back.
        let visibility = Binding<NavigationSplitViewVisibility>(get: { .all }, set: { _ in })
        #else
        let visibility = $columns
        #endif
        return NavigationSplitView(columnVisibility: visibility, preferredCompactColumn: $compactColumn) {
            List(selection: $selection) {
                ForEach(SettingsSection.groups, id: \.self) { group in
                    Section {
                        ForEach(group) { section in
                            NavigationLink(value: section) { Label(section.title, systemImage: section.symbol) }
                                // The Mac's sidebar takes its icons' colour from here, not from the tint: the app's
                                // accent, as on iPhone and iPad.
                                .listItemTint(settings.accent.tint)
                        }
                    }
                }
                #if os(iOS) || os(visionOS)
                // At the very bottom, quiet: opened only when chosen (on the Mac it is in the app menu).
                if RateApp.url != nil {
                    Section { RateAppButton() }
                }
                #endif
            }
            .navigationTitle("Settings")
            // A new language pack redraws the list with its strings; the selection lives above it and stays.
            .id(LanguagePacks.shared.revision)
            #if os(macOS)
            .toolbar(removing: .sidebarToggle)
            // One width on the Mac, wide enough for every section's name, that a drag does not change; on iPad
            // the system's own width keeps every name whole ("Синхронізація" broke across lines in a narrower
            // one). Last on the column: under a later `.toolbar(removing:)` the split view does not see it,
            // gives the sidebar its default 144 pt and lets AppKit put back any divider place it saved.
            .navigationSplitViewColumnWidth(210)
            #elseif os(iOS) || os(visionOS)
            // Toolbar items belong to a column: the split view itself has no bar of its own in a sheet.
            .toolbar { if sizeClass != .regular { done } }
            #endif
        } detail: {
            NavigationStack {
                (selection ?? .library).detail
                    // Groups open with their chevron at the end of the row, as on a phone.
                    .trailingDisclosures()
                    #if os(iOS) || os(visionOS)
                    .toolbar { if sizeClass == .regular { done } }
                    #endif
            }
            .id(selection)
        }
    }

    #if os(iOS) || os(visionOS)
    private var done: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
    }
    #endif
}

/// The short line at the top of a section that says what it is for: the header of its first group.
struct SettingsIntro: View {
    let text: LocalizedStringKey
    init(_ text: LocalizedStringKey) { self.text = text }

    var body: some View {
        Text(text)
            .font(.callout)
            .fontWeight(.regular)
            .foregroundStyle(.secondary)
            .textCase(nil)
            .padding(.bottom, 4)
    }
}

/// A segmented choice with its name shown above it, the same on the Mac, iPhone and iPad (a segmented control in a
/// phone's form shows no label of its own).
struct SegmentedRow<Value: Hashable, Options: View>: View {
    let title: LocalizedStringKey
    @Binding var selection: Value
    @ViewBuilder let options: Options

    init(_ title: LocalizedStringKey, selection: Binding<Value>, @ViewBuilder options: () -> Options) {
        self.title = title
        _selection = selection
        self.options = options()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
            Picker(title, selection: $selection) { options }
                .pickerStyle(.segmented)
                .labelsHidden()
        }
        .padding(.vertical, 2)
    }
}

extension Color {
    /// sRGB value as 0xRRGGBB.
    var hexValue: UInt32? {
        let resolved = resolve(in: EnvironmentValues())
        let r = UInt32((min(max(resolved.red, 0), 1) * 255).rounded())
        let g = UInt32((min(max(resolved.green, 0), 1) * 255).rounded())
        let b = UInt32((min(max(resolved.blue, 0), 1) * 255).rounded())
        return r << 16 | g << 8 | b
    }
}
