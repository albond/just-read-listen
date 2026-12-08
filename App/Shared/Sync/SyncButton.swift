import Library
import SwiftUI

/// The one Sync button: the same glass bar button on every device, on the shelf's bar
/// (the side rail on a shut foldable) and at the top of Settings › Sync. A press syncs, checks the watched folders and
/// tells honestly what is still on its way; ⌘R does the same on an iPad with a keyboard (the Mac's Sync menu has it).
/// A long press, or a secondary click on the Mac, opens the status panel: the library, covers, files, folders and
/// the other devices, which of them changed what and when.
struct SyncButton: View {
    @Environment(SyncCenter.self) private var sync
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Opens Settings › Sync from the panel; nil where Settings opens by itself (`SettingsLink` on the Mac) or is
    /// already open.
    var openSettings: (() -> Void)?
    /// Whether ⌘R presses this button: the shelf's, not the one inside Settings.
    var takesShortcut = true
    /// Whether the button is drawn filled with the accent (Settings › Sync on the Mac): the symbol then takes the
    /// colour that reads on the fill, not the accent's own, which would vanish into it.
    var filled = false
    @State private var showsStatus = false
    /// The checkmark shown for two seconds after a run that went through.
    @State private var justDone = false
    /// When a long press opened the panel: the tap its release brings does not sync.
    @State private var heldAt = Date.distantPast

    var body: some View {
        Button(action: press) { label }
            .help(SyncStatusPanel.resultLine(sync.lastResult) ?? String(localized: "Sync"))
            .accessibilityLabel(Text("Sync"))
            .accessibilityValue(Text(lastSynced))
            .accessibilityAction(named: Text("Sync Status")) { showsStatus = true }
            .accessibilityIdentifier("sync.button")
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.5).onEnded { _ in
                heldAt = .now
                showsStatus = true
            })
            #if os(macOS)
            // A secondary click: the panel, as a long press opens it elsewhere.
            .contextMenu { Button("Sync Status", systemImage: "info.circle") { showsStatus = true } }
            #elseif !os(tvOS)
            .modifier(SyncShortcut(on: takesShortcut))
            #endif
            .popover(isPresented: $showsStatus) {
                SyncStatusPanel(openSettings: openSettings.map { open in { showsStatus = false; open() } }, showsLegend: takesShortcut)
                    .panelSurface()
            }
            // The panel closed: the next tap is a press again.
            .onChange(of: showsStatus) { _, shown in if !shown { heldAt = .distantPast } }
    }

    /// Spins while a press waits for the run, up to the cap; past it the run goes on and the result says so.
    private var running: Bool { sync.buttonRun.isSpinning }

    /// Files going up or coming down now, counted on the button while it runs.
    private var moving: Int { sync.engine.uploadingBooks.count + sync.downloads.count }

    @ViewBuilder
    private var label: some View {
        if filled { symbol } else { symbol.barTint() }
    }

    private var symbol: some View {
        Image(systemName: justDone ? "checkmark" : "arrow.triangle.2.circlepath")
            .contentTransition(.symbolEffect(.replace))
            .symbolEffect(.rotate, options: .repeating, isActive: running && !reduceMotion)
            .symbolEffect(.pulse, options: .repeating, isActive: running && reduceMotion)
            .overlay(alignment: .topTrailing) { badge }
            #if os(tvOS)
            // At the size of the other symbols of Apple TV's bar (`TVBarSymbol`).
            .font(.title3.weight(.semibold))
            #endif
    }

    /// A problem: an exclamation mark, never colour alone. While files move: how many.
    @ViewBuilder
    private var badge: some View {
        if sync.lastResult?.mark == .problem, !running {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.caption2)
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, .red)
                .offset(x: 6, y: -6)
                .accessibilityHidden(true)
        } else if running, moving > 0 {
            Text(moving, format: .number)
                .font(.caption2.monospacedDigit().weight(.semibold))
                .padding(.horizontal, 3)
                .background(.tint, in: Capsule())
                .foregroundStyle(.white)
                .offset(x: 8, y: -6)
                .accessibilityHidden(true)
        }
    }

    /// "Last synced 2 minutes ago", for VoiceOver.
    private var lastSynced: String {
        guard let last = sync.engine.lastSync else { return String(localized: "Not synced yet") }
        return String(localized: "Last synced \(last.formatted(.relative(presentation: .named)))")
    }

    private func press() {
        // The release of the long press that opened the panel (swallowed within 3 s, as on the shelf).
        guard Date.now.timeIntervalSince(heldAt) > 3 else { return }
        Task {
            let result = await sync.runButton()
            guard result.mark == .done else { return }
            withAnimation(reduceMotion ? nil : .default) { justDone = true }
            try? await Task.sleep(for: .seconds(2))
            withAnimation(reduceMotion ? nil : .default) { justDone = false }
        }
    }
}

