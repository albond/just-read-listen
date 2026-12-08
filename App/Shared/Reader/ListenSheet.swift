import AVFoundation
import Formats
import ReaderCore
import ReaderLayout
import SwiftUI
import Voices
import WatchLink

/// Where a voice comes from: the system's voices, the models on this device, or one connected service.
enum VoiceSource: Hashable, Identifiable {
    case apple
    case engine(EngineKind)

    var id: String {
        switch self {
        case .apple: "apple"
        case .engine(let kind): kind.rawValue
        }
    }

    var title: String {
        switch self {
        case .apple: String(localized: "Apple voices")
        case .engine(let kind): EngineKind.title(kind)
        }
    }

    var symbol: String {
        switch self {
        case .apple: "apple.logo"
        case .engine(let kind): kind.symbol
        }
    }
}

/// "Listen": the language of the book, where the voice comes from, the voice itself on a page of its own, how fast
/// and how high it speaks, the pause between sentences and the sleep timer, then "Listen from here", which reads
/// from the first sentence on the screen.
struct ListenSheet: View {
    let model: ReaderModel
    let play: () -> Void
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss

    @AppStorage(VoiceLibrary.fallbackKey) private var fallback = ""
    #if os(macOS)
    /// Height of the whole list, so the popover is as tall as its content until it has to scroll.
    @State private var contentHeight: CGFloat = 560
    #endif

    private var narrator: Narrator { model.narrator }

