import FolderImport
import Library
import Observation
import ReaderCore
import ReaderLayout
import SwiftUI

/// "Import from a folder…": looks at what a picked folder or file holds, asks before anything changes, then imports.
@MainActor
@Observable
final class FolderImportModel {
    enum Phase {
        case idle
        case looking
        case confirming(FolderFindings)
        case importing
    }

    var phase: Phase = .idle
    /// The line under the button: what the last import did, or why it could not.
    var result: String?
    /// Take the folder's reading settings too.
    var useSettings = false
    /// The picked folder, kept open while it is looked at and imported.
    @ObservationIgnored private var opened: URL?
    /// A library archive unpacked to be imported, removed when done.
    @ObservationIgnored private var unpacked: URL?
    /// The archive itself as it came: a copy in the app's Inbox (AirDrop, "Open in") goes once its import is verified.
    @ObservationIgnored private var archive: URL?

    var busy: Bool {
        switch phase {
        case .looking, .importing: true
        default: false
        }
    }

    var findings: FolderFindings? {
        if case .confirming(let findings) = phase { return findings }
        return nil
    }

    func pick(_ url: URL, store: LibraryStore) async {
        close()
        opened = url.startAccessingSecurityScopedResource() ? url : nil
        result = nil
        useSettings = false
        phase = .looking
        do {
            var folder = url
            if LibraryArchive.isArchive(url) {
                folder = try await LibraryArchive.unpack(url)
                unpacked = folder
                archive = url
            }
            let findings = try await FolderImport.inspect(folder, library: store)
            if findings.kind == .unknown {
                phase = .idle
                result = String(localized: "Nothing to import here. The folder should be a copy of the app's sync folder.")
                close()
            } else {
                phase = .confirming(findings)
            }
        } catch let error as LibraryArchive.ArchiveError {
            phase = .idle
            result = error.localizedDescription
            close()
        } catch {
            phase = .idle
            result = String(localized: "The folder can't be read: \(error.localizedDescription)")
            close()
        }
    }

    func cancel() {
        phase = .idle
        close()
    }

    func run(store: LibraryStore, stats: ReadingStats?, sync: SyncCenter?) async {
        guard let findings else { return }
        phase = .importing
        let options = sync?.folderImportOptions(takeSettings: useSettings) ?? FolderImportOptions()
        do {
            let report = try await FolderImport.run(findings, into: store, stats: stats, options: options)
            result = Self.line(report, findings: findings)
            if let unpacked {
                // Every book file of the archive, checked where it landed; one a book here lacks is put in place.
                let checked = try await LibraryArchive.check(unpacked, into: store) { url in await sync?.fill(from: url) }
                result = Self.line(report, checked: checked)
                // Imported and every book file checked here: a received copy of the archive is not needed any more.
                if let archive { await LibraryArchive.removeReceived(archive, checked: checked, from: store) }
            }
        } catch {
            result = String(localized: "The import stopped: \(error.localizedDescription)")
        }
        phase = .idle
        close()
    }

    private func close() {
        opened?.stopAccessingSecurityScopedResource()
        opened = nil
        if let unpacked { LibraryArchive.discard(unpacked) }
        unpacked = nil
        archive = nil
    }

    /// What an archive import did: the books, and the book files expected, checked and missing.
    static func line(_ report: FolderImportReport, checked: LibraryArchive.Checked) -> String {
        let books = String(AttributedString(localized: "Imported ^[\(report.books) book](inflect: true) from the archive.").characters)
        let files = checked.missing == 0
            ? String(localized: "All \(checked.expected) book files checked.")
            : String(localized: "Book files checked: \(checked.verified) of \(checked.expected). Missing: \(checked.missing).")
        return books + " " + files
    }

    static func line(_ report: FolderImportReport, findings: FolderFindings) -> String {
        if report.books == 0 && report.statisticsDays == 0 && !report.settingsApplied {
            return String(localized: "Nothing new to import from the folder.")
        }
        // Only an attributed string applies "inflect"; a plain String(localized:) shows the markup as it is.
        return String(AttributedString(localized: "Imported ^[\(report.books) book](inflect: true) from the folder.").characters)
    }
}

/// The findings of a folder, before anything is imported.
struct FolderImportSheet: View {
    @Bindable var model: FolderImportModel
    let findings: FolderFindings
    let importAction: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(summary)
                    if findings.statisticsDays > 0 {
                        Text("Reading time for ^[\(findings.statisticsDays) day](inflect: true).")
                    }
                    if findings.matched < findings.books {
                        Text("Books not in your library are added.")
                            .foregroundStyle(.secondary)
                    }
                }
                if findings.settings > 0 {
                    Section {
                        Toggle("Use the reading settings too", isOn: $model.useSettings)
                    }
                }
            }
            .formStyle(.grouped)
            .sheetTitle("Import from a Folder")
            #if os(iOS) || os(visionOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { model.cancel() }.sheetBarButton()
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import", action: importAction)
                        .sheetBarButton(confirms: true)
                }
            }
        }
        #if os(macOS)
        // A Mac sheet takes the size of its content: the least it can be. Elsewhere the system sizes the sheet.
        .frame(minWidth: 360, minHeight: 260)
        #endif
    }

    private var summary: String {
        let notes = findings.bookmarks + findings.highlights
        return String(AttributedString(localized: "Found ^[\(findings.books) book](inflect: true), ^[\(findings.places) place](inflect: true), ^[\(notes) note](inflect: true). \(findings.matched) of the books are in your library.").characters)
    }
}
