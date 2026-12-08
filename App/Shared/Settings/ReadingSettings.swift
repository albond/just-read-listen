import ReaderCore
import SwiftUI

/// Settings, Reading: what the reader shows and how it answers a tap, for every book.
struct ReadingSettings: View {
    @Environment(AppSettings.self) private var settings

    @State private var editingToolbar = false
    @Namespace private var rows

    /// A Mac without a battery has none to show.
    private static var statusItems: [StatusLineItem] {
        #if os(macOS)
        StatusLineItem.allCases.filter { $0 != .battery || StatusLine.battery != nil }
        #else
        StatusLineItem.allCases
        #endif
    }

    var body: some View {
        Form {
            Section {
                DisclosureGroup("Status line") {
                    ForEach(Self.statusItems) { item in
                        Toggle(item.label, isOn: Binding(get: { settings.statusLine.contains(item) }, set: { on in
                            if on { settings.statusLine.insert(item) } else { settings.statusLine.remove(item) }
                        }))
                    }
                    Text("A quiet line at the bottom of the page. It stays when the controls are hidden.")
                        .font(.footnote).foregroundStyle(.secondary)
                    // The thin line drawn with the percent (`StatusLine`), so it is not a mystery mark.
                    Text("With Percent read on, a thin line above it grows as you read the book.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                DisclosureGroup("Tap zones") {
                    TapZonesEditor()
                    Text("The page is split into nine zones. Tap a zone here to choose what a tap there does. While the controls are on screen, any tap hides them.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button {
                    editingToolbar = true
                } label: {
                    LabeledContent("Reader toolbar", value: settings.pins.count.formatted())
                }
                // The toolbar editor grows out of this row.
                .zoomSource("toolbar", in: rows)
                PanelSidePicker()
                Toggle(isOn: Binding(get: { settings.buttonLabels }, set: { settings.buttonLabels = $0 })) {
                    Text("Button labels")
                    Text("Short names under the icons of the reader's buttons, the player and the Select bar.")
                }
                .accessibilityIdentifier("settings.buttonLabels")
            } header: {
                SettingsIntro("Defaults for every book.")
            }
            // visionOS has no haptics to give.
            #if os(iOS)
            Section {
                Toggle(isOn: Binding(get: { settings.turnHaptics }, set: { settings.turnHaptics = $0 })) {
                    Text("Feel the page land")
                    Text("A light tap in the hand when a turned page settles.")
                }
            } header: {
                Text("Page turning")
            }
            #endif
            Section {
                Toggle(isOn: Binding(get: { settings.lineIndex }, set: { settings.lineIndex = $0 })) {
                    Text("Keep laid-out pages")
                    Text("Lines laid out once are kept on this device, so a book opens and turns without laying them out again.")
                }
                .accessibilityIdentifier("settings.lineIndex")
                Toggle(isOn: Binding(get: { settings.indexAllBooks }, set: { settings.indexAllBooks = $0 })) {
                    Text("Prepare every book")
                    Text("Books not open yet are laid out too, in the background, the ones you are reading first. It pauses in Low Power Mode and when the device is warm.")
                }
                .disabled(!settings.lineIndex)
                .accessibilityIdentifier("settings.indexAllBooks")
            } header: {
                Text("Speed")
            }
            // How books of pages (PDF, DjVu) are shown where a book does not choose, with Adapted's text over drawings.
            PageAppDefaultsSection(defaults: .shared)

        }
        .formStyle(.grouped)
        .navigationTitle("Reading")
        .sheet(isPresented: $editingToolbar) {
            ToolbarEditor().tint(settings.accent.tint).hiddenUnderLock().sheetWidth().zoomed(from: "toolbar", in: rows)
        }
    }
}
