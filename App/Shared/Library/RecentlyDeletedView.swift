import Library
import ReaderCore
import SwiftUI

/// Recently Deleted: the books removed here or on another device, kept with their places, marks, files and cover
/// until their time is over. Each can be put back (on every device) or deleted from this device now; how long they
/// are kept is set here, the one home of that setting. Settings › Library and the shelf's "More" open it.
struct RecentlyDeletedView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(AppSettings.self) private var settings
    @Environment(SyncCenter.self) private var sync: SyncCenter?
    @State private var deleting: DeletedBook?

    /// A device heard from lately runs a build that makes a removed book gone after 30 days.
    private var olderDevices: Bool { !(sync?.olderDevices.isEmpty ?? true) }

    var body: some View {
        Form {
            Section {
                if store.recentlyDeleted.isEmpty {
                    ContentUnavailableView("No Recently Deleted Books", systemImage: "trash")
                } else {
                    ForEach(store.recentlyDeleted) { row($0) }
                }
            } header: {
                SettingsIntro("Removed books stay here on every device with their places, bookmarks and notes, and can be put back until their time is over.")
            }
            Section {
                Picker("Keep removed books for", selection: retention) {
                    ForEach(TrashRetention.choices, id: \.self) { days in
                        Text("^[\(days) day](inflect: true)").tag(days)
                            .disabled(days > TrashRetention.ungatedLimit && olderDevices)
                    }
                }
            } footer: {
                if olderDevices { Text("Available when every device runs the latest version") }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Recently Deleted")
        .task { await sync?.tidyRecentlyDeleted() }
    }

    /// The retention as days; a change keeps the value it replaces, so books removed earlier keep their time.
    private var retention: Binding<Int> {
        Binding(get: { settings.trashRetention.days },
                set: { days in
                    guard days <= TrashRetention.ungatedLimit || !olderDevices else { return }
                    settings.trashRetention = settings.trashRetention.changed(to: days, at: .now)
                })
    }

    private func row(_ entry: DeletedBook) -> some View {
        let until = entry.restorableUntil(olderDevices: olderDevices)
        let open = until > .now
        return HStack(spacing: 12) {
            CoverView(book: entry.book, showsText: false, showsRibbon: false, showsCloud: false,
                      storedCover: { store.deletedCoverURL(of: entry, size: $0) })
                .frame(width: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.book.title).lineLimit(2)
                if !entry.book.author.isEmpty {
                    Text(entry.book.author).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                Group {
                    if entry.elsewhere { Text("Removed on another device") }
                    if open {
                        Text("Restorable until \(until.formatted(date: .abbreviated, time: .omitted))")
                    } else {
                        Text("Can no longer be restored")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button("Restore") { store.restore(entry.id) }
                .buttonStyle(.bordered)
                .disabled(!open)
        }
        .contextMenu {
            Button("Restore", systemImage: "arrow.uturn.backward") { store.restore(entry.id) }.disabled(!open)
            Button("Delete Now", systemImage: "trash", role: .destructive) { deleting = entry }
        }
        #if !os(tvOS)
        .swipeActions {
            Button("Delete Now", systemImage: "trash", role: .destructive) { deleting = entry }
        }
        #endif
        // The question comes out of the book's row.
        .confirmationDialog(Text("Delete “\(entry.book.title)” now?"),
                            isPresented: Binding(get: { deleting?.id == entry.id }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("Delete Now", role: .destructive) { store.deleteNow([entry.id]) }
        } message: {
            Text("Its copy on this device is deleted at once and can't be restored here.")
        }
    }
}

/// Before a Remove goes ahead: when a device that holds a removed book's files runs an older build, which deletes the
/// book there at once with no Recently Deleted, the reader is told first and may copy the book here before removing.
struct RemoveCheck: ViewModifier {
    /// Books the reader confirmed removing, still to be checked; nil when none.
    @Binding var confirmed: Set<Book.ID>?
    /// Removes the books; the flag says whether "Undo" is offered: not when a book goes with no copy left here.
    let remove: (Set<Book.ID>, Bool) -> Void
    @Environment(LibraryStore.self) private var store
    @Environment(SyncCenter.self) private var sync: SyncCenter?
    @State private var warning: Warning?

    struct Warning: Identifiable {
        let id = UUID()
        let books: Set<Book.ID>
        let devices: String
    }

    func body(content: Content) -> some View {
        content
            .task(id: confirmed) {
                guard let ids = confirmed else { return }
                var older: Set<String> = []
                if let sync {
                    for id in ids {
                        guard let book = store.book(id) else { continue }
                        for device in await sync.olderHolders(of: book) {
                            older.insert(device.name.isEmpty ? String(localized: "Another device") : device.name)
                        }
                    }
                }
                if older.isEmpty {
                    remove(ids, true)
                } else {
                    warning = Warning(books: ids, devices: older.sorted().formatted(.list(type: .and)))
                }
                confirmed = nil
            }
            .confirmationDialog(Text("\(warning?.devices ?? "") runs an older version"),
                                isPresented: Binding(get: { warning != nil }, set: { if !$0 { warning = nil } }),
                                titleVisibility: .visible, presenting: warning) { warning in
                if let sync {
                    Button("Copy Here First") {
                        Task {
                            for id in warning.books {
                                // Every file, also a volume the book hides whole: the older device deletes its copy.
                                guard let book = store.book(id), sync.lacksAnyFile(book) else { continue }
                                // A book that cannot be copied here stays on the shelf.
                                guard (try? await sync.download(book, includingHidden: true)) != nil else { return }
                            }
                            remove(warning.books, true)
                        }
                    }
                }
                Button("Remove", role: .destructive) {
                    // A book whose files are not here has no copy left once the older device deletes its own.
                    let copyHere = warning.books.allSatisfy { id in
                        store.book(id).map { !(sync?.lacksAnyFile($0) ?? false) } ?? false
                    }
                    remove(warning.books, copyHere)
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("It deletes this book there at once, and it can't be restored there.")
            }
    }
}
