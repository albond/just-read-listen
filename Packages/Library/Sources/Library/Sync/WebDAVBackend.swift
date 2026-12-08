import Foundation
import Synchronization

/// A sync folder on a WebDAV server (Nextcloud, ownCloud, a NAS, Apache mod_dav).
/// `base` is the server's WebDAV address, such as https://cloud.example.com/remote.php/dav/files/name;
/// `folder` is the library's folder under it ("Books/Library"), made on the first sync if missing.
/// Every request carries Basic auth; a server that asks for Digest gets the same name and password.
public struct WebDAVBackend: SyncBackend {
    public let base: URL
    public let folder: String
    public let user: String
    private let password: String
    let session: URLSession
    /// What was learned about the server: whether it moves files.
    let probe: WebDAVProbe
    /// Where a replacing write puts the new file before moving it in place; empty writes in place. The owner of
    /// the folder sweeps it.
    public var staging = "tmp/staging"

    public init(base: URL, folder: String, user: String, password: String, session: URLSession = .shared) {
        self.base = base
        self.folder = folder
        self.user = user
        self.password = password
        self.session = session
        self.probe = WebDAVProbe.shared(for: base)
    }

    // MARK: SyncBackend

    public var address: String? {
        let trimmed = folder.split(separator: "/").joined(separator: "/")
        return base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/" + trimmed
    }

    /// The server and the library's folder, such as "cloud.example.com/Books/Library".
    public var summary: String {
        let trimmed = folder.split(separator: "/").joined(separator: "/")
        let host = base.host() ?? base.absoluteString
        let port = base.port.map { ":\($0)" } ?? ""
        return trimmed.isEmpty ? host + port : host + port + "/" + trimmed
    }

    public func list(_ path: String) async throws -> [RemoteItem] {
        let target = url(path, isFolder: true)
        let (data, response) = try await send(propfind(target, depth: 1))
        if response.statusCode == 404 { return [] }
        try check(response, path)
        let own = Self.decodedPath(target)
        return try Self.parseMultistatus(data).compactMap { entry in
            let path = Self.decodedPath(entry.href, relativeTo: target)
            guard path != own, let name = path.split(separator: "/").last.map(String.init), !name.isEmpty else { return nil }
            return RemoteItem(name: name, size: entry.size ?? 0, modified: entry.modified, tag: entry.tag, isFolder: entry.isFolder)
        }.sorted { $0.name < $1.name }
    }

    public func read(_ path: String) async throws -> Data {
        let (data, response) = try await send(request(url(path), method: "GET"))
        try check(response, path)
        return data
    }

    public func write(_ data: Data, to path: String) async throws {
        try await withParents(of: path) {
            var request = request(url(path), method: "PUT")
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            return try await upload(request, from: .data(data))
        }
    }

    public func download(_ path: String, to local: URL, progress: (@Sendable (Double) -> Void)?) async throws {
        let delegate = Delegate(user: user, password: password, progress: progress)
        let get = request(url(path), method: "GET")
        let (temporary, response) = try await retryingSpurious(get) { () async throws -> (URL, HTTPURLResponse) in
            let temporary: URL, response: URLResponse
            do { (temporary, response) = try await session.download(for: get, delegate: delegate) } catch { throw Self.map(error) }
            guard let http = response as? HTTPURLResponse else {
                try? FileManager.default.removeItem(at: temporary)
                throw SyncError.other("The server gave an answer that is not HTTP.")
            }
            if http.statusCode == 424 { try? FileManager.default.removeItem(at: temporary) }
            return (temporary, http)
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        try check(response, path)
        let fm = FileManager.default
        try? fm.removeItem(at: local)
        try fm.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: temporary, to: local)
        progress?(1)
    }

    public func upload(_ local: URL, to path: String) async throws {
        try await withParents(of: path) {
            var request = request(url(path), method: "PUT")
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            return try await upload(request, from: .file(local))
        }
    }