    var body: some View {
        @Bindable var settings = settings
        @Bindable var narrator = narrator
        let language = narrator.language(settings: settings)
        let chosen = narrator.chosenVoice(settings: settings)
        let other = narrator.chosenOther(settings: settings)
        NavigationStack {
            Form {
                #if os(tvOS)
                // Apple TV's player: the strip at the foot of the page only shows the reading (the remote's focus
                // never reaches it), so while the book is read aloud its controls lead the panel, as a TV app's
                // player puts them first: Pause or Play, the sleep timer, Stop.
                if narrator.speaking {
                    Section {
                        Button(narrator.paused ? "Play" : "Pause", systemImage: narrator.paused ? "play.fill" : "pause.fill") {
                            narrator.togglePause()
                        }
                        SleepTimerRow(narrator: narrator)
                            .accessibilityLabel("Sleep timer")
                        Button("Stop", systemImage: "stop.fill", role: .destructive) {
                            narrator.stop()
                            dismiss()
                        }
                    }
                }
                #endif
                Section {
                    NavigationLink {
                        LanguagePicker(selection: $settings.speechLanguage, automatic: narrator.autoLanguage())
                    } label: {
                        // A book read in translation is spoken in the language it is translated into.
                        LabeledContent("Language", value: model.translated != nil ? Self.name(of: language)
                                       : settings.speechLanguage.isEmpty
                                       ? String(localized: "Auto, \(Self.name(of: narrator.autoLanguage()))")
                                       : Self.name(of: settings.speechLanguage))
                    }
                }
                if let problem = narrator.problem ?? narrator.previewProblem {
                    Section {
                        Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    }
                }
                // The language above, then every voice that speaks it from every source together, each source a
                // section of its own: no list of sources to go through first.
                Section {
                    NavigationLink {
                        LanguageVoices(model: model)
                    } label: {
                        if other == nil, SystemVoices.shared.list == nil {
                            // The system's voices are still being read, away from the main thread.
                            LabeledContent("Voice") { ProgressView().controlSize(.small) }
                        } else {
                            LabeledContent("Voice", value: other?.name ?? chosen?.name ?? String(localized: "No voices in this language"))
                        }
                    }
                    if let other {
                        NavigationLink {
                            FallbackVoices(model: model, current: other)
                        } label: {
                            LabeledContent("If the voice fails", value: FallbackVoices.name(of: fallback, language: language))
                        }
                    }
                } footer: {
                    Text("Choose the language, then the voice. Services and models are added in Settings, Voices.")
                }
                Section("Speed and pitch") {
                    LabeledContent {
                        SteppedSlider(value: $settings.speechSpeed, range: 0.5...3, step: 0.1)
                            .accessibilityLabel("Speed")
                    } label: {
                        Text("Speed \(Speed.number(settings.speechSpeed))×").monospacedDigit()
                    }
                    LabeledContent {
                        SteppedSlider(value: $settings.speechPitch, range: -5...5, step: 1)
                    } label: {
                        Text("Pitch \(settings.speechPitch > 0 ? "+" : "")\(settings.speechPitch)").monospacedDigit()
                    }
                }
                Section {
                    DisclosureGroup("Reading") {
                        Picker("Read by", selection: $settings.speechUnit) {
                            Text("Phrases").tag(SpeechUnit.phrase)
                            Text("Sentences").tag(SpeechUnit.sentence)
                            Text("Paragraphs").tag(SpeechUnit.paragraph)
                        }
                        .pickerStyle(.segmented)
                        // Read by paragraphs, the pause after a paragraph is the one that is heard; a long paragraph read
                        // in parts keeps the shorter pause between them.
                        if settings.speechUnit != .paragraph {
                            PauseRow(title: settings.speechUnit == .phrase ? String(localized: "Between phrases") : String(localized: "Between sentences"),
                                     value: $settings.speechPause, range: 0...2000)
                        }
                        PauseRow(title: String(localized: "Between paragraphs"), value: $settings.speechParagraphPause, range: 0...3000)
                        Picker("Words being read", selection: $settings.spokenMark) {
                            ForEach(SpokenMark.allCases) { Text($0.label).tag($0) }
                        }
                        Picker("Other sounds", selection: $settings.speechOtherSounds) {
                            Text("Pause them").tag(OtherSounds.pause)
                            Text("Make them quieter").tag(OtherSounds.quieter)
                            Text("Play along").tag(OtherSounds.playAlong)
                        }
                        // Only a book of pages prints its title and numbers on every page.
                        if model.content?.pageBook?.hasText == true {
                            Toggle("Skip page headers and numbers", isOn: $settings.speechSkipsPageLines)
                                .onChange(of: settings.speechSkipsPageLines) {
                                    // The page being read is cut again at once, as a new speed is taken at once; a
                                    // paused voice cuts it again when it goes on.
                                    guard narrator.speaking else { return }
                                    narrator.settingsForRemote = settings
                                    guard !narrator.paused else { return }
                                    Task { await narrator.restart(settings: settings) }
                                }
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text("The book is cut into pieces and the pauses are the app's own, so every voice reads with the same rhythm. Phrases give short, even pieces; paragraphs keep the flow of long sentences.")
                            #if os(iOS) || os(visionOS)
                            // A mixable session cannot be the Now Playing app (Apple: "Becoming a now playable app").
                            if settings.speechOtherSounds.mayLoseNowPlaying {
                                Text("While other sounds play along, the lock screen and headphones control them, not the book.")
                            }
                            #endif
                        }
                        .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section {
                    Toggle("Text moves only with the voice", isOn: $settings.listenHoldsText)
                    #if !os(tvOS)
                    Stepper("Lines above the voice: \(settings.listenLinesAbove)", value: $settings.listenLinesAbove, in: 0...5)
                    #endif
                    #if !os(tvOS)
                    Toggle("Screen lock in the player", isOn: $settings.listenLockShown)
                    #endif
                    // visionOS has neither a Lock Screen nor a paired watch.
                    #if os(iOS)
                    Toggle("Player on the Lock Screen and watch", isOn: $settings.keepPlayer)
                    #endif
                } header: {
                    Text("While reading aloud")
                } footer: {
                    Text("Swipes, scrolls and page taps then do nothing, and a tap on a sentence reads from there. The lock in the player at the bottom of the screen makes the page ignore every touch; hold it to unlock.")
                }
                Section {
                    #if os(tvOS)
                    // While reading aloud the timer leads the panel with the player's other controls.
                    if !narrator.speaking { SleepTimerRow(narrator: narrator) }
                    #else
                    SleepTimerRow(narrator: narrator)
                    #endif
                    Toggle("Pause instead of stopping", isOn: $settings.sleepPauses)
                } header: {
                    Text("Sleep timer")
                } footer: {
                    Text("The sentence being read is always finished first. With a pause, Play goes on from the next one.")
                }
            }
            // Sections with their labels and values in one row each; the Mac's default form puts the labels in a
            // column of their own and squeezes the rows.
            .formStyle(.grouped)
            .sheetWidth()
            #if os(macOS)
            // A popover hanging from the Listen button, in the look of Text and layout: it has no bar, so the title
            // is on the panel, and a click beside it closes it.
            .panelPage(Text("Listen"))
            .panelHeight($contentHeight)
            #else
            .panelSheetBar("Listen") { dismiss() }
            // The rows follow one another as on the Mac's panel, not a screen's height of gaps between them.
            #if !os(tvOS)
            .listSectionSpacing(.compact)
            #endif
            #endif
            // Groups open with their chevron at the end of the row, as on a phone.
            .trailingDisclosures()
            // The list ends at the button's bar: nothing of it shows through under the button.
            #if !os(visionOS)
            .scrollEdgeEffectStyle(.hard, for: .bottom)
            #endif
            // A bar of its own under the list: the list scrolls under it with the system's soft edge, and the button
            // never sits on a block of plain background.
            .safeAreaBar(edge: .bottom) {
                Button {
                    dismiss()
                    play()
                } label: {
                    Label(narrator.speaking ? "Apply and continue" : "Listen from here", systemImage: "play.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
                // The accent's deep fill with a white label in both appearances: the pale text tone of the dark
                // appearance washed the label out.
                .primaryActionStyle()
                .buttonBorderShape(.capsule)
                .controlSize(.extraLarge)
                // While the system's voices are still being read it stays on: the reading waits for them.
                .disabled(chosen == nil && other == nil && SystemVoices.shared.list != nil)
                .padding(.horizontal, 20)
                .padding(.bottom, 6)
                #if os(visionOS)
                // visionOS has no hard scroll edge: the bar stands on frosted glass of its own, so the rows that
                // scroll under it never show through around the button.
                .padding(.top, 10)
                .background(.regularMaterial)
                #endif
            }
        }
        .presentationDetents([.medium, .large])
        .task {
            VoiceLibrary.shared.loadMissingVoices()
            // The chosen voice's connection is opened while the sheet is read, so "Listen" starts at once.
            if let other = narrator.chosenOther(settings: settings) {
                VoiceLibrary.shared.prewarm(other, language: narrator.language(settings: settings))
            }
        }
        #if os(macOS)
        .panelFrame(height: contentHeight, idealWidth: 400)
        #endif
    }

    /// The sources the reader can choose from: the system's voices always, then the models on this device and
    /// each connected service.
    static func sources(for language: String) -> [VoiceSource] {
        let library = VoiceLibrary.shared
        var list: [VoiceSource] = [.apple]
        if !library.installed.isEmpty { list.append(.engine(.local)) }
        list += VoiceLibrary.cloud.filter { library.services[$0]?.connected == true }.map { .engine($0) }
        return list
    }

    /// How many voices of a source speak a language.
    static func count(of source: VoiceSource, language: String) -> Int {
        switch source {
        case .apple: Narrator.voices(for: language).count
        case .engine(let kind): VoiceLibrary.shared.voices(for: language).first { $0.0 == kind }?.1.count ?? 0
        }
    }

    static func name(of code: String) -> String {
        Locale.current.localizedString(forLanguageCode: code)?.capitalized(with: .current) ?? code
    }

    static func detail(of voice: AVSpeechSynthesisVoice) -> String {
        let quality = switch voice.quality {
        case .premium: String(localized: "Premium")
        case .enhanced: String(localized: "Enhanced")
        default: String(localized: "Standard")
        }
        let region = Locale.current.localizedString(forIdentifier: voice.language) ?? voice.language
        return "\(quality), \(region)"
    }
}

/// A pause: its name and length on one line, the slider under them, so neither is cut short.
private struct PauseRow: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Double>

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Text("\(value) ms").monospacedDigit().foregroundStyle(.secondary)
            }
            SteppedSlider(value: $value, range: range, step: 50)
                .accessibilityLabel(title)
                .accessibilityValue("\(value) milliseconds")
        }
    }
}