#if os(iOS) || os(visionOS)
/// ⌘R on an iPad with a keyboard, for the shelf's button only.
private struct SyncShortcut: ViewModifier {
    var on: Bool

    func body(content: Content) -> some View {
        if on { content.keyboardShortcut("r", modifiers: .command) } else { content }
    }
}
#endif

/// The status panel of the Sync button, in the look of every panel (`PanelPage`): grouped sections on glass, from
/// what this device knows now.
struct SyncStatusPanel: View {
    @Environment(SyncCenter.self) private var sync
    @Environment(WatchedFolders.self) private var watched
    @Environment(LibraryStore.self) private var store
    var openSettings: (() -> Void)?
    /// "Cover Signs": on the shelf's panel, whose window shows the legend.
    var showsLegend = true
    @State private var goingUp: Int?
    @State private var changes: [DeviceChange] = []

    var body: some View {
        PanelPage("Sync Status") {
            if let line = Self.resultText(sync.lastResult) {
                Label { line } icon: { Image(systemName: Self.symbol(sync.lastResult?.mark ?? .done)) }
                    .font(.subheadline)
            }
            if sync.isOn || SyncCenter.disabledLocally {
                section("Library") { libraryRows }
                if sync.isOn {
                    if let report = sync.engine.lastReport, report.coversNamed > 0 {
                        section("Covers") {
                            LabeledContent("Covers", value: String(localized: "\(report.coversHere) of \(report.coversNamed)"))
                        }
                    }
                    section("Files") { fileRows }
                }
            }
            if !watched.folders.isEmpty { section("Folders") { folderRows } }
            if sync.isOn { section("Devices") { deviceRows } }
            HStack {
                if showsLegend { Button("Cover Signs", systemImage: "info.circle") { sync.showsCoverSigns = true } }
                Spacer()
                settingsButton
            }
            .font(.subheadline)
        }
        .task(id: sync.syncCount) {
            goingUp = await sync.stillGoingUp()?.count
            changes = await sync.engine.deviceChanges()
        }
    }

