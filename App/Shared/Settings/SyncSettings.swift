import Library
import ReaderCore
import SwiftUI

/// Settings, Sync: where the library is kept in step (iCloud, a folder on an SMB share, a WebDAV server, or
/// nowhere), where the book files are kept (with the library, on a server of their own, or only on the devices),
/// what goes there, and which book files stay on this device.
struct SyncSettings: View {
    @Environment(AppSettings.self) private var settings
    @Environment(SyncCenter.self) private var sync
    @Environment(LibraryStore.self) private var store
    @Environment(WatchedFolders.self) private var watched
    @State private var picking = false
    /// The setup the folder picker chooses for: the library's folder or the folder on the SMB share.
    @State private var pickingFor = SyncCenter.PickedFor.iCloud
    /// Where the picker opens: the mounted share, after connecting on the Mac.
    @State private var pickDirectory: URL?
    /// A folder that holds other things, while asked whether to make "Just Read" inside it.
    @State private var foreign: URL?
    @State private var pickProblem: String?
    /// What is typed into the password field: a stored password is never read into it.
    @State private var password = ""
    /// Whether a password is stored, so the field can say so while it stays empty. Known from the first frame: a
    /// field drawn first with no prompt keeps showing its label as the placeholder on iOS once one is set.
    @State private var passwordSaved = Self.passwordStored
    /// The password stored when typing began (nil inside: none), put back when the field is cleared again, so a
    /// stray letter typed and deleted never replaces it. Kept here only, never shown.
    @State private var storedBeforeTyping: String??
    @State private var testing = false
    @State private var testResult: (ok: Bool, text: String)?
    /// A picked folder that holds another library's book files or a library of the older format, asked about first.
    @State private var pickedWarning: PickedWarning?
    /// Book files about to stop being kept in the storage while some are not on this device: refused, with download.
    @State private var notHere: [Book] = []
    /// The device asked about before it is forgotten.
    @State private var forgetting: SyncPeer?
    /// The device this one was copied from, asked about before it is forgotten.
    @State private var forgettingOrigin = false
    /// The name being typed for this device; it is taken when the field is left.
    @State private var nameDraft: String?
    @FocusState private var naming: Bool