/// The language to read in: the book's own first, then every language a voice speaks, with a search field.
private struct LanguagePicker: View {
    @Binding var selection: String
    let automatic: String
    @State private var search = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            if search.isEmpty {
                Section {
                    row(code: "", title: String(localized: "Auto, \(ListenSheet.name(of: automatic))"),
                        detail: String(localized: "The language of the book"))
                }
            }
            Section(search.isEmpty ? "All languages" : "") {
                ForEach(Self.languages.filter { search.isEmpty || ListenSheet.name(of: $0).localizedCaseInsensitiveContains(search) }, id: \.self) {
                    row(code: $0, title: ListenSheet.name(of: $0), detail: nil)
                }
            }
        }
        .sheetWidth()
        #if os(macOS)
        .panelPage(Text("Language"), back: { dismiss() }, search: $search, prompt: "Language")
        #else
        .sheetTitle("Language")
        .searchable(text: $search, prompt: "Language")
        #endif
    }

    private func row(code: String, title: String, detail: String?) -> some View {
        Button {
            selection = code
            dismiss()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                if selection == code { Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .accessibilityAddTraits(selection == code ? .isSelected : [])
    }

    /// Every language a voice speaks: the built-in ones (a constant, so the system is not asked for its voices), the
    /// system's voices once they are read, the models on this device and the connected services.
    static var languages: [String] {
        var codes = Set(ModelCatalog.languages)
        codes.formUnion((SystemVoices.shared.list ?? []).map { LanguageTag.base($0.language) })
        let library = VoiceLibrary.shared
        for model in library.installed { codes.formUnion(model.manifest.languages.map(LanguageTag.base)) }
        for (kind, voices) in library.voices where library.services[kind]?.connected == true {
            for voice in voices { codes.formUnion(voice.languages.map(LanguageTag.base)) }
        }
        return codes.filter { !$0.isEmpty }.sorted { ListenSheet.name(of: $0).localizedCompare(ListenSheet.name(of: $1)) == .orderedAscending }
    }
}

/// Every voice that speaks the chosen language, from the system, the models on this device and the connected
/// services together, a section for each source. A tap chooses the voice and lets it be heard.
private struct LanguageVoices: View {
    let model: ReaderModel
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    private var narrator: Narrator { model.narrator }

    var body: some View {
        let language = narrator.language(settings: settings)
        let sources = ListenSheet.sources(for: language).filter { ListenSheet.count(of: $0, language: language) > 0 }
        let total = sources.reduce(0) { $0 + ListenSheet.count(of: $1, language: language) }
        List {
            if SystemVoices.shared.list == nil {
                // The system's voices are still being read, away from the main thread.
                Section {
                    ProgressView().frame(maxWidth: .infinity)
                } header: {
                    Label(VoiceSource.apple.title, systemImage: VoiceSource.apple.symbol)
                }
            } else if sources.isEmpty {
                Text("No voices in this language").foregroundStyle(.secondary)
            }
            ForEach(sources) { source in
                switch source {
                case .apple: apple(language)
                case .engine(.local): local(language)
                case .engine(let kind): service(kind, language)
                }
            }
        }
        .sheetWidth()
        #if os(macOS)
        .panelPage(Text("Voice"), back: { dismiss() }, search: total > 12 ? $search : nil, prompt: "Voice")
        #else
        .sheetTitle("Voice")
        #if !os(tvOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .modifier(SearchWhenMany(search: $search, many: total > 12))
        #endif
    }

    private func matches(_ name: String) -> Bool { search.isEmpty || name.localizedCaseInsensitiveContains(search) }

    @ViewBuilder
    private func apple(_ language: String) -> some View {
        let voices = Narrator.voices(for: language).filter { matches($0.name) }
        let chosen = narrator.chosenVoice(settings: settings)
        let other = narrator.chosenOther(settings: settings)
        Section {
            ForEach(voices, id: \.identifier) { voice in
                VoiceRow(name: voice.name, detail: ListenSheet.detail(of: voice), chosen: other == nil && voice.identifier == chosen?.identifier) {
                    settings.speechVoice = voice.identifier
                    narrator.preview(voice, settings: settings)
                }
            }
        } header: {
            Label(VoiceSource.apple.title, systemImage: VoiceSource.apple.symbol)
        } footer: {
            Text("On this device, offline. Better voices can be downloaded in the system's accessibility settings for spoken content.")
        }
    }

    @ViewBuilder
    private func local(_ language: String) -> some View {
        let other = narrator.chosenOther(settings: settings)
        ForEach(VoiceLibrary.shared.installed) { installed in
            let voices = installed.voices.filter { $0.speaks(language) && matches($0.name) }
            if !voices.isEmpty {
                Section {
                    ForEach(voices) { voice in
                        VoiceRow(name: voice.name.replacingOccurrences(of: installed.manifest.name + " ", with: ""), detail: "",
                                 chosen: voice.id == other?.id) {
                            settings.speechVoice = voice.id
                            narrator.preview(voice, settings: settings)
                        }
                    }
                } header: {
                    Label(installed.manifest.name, systemImage: EngineKind.local.symbol)
                } footer: {
                    if let speed = installed.speed {
                        Text("\(speed.formatted(.number.precision(.fractionLength(1))))× real time on this device")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func service(_ kind: EngineKind, _ language: String) -> some View {
        let other = narrator.chosenOther(settings: settings)
        let voices = (VoiceLibrary.shared.voices(for: language).first { $0.0 == kind }?.1 ?? []).filter { matches($0.name) }
        Section {
            ForEach(voices) { voice in
                VoiceRow(name: voice.name, detail: Self.detail(of: voice), chosen: voice.id == other?.id) {
                    settings.speechVoice = voice.id
                    narrator.preview(voice, settings: settings)
                }
            }
        } header: {
            Label(EngineKind.title(kind), systemImage: kind.symbol)
        } footer: {
            Text("A tap lets you hear the voice. You pay \(EngineKind.title(kind)) for what it reads; speech already made is kept, so nothing is paid for twice.")
        }
    }

    private static func detail(of voice: VoiceInfo) -> String {
        let languages = voice.languages.count > 3 ? String(localized: "\(voice.languages.count) languages")
            : voice.languages.map { Locale.current.localizedString(forIdentifier: $0) ?? $0 }.joined(separator: ", ")
        return [voice.detail, languages].filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// The voice that reads on when the chosen one fails: none, the system's voice, or another voice of a service or a
/// model that speaks the language. A tap lets it be heard.
private struct FallbackVoices: View {
    let model: ReaderModel
    let current: VoiceInfo
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @AppStorage(VoiceLibrary.fallbackKey) private var fallback = ""
    @State private var search = ""

    private var narrator: Narrator { model.narrator }

    static func name(of id: String, language: String) -> String {
        switch id {
        case "": String(localized: "Stop and say why")
        case "apple": String(localized: "Apple voice")
        default:
            if let voice = VoiceLibrary.shared.voice(id: id), voice.speaks(language) {
                "\(voice.name), \(EngineKind.title(voice.engine))"
            } else {
                String(localized: "Stop and say why")
            }
        }
    }

    var body: some View {
        let language = narrator.language(settings: settings)
        let all = VoiceLibrary.shared.voices(for: language)
        let total = all.reduce(0) { $0 + $1.1.count }
        let groups = all.map { group in
            (group.0, group.1.filter { $0.id != current.id && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)) })
        }
        .filter { !$0.1.isEmpty }
        List {
            Section {
                VoiceRow(name: String(localized: "Stop and say why"), detail: "", chosen: fallback.isEmpty) { fallback = "" }
                VoiceRow(name: String(localized: "Apple voice"), detail: String(localized: "On this device, offline"),
                         chosen: fallback == "apple") { fallback = "apple" }
            } footer: {
                Text("When the chosen voice cannot go on, because the service does not answer or the key stops working, this voice reads on from the same sentence.")
            }
            ForEach(groups, id: \.0) { kind, voices in
                Section(EngineKind.title(kind)) {
                    ForEach(voices) { voice in
                        VoiceRow(name: voice.name, detail: voice.detail, chosen: voice.id == fallback) {
                            fallback = voice.id
                            narrator.preview(voice, settings: settings)
                        }
                    }
                }
            }
        }
        .sheetWidth()
        #if os(macOS)
        .panelPage(Text("If the voice fails"), back: { dismiss() }, search: total > 12 ? $search : nil, prompt: "Voice")
        #else
        .sheetTitle("If the voice fails")
        #if !os(tvOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .modifier(SearchWhenMany(search: $search, many: total > 12))
        #endif
    }
}

/// One voice in a list: its name and a line about it, ticked when it is the one that reads.
private struct VoiceRow: View {
    let name: String
    let detail: String
    let chosen: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                    if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer()
                if chosen { Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityHint("Chooses this voice and plays a sample")
    }
}

/// A search field only where the list is long enough to need one.
private struct SearchWhenMany: ViewModifier {
    @Binding var search: String
    let many: Bool

    func body(content: Content) -> some View {
        if many { content.searchable(text: $search, prompt: "Voice") } else { content }
    }
}

/// The strip shown while the book is read aloud: the lock, who reads and how fast, pause, the voice settings, stop.
struct SpeechStrip: View {
    let model: ReaderModel
    let settingsTapped: () -> Void
    @Environment(AppSettings.self) private var settings
    /// In the column on the right edge of a shut foldable the voice's name has no room; Voice settings shows it.
    @Environment(\.readerControls) private var controls
    /// The touch on a locked page being answered with how the lock opens.
    @State private var hint: Int?
    #if os(tvOS)
    /// Apple TV: the strip has the remote while it is shown, its focus starting on Pause (`ReaderView.textBare`).
    @Environment(\.remote) private var remote
    @FocusState private var pauseFocused: Bool
    #endif

    private var narrator: Narrator { model.narrator }

    var body: some View {
        #if os(visionOS)
        // Under the window there is no page above the strip for the hint to stand on: it stands under the strip, in
        // the strip's ornament, which grows down for it, so nothing above moves.
        VStack(spacing: 8) {
            strip
            if hint != nil { hintLabel.transition(.opacity) }
        }
        .animation(.easeOut(duration: 0.2), value: hint)
        #else
        strip
        #endif
    }

    /// How the lock opens, said where the locked page was touched.
    private var hintLabel: some View {
        Text("Hold the lock to unlock")
            .font(.subheadline.weight(.medium))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            // It lights in and out as glass does.
            .glassEffectTransition(.materialize)
            .allowsHitTesting(false)
    }

    private var strip: some View {
        let locked = model.listenLocked
        return GlassControls {
            // Apple TV has no touches on the page to lock out.
            #if !os(tvOS)
            if settings.listenLockShown { ListenLock(model: model) }
            #endif
            if controls == .bottom {
            // Who reads and how fast; a tap chooses the speed.
            Menu {
                Picker("Speed", selection: Binding(get: { settings.speechSpeed }, set: { setSpeed($0) })) {
                    ForEach(Self.speeds(around: settings.speechSpeed), id: \.self) { speed in
                        Text(verbatim: Speed.number(speed) + "×")
                            .tag(speed)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                // Where the row is narrow (an iPhone), the voice's name goes first: the speed and the time left
                // always show whole, never cut to "L…".
                ViewThatFits(in: .horizontal) {
                    speedChip(named: true)
                    speedChip(named: false)
                }
                .lineLimit(1)
                .foregroundStyle(.primary)
                .controlTarget()
                .contentShape(Capsule())
            }
            .menuStyle(.button)
            // Its own capsule of interactive glass, which lifts out of the strip under the finger as the round
            // controls' circles do (GlassChipStyle).
            .buttonStyle(GlassChipStyle())
            .menuIndicator(.hidden)
            .accessibilityLabel("Speed")
            .accessibilityValue(Text("\(narrator.voiceName), \(Speed.number(settings.speechSpeed))×"))
            .accessibilityIdentifier("listen.speedMenu")
            // The speed and the time left take the room first; the round controls keep their own size.
            .layoutPriority(1)
            .disabled(locked)
            }
            // Behind a closed lock the strip only shows the reading; the headphones and the lock screen still control it.
            Group {
                Button(narrator.paused ? "Play" : "Pause", systemImage: narrator.paused ? "play.fill" : "pause.fill") { narrator.togglePause() }
                    // Its shortcut is the Listen menu's (Settings › Keys).
                    #if os(tvOS)
                    .focused($pauseFocused)
                    #endif
                Button("Voice settings", systemImage: "waveform", action: settingsTapped)
                    .controlCaption(String(localized: "Voice"))
                SleepTimerMenu(narrator: narrator)
                    .controlCaption(String(localized: "Timer"))
                Button("Stop", systemImage: "xmark") { narrator.stop() }
            }
            .disabled(locked)
        }
        #if os(tvOS)
        // The remote reaches the strip as the phone's finger does: left and right along it, up out of it brings up the
        // controls, Back as on the page.
        .takesRemote($pauseFocused, back: remote.back, up: remote.select)
        #endif
        // A touch on the locked page, or a short tap on the lock, says how it opens.
        .overlay(alignment: controls == .side ? .leading : .top) {
            #if !os(visionOS)
            if hint != nil {
                hintLabel
                    // As wide as the screen allows, not the strip: a long translation wraps instead of running off.
                    .containerRelativeFrame(.horizontal, alignment: controls == .side ? .trailing : .center) { length, _ in
                        controls == .side ? length * 0.6 : max(length - 32, 0)
                    }
                    .alignmentGuide(.top) { $0[.bottom] + 8 }
                    .alignmentGuide(.leading) { $0[.trailing] + 8 }
            }
            #endif
        }
        .animation(.easeOut(duration: 0.2), value: hint)
        .onChange(of: model.lockNudges) { _, nudge in
            hint = nudge
            AccessibilityNotification.Announcement(String(localized: "Hold the lock to unlock")).post()
        }
        .task(id: hint) {
            guard hint != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { hint = nil }
        }
        .padding(.bottom, 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(narrator.voiceName), \(Speed.number(settings.speechSpeed))×")
    }
}

extension SpeechStrip {
    /// The speeds the strip offers: the usual steps, and the speed in use if it is none of them (set in the Listen
    /// sheet in steps of 0.1).
    static func speeds(around current: Double) -> [Double] { SliderStep.speeds(around: current) }

    /// The speed menu's face. Named: "Daniel, 1.25×" with the time left under it and the menu's chevrons. Without
    /// the name: the speed in the place of a symbol and, under it as under every control of the row, the time
    /// left while a timer runs, else the control's name ("Speed") while "Button labels" is on.
    @ViewBuilder
    func speedChip(named: Bool) -> some View {
        let speed = Speed.number(settings.speechSpeed)
        if named {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(narrator.voiceName), \(speed)×")
                        .font(.subheadline.weight(.medium))
                    if let left = SleepLeft(narrator: narrator) { timeLeft(left) }
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.leading, 14)
            .padding(.trailing, 10)
            .fixedSize()
        } else {
            VStack(spacing: 1) {
                Text(verbatim: speed + "×")
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .fixedSize()
                Group {
                    if let left = SleepLeft(narrator: narrator) {
                        timeLeft(left)
                    } else if settings.buttonLabels {
                        Text("Speed")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.tint)
                    }
                }
                // A long count of chapters in a long language gives a little of its size rather than its end.
                .minimumScaleFactor(0.6)
            }
            .padding(.horizontal, 6)
        }
    }

    /// The time or chapters a running sleep timer has left, with its moon.
    private func timeLeft(_ left: SleepLeft) -> some View {
        Label { left } icon: { Image(systemName: "moon.zzz.fill") }
            .labelStyle(.titleAndIcon)
            .font(.caption.weight(.medium))
            .foregroundStyle(.tint)
            .monospacedDigit()
    }

    /// Takes a speed chosen on the strip; a voice that is reading starts its sentence again at it, one paused uses
    /// it when it goes on (as the watch's crown does).
    func setSpeed(_ speed: Double) {
        guard speed != settings.speechSpeed else { return }
        settings.speechSpeed = speed
        guard narrator.speaking, !narrator.paused else { return }
        narrator.settingsForRemote = settings
        Task { await narrator.restart(settings: settings) }
    }
}

/// The lock of the reading screen while the book is read aloud. A tap closes it, and the page then ignores every
/// touch; only holding the lock opens it again. It answers the finger at once (its glass swells), a ring fills
/// while it is held so the opening can be seen coming, a short tap on it says to hold, and closing and opening
/// are felt.
private struct ListenLock: View {
    let model: ReaderModel
    @Environment(AppSettings.self) private var settings
    /// The finger is on the closed lock.
    @GestureState private var pressing = false
    /// How much of the hold is done, drawn as a ring.
    @State private var progress: CGFloat = 0
    @State private var pressedAt: Date?

    /// Where the glass does not answer the finger, the press shows as a soft disc.
    private static var pressDisc: Bool {
        #if os(iOS) || os(macOS)
        false
        #else
        true
        #endif
    }

    /// How long the lock is held to open.
    private static let hold: Double = 0.8
    /// Held still on the lock; Apple TV's remote has no finger that could wander off it.
    private static var holdGesture: LongPressGesture {
        #if os(tvOS)
        LongPressGesture(minimumDuration: hold)
        #else
        LongPressGesture(minimumDuration: hold, maximumDistance: 20)
        #endif
    }

    var body: some View {
        let locked = model.listenLocked
        // Drawn as the strip's other controls (`GlassControlLabelStyle`): one size, the accent's light tone on its
        // fill while closed.
        Label("Screen lock", systemImage: locked ? "lock.fill" : "lock.open")
            .controlCaption(String(localized: "Lock"))
            .contentTransition(.symbolEffect(.replace))
            .environment(\.controlSwitchedOn, locked)
            .controlTarget(48)
            .overlay {
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(settings.accent.onFill, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(3)
                    .opacity(progress > 0 ? 1 : 0)
            }
            .contentShape(Circle())
            // Closed, the lock is the one filled control of the strip: the state is seen at a glance. The fill tone
            // of the accent carries the light glyph and ring in both appearances (the text tone is pale in the dark).
            // Its circle is interactive glass in the strip's container (`GlassControls`), one with the strip until the
            // finger lands, then a lens of its own; only the lock reacts while the strip is locked.
            .background {
                Circle().fill(locked ? AnyShapeStyle(settings.accent.fill) : AnyShapeStyle(Color.primary.opacity(Self.pressDisc && pressing ? 0.14 : 0)))
            }
            #if os(iOS) || os(macOS)
            .glassEffect(.regular.interactive(), in: Circle())
            #endif
            .gesture(TapGesture().onEnded { close() }, isEnabled: !locked)
            .gesture(Self.holdGesture
                .updating($pressing) { now, state, _ in state = now }
                .onEnded { _ in open() }, isEnabled: locked)
            .onChange(of: pressing) { _, now in
                if now {
                    pressedAt = .now
                    withAnimation(.linear(duration: Self.hold)) { progress = 1 }
                } else {
                    let short = pressedAt.map { Date.now.timeIntervalSince($0) < Self.hold * 0.9 } ?? true
                    pressedAt = nil
                    withAnimation(.easeOut(duration: 0.2)) { progress = 0 }
                    if short, model.listenLocked { model.nudgeLock() }
                }
            }
            .sensoryFeedback(trigger: locked) { _, now in .impact(weight: now ? .heavy : .light) }
            .accessibilityElement()
            .accessibilityLabel("Screen lock")
            .accessibilityValue(locked ? Text("Locked") : Text("Unlocked"))
            .accessibilityHint(locked ? Text("Hold the lock to unlock") : Text("Ignores every touch on the page while the book is read aloud"))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { if locked { model.nudgeLock() } else { close() } }
            .accessibilityActions {
                if locked { Button("Unlock") { open() } }
            }
            .accessibilityIdentifier("reader.listenLock")
    }

    private func close() {
        model.select(nil)
        model.listenLocked = true
    }

    private func open() {
        model.listenLocked = false
    }
}

/// How a sleep timer is named in the lists.
enum SleepNames {
    static func name(_ choice: SleepChoice) -> String {
        switch choice {
        case .minutes(let minutes): String(localized: "\(minutes) min")
        case .chapters(1): String(localized: "End of chapter")
        // Only an attributed string applies "inflect"; a plain String(localized:) shows the markup as it is.
        case .chapters(let chapters): String(AttributedString(localized: "^[\(chapters) chapter](inflect: true)").characters)
        }
    }

    /// The chapters a timer has left, the one being read counted in.
    static func chaptersLeft(_ left: Int) -> String {
        left <= 1 ? String(localized: "End of chapter")
                  : String(AttributedString(localized: "^[\(left) chapter](inflect: true) left").characters)
    }

    /// What the timer is doing, in words for VoiceOver.
    static func spoken(_ narrator: Narrator) -> String {
        guard let sleep = narrator.sleep else { return String(localized: "Off") }
        if let end = narrator.sleepEnds { return end.formatted(.relative(presentation: .numeric)) }
        if let left = narrator.sleepChaptersLeft { return chaptersLeft(left) }
        return name(sleep)
    }
}

/// What a running sleep timer has left: the time, counting down, or the chapters, the one being read counted in.
/// Nil while no timer runs.
struct SleepLeft: View {
    let narrator: Narrator

    init?(narrator: Narrator) {
        guard narrator.speaking, narrator.sleepEnds != nil || narrator.sleepChaptersLeft != nil else { return nil }
        self.narrator = narrator
    }

    var body: some View {
        if let end = narrator.sleepEnds {
            Text(timerInterval: Date.now...max(end, .now), countsDown: true, showsHours: true)
        } else if let left = narrator.sleepChaptersLeft {
            Text(SleepNames.chaptersLeft(left))
        }
    }
}

/// The strip shown while the text moves by itself: how fast, slower, faster, stop.
struct AutoScrollStrip: View {
    let model: ReaderModel
    @Environment(AppSettings.self) private var settings
    @Environment(\.readerControls) private var controls
    #if os(tvOS)
    /// Apple TV: the strip has the remote while it is shown, its focus starting on Stop (`ReaderView.textBare`).
    @Environment(\.remote) private var remote
    @FocusState private var stopFocused: Bool
    #endif

    var body: some View {
        GlassControls {
            // Upright in the column of a shut foldable, only the speed.
            Text(controls == .side ? "\(model.autoSpeed)" : "Auto-scroll \(model.autoSpeed)")
                .font(.subheadline.weight(.medium))
                .monospacedDigit()
                .lineLimit(1)
                .padding(.leading, controls == .side ? 0 : 14)
                .padding(.trailing, controls == .side ? 0 : 6)
                .controlTarget()
                .modifier(GlassBar())
            Button("Slower", systemImage: "minus") { change(-1) }
                .disabled(model.autoSpeed <= 1)
            Button("Faster", systemImage: "plus") { change(1) }
                .disabled(model.autoSpeed >= 9)
            Button("Stop", systemImage: "xmark") { model.autoSpeed = 0 }
                #if os(tvOS)
                .focused($stopFocused)
                #endif
        }
        .padding(.bottom, 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Auto-scroll, speed \(model.autoSpeed)")
        #if os(tvOS)
        // Back stops it, as Stop does; up out of the strip brings up the controls.
        .takesRemote($stopFocused, back: { model.autoSpeed = 0 }, up: remote.select)
        #endif
    }

    private func change(_ step: Int) {
        model.autoSpeed = min(max(model.autoSpeed + step, 1), 9)
        settings.autoSpeed = model.autoSpeed
    }
}
