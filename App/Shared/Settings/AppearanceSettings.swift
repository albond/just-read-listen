import SwiftUI

/// Settings, Appearance: the accent colour, light or dark outside the reader, and the language.
struct AppearanceSettings: View {
    @Environment(AppSettings.self) private var settings
    @State private var custom = Color.gray
    /// A swatch grows with the text; the gap between swatches is part of each one's tap area.
    @ScaledMetric(relativeTo: .body) private var swatch = 26
    @ScaledMetric(relativeTo: .body) private var swatchGap = 12

    /// The language the app's words are shown in.
    private var language: String {
        let code = Bundle.main.preferredLocalizations.first ?? "en"
        return Locale.current.localizedString(forIdentifier: code)?.localizedCapitalized ?? code
    }

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section {
                SegmentedRow("App look", selection: $settings.appLook) {
                    ForEach(AppLook.allCases) { Text($0.label).tag($0) }
                }
            } footer: {
                Text("The look of the library and these settings. An open book keeps the theme chosen in the reader.")
            }
            Section {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: max(44, swatch + swatchGap)))], alignment: .leading) {
                    ForEach(Accent.presets, id: \.self) { accent in
                        Button { settings.accent = accent } label: {
                            Circle().fill(accent.color).frame(width: swatch, height: swatch)
                                .overlay { if settings.accent == accent { Circle().stroke(Palette.ink, lineWidth: 2).padding(-4) } }
                                .frame(minWidth: max(44, swatch + swatchGap), minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.pressableTile)
                        .accessibilityLabel(accent.name)
                        .accessibilityAddTraits(settings.accent == accent ? .isSelected : [])
                    }
                }
                // Apple TV has no colour picker: the accents above are its choice.
                #if !os(tvOS)
                ColorPicker("Your own colour", selection: $custom, supportsOpacity: false)
                    .onChange(of: custom) { _, new in
                        if let hex = new.hexValue { settings.accent = .custom(hex) }
                    }
                #endif
            } header: {
                Text("Accent")
            } footer: {
                Text("One accent colour for buttons, selection and the Reading ribbon.")
            }
            LanguageSection(language: language)
        }
        .formStyle(.grouped)
        .navigationTitle("Appearance")
        .onAppear {
            if case .custom(let hex) = settings.accent { custom = Color(hex: hex) }
        }
    }
}
