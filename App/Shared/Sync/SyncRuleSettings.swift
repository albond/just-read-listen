import Foundation
import Library
import ReaderCore
import SwiftUI

// The files rule as Settings › Sync shows it: the place, which books and the days, read from the
// settings of earlier builds until first changed, and written back to them for the nearest meaning, so an earlier
// build on this device keeps working (read both, write old).

/// How the settings of earlier builds map to the files rule, and what that changes, said once.
enum SyncMigration {
    /// The rule the earlier settings meant: files with the library or on a server kept every book for good; files
    /// on the devices with "Books I'm reading are always in iCloud" kept the current books, freed after the chosen
    /// days (7 becomes 30: the shortest choice now).
    static func rule(bookFiles: BookFiles, currentInLibrary: Bool, storedDays: Int) -> (which: FileRule.Which, freeAfter: Int) {
        FileRule.earlier(filesOnDevices: bookFiles == .devices, keptCurrent: currentInLibrary, storedDays: storedDays)
    }

    /// What the move changes for this device, as note codes (`text(_:)`); empty when nothing it did changes.
    static func note(bookFiles: BookFiles, currentInLibrary: Bool, storedDays: Int, storedStatuses: Set<ReadingStatus>, off: Bool) -> [String] {
        var out: [String] = []
        let current = bookFiles == .devices && currentInLibrary
        if current, storedDays == 7 { out.append("days") }
        if current, storedDays > 0 { out.append("reading") }
        if current, storedStatuses != SyncEngine.currentStatuses { out.append("statuses") }
        if off { out.append("off") }
        return out
    }

    /// One code of the note in plain words.
    static func text(_ code: String) -> String? {
        switch code {
        case "days": String(localized: "Books now leave storage after 30 days without reading, not 7.")
        case "reading": String(localized: "Books you're reading or plan to read now stay in storage, however long ago you read them.")
        case "statuses": String(localized: "Storage now keeps Current books (Reading, To read, Paused and kept ones) or All books.")
        case "off": String(localized: "What you turned off in “What to sync” stays off on this device. Turn it on in Settings, Sync.")
        default: nil
        }
    }
}

extension AppSettings {
    /// The place of the book files, as Settings › Sync › Book files shows it.
    var filesPlaceNow: FileRule.Place {
        switch filesPlace {
        case .library: return .library
        case .smb: return .smb
        case .webDAV: return .webdav
        case .devices:
            if let choice = filesPlaceChoice, choice == .none || choice == .library { return choice }
            // Earlier builds kept the books being read with a server library always, in iCloud when asked.
            return currentInLibrary || librarySync != .iCloud ? .library : .none
        }
    }

    /// The files rule this device is set up with.
    var fileRule: FileRule { FileRule(place: filesPlaceNow, which: filesWhich, freeAfter: filesFreeAfter) }

    /// Book files → a place. With the library, "All books" keeps every file there as before, and "Current books"
    /// keeps the books being read there while the files stay on the devices; the earlier settings say the same.
    func setFilesPlace(_ place: FileRule.Place) {
        filesPlaceChoice = place
        switch place {
        case .none:
            bookFiles = .devices
            currentInLibrary = false
        case .library:
            bookFiles = filesWhich == .all ? .library : .devices
            currentInLibrary = true
        case .smb:
            bookFiles = .smb
        case .webdav:
            bookFiles = .webDAV
        }
    }

    func setFilesWhich(_ which: FileRule.Which) {
        filesWhich = which
        if filesPlaceNow == .library { setFilesPlace(.library) }
    }

    /// The days, and for earlier builds the nearest of their choices that frees no sooner (365 is "any time" there).
    func setFilesFreeAfter(_ days: Int) {
        filesFreeAfter = FileRule(place: .library, which: .all, freeAfter: days).freeAfter
        storedDays = Self.storedDayChoices.contains(filesFreeAfter) ? filesFreeAfter : 0
    }

    /// The parts of the library this device was told not to sync by the "What to sync" switches of earlier builds,
    /// named; empty when it syncs everything, as every device now does.
    var notSynced: [String] {
        var out: [String] = []
        if !syncPositions { out.append(String(localized: "Reading positions and bookmarks")) }
        if !syncStatuses { out.append(String(localized: "Statuses and shelf filters")) }
        if !syncSettings { out.append(String(localized: "Settings and reader toolbar")) }
        if !syncVoices { out.append(String(localized: "Voice presets")) }
        return out
    }

    /// Syncs everything from now on.
    func syncEverything() {
        syncPositions = true
        syncStatuses = true
        syncSettings = true
        syncVoices = true
    }

    /// The note of what the move to the new Sync settings changed, in plain words; nil once read.
    var syncNoteText: String? {
        let lines = syncNote.compactMap(SyncMigration.text)
        return lines.isEmpty ? nil : lines.joined(separator: "\n\n")
    }
}

/// The one-time note of what the move to the new Sync settings changed on this device, shown once on
/// the shelf; OK puts it away for good.
struct SyncSettingsNote: ViewModifier {
    @Environment(AppSettings.self) private var settings

    func body(content: Content) -> some View {
        content.alert("Sync settings changed", isPresented: Binding(get: { settings.syncNoteText != nil }, set: { if !$0 { settings.syncNote = [] } })) {
            Button("OK") { settings.syncNote = [] }
        } message: {
            Text(settings.syncNoteText ?? "")
        }
    }
}

/// The file-rule question: another device keeping its book files in the same storage chose another rule than this
/// device's own. Asked once on the shelf: its rule from now on here, or this device's for every device. Until
/// answered, each goes on by its own and neither is written over the other.
struct RuleQuestionAlert: ViewModifier {
    @Environment(SyncCenter.self) private var sync: SyncCenter?

    func body(content: Content) -> some View {
        let question = sync?.ruleQuestion
        let device = question?.device ?? String(localized: "Another device")
        content.alert("Which rule for book files?", isPresented: Binding(get: { question != nil }, set: { _ in })) {
            Button("Use the Rule from \(device)") { sync?.answerRuleQuestion(takeTheirs: true) }
            Button("Use This Device's Rule") { sync?.answerRuleQuestion(takeTheirs: false) }
        } message: {
            if let question {
                Text("\(device) keeps book files in the same storage: \(Self.summary(question.theirs)). This device: \(Self.summary(question.mine)). The rule you choose is used on every device.")
            }
        }
    }

    /// A rule in a few words: "Current books, freed after 30 days".
    static func summary(_ rule: FileRule) -> String {
        let which = rule.which == .all ? String(localized: "All books") : String(localized: "Current books")
        guard rule.freeAfter > 0 else { return String(localized: "\(which), never freed") }
        return String(AttributedString(localized: "\(which), freed after ^[\(rule.freeAfter) day](inflect: true)").characters)
    }
}
