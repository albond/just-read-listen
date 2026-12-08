import Library
import LivingShelf
import ReaderCore
import SwiftUI
import UniformTypeIdentifiers

/// Settings, Library: how books are added and kept together, and the folders watched for new ones.
struct LibrarySettings: View {
    @Environment(LibraryStore.self) private var store
    @Environment(AppSettings.self) private var settings
    @Environment(WatchedFolders.self) private var watched
    @Environment(ReadingStats.self) private var stats: ReadingStats?
    @Environment(SyncCenter.self) private var sync: SyncCenter?
    @State private var addingFolder = false
    /// "Import from a folder…": the same picker, for one folder or file of reading data.
    @State private var importingData = false
    /// What the open picker is for: reading data, or a folder to watch. Kept until its answer is handled, since
    /// closing the picker clears `addingFolder` and `importingData` before that.
    @State private var pickingData = false
    @State private var dataImport = FolderImportModel()
    @State private var confirmingReset = false
    @State private var resetDone = false
    /// The server address the next picked folder is on, for "Add a folder on a server…".
    @State private var pickServer: String?
    /// Where the picker opens: the mounted share, after connecting on the Mac.
    @State private var pickDirectory: URL?
    /// "Add a folder on a server…": asking for the address on the Mac, the Files app hint on iPhone and iPad.
    @State private var askingServer = false
    @State private var serverAddress = ""
    @State private var connecting = false
    @State private var addProblem: String?
    @State private var joined: Int?