    var body: some View {
        // An SMB share or a WebDAV server being set up shows as chosen, while the library keeps syncing where it did.
        let library = sync.pendingLibrary ?? settings.librarySync
        let on = settings.librarySync != .off && sync.pendingLibrary == nil
        Form {
            // The status line and the Sync button first.
            if on { nowSection }
            Section {
                // Backends switched off in Features are not offered, unless the library still uses one.
                SegmentedRow("Library", selection: Binding(get: { library }, set: { choice in
                    testResult = nil
                    pickProblem = nil
                    sync.chooseLibrary(choice)
                })) {
                    if offers(.iCloud) { Text("iCloud").tag(LibrarySync.iCloud) }
                    if offers(.smb) { Text("SMB").tag(LibrarySync.smb) }
                    if offers(.webDAV) { Text("WebDAV").tag(LibrarySync.webDAV) }
                    Text("This device").tag(LibrarySync.off)
                }
                .accessibilityIdentifier("sync.library")
            } header: {
                Text("Library and covers")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    switch library {
                    case .iCloud, .smb, .webDAV:
                        Text("All books, covers, progress, notes and settings. Nothing here can be turned off.")
                        if library != .iCloud { Text("WebDAV works best on iPhone and iPad.") }
                        Text(library == .webDAV
                             ? "Voice service keys stay in the Keychain, never in the sync folder. With WebDAV they stay on this device: add them once on each device."
                             : "Voice service keys stay in the Keychain, never in the sync folder. They reach your other devices through iCloud Keychain.")
                    case .off:
                        Text("Nothing leaves this device. Turn sync on later and your library is uploaded as it is.")
                    }
                }
            }
            switch library {
            case .iCloud: iCloudSection
            case .smb: shareSection(forFiles: false)
            case .webDAV: serverSection(forFiles: false)
            case .off: EmptyView()
            }
            if on {
                filesSection
                switch settings.filesPlace {
                case .smb: shareSection(forFiles: true)
                case .webDAV: serverSection(forFiles: true)
                case .library, .devices: EmptyView()
                }
            }
            if on {
                thisDeviceSection(on: on)
                continueSection
            }
            devicesSection(on: on)
            linksSection
        }
        .formStyle(.grouped)
        .navigationTitle("Sync")
        // Sections and rows that follow a choice (where the library syncs, where its files are, a sync running)
        // slide in and out instead of popping.
        .animation(.default, value: library)
        .animation(.default, value: on)
        .animation(.default, value: settings.filesPlace)
        .animation(.default, value: sync.engine.syncing)
        .onAppear { passwordSaved = Self.passwordStored }
        .task { await sync.checkICloud() }
        .onChange(of: settings.librarySync) { _, library in
            // The library reaches a WebDAV server only after its test passed: that result stays.
            if library != .webDAV { testResult = nil }
            pickProblem = nil
            if library == .off { sync.stop() } else { sync.syncNow() }
        }
        .onChange(of: settings.bookFiles) { testResult = nil; sync.syncNow() }
        .onChange(of: settings.iCloudPlace) { sync.syncNow() }
        // Apple TV has no Files to choose a folder in: the app's own iCloud and WebDAV are its places.
        #if !os(tvOS)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url):
                Task { await inspect(url) }
            case .failure(let error as CocoaError) where error.code == .userCancelled:
                break
            case .failure(let error):
                pickProblem = error.localizedDescription
            }
        }
        #endif
        .confirmationDialog("This folder has other files in it", isPresented: Binding(get: { foreign != nil }, set: { if !$0 { foreign = nil } }),
                            titleVisibility: .visible) {
            Button("Make “\(SyncCenter.suggestedName)” inside it") { if let foreign { choose(foreign, makingSubfolder: true) } }
            Button("Use this folder") { if let foreign { choose(foreign, makingSubfolder: false) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The library is easier to keep apart in a folder of its own.")
        }
        .confirmationDialog(pickedWarning?.title ?? "", isPresented: Binding(get: { pickedWarning != nil }, set: { if !$0 { pickedWarning = nil } }),
                            titleVisibility: .visible, presenting: pickedWarning) { warning in
            Button("Use It") { warning.use() }
            Button("Choose Another") { warning.chooseAnother() }
            Button("Cancel", role: .cancel) {}
        } message: { warning in
            Text(warning.message)
        }
        .alert(Text("Books not on this device: \(notHere.count)"), isPresented: Binding(get: { !notHere.isEmpty }, set: { if !$0 { notHere = [] } })) {
            Button("Download All") { download(notHere) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Their files are kept only in your storage now. Download them to this device first, so no book is left without its file.")
        }
        #if os(macOS)
        .fileDialogDefaultDirectory(pickDirectory)
        #endif
    }

    /// The question about a folder picked for the library or the book files.
    struct PickedWarning: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        let use: () -> Void
        let chooseAnother: () -> Void
    }

    /// Looks at a picked folder before it is used: another library's book files or a library of the older format is
    /// asked about; a folder of other things is offered a folder of its own; anything else is taken.
    private func inspect(_ url: URL) async {
        let contents = await SyncCenter.inspect(url, library: sync.engine.libraryID)
        let purpose = pickingFor
        if let warning = warning(for: contents, use: { pickingFor = purpose; choose(url, makingSubfolder: false) },
                                 chooseAnother: { pick(for: purpose) }) {
            pickedWarning = warning
        } else if SyncCenter.looksForeign(url) {
            foreign = url
        } else {
            choose(url, makingSubfolder: false)
        }
    }

    private func warning(for contents: PickedFolderContents?, use: @escaping () -> Void, chooseAnother: @escaping () -> Void) -> PickedWarning? {
        switch contents {
        case .anotherLibrarysFiles?:
            PickedWarning(title: String(localized: "This folder holds another library's book files"),
                          message: String(localized: "Another library keeps its book files here. Using the folder for this library too mixes the two."),
                          use: use, chooseAnother: chooseAnother)
        case .oldLibrary?:
            PickedWarning(title: String(localized: "This folder holds a library from an older version"),
                          message: String(localized: "It is converted to the current format when this library syncs here. Devices still on the older version then stop syncing with it until they are updated."),
                          use: use, chooseAnother: chooseAnother)
        default:
            nil
        }
    }

    /// Book files → a place. "This device only" goes ahead only when every book has its files here; the
    /// switch itself deletes nothing.
    private func setFilesPlace(_ place: FileRule.Place) {
        guard place != settings.filesPlaceNow else { return }
        if place == .none {
            let missing = FileSwitchGuard.booksNotHere(in: store)
            guard missing.isEmpty else { return notHere = missing }
        }
        settings.setFilesPlace(place)
        sync.fileRuleChanged()
    }

    /// Downloads the books one after another; their covers show the progress.
    private func download(_ books: [Book]) {
        Task {
            for book in books { try? await sync.download(book) }
        }
    }

    // MARK: Sections

    private var iCloudSection: some View {
        @Bindable var settings = settings
        return Section {
            if settings.iCloudPlace == .container {
                switch sync.iCloud {
                case .available:
                    LabeledContent("Folder", value: String(localized: "“\(SyncCenter.suggestedName)” in iCloud Drive"))
                    statusRow(String(localized: "Last sync"))
                case .unknown:
                    LabeledContent("Folder") { ProgressView().controlSize(.small) }
                case .signedOut, .unavailable:
                    if sync.cloudOnly {
                        // iCloud Drive is off for the app, but CloudKit holds the library.
                        LabeledContent("Library", value: String(localized: "In iCloud"))
                        statusRow(String(localized: "Last sync"))
                    } else {
                        if let problem = sync.iCloudProblem { Text(problem).foregroundStyle(.secondary) }
                        #if !os(tvOS)
                        Button("Choose a folder in iCloud Drive…", systemImage: "folder.badge.plus") { pick(for: .iCloud) }
                        #endif
                    }
                }
            } else {
                if settings.syncFolderName.isEmpty {
                    #if !os(tvOS)
                    Button("Choose a folder in iCloud Drive…", systemImage: "folder.badge.plus") { pick(for: .iCloud) }
                    #endif
                } else {
                    LabeledContent {
                        #if !os(tvOS)
                        Button("Change…") { pick(for: .iCloud) }
                        #endif
                    } label: {
                        Text("Library")
                        Text("Folder “\(settings.syncFolderName)”")
                    }
                    statusRow(String(localized: "Last sync"))
                }
                if sync.iCloud == .available {
                    Button("Use the app's own iCloud folder") { settings.iCloudPlace = .container }
                }
            }
            if let problem = sync.cloudKitProblem {
                Label(problem, systemImage: "exclamationmark.icloud").foregroundStyle(.secondary)
            }
            if let pickProblem { Text(pickProblem).foregroundStyle(.red) }
        } header: {
            Text("iCloud")
        } footer: {
            if settings.iCloudPlace == .container, sync.iCloud == .available {
                Text("The library is in the “\(SyncCenter.suggestedName)” folder in iCloud Drive. Nothing to set up: sign in to the same iCloud account on your other devices.")
            } else {
                Text("Choose a folder in iCloud Drive, such as “\(SyncCenter.suggestedName)”, and the same folder on your other devices. Any synced folder works too: Dropbox, Syncthing or a shared folder on a NAS.")
            }
        }
    }

    /// Book files: the one synced place, which books go there, after how long a copy may leave it,
    /// the pins, and what the rule does now.
    private var filesSection: some View {
        let place = settings.filesPlaceNow
        return Section {
            if let elsewhere = sync.filesElsewhere {
                LabeledContent {
                    Button("Set up") { setFilesPlace(elsewhere.place == .webdav ? .webdav : .smb) }
                } label: {
                    Text(elsewhere.place == .webdav ? "On a WebDAV server" : "On an SMB share")
                    Text(elsewhere.summary.isEmpty ? String(localized: "Your other devices keep the book files there. This device isn't set up for it yet.")
                                                   : String(localized: "Your other devices keep the book files on \(elsewhere.summary). This device isn't set up for it yet."))
                }
            }
            Picker("Book files", selection: Binding(get: { place }, set: { setFilesPlace($0) })) {
                Text("This device only").tag(FileRule.Place.none)
                Text(settings.librarySync == .iCloud ? String(localized: "iCloud") : String(localized: "Same server as library"))
                    .tag(FileRule.Place.library)
                if settings.librarySync != .smb, offersFiles(.smb) { Text("SMB").tag(FileRule.Place.smb) }
                if settings.librarySync != .webDAV, offersFiles(.webDAV) { Text("WebDAV").tag(FileRule.Place.webdav) }
            }
            .accessibilityIdentifier("sync.bookFiles")
            if place != .none {
                Picker("Which books", selection: Binding(get: { settings.filesWhich }, set: { which in
                    settings.setFilesWhich(which)
                    sync.fileRuleChanged()
                })) {
                    Text("Current books").tag(FileRule.Which.current)
                    Text("All books").tag(FileRule.Which.all)
                }
                .accessibilityIdentifier("sync.whichBooks")
                Picker("Free storage after not reading for", selection: Binding(get: { settings.filesFreeAfter }, set: { days in
                    settings.setFilesFreeAfter(days)
                    sync.fileRuleChanged()
                })) {
                    ForEach(FileRule.freeAfterChoices, id: \.self) { days in
                        Text(days == 0 ? String(localized: "Never") : String(AttributedString(localized: "^[\(days) day](inflect: true)").characters)).tag(days)
                    }
                }
                .accessibilityIdentifier("sync.freeAfter")
                let kept = sync.keptInStorage
                if !kept.isEmpty {
                    NavigationLink {
                        KeptInStorageView()
                    } label: {
                        LabeledContent("Kept in storage") { Text(kept.count, format: .number) }
                    }
                }
                if let plan = sync.engine.filePlan {
                    LabeledContent("Now") {
                        Text(Self.planText(plan))
                            .multilineTextAlignment(.trailing)
                    }
                    .accessibilityIdentifier("sync.plan")
                }
            }
        } header: {
            Text("Book files")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Where book files are kept so every device can open them.")
                if place == .none {
                    Text("Books stay on the devices you add them to. Other devices see them on the shelf and can ask a device that has them.")
                } else {
                    Text("Books you're reading or plan to read are never removed from storage. Nothing is deleted from your devices.")
                }
            }
        }
    }

    /// What the files rule does now (its dry run), in one line: "Upload 40 books (1.2 GB) · Free 120 after 7 days ·
    /// Keep 3 (only copy)".
    static func planText(_ plan: FilePlan) -> String {
        var parts: [String] = []
        let size = { (bytes: Int64) in bytes.formatted(.byteCount(style: .file)) }
        if plan.upload.books > 0 {
            parts.append(String(AttributedString(localized: "Upload ^[\(plan.upload.books) book](inflect: true) (\(size(plan.upload.bytes)))").characters))
        }
        if plan.free.books > 0 {
            // While this build only previews releases (the dry run), it says what it would free, not that it will.
            parts.append(plan.live ? String(localized: "Free \(plan.free.books) after 7 days")
                         : plan.dryRun ? String(localized: "Would free \(plan.free.books) (preview only)")
                                       : String(localized: "Free \(plan.free.books) once every device is updated"))
        }
        if plan.onlyCopy.books > 0 { parts.append(String(localized: "Keep \(plan.onlyCopy.books) (only copy)")) }
        return parts.isEmpty ? String(localized: "Everything is in place") : parts.joined(separator: " · ")
    }

    /// The SMB share, for the library or for the book files; both use the same share and folder.
    private func shareSection(forFiles: Bool) -> some View {
        @Bindable var settings = settings
        return Section {
            if !forFiles, sync.pendingLibrary != nil { pendingNote }
            #if os(macOS)
            TextField("Server address", text: $settings.smbAddress, prompt: Text(verbatim: "smb://nas.local/books"))
                .textContentType(.URL)
                .autocorrectionDisabled()
                .onSubmit { Task { await connect() } }
            if !settings.smbAddress.isEmpty, case .failure(let problem) = SyncCenter.checkSMB(settings.smbAddress) {
                Text(sync.describe(problem)).foregroundStyle(.red).font(.callout)
            }
            HStack {
                Button("Connect") { Task { await connect() } }
                    .disabled(sync.connecting || settings.smbAddress.isEmpty)
                Spacer()
                if sync.connecting { ProgressView().controlSize(.small) }
            }
            #endif
            if settings.smbFolderName.isEmpty {
                Button("Choose a folder on the server…", systemImage: "folder.badge.plus") { Task { await chooseOnServer() } }
                    .disabled(sync.connecting)
            } else {
                LabeledContent {
                    Button("Change…") { Task { await chooseOnServer() } }
                        .disabled(sync.connecting)
                } label: {
                    Text(forFiles ? "Book files" : "Library")
                    Text("Folder “\(settings.smbFolderName)”")
                }
                if forFiles {
                    if let problem = sync.filesProblem { Text(problem).foregroundStyle(.red).font(.callout) }
                } else if sync.pendingLibrary == nil {
                    statusRow(String(localized: "Last sync"))
                }
            }
            if let pickProblem { Text(pickProblem).foregroundStyle(.red) }
        } header: {
            Text(forFiles ? "SMB share for book files" : "SMB file sharing")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Uses the system's own SMB client (SMB 3, encrypted when the server allows). On iPhone and iPad, add the server in the Files app first: Browse, More, Connect to Server.")
                Text("Works with Synology, QNAP, TrueNAS, macOS and Windows file sharing.")
            }
        }
    }

    /// The WebDAV server, for the library or for the book files; both use the same server and folder.
    private func serverSection(forFiles: Bool) -> some View {
        @Bindable var settings = settings
        return Section {
            if !forFiles, sync.pendingLibrary != nil { pendingNote }
            TextField("Address", text: $settings.webDAVAddress, prompt: Text(verbatim: "https://cloud.example.com/remote.php/dav/files/me"))
                .textContentType(.URL)
                .autocorrectionDisabled()
            #if os(iOS) || os(visionOS)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
            #endif
            TextField("Folder", text: $settings.webDAVFolder, prompt: Text(verbatim: "JustRead"))
                .autocorrectionDisabled()
            #if os(iOS) || os(visionOS)
                .textInputAutocapitalization(.never)
            #endif
            TextField("User name", text: $settings.webDAVUser)
                .textContentType(.username)
                .autocorrectionDisabled()
            #if os(iOS) || os(visionOS)
                .textInputAutocapitalization(.never)
            #endif
            HStack {
                // The stored password stays in the Keychain: the field says it is there and takes a new one.
                SecureField("Password", text: $password, prompt: passwordSaved ? Text("Saved in Keychain") : nil)
                    .textContentType(.password)
                    .onChange(of: password) { _, value in
                        if storedBeforeTyping == nil { storedBeforeTyping = .some(KeyStore.get(SyncCenter.passwordAccount)) }
                        guard !value.isEmpty else {
                            // Typed and deleted again: the password stored before stays as it was.
                            KeyStore.set(storedBeforeTyping ?? nil, for: SyncCenter.passwordAccount, trimming: false)
                            passwordSaved = Self.passwordStored
                            return
                        }
                        if KeyStore.set(value, for: SyncCenter.passwordAccount, trimming: false) { passwordSaved = true }
                    }
                    .accessibilityIdentifier("sync.password")
                if passwordSaved, password.isEmpty, KeyStore.has(SyncCenter.passwordAccount) {
                    Button("Remove", role: .destructive) {
                        KeyStore.remove(SyncCenter.passwordAccount)
                        storedBeforeTyping = nil
                        passwordSaved = Self.passwordStored
                    }
                    .buttonStyle(.borderless)
                    .fixedSize()
                    .accessibilityLabel(String(localized: "Remove saved password"))
                }
            }
            HStack {
                Button("Test connection") { Task { await test() } }
                    .disabled(testing || SyncCenter.address(settings.webDAVAddress) == nil)
                Spacer()
                if testing {
                    ProgressView().controlSize(.small)
                } else if let testResult {
                    Label(testResult.text, systemImage: testResult.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(testResult.ok ? Color.green : Color.red)
                        .font(.callout)
                        .multilineTextAlignment(.trailing)
                }
            }
            if forFiles {
                if let problem = sync.filesProblem { Text(problem).foregroundStyle(.red).font(.callout) }
            } else if sync.pendingLibrary == nil {
                statusRow(String(localized: "Last sync"))
            }
        } header: {
            Text(forFiles ? "WebDAV server for book files" : "WebDAV server")
        } footer: {
            // Says whether a password is saved, so an empty field does not leave it open.
            Text(!passwordSaved
                 ? "Works with Nextcloud, Synology and other WebDAV servers. No password is saved yet: type it above and it is kept in the Keychain."
                 : "Works with Nextcloud, Synology and other WebDAV servers. Your password is saved in the Keychain.")
        }
        .onChange(of: settings.webDAVAddress) { testResult = nil }
        .onChange(of: settings.webDAVFolder) { testResult = nil }
        .onChange(of: settings.webDAVUser) { testResult = nil }
    }

    /// This device: which downloaded books stay here, when this device sends its place, and the
    /// parts an earlier build was told not to sync from here.
    private func thisDeviceSection(on: Bool) -> some View {
        @Bindable var settings = settings
        let frees = on && settings.filesPlace != .devices
        return Section {
            if frees {
                Picker("Downloaded books", selection: Binding(get: { settings.keepFiles == .all ? 0 : settings.keepDays }, set: { days in
                    if days == 0 {
                        settings.keepFiles = .all
                    } else {
                        settings.keepDays = days
                        settings.keepFiles = .recent
                    }
                })) {
                    Text("Keep all").tag(0)
                    ForEach(AppSettings.keepDayChoices, id: \.self) { days in
                        Text("Free if not opened in ^[\(days) day](inflect: true)").tag(days)
                    }
                }
                .accessibilityIdentifier("sync.keepHere")
            }
            // Any place that keeps book files for the other devices: the books being read come down ahead.
            if on, settings.filesPlaceNow != .none {
                Toggle(isOn: $settings.prefetchOnWiFi) {
                    Text("Download books on Wi-Fi")
                    Text("Reading and To read books are downloaded ahead, so they open at once.")
                }
                .accessibilityIdentifier("sync.prefetch")
                // Turned off: a download ahead already going stops after the book it is on.
                .onChange(of: settings.prefetchOnWiFi) { _, on in if !on { sync.stopPrefetch() } }
            }
            if on {
                Picker("Send my place after a pause of", selection: $settings.placePause) {
                    ForEach(ReadingStops.idleChoices, id: \.self) { seconds in
                        Text(Duration.seconds(seconds), format: .units(allowed: [.minutes, .seconds], width: .wide)).tag(seconds)
                    }
                }
                .disabled(!settings.syncPositions)
                Picker("While listening, send my place every", selection: $settings.voicePlacePause) {
                    ForEach(ReadingStops.idleChoices, id: \.self) { seconds in
                        Text(Duration.seconds(seconds), format: .units(allowed: [.minutes, .seconds], width: .wide)).tag(seconds)
                    }
                }
                .disabled(!settings.syncPositions)
                let off = settings.notSynced
                if !off.isEmpty {
                    // The "What to sync" switches of earlier builds are gone; a part turned off there stays off here
                    // until the reader turns it on.
                    LabeledContent {
                        Button("Sync All") {
                            settings.syncEverything()
                            sync.syncNow()
                        }
                    } label: {
                        Text("Not synced from this device")
                        Text(off.formatted(.list(type: .and)))
                    }
                }
            }
        } header: {
            Text("This device")
        } footer: {
            if !frees {
                EmptyView()
            } else if settings.keepFiles == .all {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Every book file that reaches this device stays here. A book added on another device is downloaded when you open it.")
                    if let free = sync.freeable {
                        Text("Freeing space for books not opened in \(settings.keepDays) days would free \(Self.booksAndBytes(free)).")
                    }
                }
            } else if !sync.freesSpaceSafely {
                // A copy in iCloud Drive can be deleted there by hand.
                Text("With book files in iCloud Drive or a folder you can open, every file here stays for now: a copy there can be deleted by hand.")
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Only books with a confirmed copy in storage are freed. Books added on this device and books stored nowhere else always stay.")
                    if let free = sync.freeable {
                        Text("Can be freed now: \(Self.booksAndBytes(free)).")
                    }
                }
            }
        }
    }

    /// "3 books, 120 MB".
    static func booksAndBytes(_ item: FilePlan.Item) -> String {
        String(AttributedString(localized: "^[\(item.books) book](inflect: true), \(item.bytes.formatted(.byteCount(style: .file)))").characters)
    }

    /// "Continue from another device": when reading on another device makes its place one this device offers.
    /// Reading time and pages read up front, the rest under Advanced. One value for the library.
    private var continueSection: some View {
        let rule = settings.continueRule
        return Section {
            ChoiceStepper("Reading time", value: rule.readingTime, choices: [30, 45, 60, 90, 120, 180, 240, 300],
                          text: Self.duration, set: change { $0.readingTime = $1 })
            ChoiceStepper("Pages read", value: rule.advance, choices: [0.5, 1, 1.5, 2, 3, 4, 5],
                          text: Self.number, set: change { $0.advance = $1 })
            DisclosureGroup("Advanced") {
                ChoiceStepper("Pause between sessions", value: rule.sessionGap,
                              choices: [2, 5, 10, 15, 20, 30, 45, 60, 90, 120].map { Double($0 * 60) },
                              text: Self.duration, set: change { $0.sessionGap = $1 })
                ChoiceStepper("Time on a page", value: rule.pageDwell, choices: [0, 1, 2, 3, 4, 5, 6, 8, 10, 12, 15],
                              text: Self.duration, set: change { $0.pageDwell = $1 })
                ChoiceStepper("Least distance in pages", value: rule.distance, choices: [0.5, 1, 2, 3, 5, 10],
                              text: Self.number, set: change { $0.distance = $1 })
                ChoiceStepper("Going back", value: rule.backward, choices: [1, 2, 3, 4, 5, 6, 8, 10],
                              text: { "\(Self.number($0))×" }, set: change { $0.backward = $1 })
                ChoiceStepper("Sleep timer margin", value: rule.sleepMargin,
                              choices: [0, 1, 2, 3, 5, 10, 15, 20, 30].map { Double($0 * 60) },
                              text: Self.duration, set: change { $0.sleepMargin = $1 })
            }
        } header: {
            Text("Continue from Another Device")
        } footer: {
            Text("A place read on another device is offered here only after real reading there: this long and this far.")
        }
        .disabled(!settings.syncPositions)
    }

    /// Changes one threshold, stamped now so it reaches the other devices and wins over older changes.
    private func change(_ edit: @escaping (inout ContinueRule, Double) -> Void) -> (Double) -> Void {
        { value in
            var rule = settings.continueRule
            edit(&rule, value)
            guard !rule.sameRule(as: settings.continueRule) else { return }
            rule.since = Date.now.timeIntervalSince1970
            settings.continueRule = rule
        }
    }

    static func duration(_ seconds: Double) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.minutes, .seconds], width: .abbreviated))
    }

    static func number(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...1)))
    }

    /// This device's own name, the name the other devices show it by.
    private var thisDeviceRow: some View {
        @Bindable var settings = settings
        let system = sync.deviceName.system
        return LabeledContent {
            TextField("This device", text: Binding(get: { nameDraft ?? settings.deviceName }, set: { nameDraft = $0 }),
                      prompt: Text(verbatim: system))
                .multilineTextAlignment(.trailing)
                .focused($naming)
                .onSubmit(commitName)
                .accessibilityIdentifier("settings.deviceName")
        } label: {
            Label("This device", systemImage: SyncCenter.kindImage(sync.engine.deviceInfo.kind))
        }
        .onChange(of: naming) { _, focused in if !focused { commitName() } }
        .onDisappear(perform: commitName)
    }

    /// The name typed is kept (trimmed, at most `DeviceInfo.nameLimit` characters); empty brings the system's back.
    private func commitName() {
        guard let draft = nameDraft else { return }
        nameDraft = nil
        let kept = DeviceInfo.normalized(draft) ?? ""
        if kept != settings.deviceName { settings.deviceName = kept }
    }

    /// Devices and moving: this device, named here, with the books only it holds; the other devices
    /// of the library, each with its app version, the books only it holds, and "Forget" for one retired for good.
    private func devicesSection(on: Bool) -> some View {
        return Section {
            if on { thisDeviceRow }
            if on, let origin = sync.engine.copiedFrom { copiedRow(origin) }
            if let only = sync.onlyOnThisDevice {
                if only.books > 0, on {
                    NavigationLink {
                        OnlyOnDeviceView(title: String(localized: "Only on this device"), ids: sync.engine.onlyHereBooks, kind: .here)
                    } label: {
                        LabeledContent("Only on this device") { Text(Self.booksAndBytes(only)) }
                    }
                    .accessibilityIdentifier("sync.onlyHere")
                } else {
                    LabeledContent("Only on this device") {
                        Text(only.books == 0 ? String(localized: "No books") : Self.booksAndBytes(only))
                    }
                    .accessibilityIdentifier("sync.onlyHere")
                }
            }
            if on {
                ForEach(sync.peers, id: \.device) { peer in
                    let there = sync.engine.onlyThereBooks[peer.device] ?? []
                    HStack {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(peer.name.isEmpty ? SyncCenter.kindName(peer.kind) : peer.name)
                                Text(peerLine(peer))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: SyncCenter.kindImage(peer.kind))
                        }
                        Spacer()
                        if !there.isEmpty {
                            NavigationLink {
                                OnlyOnDeviceView(title: String(localized: "Only on \(Self.name(of: peer))"), ids: there, kind: .there)
                            } label: {
                                Text("Books")
                            }
                            .fixedSize()
                            .accessibilityLabel(String(localized: "Books only on \(Self.name(of: peer))"))
                        }
                        Button("Forget", role: .destructive) { forgetting = peer }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(String(localized: "Forget \(peer.name.isEmpty ? SyncCenter.kindName(peer.kind) : peer.name)"))
                            // An alert, not a dialog: on iPad a dialog is a popover that shows no Cancel, and a tap outside it was the
                            // only way out.
                            .alert(String(localized: "Forget \(peer.name.isEmpty ? SyncCenter.kindName(peer.kind) : peer.name)?"),
                                   isPresented: Binding(get: { forgetting?.device == peer.device }, set: { if !$0 { forgetting = nil } })) {
                                let there = sync.engine.onlyThereBooks[peer.device] ?? []
                                if !there.isEmpty {
                                    Button("Get Its Books First") {
                                        forgetting = nil
                                        Task { try? await sync.getAll(there) }
                                    }
                                }
                                Button("Forget Device", role: .destructive) {
                                    forgetting = nil
                                    Task { await sync.forget(peer) }
                                }
                                // Said, not only a tap outside: the device stays.
                                Button("Cancel", role: .cancel) { forgetting = nil }
                            } message: {
                                let there = sync.engine.onlyThereBooks[peer.device]?.count ?? 0
                                if there > 0 {
                                    Text(verbatim: [String(AttributedString(localized: "Only there: ^[\(there) book](inflect: true)").characters) + ".",
                                                    String(localized: "After you forget it, no other copy of them is known."),
                                                    String(localized: "Its place in each book and its list of downloaded books stop counting. Nothing on that device is deleted.")]
                                        .joined(separator: " "))
                                } else {
                                    Text("Its place in each book and its list of downloaded books stop counting. Nothing on that device is deleted.")
                                }
                            }
                    }
                }
            }
            // Apple TV has no AirDrop or Files to send the library file through.
            #if !os(tvOS)
            ExportLibraryRow()
            #endif
        } header: {
            Text("Devices and moving")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if on { Text("Your other devices show this device by the name you give it here. Leave it empty for the system's name.") }
                Text("Books only on this device are not in storage yet: keep them in storage, or choose All books, so another device can open them.")
                Text("Without iCloud or a server, export the library to one file and open it on the new device.")
                if on, !sync.peers.isEmpty {
                    Text("Forget a device you no longer use, so it no longer keeps old copies and places around. If it syncs again, it comes back.")
                }
            }
        }
    }

    /// A peer's name, or its kind when it has none.
    static func name(of peer: SyncPeer) -> String {
        peer.name.isEmpty ? SyncCenter.kindName(peer.kind) : peer.name
    }

    /// This device was found to be a copy of another: keep that device, or forget it.
    private func copiedRow(_ origin: CopiedDevice) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Copied from “\(origin.name)”")
                    Text("This device was set up from a backup or another device. Is that device still in use?")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "doc.on.doc")
            }
            HStack {
                Button("Still in Use") { sync.keepCopiedOrigin() }
                Button("Forget It", role: .destructive) { forgettingOrigin = true }
                    .alert(String(localized: "Forget the device this one was copied from?"), isPresented: $forgettingOrigin) {
                        Button("Forget Device", role: .destructive) { Task { await sync.forgetCopiedOrigin() } }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Do this when that device was erased or given away. Nothing is deleted on any device.")
                    }
            }
            .buttonStyle(.bordered)
        }
        .accessibilityIdentifier("sync.copiedFrom")
    }

    /// "Seen 2 hours ago · 1.4 (52) · Only there: 3 books".
    private func peerLine(_ peer: SyncPeer) -> String {
        var parts = [String(localized: "Seen \(peer.lastSeen.formatted(.relative(presentation: .named)))")]
        if !peer.app.isEmpty { parts.append(peer.app) }
        if let count = sync.engine.onlyThere[peer.device], count > 0 {
            parts.append(String(AttributedString(localized: "Only there: ^[\(count) book](inflect: true)").characters))
        }
        return parts.joined(separator: " · ")
    }

    /// Links: the folders this device watches and how it opens files from other apps, both kept on
    /// this device.
    private var linksSection: some View {
        Section {
            NavigationLink {
                LibrarySettings()
            } label: {
                LabeledContent {
                    Text(watched.folders.count, format: .number)
                } label: {
                    Label("Watched folders", systemImage: "folder.badge.gearshape")
                }
            }
            NavigationLink {
                Form { OpenFromOtherAppsSection() }
                    .formStyle(.grouped)
                    .navigationTitle("Opening files from other apps")
            } label: {
                Label("Opening files from other apps", systemImage: "arrow.up.forward.app")
            }
        } header: {
            Text("Links")
        } footer: {
            Text("Kept on each device.")
        }
    }

    /// The status line and the Sync button, the same one as on the shelf.
    private var nowSection: some View {
        Section {
            HStack {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(sync.status(now: context.date))
                            .foregroundStyle(sync.hasProblem ? Color.red : Color.primary)
                        if let line = SyncStatusPanel.resultText(sync.lastResult) {
                            line.font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength: 0)
                #if os(macOS)
                // The Mac fills a tinted glass button with the accent; there it takes the app's filled look, with
                // a symbol that reads on the fill.
                SyncButton(takesShortcut: false, filled: true)
                    .primaryActionStyle()
                #else
                SyncButton(takesShortcut: false)
                    .buttonStyle(.glass)
                #endif
            }
            // Its own row, as wide as the list.
            if sync.engine.syncing {
                ProgressView(value: sync.engine.progress)
            }
        }
    }

    /// Says that the SMB share or WebDAV server being set up isn't used yet, and what puts it in use.
    private var pendingNote: some View {
        let off = settings.librarySync == .off
        let text = sync.pendingLibrary == .webDAV
            ? (off ? String(localized: "Not in use yet: sync stays off until “Test connection” succeeds.")
                   : String(localized: "Not in use yet: the library keeps syncing as before until “Test connection” succeeds."))
            : (off ? String(localized: "Not in use yet: sync stays off until a folder on the server is chosen and opens.")
                   : String(localized: "Not in use yet: the library keeps syncing as before until a folder on the server is chosen and opens."))
        return Label(text, systemImage: "exclamationmark.circle")
            .foregroundStyle(.orange)
            .font(.callout)
    }

    /// The state of the sync, kept fresh while the pane is open.
    private func statusRow(_ title: String) -> some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            LabeledContent(title) {
                Text(sync.status(now: context.date))
                    .foregroundStyle(sync.hasProblem ? Color.red : Color.secondary)
                    .multilineTextAlignment(.trailing)
            }
        }
    }

    // MARK: Features

    /// True when the library can be kept in step this way: on in Features, or in use now.
    private func offers(_ library: LibrarySync) -> Bool {
        let features = Features.shared
        let on = switch library {
        case .iCloud: features.isOn(.iCloudFolder) || features.isOn(.cloudKit)
        case .smb: features.isOn(.smb)
        case .webDAV: features.isOn(.webDAV)
        case .off: true
        }
        return on || settings.librarySync == library || sync.pendingLibrary == library
    }

    /// True when book files can be kept this way: on in Features, or kept there now.
    private func offersFiles(_ place: BookFiles) -> Bool {
        let features = Features.shared
        let on = switch place {
        case .smb: features.isOn(.smb)
        case .webDAV: features.isOn(.webDAV)
        case .library, .devices: true
        }
        return on || settings.bookFiles == place
    }

    // MARK: Actions

    private func pick(for purpose: SyncCenter.PickedFor) {
        pickingFor = purpose
        pickProblem = nil
        picking = true
    }

    /// Opens the picker on the share: on the Mac it connects to the typed address first and opens there.
    private func chooseOnServer() async {
        pickDirectory = nil
        #if os(macOS)
        if !settings.smbAddress.isEmpty {
            if case .failure = SyncCenter.checkSMB(settings.smbAddress) { return }
            pickDirectory = await sync.connectServer()
        }
        #endif
        pick(for: .smb)
    }

    #if os(macOS)
    /// "Connect": mounts the share; with no folder chosen yet, the picker opens on it.
    private func connect() async {
        guard case .success = SyncCenter.checkSMB(settings.smbAddress) else { return }
        let mounted = await sync.connectServer()
        // While the share is only being set up, the sync's own status doesn't tell of it.
        if mounted == nil, sync.pendingLibrary != nil { pickProblem = String(localized: "The server isn't connected.") }
        if let mounted, settings.smbFolderName.isEmpty {
            pickDirectory = mounted
            pick(for: .smb)
        }
    }
    #endif

    private func choose(_ url: URL, makingSubfolder: Bool) {
        foreign = nil
        do {
            try sync.choose(url, makingSubfolder: makingSubfolder, for: pickingFor)
            pickProblem = nil
        } catch {
            pickProblem = String(localized: "This folder can't be used for syncing: \(error.localizedDescription)")
        }
    }

    /// Whether a WebDAV password is stored (the stand's own counts), told without reading it.
    private static var passwordStored: Bool {
        StandMode.webDAV?.password.isEmpty == false || KeyStore.has(SyncCenter.passwordAccount)
    }

    /// The password a test uses: the one typed now, else the stored one, read only for the connection.
    private var passwordForTest: String {
        password.isEmpty ? StandMode.webDAV?.password ?? KeyStore.get(SyncCenter.passwordAccount) ?? "" : password
    }

    private func test() async {
        testing = true
        defer { testing = false }
        let password = passwordForTest
        do {
            let count = try await sync.testConnection(address: settings.webDAVAddress, folder: settings.webDAVFolder,
                                                      user: settings.webDAVUser, password: password)
            let folder = SyncCenter.webDAVFolder(settings.webDAVFolder)
            testResult = (true, count == 1 ? String(localized: "Connected, 1 book found in /\(folder)")
                                           : String(localized: "Connected, \(count) books found in /\(folder)"))
            // A folder with another library's book files, or a library of the older format, is asked about first.
            let contents = await sync.inspectWebDAV(address: settings.webDAVAddress, folder: settings.webDAVFolder,
                                                    user: settings.webDAVUser, password: password)
            let reached = { [sync] in
                // A library waiting for this server moves there now.
                sync.libraryReached(.webDAV)
                sync.syncNow()
            }
            if let warning = warning(for: contents, use: reached, chooseAnother: {
                testResult = (false, String(localized: "Change the folder above, then test again."))
            }) {
                pickedWarning = warning
            } else {
                reached()
            }
        } catch {
            testResult = (false, sync.describe(error))
        }
    }
}

