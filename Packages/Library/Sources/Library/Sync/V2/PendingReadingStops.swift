import Foundation

/// The latest confirmed stop per book, kept locally until its position reaches the replica journal.
struct PendingReadingStops {
    /// Its file in the state folder. Alone there it is no state of an account: a stop kept after the account's state
    /// was put aside does not block that state's return.
    static let fileName = "voice-stops.json"
    let folder: URL
    private var url: URL { folder.appendingPathComponent(Self.fileName) }

    func load() throws -> [UUID: RealReading] {
        let bytes: Data
        do { bytes = try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [:] }
        guard let object = try JSONValue(parsing: bytes).object else { throw CocoaError(.fileReadCorruptFile) }
        var result: [UUID: RealReading] = [:]
        for (key, value) in object {
            guard let id = UUID(uuidString: key), let reading = RealReading(json: value) else { throw CocoaError(.fileReadCorruptFile) }
            result[id] = reading
        }
        return result
    }

    func keep(_ reading: RealReading, for book: UUID) {
        guard var stops = try? load() else { return }
        stops[book] = reading
        write(stops)
    }

    func recorded(_ recorded: [UUID: RealReading]) {
        guard !recorded.isEmpty else { return }
        guard var stops = try? load() else { return }
        let matched = recorded.filter { stops[$0.key] == $0.value }
        guard !matched.isEmpty else { return }
        for id in matched.keys { stops[id] = nil }
        write(stops)
    }

    private func write(_ stops: [UUID: RealReading]) {
        if stops.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let values = Dictionary(uniqueKeysWithValues: stops.map { ($0.key.uuidString, $0.value.json) })
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONValue.object(values).canonicalData.write(to: url, options: .atomic)
        } catch {
            NSLog("Could not persist a listening stop: %@", error.localizedDescription)
        }
    }
}
