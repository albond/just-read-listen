import Foundation
import Synchronization

// Format 2 on WebDAV: ETags and conditional GET, PUT with If-None-Match for immutable files, MOVE for atomic
// replacement when the server has it, and Range for downloads that go on.

/// What a WebDAV backend learned about its server, shared across instances targeting the same base URL.
final class WebDAVProbe: Sendable {
    private static let cache = Mutex<[String: WebDAVProbe]>([:])

    /// Whether MOVE works; nil until the first replacing write or move tried it.
    let move = Mutex<Bool?>(nil)

    static func shared(for base: URL) -> WebDAVProbe {
        let key = normalizedKey(for: base)
        return cache.withLock { entries in
            if let existing = entries[key] { return existing }
            let created = WebDAVProbe()
            entries[key] = created
            return created
        }
    }

    static func normalizedKey(for base: URL) -> String {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: true) else {
            return base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        components.query = nil
        components.fragment = nil
        var path = components.percentEncodedPath
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        components.percentEncodedPath = path
        return components.string ?? base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
    }
}

extension WebDAVBackend {
    /// A server: nothing the user browses as their own files (BrowseSafe).
    public var browseSafe: Bool { true }

    public var caps: BackendCaps {
        var caps: BackendCaps = [.etags, .range, .createOnly]
        if probe.move.withLock({ $0 }) == true { caps.formUnion([.move, .atomicReplace]) }
        return caps
    }

    public func stat(_ path: String) async throws -> RemoteItem? {
        let (data, response) = try await send(propfind(url(path), depth: 0))
        if response.statusCode == 404 || response.statusCode == 410 { return nil }
        try check(response, path)
        guard let entry = try Self.parseMultistatus(data).first else { return nil }
        let name = path.split(separator: "/").last.map(String.init) ?? ""
        return RemoteItem(name: name, size: entry.size ?? 0, modified: entry.modified, tag: entry.tag, isFolder: entry.isFolder)
    }

    /// A GET with If-None-Match; a 304 costs one small answer.
    public func read(_ path: String, ifNot tag: String?) async throws -> ReadResult {
        var request = request(url(path), method: "GET")
        if let tag { request.setValue("\"\(tag)\"", forHTTPHeaderField: "If-None-Match") }
        let (data, response) = try await send(request)
        switch response.statusCode {
        case 304: return .unchanged
        case 404, 410: return .missing
        default:
            try check(response, path)
            return .data(data, tag: Self.etag(response))
        }
    }

