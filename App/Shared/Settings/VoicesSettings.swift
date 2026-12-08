import AVFoundation
import SwiftUI
import Voices

/// Settings, Voices: the system's voices, which work at once; the services connected with the user's own key; and
/// small models downloaded to run on the device.
struct VoicesSettings: View {
    private var library: VoiceLibrary { .shared }
    /// The language the models and voices are shown for, the reader's own first; nil shows all of them.
    @State private var language: String? = VoiceLibrary.myLanguages.first
    @AppStorage(VoiceLibrary.cacheLimitKey) private var cacheLimit = VoiceLibrary.defaultCacheLimit

    var body: some View {
        Form {
            LanguageFilter(selection: $language)
            Section {
                LabeledContent {
                    Text("Ready").foregroundStyle(.green)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Apple voices")
                        Text("On this device, offline").font(.caption).foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text("Built-in voices are free and work offline. To use a paid service, add your own key. You pay that service directly; nothing goes through us.")
            }
            // Services and the models on the device switched off in Features are not shown.
            if library.isOn(.local) { LocalModelsSection(language: language) }
            if !library.offered.isEmpty {
                Section {
                    ForEach(library.offered) { kind in ServiceCard(kind: kind, language: language) }
                }
            }
            Section {
                Picker("Keep speech", selection: $cacheLimit) {
                    ForEach(VoiceLibrary.cacheLimits, id: \.self) { limit in
                        if limit == 0 {
                            Text("Off").tag(limit)
                        } else {
                            Text(ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file)).tag(limit)
                        }
                    }
                }
                .accessibilityIdentifier("voices.cacheLimit")
                .onChange(of: cacheLimit) { Task { await library.trimCache() } }
                LabeledContent("Speech kept on this device", value: ByteCountFormatter.string(fromByteCount: library.cacheSize, countStyle: .file))
                Button("Clear", role: .destructive) { Task { await library.clearCache() } }
                    .disabled(library.cacheSize == 0)
            } footer: {
                Text("Speech made by a service is kept on this device, so a sentence heard again is not paid for twice. Past the size you choose, what was heard longest ago is let go. Models on this device say it again for free, so their speech is not kept. Keys live in the Keychain, never in your library folder. With iCloud Keychain on, they reach your other devices.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Voices")
        .task {
            library.loadMissingVoices()
            await library.trimCache()
        }
    }
}

/// The language first: the reader's own languages (the system's and the books'), then all, then the others that a
/// voice or a model speaks.
private struct LanguageFilter: View {
    @Binding var selection: String?

    var body: some View {
        let mine = VoiceLibrary.myLanguages
        let others = VoiceLanguages.others(Self.available, mine: mine, name: ListenSheet.name(of:))
        Section {
            Picker("Language", selection: $selection) {
                Section("Your languages") {
                    ForEach(mine, id: \.self) { Text(ListenSheet.name(of: $0)).tag(String?.some($0)) }
                }
                Text("All languages").tag(String?.none)
                Section("Other languages") {
                    ForEach(others, id: \.self) { Text(ListenSheet.name(of: $0)).tag(String?.some($0)) }
                }
            }
        } footer: {
            Text("Only the models and voices that speak this language are shown.")
        }
    }

    /// Every language a built-in voice (the system's or a model on the list: a constant, so the system is not asked
    /// for its voices), a model on the device or a connected service speaks.
    private static var available: [String] {
        let library = VoiceLibrary.shared
        var codes = ModelCatalog.languages
        codes += (SystemVoices.shared.list ?? []).map(\.language)
        codes += library.installed.flatMap(\.manifest.languages)
        for (kind, voices) in library.voices where library.services[kind]?.connected == true {
            codes += voices.flatMap(\.languages)
        }
        return codes
    }
}

/// One service: its state, the fields it needs, and the ways to check or remove the key.
private struct ServiceCard: View {
    let kind: EngineKind
    /// The language the voices are counted for; nil counts them all.
    let language: String?
    @State private var key = ""
    @State private var keyID = ""
    @State private var region = ""
    @State private var address = ""
    @State private var saving = false
    @State private var sampling = false
    @State private var sampleError: String?
    /// The address being changed for a connected service; nil when it is not being changed.
    @State private var newAddress: String?
    /// The column of the service's sign, growing with the text beside it.
    @ScaledMetric(relativeTo: .body) private var symbolColumn = 24

    private var library: VoiceLibrary { .shared }
    private var state: VoiceLibrary.ServiceState { library.services[kind] ?? .init() }

    var body: some View {
        DisclosureGroup {
            if state.connected {
                if !state.message.isEmpty {
                    Text(state.message).font(.callout).foregroundStyle(state.ok ? Color.secondary : Color.red)
                }
                let all = library.voices[kind] ?? []
                let count = VoiceInfo.speaking(language, among: all).count
                if count > 0 {
                    Text("^[\(count) voice](inflect: true)").font(.callout).foregroundStyle(.secondary)
                } else if !all.isEmpty {
                    Text("No voices in this language").font(.callout).foregroundStyle(.secondary)
                }
                if let sampleError { Text(sampleError).font(.callout).foregroundStyle(.red) }
                if let usual = kind.defaultAddress { addressRow(usual: usual) }
                HStack {
                    Button(kind == .server ? "Check connection" : "Check key") { Task { await library.check(kind) } }
                        .disabled(state.checking)
                    if !all.isEmpty {
                        Button {
                            playSample()
                        } label: {
                            if sampling { ProgressView().controlSize(.small) } else { Label("Play Sample", systemImage: "play.circle") }
                        }
                        .disabled(sampling)
                        .accessibilityHint("Plays a sample in one of this service's voices")
                    }
                    Spacer()
                    Button("Remove", role: .destructive) { library.disconnect(kind) }
                }
                .buttonStyle(.borderless)
            } else {
                if kind.needsAddress {
                    TextField("Server address", text: $address, prompt: Text(verbatim: "https://tts.example.com"))
                        .textContentType(.URL)
                        .autocorrectionDisabled()
                        #if os(iOS) || os(visionOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                }
                if kind.needsKeyID {
                    TextField(kind.keyIDPrompt, text: $keyID)
                        .autocorrectionDisabled()
                        #if os(iOS) || os(visionOS)
                        .textInputAutocapitalization(.never)
                        #endif
                }
                SecureField(kind.keyPrompt, text: $key)
                if kind.needsRegion {
                    TextField(kind.regionPrompt, text: $region)
                        .autocorrectionDisabled()
                        #if os(iOS) || os(visionOS)
                        .textInputAutocapitalization(.never)
                        #endif
                }
                if let usual = kind.defaultAddress {
                    TextField("Address, if not the usual one", text: $address, prompt: Text(verbatim: usual))
                        .textContentType(.URL)
                        .autocorrectionDisabled()
                        #if os(iOS) || os(visionOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                }
                HStack {
                    if let url = kind.signUp { Link("Get a key", destination: url) }
                    Spacer()
                    Button("Save") {
                        saving = true
                        let credentials = Credentials(key: key, keyID: keyID, region: region, address: address)
                        Task {
                            await library.connect(kind, credentials: credentials)
                            key = ""
                            saving = false
                        }
                    }
                    .disabled(!canSave || saving)
                }
                .buttonStyle(.borderless)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: kind.symbol).frame(width: symbolColumn).foregroundStyle(.tint).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(EngineKind.title(kind))
                    Text(kind.subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Group {
                    if state.checking {
                        ProgressView().controlSize(.small)
                    } else if state.connected {
                        Text(kind == .server ? (state.ok ? String(localized: "Connected") : String(localized: "Address saved"))
                                             : (state.ok ? String(localized: "Key works") : String(localized: "Key saved")))
                            .foregroundStyle(state.ok ? .green : .secondary)
                    } else {
                        Text("Not connected").foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
                .multilineTextAlignment(.trailing)
            }
            .accessibilityElement(children: .combine)
        }
    }

    /// The address a connected service is reached at, and a way to change it without entering the key again.
    @ViewBuilder
    private func addressRow(usual: String) -> some View {
        if let newAddress {
            TextField("Address, if not the usual one", text: Binding(get: { newAddress }, set: { self.newAddress = $0 }),
                      prompt: Text(verbatim: usual))
                .textContentType(.URL)
                .autocorrectionDisabled()
                #if os(iOS) || os(visionOS)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                #endif
            HStack {
                Button("Cancel") { self.newAddress = nil }
                Spacer()
                Button("Save Address") {
                    let address = newAddress
                    self.newAddress = nil
                    Task { await library.setAddress(address, for: kind) }
                }
                .disabled(state.checking)
            }
            .buttonStyle(.borderless)
        } else {
            let saved = VoiceLibrary.credentials(for: kind).address.trimmingCharacters(in: .whitespacesAndNewlines)
            LabeledContent {
                Button("Change") { newAddress = saved }
                    .buttonStyle(.borderless)
            } label: {
                Text("Address")
                Text(verbatim: saved.isEmpty ? usual : saved)
            }
        }
    }

    /// Speaks a line in one of the service's voices, so the key is heard working.
    private func playSample() {
        sampling = true
        sampleError = nil
        Task {
            defer { sampling = false }
            do {
                let clip = try await library.sample(kind)
                try SamplePlayer.shared.play(clip)
            } catch {
                sampleError = error.localizedDescription
            }
        }
    }

    private var canSave: Bool {
        let has = { (text: String) in !text.trimmingCharacters(in: .whitespaces).isEmpty }
        if kind.needsAddress, !has(address) { return false }
        if kind.needsKeyID, !has(keyID) { return false }
        if kind.needsRegion, !has(region) { return false }
        return kind.keyOptional || has(key)
    }
}

/// Models that run on the device: the ones installed, the tested ones to download, and any other by its link.
private struct LocalModelsSection: View {
    /// The language the list is shown for; nil shows every model.
    let language: String?
    @State private var link = ""
    @State private var found: ModelManifest?
    @State private var looking = false
    @State private var linkError: String?

    private var library: VoiceLibrary { .shared }

    var body: some View {
        Section {
            ForEach(library.installed) { model in
                InstalledRow(model: model)
            }
            DisclosureGroup("Small models that run offline") {
                // Only the models that speak the chosen language, the recommended one first; a model found by its link
                // is shown whatever it speaks, since it was asked for. With all languages, the voices of one language
                // stand together. A download that fails says why.
                let speaking = (language.map(ModelCatalog.models(speaking:))
                    ?? ModelCatalog.sortedByLanguage(ModelCatalog.all, name: ListenSheet.name(of:)))
                    .filter { manifest in !library.installed.contains { $0.id == manifest.id } }
                ForEach(speaking) { manifest in
                    CatalogRow(manifest: manifest)
                }
                if speaking.isEmpty {
                    Text("No model on this list speaks this language. Another can be added by its Hugging Face link.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let found, !library.installed.contains(where: { $0.id == found.id }) {
                    CatalogRow(manifest: found)
                }
                HStack {
                    TextField("Hugging Face model link", text: $link, prompt: Text(verbatim: "https://huggingface.co/owner/model"))
                        .autocorrectionDisabled()
                        #if os(iOS) || os(visionOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                        .onSubmit(look)
                    if looking {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Find", action: look).buttonStyle(.borderless).disabled(link.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                if let linkError { Text(linkError).font(.callout).foregroundStyle(.red) }
            }
            if let error = library.lastModelError { Text(error).font(.callout).foregroundStyle(.red) }
        } header: {
            Text("On this device")
        } footer: {
            Text("Small models that read offline, downloaded once from Hugging Face. Any model of a kind the app can run works; large ones are left out because they cannot keep up with reading. After a download the model is timed on this device.")
        }
    }

    private func look() {
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        looking = true
        linkError = nil
        Task {
            defer { looking = false }
            do {
                let manifest = try await library.manifest(fromLink: text)
                // Models too big to keep up with reading are not offered.
                if manifest.size > 400_000_000 {
                    linkError = String(localized: "This model is too large to read in real time on this device.")
                } else {
                    found = manifest
                    link = ""
                }
            } catch {
                linkError = error.localizedDescription
            }
        }
    }
}

private struct CatalogRow: View {
    let manifest: ModelManifest
    private var library: VoiceLibrary { .shared }

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(manifest.name)
                Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                // Under the name, as wide as the row's text.
                if let share = library.downloads[manifest.id] { ProgressView(value: share) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if library.downloads[manifest.id] != nil {
                Button("Cancel", systemImage: "xmark.circle.fill") { library.cancelDownload(manifest.id) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
            } else {
                Button("Get") { library.download(manifest) }.buttonStyle(.borderless)
            }
        }
        // Get turns into the download and back smoothly.
        .animation(.default, value: library.downloads[manifest.id] != nil)
    }

    private var caption: String {
        let size = ByteCountFormatter.string(fromByteCount: manifest.size, countStyle: .file)
        let languages = manifest.languages.count > 4 ? String(localized: "\(manifest.languages.count) languages")
            : manifest.languages.map { Locale.current.localizedString(forIdentifier: $0) ?? $0 }.joined(separator: ", ")
        return [size, languages, manifest.license].filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

private struct InstalledRow: View {
    let model: InstalledModel
    @State private var confirm = false
    private var library: VoiceLibrary { .shared }

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.manifest.name)
                Group {
                    if library.measuring.contains(model.id) {
                        Text("Timing on this device…")
                    } else if let speed = model.speed {
                        Text(speed >= 1.2 ? "\(Self.format(speed))× real time: keeps up with reading"
                                          : "\(Self.format(speed))× real time: too slow to read without pauses")
                            .foregroundStyle(speed >= 1.2 ? Color.secondary : Color.orange)
                    } else {
                        Text(ByteCountFormatter.string(fromByteCount: model.manifest.size, countStyle: .file))
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Delete", systemImage: "trash", role: .destructive) { confirm = true }
                .labelStyle(.iconOnly).buttonStyle(.borderless)
                // The question comes out of the button that asked it.
                .confirmationDialog("Delete \(model.manifest.name)?", isPresented: $confirm) {
                    Button("Delete", role: .destructive) { library.remove(model) }
                } message: {
                    Text("The model's files are removed from this device. It can be downloaded again.")
                }
        }
    }

    private static func format(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(1))) }
}

/// Plays one sample at a time in the settings.
@MainActor
final class SamplePlayer {
    static let shared = SamplePlayer()
    private var player: AVAudioPlayer?

    func play(_ clip: SpeechClip) throws {
        player?.stop()
        #if os(iOS) || os(visionOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        let player = try AVAudioPlayer(data: clip.audio, fileTypeHint: AudioSpeaker.typeHint(clip.format))
        self.player = player
        player.play()
    }
}
