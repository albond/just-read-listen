import Library
import ReaderCore
import SwiftUI

extension StorageKind {
    /// The storage by its kind, never by its address.
    var name: String {
        switch self {
        case .iCloud: "iCloud"
        case .folder: String(localized: "Sync folder")
        case .smb: "SMB"
        case .webDAV: "WebDAV"
        }
    }
}

extension CoverSign {
    /// The sign in a word, for a cover wide enough to carry it.
    var word: String {
        switch self {
        case .stored(let kind), .notHere(let kind): kind.name
        case .onDevice(let kind): SyncCenter.kindName(kind)
        case .notDownloaded: String(localized: "Not downloaded")
        case .queued: String(localized: "Queued")
        case .uploading: String(localized: "Uploading")
        case .onlyHere: String(localized: "Only here")
        }
    }

    /// What the sign means, for the legend, the pointer's help and VoiceOver.
    var meaning: String {
        switch self {
        case .stored(let kind): String(localized: "In \(kind.name) and on this device")
        case .notHere(let kind): String(localized: "In \(kind.name), not downloaded to this device yet")
        case .onDevice(let kind): String(localized: "On \(SyncCenter.kindName(kind)), not downloaded to this device yet")
        case .notDownloaded: String(localized: "Not downloaded")
        case .queued: String(localized: "Waiting to go up to the library")
        case .uploading: String(localized: "Going up to the library now")
        case .onlyHere: String(localized: "Kept on this device only")
        }
    }
}

/// One legend for everything the shelf shows in colour or by a sign: the status colours of the ribbons on the covers
/// and of the dots in the list, and, while the library syncs, the signs at the foot of the covers for the storage
/// this device syncs with.
struct CoverSignsLegend: View {
    /// The storage this device syncs with; nil while sync is off, when the covers carry no storage signs.
    let storage: StorageKind?
    /// The book files stay on the devices: books not being read are kept here alone.
    let filesOnDevices: Bool
    /// "Keep book files on this device: All".
    let keepsAll: Bool
    @Environment(\.dismiss) private var dismiss

    private struct Row: Identifiable {
        var id: String { symbol }
        let symbol: String
        let word: String
        let meaning: String
    }

    @Environment(AppSettings.self) private var settings
    /// The status swatches follow the text size.
    @ScaledMetric(relativeTo: .body) private var swatch: CGFloat = 9

    private func rows(_ storage: StorageKind) -> [Row] {
        var signs: [CoverSign] = [.stored(storage), .notHere(storage)]
        var out = signs.map { Row(symbol: $0.symbol, word: $0.word, meaning: $0.meaning) }
        // Each device shows its own kind; the legend names them together.
        out.append(Row(symbol: CoverSign.onDevice(kind: "iphone").symbol, word: String(localized: "Another device"),
                       meaning: String(localized: "On another device, not downloaded to this device yet")))
        // Not downloaded, where it is not known yet: its own row unless the storage's sign already looks the same.
        signs = out.contains { $0.symbol == CoverSign.notDownloaded.symbol } ? [] : [.notDownloaded]
        signs += [.queued(storage), .uploading(storage)]
        if filesOnDevices { signs.append(.onlyHere) }
        // A sign whose meaning is its word says it once.
        out += signs.map { Row(symbol: $0.symbol, word: $0.word, meaning: $0.meaning == $0.word ? "" : $0.meaning) }
        return out
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(ReadingStatus.allCases) { status in
                        Label {
                            Text(status.label)
                        } icon: {
                            HStack(spacing: 6) {
                                Ribbon().fill(status.color(accent: settings.accent.color)).frame(width: swatch, height: swatch * 1.8)
                                Circle().fill(status.color(accent: settings.accent.color)).frame(width: swatch, height: swatch)
                            }
                            .accessibilityHidden(true)
                        }
                    }
                } header: {
                    Text("Status")
                } footer: {
                    Text("The ribbon on a cover and the dot in the list show the book's status.")
                }
                if let storage { storageSection(storage) }
            }
            .formStyle(.grouped)
            .sheetWidth()
            .sheetTitle("Cover Signs")
            #if os(iOS) || os(visionOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.sheetBarButton(confirms: true) } }
        }
        .presentationDetents([.medium, .large])
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 420)
        #endif
    }

    private func storageSection(_ storage: StorageKind) -> some View {
        Section {
            ForEach(rows(storage)) { row in
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.word).font(.body.weight(.medium))
                        if !row.meaning.isEmpty { Text(row.meaning).font(.subheadline).foregroundStyle(.secondary) }
                    }
                } icon: {
                    Image(systemName: row.symbol)
                }
                .accessibilityElement(children: .combine)
            }
        } footer: {
            if filesOnDevices {
                Text("With book files only on your devices, every file here stays: there is no other copy to download again.")
            } else if keepsAll {
                Text("Every book file that reaches this device stays here. A book added on another device is downloaded when you open it.")
            } else {
                Text("Other books stay on the shelf and are downloaded again when you open them.")
            }
        }
    }
}