    /// The ETag of an answer without quotes or the weak marker, as listings give it.
    static func etag(_ response: HTTPURLResponse) -> String? {
        guard var tag = response.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespaces) else { return nil }
        if tag.hasPrefix("W/") { tag.removeFirst(2) }
        tag = tag.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        return tag.isEmpty ? nil : tag
    }

    @discardableResult
    public func write(_ data: Data, to path: String, mode: WriteMode) async throws -> Bool {
        switch mode {
        case .createOnly:
            let response = try await put(data, to: path, headers: ["If-None-Match": "*"])
            // 412: it is there already. Some servers answer 405 for a PUT they refuse over an existing file.
            if response.statusCode == 412 || response.statusCode == 405 { return false }
            try check(response, path)
            return true
        case .replace:
            if !staging.isEmpty, probe.move.withLock({ $0 }) != false, try await replaceByMove(data, path) { return true }
            let response = try await put(data, to: path, headers: [:])
            try check(response, path)
            return true
        }
    }

    /// PUT to the staging folder, then MOVE in place. False when staging or MOVE is unsupported or forbidden, after
    /// which writes go straight to their place.
    private func replaceByMove(_ data: Data, _ path: String) async throws -> Bool {
        let temporary = staging + "/" + UUID().uuidString.lowercased()
        func makeStagingPut() -> URLRequest {
            var request = request(url(temporary), method: "PUT")
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            return request
        }
        var putResponse = try await upload(makeStagingPut(), from: .data(data))
        if putResponse.statusCode == 409 || putResponse.statusCode == 404 {
            do {
                try await ensureFolder(Self.split(temporary).folder)
            } catch SyncError.unauthorized, SyncError.notFound, SyncError.other {
                return false
            }
            putResponse = try await upload(makeStagingPut(), from: .data(data))
        }
        switch putResponse.statusCode {
        case 200...299:
            break
        case 405, 501:
            probe.move.withLock { $0 = false }
            return false
        case 403, 404, 409:
            return false
        default:
            try check(putResponse, temporary)
        }
        var response = try await sendMove(temporary, to: path)
        if Self.missingFolder(response) {
            try await ensureFolder(Self.split(path).folder)
            response = try await sendMove(temporary, to: path)
        }
        switch response.statusCode {
        case 200...299:
            probe.move.withLock { $0 = true }
            return true
        case 405, 501:
            probe.move.withLock { $0 = false }
            try? await remove(temporary)
            return false
        case 400, 403, 502:
            try? await remove(temporary)
            return false
        default:
            try? await remove(temporary)
            try check(response, path)
            return false
        }
    }

    /// Sends MOVE (creating destination folders if missing) and records whether the server supports MOVE.
    /// Returns false when the server answers 405/501 so callers can fall back cleanly.
    func tryMove(_ from: String, to: String) async throws -> Bool {
        var response = try await sendMove(from, to: to)
        if Self.missingFolder(response) {
            try await ensureFolder(Self.split(to).folder)
            response = try await sendMove(from, to: to)
        }
        switch response.statusCode {
        case 200...299:
            probe.move.withLock { $0 = true }
            return true
        case 405, 501:
            probe.move.withLock { $0 = false }
            return false
        default:
            try check(response, to)
            return false
        }
    }

    public func move(_ from: String, to: String) async throws {
        if try await tryMove(from, to: to) { return }
        let data = try await read(from)
        try await write(data, to: to)
        try await remove(from)
    }

    /// Asks only for the bytes after `offset` and appends them; a server that sends the whole file anyway
    /// replaces what was there.
    public func download(_ path: String, to local: URL, from offset: Int64, progress: (@Sendable (Double) -> Void)?) async throws {
        let fm = FileManager.default
        guard offset > 0, fm.fileExists(atPath: local.path) else { return try await download(path, to: local, progress: progress) }
        var request = request(url(path), method: "GET")
        request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        let ranged = request
        let (temporary, response) = try await retryingSpurious(ranged) { () async throws -> (URL, HTTPURLResponse) in
            let temporary: URL, answer: URLResponse
            do { (temporary, answer) = try await session.download(for: ranged, delegate: delegate(progress: progress)) } catch {
                throw Self.map(error)
            }
            guard let http = answer as? HTTPURLResponse else {
                try? fm.removeItem(at: temporary)
                throw SyncError.other("The server gave an answer that is not HTTP.")
            }
            if http.statusCode == 424 { try? fm.removeItem(at: temporary) }
            return (temporary, http)
        }
        defer { try? fm.removeItem(at: temporary) }
        switch response.statusCode {
        case 206:
            switch Self.contentRangeRelation(response, requestedOffset: offset) {
            case .matches(let start):
                try Self.appendFile(from: temporary, to: local, truncateTo: start)
            case .fromStart:
                try? fm.removeItem(at: local)
                try fm.moveItem(at: temporary, to: local)
            case .unusable:
                return try await download(path, to: local, progress: progress)
            }
        case 416:
            break // Nothing after the offset: the file is complete.
        default:
            try check(response, path)
            try? fm.removeItem(at: local)
            try fm.moveItem(at: temporary, to: local)
        }
        progress?(1)
    }

    private enum ContentRangeRelation {
        case matches(Int64)
        case fromStart
        case unusable
    }

    private static func contentRangeRelation(_ response: HTTPURLResponse, requestedOffset: Int64) -> ContentRangeRelation {
        guard let raw = response.value(forHTTPHeaderField: "Content-Range")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return .matches(requestedOffset)
        }
        guard let start = parseContentRangeStart(raw) else { return .unusable }
        if start == 0 { return .fromStart }
        if start > 0 && start <= requestedOffset { return .matches(start) }
        return .unusable
    }

    static func parseContentRangeStart(_ header: String) -> Int64? {
        let parts = header.split(whereSeparator: \.isWhitespace)
        guard parts.count >= 2, parts[0].lowercased() == "bytes" else { return nil }
        guard let dash = parts[1].firstIndex(of: "-") else { return nil }
        return Int64(parts[1][..<dash])
    }

    private static func appendFile(from source: URL, to destination: URL, truncateTo offset: Int64) throws {
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        let writer = try FileHandle(forWritingTo: destination)
        defer { try? writer.close() }
        try writer.truncate(atOffset: UInt64(offset))
        try writer.seekToEnd()
        while let chunk = try reader.read(upToCount: 1 << 20), !chunk.isEmpty {
            try writer.write(contentsOf: chunk)
        }
    }

    /// A GET of one range; a server that ignores Range sends the whole file, which is cut here.
    public func read(_ path: String, offset: Int64, length: Int) async throws -> Data {
        guard length > 0 else { return Data() }
        let clampedOffset = max(0, offset)
        var request = request(url(path), method: "GET")
        request.setValue("bytes=\(clampedOffset)-\(clampedOffset + Int64(length) - 1)", forHTTPHeaderField: "Range")
        let (data, response) = try await send(request)
        switch response.statusCode {
        case 206:
            if let raw = response.value(forHTTPHeaderField: "Content-Range"),
               let start = Self.parseContentRangeStart(raw),
               start == 0, clampedOffset > 0 {
                let sliceStart = Int(min(clampedOffset, Int64(data.count)))
                return data.subdata(in: sliceStart..<min(data.count, sliceStart + length))
            }
            return data
        case 416: return Data()
        default:
            try check(response, path)
            let start = Int(min(clampedOffset, Int64(data.count)))
            return data.subdata(in: start..<min(data.count, start + length))
        }
    }

    /// A PUT that makes the folders above once when the server says they are missing.
    private func put(_ data: Data, to path: String, headers: [String: String]) async throws -> HTTPURLResponse {
        func make() -> URLRequest {
            var request = request(url(path), method: "PUT")
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            return request
        }
        var response = try await upload(make(), from: .data(data))
        if response.statusCode == 409 {
            try await ensureFolder(Self.split(path).folder)
            response = try await upload(make(), from: .data(data))
        }
        return response
    }

    /// Whether a MOVE failed for a missing folder at the destination: 409, or 500 from Apache mod_dav on a Synology
    /// NAS. The folders are made and the MOVE is sent once more.
    static func missingFolder(_ response: HTTPURLResponse) -> Bool {
        response.statusCode == 409 || response.statusCode == 500
    }

    private func sendMove(_ from: String, to: String) async throws -> HTTPURLResponse {
        var request = request(url(from), method: "MOVE")
        request.setValue(url(to).absoluteString, forHTTPHeaderField: "Destination")
        request.setValue("T", forHTTPHeaderField: "Overwrite")
        return try await send(request).1
    }
}