    private func section(_ title: LocalizedStringKey, @ViewBuilder _ rows: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            rows()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var libraryRows: some View {
        if SyncCenter.disabledLocally {
            Text("Sync is disabled in this build").foregroundStyle(.secondary)
        } else {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                Text(sync.status(now: context.date))
                    .foregroundStyle(sync.hasProblem ? Color.red : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if sync.engine.changesDuringSync {
                Text("Changes waiting to be sent").foregroundStyle(.secondary)
            }
            #if os(macOS)
            if sync.serverNotConnected {
                Button("Connect") { Task { await sync.connectServer() } }
            }
            #endif
        }
    }

    @ViewBuilder
    private var fileRows: some View {
        if let goingUp, goingUp > 0 {
            Label(String(localized: "Books still uploading: \(goingUp)"), systemImage: "arrow.up.circle")
        } else if goingUp != nil {
            Label("Every book you added is in the storage", systemImage: "checkmark.circle")
        }
        if sync.engine.awaitingUpload > 0 {
            Label(String(localized: "Waiting for the provider to upload: \(sync.engine.awaitingUpload)"), systemImage: "clock")
        }
        if sync.engine.uploadError == .full {
            Label("The storage is full: files wait until there is room", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.red)
        }
        if !sync.downloads.isEmpty {
            Label(String(localized: "Downloading: \(sync.downloads.count)"), systemImage: "arrow.down.circle")
        }
        // Books this device let go of whose copy the storage lost since.
        if let missing = sync.evictedMissingLine {
            Label(missing, systemImage: "exclamationmark.icloud")
                .foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private var folderRows: some View {
        ForEach(watched.folders) { folder in
            VStack(alignment: .leading, spacing: 2) {
                Label(folder.name, systemImage: "folder")
                if let problem = folder.problem {
                    Text(problem).font(.footnote).foregroundStyle(.red)
                    #if os(macOS)
                    if folder.server != nil {
                        Button("Connect") {
                            Task {
                                if await watched.connect(folder.id) { await sync.runButton() }
                            }
                        }
                        .font(.footnote)
                    }
                    #endif
                } else if let checked = folder.lastChecked {
                    Text(String(localized: "Checked \(checked.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)))"))
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    Text("Not checked yet").font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        if let imported = sync.lastResult?.imported, imported > 0 {
            Text(String(localized: "New from folders: \(imported)")).font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var deviceRows: some View {
        if sync.peers.isEmpty {
            Text("No other devices yet").foregroundStyle(.secondary)
        }
        ForEach(sync.peers, id: \.device) { peer in
            let name = peer.name.isEmpty ? SyncCenter.kindName(peer.kind) : peer.name
            VStack(alignment: .leading, spacing: 2) {
                Label(name, systemImage: SyncCenter.kindImage(peer.kind))
                let theirs = changes.filter { $0.device == peer.device }
                if theirs.isEmpty {
                    Text(String(localized: "Seen \(peer.lastSeen.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)))"))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(theirs) { change in
                    Text(describe(change) + " · " + change.at.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)))
                        .font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder
    private var settingsButton: some View {
        #if os(macOS)
        SettingsLink { Label("Sync Settings", systemImage: "gear") }
        #else
        if let openSettings {
            Button("Sync Settings", systemImage: "gear", action: openSettings)
        }
        #endif
    }

    /// One change of another device in plain words.
    private func describe(_ change: DeviceChange) -> String {
        let title = change.book.flatMap { store.book($0)?.title } ?? String(localized: "a book")
        return switch change.what {
        case .place: String(localized: "Read on in “\(title)”")
        case .status: String(localized: "Changed the status of “\(title)”")
        case .added: String(localized: "Added “\(title)”")
        case .removed: String(localized: "Removed “\(title)”")
        case .cover: String(localized: "Changed the cover of “\(title)”")
        case .details: String(localized: "Edited “\(title)”")
        case .note: String(localized: "Changed a note in “\(title)”")
        case .settings: String(localized: "Changed the settings")
        case .files: String(localized: "Changed a book's files")
        case .uploaded: String(localized: "Uploaded a book file")
        }
    }

    static func symbol(_ mark: SyncResult.Mark) -> String {
        switch mark {
        case .done: "checkmark.circle"
        case .moving: "arrow.up.circle"
        case .problem: "exclamationmark.circle"
        }
    }

    /// The result line of a run: "Synced · New from folders: 3 · Covers fetched: 2", "Synced · Books still
    /// uploading: 1". Nil before the first press.
    static func resultLine(_ result: SyncResult?) -> String? {
        resultParts(result).map { $0.map(\.text).joined(separator: " · ") }
    }

    /// The same line with what went wrong in red (the problem, a full storage, folders out of reach), so it is not
    /// read past as one more piece of news.
    static func resultText(_ result: SyncResult?) -> Text? {
        guard let parts = resultParts(result) else { return nil }
        var line = AttributedString()
        for (index, part) in parts.enumerated() {
            if index > 0 { line += AttributedString(" · ") }
            var piece = AttributedString(part.text)
            if part.wrong { piece.foregroundColor = .red }
            line += piece
        }
        return Text(line)
    }

    /// The pieces of the result line, each marked when it says something went wrong. Nil before the first press.
    private static func resultParts(_ result: SyncResult?) -> [(text: String, wrong: Bool)]? {
        guard let result else { return nil }
        var parts: [(text: String, wrong: Bool)] = []
        if SyncCenter.disabledLocally {
            parts.append((String(localized: "Sync is disabled in this build"), false))
        } else if !result.syncs {
            parts.append((String(localized: "Folders checked"), false))
        } else if let problem = result.problem {
            parts.append((problem, true))
        } else {
            parts.append((result.finished ? String(localized: "Synced") : String(localized: "Still syncing…"), false))
        }
        if result.imported > 0 { parts.append((String(localized: "New from folders: \(result.imported)"), false)) }
        if result.coversFetched > 0 { parts.append((String(localized: "Covers fetched: \(result.coversFetched)"), false)) }
        if result.stillGoingUp > 0 { parts.append((String(localized: "Books still uploading: \(result.stillGoingUp)"), false)) }
        if result.storageFull { parts.append((String(localized: "The storage is full: files wait until there is room"), true)) }
        if result.foldersUnreachable > 0 {
            parts.append((String(localized: "Folders not reachable: \(result.foldersUnreachable)"), true))
        }
        return parts
    }
}