    /// What grouping does now: not decided, on, or off.
    private var groupingState: LocalizedStringKey {
        switch settings.grouping {
        case nil: "Not decided yet. You are asked the first time an import looks like a book you already have."
        case true?: "On. Each import tells you what was grouped, with a “Keep separate” button."
        case false?: "Off. Every file is its own book. You can still join books by hand from Select."
        }
    }

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section {
                Toggle(isOn: Binding(get: { settings.grouping == true }, set: { settings.grouping = $0 })) {
                    Text("Group files of the same book")
                    Text("New chapters of a book you already have join it, instead of showing up as a second cover.")
                }
                HStack {
                    Text(groupingState).font(.callout).foregroundStyle(.secondary)
                    if settings.grouping != nil {
                        Spacer()
                        Button("Ask me again") { settings.grouping = nil }
                    }
                }
                Button("Group books already on the shelf") { joined = store.groupSameBooks() }
            } header: {
                SettingsIntro("How books are added and kept together.")
            } footer: {
                if let joined {
                    Text(joined == 0 ? "No books to join." : "Joined. ^[\(joined) cover](inflect: true) fewer on the shelf.")
                }
            }
            // "Ask me again" and the line of what was joined come and go smoothly.
            .animation(.default, value: settings.grouping)
            .animation(.default, value: joined)
            Section {
                Picker("New books start as", selection: $settings.newBookStatus) {
                    ForEach(ReadingStatus.allCases) { Text($0.label).tag($0) }
                }
                Toggle(isOn: $settings.rememberFilters) {
                    Text("Remember shelf filters")
                    Text("Hidden statuses stay hidden after the app is closed and opened again.")
                }
                #if os(macOS)
                Toggle(isOn: $settings.listClickShowsCard) {
                    Text("Click a list row for the book's details")
                    Text("Double-click a row to open the book.")
                }
                #endif
                Toggle(isOn: $settings.livingShelf) {
                    Text("Living shelf")
                    // Says when it plays: covers in the grid, idle a while, not with Reduce Motion or Low Power.
                    Text("When the covers are left alone for \(Int(LivingShelfGate.idleDelay)) seconds, letters come out of the books and play between them. A touch sends them home. Not in the list, with Reduce Motion or in Low Power Mode.")
                }
            }
            Section {
                NavigationLink {
                    RecentlyDeletedView()
                } label: {
                    LabeledContent {
                        Text(store.recentlyDeleted.count, format: .number)
                    } label: {
                        Label("Recently Deleted", systemImage: "trash")
                    }
                }
                ReceivedFilesRow()
            }
            // Apple TV has no Files: no folders to watch or to import reading data from, and no files opened from other apps.
            #if !os(tvOS)
            OpenFromOtherAppsSection()
            Section {
                ForEach(watched.folders) { folder in
                    WatchedFolderRow(folder: folder, connect: {
                        #if os(macOS)
                        if await watched.connect(folder.id) {
                            await watched.importNew(into: store, grouping: settings.grouping, force: true)
                        }
                        #endif
                    }, remove: { watched.remove(folder.id) })
                }
                Button("Add a folder…", systemImage: "folder.badge.plus") {
                    pickServer = nil
                    pickDirectory = nil
                    pickingData = false
                    addingFolder = true
                }
                Button {
                    askingServer = true
                } label: {
                    HStack {
                        Label("Add a folder on a server…", systemImage: "externaldrive.badge.wifi")
                        if connecting {
                            Spacer()
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .disabled(connecting)
                #if os(macOS)
                .alert("Add a folder on a server", isPresented: $askingServer) {
                    TextField("Server address", text: $serverAddress, prompt: Text(verbatim: "smb://nas.local/books"))
                        .autocorrectionDisabled()
                    Button("Connect") { Task { await connectAndPick() } }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("The server's address, such as smb://nas.local/books. The Mac asks for the password if it needs one and keeps it in the Keychain.")
                }
                #else
                .alert("Add a folder on a server", isPresented: $askingServer) {
                    Button("Choose a Folder") {
                        pickServer = nil
                        pickDirectory = nil
                        pickingData = false
                        addingFolder = true
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Add the server in the Files app first: Browse, More, Connect to Server. Then choose the folder on it.")
                }
                #endif
                Button {
                    Task {
                        if let sync { await sync.runButton() } else { await watched.checkNow(into: store, grouping: settings.grouping) }
                    }
                } label: {
                    HStack {
                        Label("Check now", systemImage: "arrow.clockwise")
                        if watched.checking {
                            Spacer()
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .disabled(watched.checking || watched.folders.isEmpty)
            } header: {
                Text("Folders to check for new books")
            } footer: {
                Text("New books in these folders are added to the library by themselves. Removing a folder keeps its books.")
            }
            Section {
                Button {
                    pickingData = true
                    importingData = true
                } label: {
                    HStack {
                        Label("Import from a Folder…", systemImage: "square.and.arrow.down.on.square")
                        if dataImport.busy {
                            Spacer()
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .disabled(dataImport.busy)
            } header: {
                Text("Data")
            } footer: {
                if let line = dataImport.result {
                    Text(line)
                } else {
                    Text("Places, bookmarks, notes and reading time from a copy of the sync folder or from another app's reading data.")
                }
            }
            #endif
            Section {
                Button("Delete All Settings…", systemImage: "arrow.counterclockwise", role: .destructive) { confirmingReset = true }
                    // The question comes out of the button that asked it.
                    .confirmationDialog("Delete all settings?", isPresented: $confirmingReset, titleVisibility: .visible) {
                        Button("Delete Settings on This Device", role: .destructive) { reset(everywhere: false) }
                        if sync?.isOn == true {
                            Button("Also on My Other Devices", role: .destructive) { reset(everywhere: true) }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Every setting on this device goes back to its default. Books, places, notes and statistics stay, and so do the app lock and the sync connection. This can't be undone.")
                    }
            } footer: {
                if resetDone { Text("Settings are back to their defaults.") }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Library")
        #if !os(tvOS)
        .fileImporter(isPresented: Binding(get: { addingFolder || importingData }, set: { if !$0 { addingFolder = false; importingData = false } }),
                      allowedContentTypes: pickingData ? [.folder, .zip, .data] : [.folder], allowsMultipleSelection: !pickingData) { result in
            let forData = pickingData
            importingData = false
            guard case .success(let urls) = result else { return }
            if forData {
                guard let url = urls.first else { return }
                resetDone = false
                Task { await dataImport.pick(url, store: store) }
                return
            }
            do {
                for url in urls { try watched.add(url, server: pickServer) }
            } catch {
                addProblem = error.localizedDescription
            }
            // The books already in a new folder come in now.
            Task { await watched.importNew(into: store, grouping: settings.grouping, force: true) }
        }
        #endif
        .sheet(isPresented: Binding(get: { dataImport.findings != nil }, set: { if !$0, dataImport.findings != nil { dataImport.cancel() } })) {
            if let findings = dataImport.findings {
                FolderImportSheet(model: dataImport, findings: findings) {
                    Task { await dataImport.run(store: store, stats: stats, sync: sync) }
                }
            }
        }
        #if os(macOS)
        .fileDialogDefaultDirectory(pickDirectory)
        #endif
        .alert("Can't watch this folder", isPresented: Binding(get: { addProblem != nil }, set: { if !$0 { addProblem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(addProblem ?? "")
        }
    }
}

extension LibrarySettings {
    fileprivate func reset(everywhere: Bool) {
        dataImport.result = nil
        Task {
            if let sync {
                await sync.resetSettings(everywhere: everywhere)
            } else {
                settings.resetToDefaults()
                PageDefaults.shared.reset()
                KeySettings.shared.reset()
            }
            resetDone = true
        }
    }
}

#if os(macOS)
extension LibrarySettings {
    /// Connects to the typed server, then opens the picker on its share.
    fileprivate func connectAndPick() async {
        switch SyncCenter.checkSMB(serverAddress) {
        case .failure(let problem):
            if case .other(let text) = problem { addProblem = text }
        case .success(let address):
            connecting = true
            let mounted = await SyncCenter.connect(to: address)
            connecting = false
            guard let mounted else {
                addProblem = String(localized: "The server didn't connect. Check the address and try again.")
                return
            }
            pickServer = address.absoluteString
            pickDirectory = mounted
            pickingData = false
            addingFolder = true
        }
    }
}
#endif

/// A feature that is planned but not here yet: shown dimmed, so nobody looks for a way to use it.
struct PlannedRow: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    var status: LocalizedStringKey = "Planned"

    var body: some View {
        LabeledContent {
            Text(status)
        } label: {
            Text(title)
            Text(detail)
        }
        .disabled(true)
        .accessibilityElement(children: .combine)
    }
}

/// A watched folder: its name, and when it was last checked or why it can't be read.
private struct WatchedFolderRow: View {
    let folder: WatchedFolders.Folder
    let connect: () async -> Void
    let remove: () -> Void
    @State private var connecting = false

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Label(folder.name, systemImage: "folder")
                status.font(.footnote)
            }
            #if os(macOS)
            Spacer()
            if folder.notConnected {
                if connecting {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Connect") {
                        Task {
                            connecting = true
                            await connect()
                            connecting = false
                        }
                    }
                }
            }
            Button("Remove", systemImage: "minus.circle", action: remove)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
            #endif
        }
        .contextMenu {
            Button("Remove", systemImage: "trash", role: .destructive, action: remove)
        }
        #if os(iOS) || os(visionOS)
        .swipeActions {
            Button("Remove", systemImage: "trash", role: .destructive, action: remove)
        }
        #endif
    }

    @ViewBuilder private var status: some View {
        if let problem = folder.problem {
            Text(problem).foregroundStyle(.red.opacity(0.8))
        } else if let checked = folder.lastChecked {
            // Redrawn each minute, so "5 min ago" keeps up.
            TimelineView(.periodic(from: .now, by: 60)) { context in
                if context.date.timeIntervalSince(checked) < 60 {
                    Text("Checked just now").foregroundStyle(.secondary)
                } else {
                    Text("Checked \(checked.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)))")
                        .foregroundStyle(.secondary)
                }
            }
        } else {
            Text("Not checked yet").foregroundStyle(.secondary)
        }
    }
}