    public func remove(_ path: String) async throws {
        // Files only: a DELETE of a folder takes everything in it, and an empty path is the library's folder. A
        // path whose last part is empty, "." or "..", or one the server says is a folder, names a folder.
        let last = path.split(separator: "/", omittingEmptySubsequences: false).last ?? ""
        guard path.contains(where: { $0 != "/" }), !["", ".", ".."].contains(last) else {
            throw SyncError.other("Refused to delete the folder \(path.isEmpty ? "of the library" : path) on the server.")
        }
        if try await stat(path)?.isFolder == true { throw SyncError.other("Refused to delete the folder \(path) on the server.") }
        let (_, response) = try await send(request(url(path), method: "DELETE"))
        if response.statusCode == 404 { return }
        try check(response, path)
    }

    public func ensureFolder(_ path: String) async throws {
        // The deepest folder is asked for first, as usually only it is missing; a folder above that is missing too
        // is made on the way back up. The base must exist already.
        let parts = components(path)
        guard !parts.isEmpty else { return }
        try await makeFolder(parts[...], path)
    }

    private func makeFolder(_ parts: ArraySlice<String>, _ path: String) async throws {
        let folder = address(parts, isFolder: true)
        var made = false
        while true {
            let (_, response) = try await send(request(folder, method: "MKCOL"))
            switch response.statusCode {
            case 200...299, 405: return // 405: the folder is there already.
            case 403 where try await send(propfind(folder, depth: 0)).1.statusCode == 207:
                return // Made a moment ago by another request: Apache mod_dav on a Synology NAS may answer 403.
            case 409 where parts.count > 1 && !made:
                try await makeFolder(parts.dropLast(), path)
                made = true
            case 409: throw SyncError.notFound(parts.count == 1 ? base.absoluteString : parts.dropLast().joined(separator: "/"))
            default: try check(response, path); return
            }
        }
    }

    /// Checks the address and the account, and returns how many book maps the folder holds
    /// (removal records included); 0 when the library's folder is not there yet.
    /// Makes nothing on the server.
    public func testConnection() async throws -> Int {
        let books = try await list("books")
        if books.isEmpty {
            // An empty answer may also mean the address is wrong: the base itself must be there.
            let (_, response) = try await send(propfind(url("", root: true, isFolder: true), depth: 0))
            if response.statusCode == 404 { throw SyncError.notFound(base.absoluteString) }
            try check(response, "")
        }
        return books.filter { !$0.isFolder && $0.name.hasSuffix(".json") }.count
    }

    // MARK: Addresses

    /// The non-empty parts of the library's folder and then of `path`.
    func components(_ path: String) -> [String] {
        (folder.split(separator: "/") + path.split(separator: "/")).map(String.init)
    }

    func url(_ path: String, root: Bool = false, isFolder: Bool = false) -> URL {
        address(root ? [] : components(path)[...], isFolder: isFolder)
    }

