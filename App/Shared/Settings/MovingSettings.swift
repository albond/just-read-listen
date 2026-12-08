import FolderImport
import Library
import ReaderCore
import SwiftUI

/// Settings › Sync › Devices and moving › the books only one device holds: those only on this
/// device, with "Keep All in Storage" so another device can open them; or those only on another device, with "Get
/// All" so this one has them before that device is forgotten or given away.
struct OnlyOnDeviceView: View {
    enum Kind {
        /// Only on this device.
        case here
        /// Only on another device.
        case there
    }

    let title: String
    let ids: [Book.ID]
    let kind: Kind
    @Environment(SyncCenter.self) private var sync
    @Environment(LibraryStore.self) private var store
    @State private var done = false
    @State private var problem: String?

    var body: some View {
        let books = ids.compactMap(store.book)
        Form {
            Section {
                ForEach(books) { book in
                    LabeledContent {
                        Text(Int64(book.files.reduce(0) { $0 + $1.byteCount }).formatted(.byteCount(style: .file)))
                            .monospacedDigit()
                    } label: {
                        Text(book.title)
                        if !book.author.isEmpty { Text(book.author) }
                    }
                }
            } footer: {
                switch kind {
                case .here: Text("No storage and no other device holds these books. Keep them in storage so your other devices can open them.")
                case .there: Text("Only that device holds these books. Get them here before you forget it or give it away.")
                }
            }
            Section {
                Button(kind == .here ? "Keep All in Storage" : "Get All", systemImage: kind == .here ? "icloud.and.arrow.up" : "arrow.down.circle") {
                    act(books.map(\.id))
                }
                .disabled(books.isEmpty || done)
                .accessibilityIdentifier("sync.onlyAction")
            } footer: {
                if let problem {
                    Text(problem).foregroundStyle(.red)
                } else if done {
                    Text(kind == .here ? "They go up with the next sync." : "Asked for. They come as soon as that device sends them.")
                } else if kind == .here, !books.isEmpty {
                    // What they take in storage, before they go there.
                    let bytes = Int64(books.reduce(0) { total, book in total + book.files.reduce(0) { $0 + $1.byteCount } })
                    Text("They take \(bytes.formatted(.byteCount(style: .file))) in storage. Check there is room for them.")
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(title)
    }

    private func act(_ ids: [Book.ID]) {
        problem = nil
        switch kind {
        case .here:
            sync.keepInLibrary(Set(ids))
            done = true
        case .there:
            Task {
                do {
                    try await sync.getAll(ids)
                    done = true
                } catch {
                    problem = sync.describe(error)
                }
            }
        }
    }
}

#if !os(tvOS)
/// "Export Library": the whole library in one file to send by AirDrop or save to Files, for a
/// new device without iCloud or a server. Opening the file there imports it.
struct ExportLibraryRow: View {
    @Environment(SyncCenter.self) private var sync
    @State private var exporting = false
    @State private var exported: (url: URL, exported: LibraryArchive.Exported)?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let exported {
                ShareLink(item: exported.url) {
                    Label("Send the Library File", systemImage: "square.and.arrow.up")
                }
                .accessibilityIdentifier("sync.exportShare")
                Text("^[\(exported.exported.books) book](inflect: true), \(exported.exported.bytes.formatted(.byteCount(style: .file)))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if exported.exported.notHere > 0 {
                    Text("Left out, not on this device: ^[\(exported.exported.notHere) book file](inflect: true)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Button {
                    export()
                } label: {
                    HStack {
                        Label("Export Library…", systemImage: "archivebox")
                        if exporting {
                            Spacer()
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .disabled(exporting)
                .accessibilityIdentifier("sync.export")
            }
            if let problem {
                Text(problem).font(.caption).foregroundStyle(.red)
            }
        }
    }

    private func export() {
        exporting = true
        problem = nil
        Task {
            defer { exporting = false }
            do {
                exported = try await sync.exportLibrary()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
#endif