/// Settings › Sync › Book files › Kept in storage: the books pinned in storage for every device, each with
/// "Stop Keeping". The pins themselves are set on the book card and in the shelf's Select bar ("Keep in Storage").
struct KeptInStorageView: View {
    @Environment(SyncCenter.self) private var sync

    var body: some View {
        let books = sync.keptInStorage.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        Form {
            Section {
                ForEach(books) { book in
                    LabeledContent {
                        Button("Stop Keeping") { sync.stopKeeping([book.id]) }
                            .buttonStyle(.borderless)
                    } label: {
                        Text(book.title)
                        if !book.author.isEmpty { Text(book.author) }
                    }
                }
            } footer: {
                Text("Pinned books stay in storage for all devices.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Kept in storage")
    }
}

/// A setting stepped through a list of choices, its value said beside the label.
private struct ChoiceStepper: View {
    let title: LocalizedStringKey
    let value: Double
    let choices: [Double]
    let text: (Double) -> String
    let set: (Double) -> Void

    init(_ title: LocalizedStringKey, value: Double, choices: [Double], text: @escaping (Double) -> String,
         set: @escaping (Double) -> Void) {
        self.title = title
        self.value = value
        self.choices = choices
        self.text = text
        self.set = set
    }

    /// The choice nearest the value (a value synced from elsewhere may lie between them).
    private var index: Int {
        choices.indices.min { abs(choices[$0] - value) < abs(choices[$1] - value) } ?? 0
    }

    var body: some View {
        Stepper {
            LabeledContent(title) { Text(verbatim: text(value)).monospacedDigit() }
        } onIncrement: {
            set(choices[min(index + 1, choices.count - 1)])
        } onDecrement: {
            set(choices[max(index - 1, 0)])
        }
    }
}
