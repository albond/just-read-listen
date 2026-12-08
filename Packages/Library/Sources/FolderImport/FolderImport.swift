import Foundation
import Library

/// What a picked folder or file is.
public enum FolderKind: Sendable, Equatable {
    /// This app's sync folder, or a copy of one.
    case ours
    case unknown
}

/// What `FolderImport.inspect` found, for the confirmation before anything is changed.
public struct FolderFindings: Sendable {
    public var url: URL
    public var kind: FolderKind
    /// Books the folder names.
    public var books = 0
    /// Of those, books in this library.
    public var matched = 0
    public var places = 0
    public var bookmarks = 0
    public var highlights = 0
    /// Highlights with a note of their own.
    public var notes = 0
    public var statisticsDays = 0
    /// How many settings were found.
    public var settings = 0
    /// Books the folder names that are not in the library, by name.
    public var missing: [String] = []

    public init(url: URL, kind: FolderKind) {
        self.url = url
        self.kind = kind
    }
}

/// What `FolderImport.run` did.
public struct FolderImportReport: Sendable, Equatable {
    /// Books that took a place, a bookmark or a highlight.
    public var books = 0
    /// Books added to the library.
    public var added = 0
    public var places = 0
    public var bookmarks = 0
    public var highlights = 0
    public var statisticsDays = 0
    public var settingsApplied = false

    public init() {}
}

/// How `FolderImport.run` goes about it.
public struct FolderImportOptions: Sendable {
    /// Take the folder's settings too, through `settingsApplier`.
    public var settings: Bool
    /// This device's synced settings as they are now, and what takes the folder's.
    public var settingsProvider: (@MainActor @Sendable () -> Data?)?
    public var settingsApplier: (@MainActor @Sendable (Data) -> Void)?
    /// Copy the files of books added from the folder when the folder keeps them.
    public var fetchFiles: Bool

    public init(settings: Bool = false, settingsProvider: (@MainActor @Sendable () -> Data?)? = nil,
                settingsApplier: (@MainActor @Sendable (Data) -> Void)? = nil, fetchFiles: Bool = true) {
        self.settings = settings
        self.settingsProvider = settingsProvider
        self.settingsApplier = settingsApplier
        self.fetchFiles = fetchFiles
    }
}

/// "Import from a folder": takes in a copy of this app's sync folder.
@MainActor
public enum FolderImport {
    /// Tells what `url` is, without reading it all.
    public nonisolated static func kind(of url: URL) -> FolderKind {
        OwnFolder.isOwn(url) ? .ours : .unknown
    }

    /// Looks at what the folder holds and how much of it fits the library. Nothing is changed.
    public static func inspect(_ url: URL, library store: LibraryStore) async throws -> FolderFindings {
        let kind = await Task.detached { Self.kind(of: url) }.value
        var findings = FolderFindings(url: url, kind: kind)
        switch kind {
        case .unknown:
            return findings
        case .ours:
            let summary = try await OwnFolder.peek(url, library: store)
            findings.books = summary.books
            findings.matched = summary.matched
            findings.places = summary.places
            findings.bookmarks = summary.bookmarks
            findings.highlights = summary.highlights
            findings.notes = summary.notes
            findings.statisticsDays = summary.statisticsDays
            findings.settings = summary.settings
            findings.missing = summary.missing
        }
        return findings
    }

    /// Imports what `inspect` found, merged by the sync's own rules.
    public static func run(_ findings: FolderFindings, into store: LibraryStore, stats: ReadingStats?,
                           options: FolderImportOptions = FolderImportOptions()) async throws -> FolderImportReport {
        var report = FolderImportReport()
        switch findings.kind {
        case .unknown:
            return report
        case .ours:
            let merged = try await OwnFolder.merge(findings.url, into: store, stats: stats,
                                                   settingsProvider: options.settings ? options.settingsProvider : nil,
                                                   settingsApplier: options.settings ? options.settingsApplier : nil,
                                                   fetchFiles: options.fetchFiles)
            report.added = merged.added
            report.books = merged.changed + merged.added
            report.statisticsDays = merged.statisticsDays
            report.settingsApplied = merged.settings
            return report
        }
    }
}
