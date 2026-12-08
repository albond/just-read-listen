import Library
import SwiftUI

/// Settings › Library › Received Files: books other apps sent here (AirDrop, Mail, "Open in") that are not in the
/// library. Each stays until the reader adds it or discards it; a discarded one waits 30 days and can be put back.
/// Also the memory of places in files only opened, which forgets nothing by itself.
struct ReceivedFilesView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(AppSettings.self) private var settings
    @State private var kept: [ReceivedBox.Item] = []
    @State private var discarded: [ReceivedBox.Item] = []
    @State private var places = 0
    @State private var confirmingDiscardAll = false
    @State private var adding: URL?

    private let box = ReceivedBox.app

    var body: some View {
        Form {
            Section {
                if kept.isEmpty {
                    ContentUnavailableView("No Received Files", systemImage: "tray")
                } else {
                    ForEach(kept) { row($0) }
                    Button("Discard All", role: .destructive) { confirmingDiscardAll = true }
                        // The question comes out of the button that asked it.
                        .confirmationDialog("Discard all received files?", isPresented: $confirmingDiscardAll, titleVisibility: .visible) {
                            Button("Discard All", role: .destructive) {
                                for item in kept { try? box.discard(item.url) }
                                reload()
                            }
                        } message: {
                            Text("Discarded files are deleted 30 days after they were discarded.")
                        }
                }
            } header: {
                SettingsIntro("Books other apps sent here that aren't in your library. Each stays until you add it or discard it.")
            }
            if !discarded.isEmpty {
                Section {
                    ForEach(discarded) { item in
                        LabeledContent {
                            Button("Put Back") {
                                box.putBack(item)
                                reload()
                            }
                            .buttonStyle(.bordered)
                        } label: {
                            Text(item.name).lineLimit(2)
                            Text(ByteCountFormatter.string(fromByteCount: Int64(item.size), countStyle: .file))
                        }
                    }
                } header: {
                    Text("Discarded")
                } footer: {
                    Text("Discarded files are deleted 30 days after they were discarded.")
                }
            }
            Section {
                LabeledContent("Places remembered in opened files", value: places.formatted())
                if places > 0 {
                    Button("Forget the Oldest") {
                        ViewerPlaces.shared.forgetOldest(keeping: ViewerReader.placesAfterForgetting)
                        reload()
                    }
                    .disabled(places <= ViewerReader.placesAfterForgetting)
                }
            } footer: {
                Text("Places, bookmarks and notes are kept for up to \(ViewerPlaces.shared.limit) files you only opened, and nothing is forgotten until you say so.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Received Files")
        .onAppear(perform: reload)
    }

    private func row(_ item: ReceivedBox.Item) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).lineLimit(2)
                Text(verbatim: "\(ByteCountFormatter.string(fromByteCount: Int64(item.size), countStyle: .file)) · \(item.date.formatted(date: .abbreviated, time: .omitted))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if adding == item.url {
                ProgressView().controlSize(.small)
            } else {
                Button("Add to Library") { add(item) }
                    .buttonStyle(.bordered)
                    .disabled(adding != nil)
            }
        }
        .contextMenu {
            Button("Add to Library", systemImage: "plus.rectangle.on.rectangle") { add(item) }.disabled(adding != nil)
            Button("Discard", systemImage: "trash", role: .destructive) { discard(item) }
        }
        .swipeActions {
            Button("Discard", systemImage: "trash", role: .destructive) { discard(item) }
        }
    }

    private func add(_ item: ReceivedBox.Item) {
        adding = item.url
        Task {
            await store.importFiles([item.url], grouping: settings.grouping)
            // The library holds it now: the received copy goes; one it could not take stays here.
            await store.removeReceivedCopies([item.url])
            adding = nil
            reload()
        }
    }

    private func discard(_ item: ReceivedBox.Item) {
        try? box.discard(item.url)
        reload()
    }

    private func reload() {
        kept = box.items()
        discarded = box.discardedItems()
        places = ViewerPlaces.shared.count
    }
}

/// The row in Settings › Library: how many received files are kept and how much room they take.
struct ReceivedFilesRow: View {
    @State private var summary = (count: 0, bytes: 0)

    var body: some View {
        NavigationLink {
            ReceivedFilesView()
        } label: {
            LabeledContent {
                Text(verbatim: summary.count == 0 ? "0" : "\(summary.count) · \(ByteCountFormatter.string(fromByteCount: Int64(summary.bytes), countStyle: .file))")
            } label: {
                Label("Received Files", systemImage: "tray.and.arrow.down")
            }
        }
        .onAppear { summary = ReceivedBox.app.summary() }
    }
}
