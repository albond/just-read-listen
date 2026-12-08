import SwiftUI
import Translations
import UniformTypeIdentifiers

/// Settings, Appearance, Language: the system's language for the app, and language packs, which anyone can make to
/// bring another language or correct one.
struct LanguageSection: View {
    let language: String
    @State private var packs = LanguagePacks.shared
    @State private var importing = false
    @State private var exporting = false
    #if !os(tvOS)
    @State private var template: PackFile?
    #endif
    @State private var problem: String?

    var body: some View {
        Section {
            LabeledContent("Language", value: packs.activePack?.name ?? language)
            Button("Change the App's Language…", systemImage: "globe") { openSystemLanguage() }
            DisclosureGroup("Language pack") {
                Picker("Language pack", selection: Binding(get: { packs.active }, set: { packs.use($0) })) {
                    Text("None").tag(String?.none)
                    ForEach(packs.packs, id: \.language) { pack in
                        Text("\(pack.name) · \(packs.review(pack).fraction.formatted(.percent.precision(.fractionLength(0))))")
                            .tag(Optional(pack.language))
                    }
                }
                ForEach(packs.packs, id: \.language) { pack in
                    let review = packs.review(pack)
                    LabeledContent {
                        Button("Remove", role: .destructive) { packs.remove(pack.language) }
                            .buttonStyle(.borderless)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(pack.name)
                            Text("\(review.translated) of \(review.total) strings translated")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                // Packs come and go as files, and Apple TV has no Files.
                #if !os(tvOS)
                Button("Add a Language Pack…", systemImage: "square.and.arrow.down") { importing = true }
                Button("Make a Language Pack…", systemImage: "square.and.arrow.up") {
                    if let data = try? packs.template(language: "xx", name: "New language") {
                        template = PackFile(data: data)
                        exporting = true
                    }
                }
                #endif
                Text("A language pack is a file with the app's words in another language. Make one to translate the app yourself: it holds every string in English, to replace with yours. Strings a pack leaves out stay in the app's own language.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Language")
        }
        #if !os(tvOS)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            guard case .success(let url) = result else { return }
            do {
                let pack = try packs.install(from: url)
                packs.use(pack.language)
            } catch {
                problem = String(localized: "This file is not a language pack the app can read.")
            }
        }
        .fileExporter(isPresented: $exporting, document: template, contentType: .json, defaultFilename: "Just Read language pack") { _ in }
        #endif
        .alert("Language pack", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
    }

    private func openSystemLanguage() {
        #if os(iOS) || os(visionOS) || os(tvOS)
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        #else
        if let url = URL(string: "x-apple.systempreferences:com.apple.Localization-Settings.extension") { NSWorkspace.shared.open(url) }
        #endif
    }
}

#if !os(tvOS)
/// A language pack template, written to a file the user picks.
nonisolated struct PackFile: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    var data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}
#endif