    /// The base followed by each part percent-encoded on its own, so any name (Cyrillic, spaces, "#") is safe.
    func address(_ parts: ArraySlice<String>, isFolder: Bool) -> URL {
        var text = base.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        for part in parts { text += "/" + (part.addingPercentEncoding(withAllowedCharacters: Self.unreserved) ?? part) }
        if isFolder { text += "/" }
        return URL(string: text) ?? base
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// The decoded path of an href (a full address or a path), without a trailing slash.
    static func decodedPath(_ href: String, relativeTo base: URL) -> String {
        let path = URL(string: href, relativeTo: base)?.path(percentEncoded: true) ?? href
        return clean(path.removingPercentEncoding ?? path)
    }

    static func decodedPath(_ url: URL) -> String {
        clean(url.path(percentEncoded: false))
    }

    private static func clean(_ path: String) -> String {
        var path = path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path.precomposedStringWithCanonicalMapping
    }

    // MARK: Requests

    func request(_ url: URL, method: String) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.httpMethod = method
        if !user.isEmpty {
            let token = Data("\(user):\(password)".utf8).base64EncodedString()
            request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    func propfind(_ url: URL, depth: Int) -> URLRequest {
        var request = request(url, method: "PROPFIND")
        request.setValue(String(depth), forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("""
            <?xml version="1.0" encoding="utf-8"?>
            <d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/><d:getcontentlength/><d:getlastmodified/><d:getetag/></d:prop></d:propfind>
            """.utf8)
        return request
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await retryingSpurious(request) {
            let data: Data, response: URLResponse
            do {
                (data, response) = try await session.data(for: request, delegate: Delegate(user: user, password: password, progress: nil))
            } catch { throw Self.map(error) }
            guard let http = response as? HTTPURLResponse else { throw SyncError.other("The server gave an answer that is not HTTP.") }
            return (data, http)
        }
    }

    /// Some servers (Apache mod_dav on a Synology NAS) answer the request that follows a PUT refused with 409 on the
    /// same connection with 424, without doing it. 424 means nothing for a request on one resource, so such a
    /// request is sent once more.
    func retryingSpurious<T>(_ request: URLRequest, _ attempt: () async throws -> (T, HTTPURLResponse)) async throws -> (T, HTTPURLResponse) {
        let answer = try await attempt()
        guard answer.1.statusCode == 424, Self.singleResource.contains(request.httpMethod ?? "GET") else { return answer }
        return try await attempt()
    }

    static let singleResource: Set<String> = ["GET", "HEAD", "PUT", "MKCOL", "PROPFIND", "DELETE"]

    enum Body { case data(Data), file(URL) }

    /// Answers the server's request for a password and reports progress, for one task.
    func delegate(progress: (@Sendable (Double) -> Void)?) -> Delegate {
        Delegate(user: user, password: password, progress: progress)
    }

    func upload(_ request: URLRequest, from body: Body) async throws -> HTTPURLResponse {
        try await retryingSpurious(request) {
            let delegate = Delegate(user: user, password: password, progress: nil)
            let response: URLResponse
            do {
                switch body {
                case .data(let data): (_, response) = try await session.upload(for: request, from: data, delegate: delegate)
                case .file(let url): (_, response) = try await session.upload(for: request, fromFile: url, delegate: delegate)
                }
            } catch { throw Self.map(error) }
            guard let http = response as? HTTPURLResponse else { throw SyncError.other("The server gave an answer that is not HTTP.") }
            return ((), http)
        }.1
    }

    /// Runs a PUT; when the server says the folder above is missing (409), makes it and tries once more.
    func withParents(of path: String, _ put: () async throws -> HTTPURLResponse) async throws {
        var response = try await put()
        if response.statusCode == 409 {
            try await ensureFolder(path.split(separator: "/").dropLast().joined(separator: "/"))
            response = try await put()
        }
        try check(response, path)
    }

    // MARK: Errors

    func check(_ response: HTTPURLResponse?, _ path: String) throws {
        guard let response else { throw SyncError.other("The server gave an answer that is not HTTP.") }
        if let error = Self.error(status: response.statusCode, path) { throw error }
    }

    static func error(status: Int, _ path: String) -> SyncError? {
        switch status {
        case 200...299: nil
        case 401, 403: .unauthorized
        case 404, 410: .notFound(path)
        case 409, 412, 423: .conflict
        case 507: .full
        case 502, 503, 504: .unreachable
        default: .other("The server answered \(status) (\(HTTPURLResponse.localizedString(forStatusCode: status))).")
        }
    }

    static func map(_ error: Error) -> Error {
        if error is SyncError || error is CancellationError { return error }
        guard let error = error as? URLError else { return SyncError.other(error.localizedDescription) }
        switch error.code {
        case .cancelled: return CancellationError()
        case .userAuthenticationRequired, .userCancelledAuthentication: return SyncError.unauthorized
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .timedOut, .networkConnectionLost, .dnsLookupFailed,
             .internationalRoamingOff, .dataNotAllowed, .callIsActive, .secureConnectionFailed, .cannotLoadFromNetwork:
            return SyncError.unreachable
        default: return SyncError.other(error.localizedDescription)
        }
    }

    // MARK: Multistatus

    struct Entry: Equatable {
        var href = ""
        var size: Int?
        var modified: Date?
        var tag: String?
        var isFolder = false
    }

    /// The responses of a PROPFIND answer. Only properties under a 200 propstat count; tags may use any prefix.
    static func parseMultistatus(_ data: Data) throws -> [Entry] {
        let reader = MultistatusReader()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = reader
        guard parser.parse() else {
            throw SyncError.other("The server's folder list could not be read: \(parser.parserError?.localizedDescription ?? "bad XML").")
        }
        return reader.entries
    }

    private struct HTTPDateParsers: @unchecked Sendable {
        let httpFormatters: [DateFormatter]
        let isoFormatter: ISO8601DateFormatter

        init() {
            let locale = Locale(identifier: "en_US_POSIX")
            let gmt = TimeZone(identifier: "GMT")
            httpFormatters = [
                "EEE, dd MMM yyyy HH:mm:ss zzz",
                "EEEE, dd-MMM-yy HH:mm:ss zzz",
                "EEE MMM d HH:mm:ss yyyy"
            ].map { format in
                let formatter = DateFormatter()
                formatter.locale = locale
                formatter.timeZone = gmt
                formatter.dateFormat = format
                return formatter
            }
            isoFormatter = ISO8601DateFormatter()
        }
    }

    private static let dateParsers = Mutex(HTTPDateParsers())

    /// "Sat, 28 Nov 2026 10:00:00 GMT", as WebDAV gives getlastmodified.
    static func httpDate(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return dateParsers.withLock { parsers in
            for formatter in parsers.httpFormatters {
                if let date = formatter.date(from: trimmed) { return date }
            }
            return parsers.isoFormatter.date(from: trimmed)
        }
    }
}

/// Collects the responses of a multistatus document.
private final class MultistatusReader: NSObject, XMLParserDelegate {
    var entries: [WebDAVBackend.Entry] = []
    private var entry = WebDAVBackend.Entry()
    private var found = WebDAVBackend.Entry()
    private var status = ""
    private var text = ""
    private var inPropstat = false

    private static func local(_ name: String) -> String { name.split(separator: ":").last.map(String.init)?.lowercased() ?? name }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String] = [:]) {
        text = ""
        switch Self.local(name) {
        case "response": entry = WebDAVBackend.Entry()
        case "propstat": inPropstat = true; found = WebDAVBackend.Entry(); status = ""
        case "collection" where inPropstat: found.isFolder = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch Self.local(name) {
        case "href" where !inPropstat: entry.href = value
        case "getcontentlength": found.size = Int(value)
        case "getlastmodified": found.modified = WebDAVBackend.httpDate(value)
        case "getetag":
            var tag = value
            if tag.hasPrefix("W/") { tag.removeFirst(2) }
            tag = tag.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            found.tag = tag.isEmpty ? nil : tag
        case "status" where inPropstat: status = value
        case "propstat":
            inPropstat = false
            // "HTTP/1.1 200 OK"; a 404 propstat lists what the server does not have.
            if status.split(separator: " ").dropFirst().first == "200" || status.isEmpty {
                entry.size = found.size ?? entry.size
                entry.modified = found.modified ?? entry.modified
                entry.tag = found.tag ?? entry.tag
                entry.isFolder = entry.isFolder || found.isFolder
            }
        case "response": if !entry.href.isEmpty { entries.append(entry) }
        default: break
        }
        text = ""
    }
}

/// Answers the server's request for a password (Basic or Digest) once, and reports download progress.
final class Delegate: NSObject, URLSessionTaskDelegate, Sendable {
    let user: String
    let password: String
    let progress: (@Sendable (Double) -> Void)?
    private let observation = Mutex<NSKeyValueObservation?>(nil)

    init(user: String, password: String, progress: (@Sendable (Double) -> Void)?) {
        self.user = user
        self.password = password
        self.progress = progress
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        guard let progress else { return }
        let watch = task.progress.observe(\.fractionCompleted) { value, _ in
            let fraction = value.fractionCompleted
            if fraction > 0, fraction < 1 { progress(fraction) }
        }
        observation.withLock { $0 = watch }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge)
        async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let method = challenge.protectionSpace.authenticationMethod
        guard method == NSURLAuthenticationMethodHTTPBasic || method == NSURLAuthenticationMethodHTTPDigest else {
            return (.performDefaultHandling, nil)
        }
        // A second ask means the name or password is wrong; the 401 then reaches the caller.
        guard challenge.previousFailureCount == 0, !user.isEmpty else { return (.rejectProtectionSpace, nil) }
        return (.useCredential, URLCredential(user: user, password: password, persistence: .forSession))
    }
}
