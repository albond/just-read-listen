import CryptoKit
import Foundation
import ReaderCore

/// The page settings kept for each series, as the synced settings carry them.
public enum SeriesPageSettings {
    /// One series' settings.
    public struct Entry: Codable, Equatable, Sendable {
        public var name: String
        public var settings: PageSettings

        public init(name: String, settings: PageSettings) {
            self.name = name
            self.settings = settings
        }
    }

    /// The names under `pages` that hold a series' newer fields begin with this.
    public static let keyPrefix = "sv-"

    /// The name under `pages` of a series' newer fields: short and without dots whatever the series is called.
    public static func key(_ name: String) -> String {
        keyPrefix + SHA256.hash(data: Data(name.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// The newer fields of each series that chose one, by their name under `pages`. Empty when none did, so a library
    /// without them keeps its bytes.
    public static func newer(_ series: [String: PageSettings]) -> [String: [Entry]] {
        var out: [String: [Entry]] = [:]
        for (name, settings) in series where !settings.newerBuildFields.isEmpty {
            out[key(name)] = [Entry(name: name, settings: settings.newerBuildFields)]
        }
        return out
    }

    /// The list as `pages.series` carries it: only the fields build 5ed301a0 knows.
    public static func forOlderBuilds(_ series: [String: PageSettings]) -> [String: PageSettings] {
        series.mapValues(\.olderBuildFields)
    }

    /// The list from both. The series are those `older` holds: one build 5ed301a0 took out is gone, whatever newer
    /// fields are left of it. A series whose `older` settings carry a newer field was written whole by a build that
    /// kept every field in `pages.series`, and is taken as it is; else the fields build 5ed301a0 knows come from
    /// `older` and the others from `newer`.
    public static func taken(older: [String: PageSettings], newer: [String: [Entry]]) -> [String: PageSettings] {
        guard !newer.isEmpty else { return older }
        var extra: [String: PageSettings] = [:]
        for (key, entries) in newer {
            for entry in entries where Self.key(entry.name) == key { extra[entry.name] = entry.settings.newerBuildFields }
        }
        var out = older
        for (name, theirs) in older where !theirs.carriesNewerFields {
            guard let fields = extra[name] else { continue }
            var merged = fields
            merged.direction = theirs.direction
            merged.fit = theirs.fit
            merged.spread = theirs.spread
            merged.coverAlone = theirs.coverAlone
            merged.cropMargins = theirs.cropMargins
            out[name] = merged
        }
        return out
    }
}

extension PageSettings {
    /// Whether any field build 5ed301a0 does not know is set (it knows direction, fit, spread, coverAlone and
    /// cropMargins).
    var carriesNewerFields: Bool { !newerBuildFields.isEmpty }

    /// Only the fields build 5ed301a0 knows.
    var olderBuildFields: PageSettings {
        PageSettings(direction: direction, fit: fit, spread: spread, coverAlone: coverAlone, cropMargins: cropMargins)
    }

    /// Only the fields build 5ed301a0 does not know.
    var newerBuildFields: PageSettings {
        var newer = self
        newer.direction = nil
        newer.fit = nil
        newer.spread = nil
        newer.coverAlone = nil
        newer.cropMargins = nil
        return newer
    }
}
