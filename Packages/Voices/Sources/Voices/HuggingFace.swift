import CryptoKit
import Foundation

/// What can go wrong while looking up or fetching a model.
public enum ModelDownloadError: Error, Sendable, Hashable, LocalizedError {
    /// The text the user gave does not name a Hugging Face model.
    case invalidRepo(String)
    /// A file path from the repository that would land outside the model's folder.
    case invalidPath(String)
    /// The model asks its readers to sign in and accept its terms first.
    case gated(String)
    /// The repository has no file the app can use as a speech model.
    case unknownModel(String)
    /// The device has less free space than the download needs, in bytes.
    case notEnoughSpace(needed: Int64, available: Int64)
    /// A file came out with a different size than the repository lists.
    case sizeMismatch(path: String, expected: Int64, actual: Int64)
    /// A file's content does not match its checksum, even after fetching it again.
    case checksumMismatch(String)
    /// The repository no longer has a file at this path.
    case missingFile(String)
    /// The download stopped on a server error that did not go away.
    case server(Int, String)

    public var errorDescription: String? {
        switch self {
        case .invalidRepo(let text):
            String(localized: "“\(text)” is not a Hugging Face model. Use “owner/name” or the model’s address.", bundle: .main)
        case .invalidPath(let path):
            String(localized: "The model has a file with an unsafe name: \(path).", bundle: .main)
        case .gated(let repo):
            String(localized: "\(repo) asks you to accept its terms on Hugging Face before downloading.", bundle: .main)
        case .unknownModel(let repo):
            String(localized: "\(repo) does not look like a speech model this app can run.", bundle: .main)
        case .notEnoughSpace(let needed, let available):
            String(localized: "The model needs \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) of free space, but only \(ByteCountFormatter.string(fromByteCount: available, countStyle: .file)) is free.", bundle: .main)
        case .sizeMismatch(let path, _, _):
            String(localized: "\(path) did not download completely.", bundle: .main)
        case .checksumMismatch(let path):
            String(localized: "\(path) came out damaged. Try the download again.", bundle: .main)
        case .missingFile(let path):
            String(localized: "The model no longer has \(path).", bundle: .main)
        case .server(let code, let message):
            message.isEmpty ? String(localized: "Hugging Face answered with error \(code).", bundle: .main) : message
        }
    }
}

/// A model on Hugging Face as its page describes it.
public struct HuggingFaceRepoInfo: Sendable, Hashable {
    /// "owner/name".
    public var id: String
    /// The latest commit, to pin downloads to.
    public var sha: String
    /// The paths of the files in the repository.
    public var siblings: [String]
    /// True when the model asks readers to accept its terms before downloading.
    public var gated: Bool
    /// The licence from the model card, such as "apache-2.0", when it names one.
    public var license: String?

    public init(id: String, sha: String, siblings: [String], gated: Bool = false, license: String? = nil) {
        self.id = id
        self.sha = sha
        self.siblings = siblings
        self.gated = gated
        self.license = license
    }
}

/// Where a model is and, when the address named one, which revision.
public struct HuggingFaceReference: Sendable, Hashable {
    public var repo: String
    public var revision: String?

    public init(repo: String, revision: String? = nil) {
        self.repo = repo
        self.revision = revision
    }
}

/// Reads model pages and file lists from Hugging Face. Public models need no token.
public struct HuggingFaceHub: Sendable {
    public static let defaultHost = URL(string: "https://huggingface.co")!

    public let transport: any HTTPTransport
    public let host: URL
    /// A Hugging Face access token for gated models; empty for public ones.
    public let token: String

    public init(transport: any HTTPTransport = URLSessionTransport(), host: URL = HuggingFaceHub.defaultHost, token: String = "") {
        self.transport = transport
        self.host = host
        self.token = token
    }

    // MARK: Reading what the user typed

    /// The repository named by "owner/name", "https://huggingface.co/owner/name" or a longer address inside it,
    /// such as ".../tree/main/folder" or ".../blob/<commit>/file". Nil when the text names no model.
    public static func parse(_ input: String) -> HuggingFaceReference? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        var hadScheme = false
        if let range = text.range(of: "://") {
            text = String(text[range.upperBound...])
            hadScheme = true
        }
        var onHub = false
        for prefix in ["www.huggingface.co/", "huggingface.co/", "hf.co/"] where text.lowercased().hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
            onHub = true
            break
        }
        // An address on another site is not a Hugging Face model, even when its path looks like "owner/name".
        if hadScheme && !onHub { return nil }
        // Only the path counts: drop a query or a fragment.
        if let cut = text.firstIndex(where: { $0 == "?" || $0 == "#" }) { text = String(text[..<cut]) }
        var parts = text.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if parts.first == "models" { parts.removeFirst() }
        guard parts.count >= 2 else { return nil }
        let owner = parts[0], name = parts[1]
        // Datasets and spaces are not models.
        guard !["datasets", "spaces", "api", "docs"].contains(owner), isName(owner), isName(name) else { return nil }
        var revision: String?
        if parts.count >= 4, ["tree", "blob", "resolve"].contains(parts[2]) {
            revision = parts[3].removingPercentEncoding ?? parts[3]
        }
        return HuggingFaceReference(repo: "\(owner)/\(name)", revision: revision)
    }

    /// The "owner/name" the text names, or nil.
    public static func parseRepo(_ input: String) -> String? {
        parse(input)?.repo
    }

    private static func isName(_ part: String) -> Bool {
        guard !part.isEmpty, part.count <= 96, !part.hasPrefix("."), !part.hasPrefix("-"), !part.contains("..") else { return false }
        return part.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_" || scalar == ".")
        }
    }

    // MARK: Addresses

    /// One part of an address escaped whole, so a revision such as "refs/pr/1" stays one part.
    static func escapedSegment(_ text: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }

    /// A path with every segment escaped on its own, so "/" still separates folders.
    static func escapedPath(_ path: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return path.split(separator: "/", omittingEmptySubsequences: false)
            .map { String($0).addingPercentEncoding(withAllowedCharacters: allowed) ?? String($0) }
            .joined(separator: "/")
    }

    private func address(_ path: String, query: String = "") -> URL {
        var base = host.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        // The parts are escaped above, so the address is always well formed.
        return URL(string: base + "/" + path + query) ?? host
    }

    /// Where a file of a revision is fetched: `{host}/{repo}/resolve/{revision}/{path}`.
    public func resolveURL(repo: String, revision: String, path: String) -> URL {
        address("\(Self.escapedPath(repo))/resolve/\(Self.escapedSegment(revision))/\(Self.escapedPath(path))")
    }

    private func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    // MARK: Model page

    /// The model's latest commit and its files: `GET /api/models/{repo}`. With a `revision` (a branch, a tag or a
    /// commit) the page is read at that revision, `GET /api/models/{repo}/revision/{revision}`, and `sha` is its commit.
    public func repoInfo(_ repo: String, revision: String? = nil) async throws -> HuggingFaceRepoInfo {
        var path = "api/models/\(Self.escapedPath(repo))"
        if let revision, !revision.isEmpty { path += "/revision/\(Self.escapedSegment(revision))" }
        let (data, _) = try await transport.checked(request(address(path)))
        return try Self.parseRepoInfo(data)
    }

    static func parseRepoInfo(_ data: Data) throws -> HuggingFaceRepoInfo {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw EngineError.badResponse("The model page is not JSON.")
        }
        guard let id = object["id"] as? String ?? object["modelId"] as? String, let sha = object["sha"] as? String else {
            throw EngineError.badResponse("The model page has no id or commit.")
        }
        let siblings = (object["siblings"] as? [[String: Any]] ?? []).compactMap { $0["rfilename"] as? String }
        // `gated` is false, or "auto" or "manual" when the model asks for its terms to be accepted.
        let gated: Bool
        switch object["gated"] {
        case let flag as Bool: gated = flag
        case let mode as String: gated = !mode.isEmpty && mode != "false"
        default: gated = false
        }
        let card = object["cardData"] as? [String: Any]
        let license = card?["license"] as? String ?? (card?["license"] as? [String])?.first
        return HuggingFaceRepoInfo(id: id, sha: sha, siblings: siblings, gated: gated, license: license)
    }

    // MARK: File list

    /// Every file of a revision with its size and checksums: `GET /api/models/{repo}/tree/{revision}?recursive=1`,
    /// following the pages the server splits a long list into. Folders are left out.
    public func files(_ repo: String, revision: String) async throws -> [ModelFile] {
        var next: URL? = address("api/models/\(Self.escapedPath(repo))/tree/\(Self.escapedSegment(revision))",
                                    query: "?recursive=true")
        var result: [ModelFile] = []
        var pages = 0
        while let url = next, pages < 100 {
            pages += 1
            let (data, response) = try await transport.checked(request(url))
            result += try Self.parseTree(data)
            next = Self.nextPage(response.value(forHTTPHeaderField: "Link")).flatMap { link in
                // Follow only pages on the same server.
                link.host == url.host ? link : nil
            }
        }
        return result
    }

    static func parseTree(_ data: Data) throws -> [ModelFile] {
        guard let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw EngineError.badResponse("The file list is not JSON.")
        }
        return entries.compactMap { entry in
            guard entry["type"] as? String == "file", let path = entry["path"] as? String else { return nil }
            let size = (entry["size"] as? NSNumber)?.int64Value ?? 0
            let lfs = entry["lfs"] as? [String: Any]
            let sha256 = (lfs?["oid"] as? String).map { $0.lowercased() }
            let gitSHA1 = (entry["oid"] as? String).map { $0.lowercased() }
            let lfsSize = (lfs?["size"] as? NSNumber)?.int64Value
            return ModelFile(path: path, size: lfsSize ?? size, sha256: sha256, gitSHA1: gitSHA1)
        }
    }

    /// The address marked `rel="next"` in a Link header.
    static func nextPage(_ header: String?) -> URL? {
        guard let header else { return nil }
        for part in header.split(separator: ",") {
            let pieces = part.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let first = pieces.first, first.hasPrefix("<"), first.hasSuffix(">"),
                  pieces.dropFirst().contains(where: { $0.replacingOccurrences(of: " ", with: "") == "rel=\"next\"" || $0 == "rel=next" })
            else { continue }
            return URL(string: String(first.dropFirst().dropLast()))
        }
        return nil
    }

    /// The file list of a revision turned into a model the app can run. A branch or tag is turned into its
    /// commit first, so the model never changes under the user.
    public func manifest(_ repo: String, revision: String? = nil) async throws -> ModelManifest {
        let info = try await repoInfo(repo, revision: revision)
        if info.gated && token.isEmpty { throw ModelDownloadError.gated(repo) }
        let pinned = info.sha
        let files = try await files(repo, revision: pinned)
        guard let manifest = ModelCatalog.makeManifest(repo: repo, revision: pinned, files: files, license: info.license ?? "") else {
            throw ModelDownloadError.unknownModel(repo)
        }
        return manifest
    }
}

// MARK: - Checking downloaded files

/// Checks that a downloaded file is exactly the one the repository lists, reading it in pieces so big models
/// never sit in memory whole.
public enum ModelChecksum {
    static let chunk = 1 << 20

    /// The SHA-256 of a file as lowercase hex.
    public static func sha256(of url: URL) throws -> String {
        var hash = SHA256()
        try read(url) { hash.update(data: $0) }
        return hex(hash.finalize())
    }

    /// The Git blob SHA-1 of a file: SHA-1 of "blob <size>\0" followed by the bytes.
    public static func gitBlobSHA1(of url: URL) throws -> String {
        let size = try fileSize(url)
        var hash = Insecure.SHA1()
        hash.update(data: Data("blob \(size)\0".utf8))
        try read(url) { hash.update(data: $0) }
        return hex(hash.finalize())
    }

    public static func sha256(of data: Data) -> String {
        hex(SHA256.hash(data: data))
    }

    public static func gitBlobSHA1(of data: Data) -> String {
        var hash = Insecure.SHA1()
        hash.update(data: Data("blob \(data.count)\0".utf8))
        hash.update(data: data)
        return hex(hash.finalize())
    }

    /// True when the file has the listed size and matches the SHA-256, or else the Git SHA-1. A file the list
    /// gives no checksum for is taken on its size alone.
    public static func matches(_ file: ModelFile, at url: URL) throws -> Bool {
        guard try fileSize(url) == file.size else { return false }
        if let sha256 = file.sha256, !sha256.isEmpty { return try self.sha256(of: url) == sha256.lowercased() }
        if let sha1 = file.gitSHA1, !sha1.isEmpty { return try gitBlobSHA1(of: url) == sha1.lowercased() }
        return true
    }

    static func fileSize(_ url: URL) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }

    private static func read(_ url: URL, _ body: (Data) -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while true {
            let piece = try autoreleasepool { try handle.read(upToCount: chunk) }
            guard let piece, !piece.isEmpty else { break }
            body(piece)
        }
    }

    static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

#if !canImport(ObjectiveC)
private func autoreleasepool<T>(invoking body: () throws -> T) rethrows -> T { try body() }
#endif

// MARK: - Fetching files

/// The body of one file request, saved to a temporary file.
public struct ModelFetchResult: Sendable {
    /// A file the downloader now owns and moves or deletes.
    public var file: URL
    public var status: Int
    /// The Content-Range header of a partial answer, such as "bytes 100-999/1000".
    public var contentRange: String?
    /// Seconds the server asks to wait before the next request, from a 429 answer.
    public var retryAfter: Double?

    public init(file: URL, status: Int, contentRange: String? = nil, retryAfter: Double? = nil) {
        self.file = file
        self.status = status
        self.contentRange = contentRange
        self.retryAfter = retryAfter
    }

    /// The wait an answer asks for: `Retry-After` in seconds, or the `t` of Hugging Face's
    /// `RateLimit: "resolvers";r=0;t=42` header.
    public static func retryAfter(in response: HTTPURLResponse) -> Double? {
        if let value = response.value(forHTTPHeaderField: "Retry-After"),
           let seconds = Double(value.trimmingCharacters(in: .whitespaces)) {
            return seconds
        }
        guard let limit = response.value(forHTTPHeaderField: "RateLimit") else { return nil }
        for part in limit.split(separator: ";") {
            let piece = part.trimmingCharacters(in: .whitespaces)
            if piece.hasPrefix("t="), let seconds = Double(piece.dropFirst(2)) { return seconds }
        }
        return nil
    }
}

/// A file request that stopped before the end; the resume data, when the system gave it, lets it go on later.
public struct ModelFetchInterrupted: Error, Sendable {
    public var resumeData: Data?
    /// True when it stopped because the download was cancelled.
    public var cancelled: Bool
    public var underlying: String

    public init(resumeData: Data?, cancelled: Bool, underlying: String = "") {
        self.resumeData = resumeData
        self.cancelled = cancelled
        self.underlying = underlying
    }
}

/// Fetches one request into a temporary file, going on from resume data when there is some, and reports the
/// bytes received so far.
public typealias ModelFetch = @Sendable (_ request: URLRequest, _ resumeData: Data?,
                                         _ progress: @escaping @Sendable (Int64) -> Void) async throws -> ModelFetchResult

/// Fetches files with URLSession download tasks, which follow Hugging Face's redirect to its file servers and
/// can be resumed after they stop.
public struct URLSessionModelFetcher: Sendable {
    public let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func fetch(_ request: URLRequest, resumeData: Data?, progress: @escaping @Sendable (Int64) -> Void) async throws -> ModelFetchResult {
        let box = FetchTaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ModelFetchResult, Error>) in
                let handler: @Sendable (URL?, URLResponse?, Error?) -> Void = { location, response, error in
                    if let error {
                        let urlError = error as? URLError
                        let cancelled = urlError?.code == .cancelled
                        let message = error.localizedDescription
                        if let data = urlError?.downloadTaskResumeData {
                            continuation.resume(throwing: ModelFetchInterrupted(resumeData: data, cancelled: cancelled, underlying: message))
                        } else {
                            // After a cancel the resume data may come a moment later, through the cancel's own callback.
                            box.whenResumeData { data in
                                continuation.resume(throwing: ModelFetchInterrupted(resumeData: data, cancelled: cancelled, underlying: message))
                            }
                        }
                        return
                    }
                    guard let location, let http = response as? HTTPURLResponse else {
                        continuation.resume(throwing: ModelFetchInterrupted(resumeData: nil, cancelled: false, underlying: "No file."))
                        return
                    }
                    // The system deletes its file when this returns, so move it right away.
                    let kept = FileManager.default.temporaryDirectory.appending(path: "model-\(UUID().uuidString).download")
                    do {
                        try FileManager.default.moveItem(at: location, to: kept)
                        continuation.resume(returning: ModelFetchResult(file: kept, status: http.statusCode,
                                                                        contentRange: http.value(forHTTPHeaderField: "Content-Range"),
                                                                        retryAfter: ModelFetchResult.retryAfter(in: http)))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
                let task: URLSessionDownloadTask
                if let resumeData {
                    task = session.downloadTask(withResumeData: resumeData, completionHandler: handler)
                } else {
                    task = session.downloadTask(with: request, completionHandler: handler)
                }
                box.start(task, progress: progress)
            }
        } onCancel: {
            box.cancel()
        }
    }
}

/// Holds the running task so cancelling can ask it for resume data, and watches its byte count.
private final class FetchTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var observation: NSKeyValueObservation?
    private var cancelled = false
    /// True once the task was asked for resume data, until the answer comes.
    private var awaitingResumeData = false
    private var askedOnce = false
    private var savedResumeData: Data?
    private var waiting: (@Sendable (Data?) -> Void)?

    /// Calls `body` with the resume data once it is known: at once when none was asked for or it already came.
    func whenResumeData(_ body: @escaping @Sendable (Data?) -> Void) {
        let ready = lock.withLock { () -> (Bool, Data?) in
            if !awaitingResumeData { return (true, savedResumeData) }
            waiting = body
            return (false, nil)
        }
        if ready.0 { body(ready.1) }
    }

    func start(_ task: URLSessionDownloadTask, progress: @escaping @Sendable (Int64) -> Void) {
        let alreadyCancelled = lock.withLock { () -> Bool in
            self.task = task
            observation = task.observe(\.countOfBytesReceived, options: [.new]) { task, _ in
                progress(task.countOfBytesReceived)
            }
            return cancelled
        }
        task.resume()
        if alreadyCancelled { cancel() }
    }

    func cancel() {
        let task = lock.withLock { () -> URLSessionDownloadTask? in
            cancelled = true
            // Only the first cancel of a started task asks for resume data; a second would get none and lose it.
            guard let task = self.task, !askedOnce else { return nil }
            askedOnce = true
            awaitingResumeData = true
            return task
        }
        task?.cancel(byProducingResumeData: { data in
            let waiter = self.lock.withLock { () -> (@Sendable (Data?) -> Void)? in
                self.savedResumeData = data
                self.awaitingResumeData = false
                let waiter = self.waiting
                self.waiting = nil
                return waiter
            }
            waiter?(data)
        })
    }

    deinit {
        observation?.invalidate()
    }
}

// MARK: - Downloader

/// Fetches all files of a model into a folder. Files are gathered in a hidden folder next to the target and moved
/// into place only when every one is complete and checked, so a model folder is never half there. A stopped
/// download keeps what it has and goes on from there next time, asking Hugging Face for a fresh link when the
/// old one has run out.
public actor ModelDownloader {
    public let host: URL
    public let token: String
    private let fetch: ModelFetch
    private let freeSpace: @Sendable (URL) -> Int64?
    private let attempts: Int
    private var running: Task<InstalledModel, Error>?

    /// Space kept free beyond the model itself, for the system and the book's audio.
    public static let spareSpace: Int64 = 50 * 1024 * 1024

    public init(host: URL = HuggingFaceHub.defaultHost, token: String = "", attempts: Int = 4,
                fetch: @escaping ModelFetch = { try await URLSessionModelFetcher().fetch($0, resumeData: $1, progress: $2) },
                freeSpace: @escaping @Sendable (URL) -> Int64? = ModelDownloader.availableCapacity) {
        self.host = host
        self.token = token
        self.attempts = max(1, attempts)
        self.fetch = fetch
        self.freeSpace = freeSpace
    }

    /// The space the system can give to files the user asked for, on the volume of `url`.
    public static func availableCapacity(_ url: URL) -> Int64? {
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
            probe = probe.deletingLastPathComponent()
        }
        #if os(macOS) || os(iOS) || os(visionOS) || os(watchOS)
        if let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage {
            return capacity
        }
        #endif
        let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    /// The hidden folder where a model's files gather before they move into `folder`.
    public static func workFolder(for folder: URL) -> URL {
        folder.deletingLastPathComponent().appending(path: ".\(folder.lastPathComponent).partial", directoryHint: .isDirectory)
    }

    /// Stops the download in progress. What it fetched stays, so the next download of the model goes on from there.
    public func cancel() {
        running?.cancel()
    }

    /// Downloads every file of the manifest into `folder`, at their repository paths, and returns the model.
    /// `progress` gets the bytes done and the bytes in all.
    public func download(_ manifest: ModelManifest, to folder: URL,
                         progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }) async throws -> InstalledModel {
        running?.cancel()
        let job = Job(manifest: manifest, folder: folder, host: host, token: token, fetch: fetch, freeSpace: freeSpace,
                      attempts: attempts, progress: progress)
        let task = Task { try await job.run() }
        running = task
        defer { if running == task { running = nil } }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

/// One model's download, kept apart from the actor so the actor stays free to take a cancel.
private struct Job: Sendable {
    let manifest: ModelManifest
    let folder: URL
    let host: URL
    let token: String
    let fetch: ModelFetch
    let freeSpace: @Sendable (URL) -> Int64?
    let attempts: Int
    let progress: @Sendable (Int64, Int64) -> Void

    private var files: FileManager { .default }

    func run() async throws -> InstalledModel {
        let work = ModelDownloader.workFolder(for: folder)
        try files.createDirectory(at: work, withIntermediateDirectories: true)
        for file in manifest.files { _ = try target(file.path, in: work) }

        let total = manifest.size
        let have = manifest.files.reduce(Int64(0)) { sum, file in sum + onDisk(file, in: work) }
        let needed = total - have + ModelDownloader.spareSpace
        if let available = freeSpace(work), available < needed {
            throw ModelDownloadError.notEnoughSpace(needed: needed, available: available)
        }

        // Counted file by file in order, so the bar only moves forward.
        var done: Int64 = 0
        progress(0, total)
        for file in manifest.files {
            try Task.checkCancellation()
            let base = done
            try await download(file, in: work) { bytes in progress(base + bytes, total) }
            done += file.size
            progress(done, total)
        }

        // Every file is here and checked: put the folder in its place in one move.
        if files.fileExists(atPath: folder.path) { try files.removeItem(at: folder) }
        try files.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.moveItem(at: work, to: folder)
        var placed = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? placed.setResourceValues(values)
        return InstalledModel(manifest: manifest, folder: folder)
    }

    /// Where a repository path lands inside the folder; refuses paths that would leave it.
    func target(_ path: String, in work: URL) throws -> URL {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"),
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw ModelDownloadError.invalidPath(path)
        }
        return work.appending(path: path)
    }

    private func partial(_ url: URL) -> URL { url.deletingLastPathComponent().appending(path: url.lastPathComponent + ".part") }
    private func resume(_ url: URL) -> URL { url.deletingLastPathComponent().appending(path: url.lastPathComponent + ".resume") }

    /// Bytes of the file already fetched by an earlier try.
    private func onDisk(_ file: ModelFile, in work: URL) -> Int64 {
        guard let url = try? target(file.path, in: work) else { return 0 }
        if let size = try? ModelChecksum.fileSize(url), size == file.size { return size }
        return min((try? ModelChecksum.fileSize(partial(url))) ?? 0, file.size)
    }

    private func download(_ file: ModelFile, in work: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let url = try target(file.path, in: work)
        let part = partial(url), resumeFile = resume(url)
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        // A complete file from an earlier try only needs its check.
        if files.fileExists(atPath: url.path) {
            if try ModelChecksum.matches(file, at: url) { return }
            try files.removeItem(at: url)
        }

        var failures = 0
        var lastError: Error = ModelDownloadError.server(0, "")
        while failures < attempts {
            try Task.checkCancellation()
            if !files.fileExists(atPath: part.path) { files.createFile(atPath: part.path, contents: nil) }
            let offset = try ModelChecksum.fileSize(part)

            if offset >= file.size {
                if offset == file.size, try ModelChecksum.matches(file, at: part) {
                    try? files.removeItem(at: resumeFile)
                    try files.moveItem(at: part, to: url)
                    return
                }
                // Too long or damaged: start this file again.
                try files.removeItem(at: part)
                failures += 1
                lastError = offset == file.size ? ModelDownloadError.checksumMismatch(file.path)
                    : ModelDownloadError.sizeMismatch(path: file.path, expected: file.size, actual: offset)
                continue
            }

            // Resume data is only good for the offset it was made at.
            let saved = loadResume(resumeFile, offset: offset)
            try? files.removeItem(at: resumeFile)
            do {
                let result = try await fetch(request(for: file, from: offset), saved) { bytes in progress(offset + bytes) }
                try take(result, into: part, offset: offset, file: file, resumed: saved != nil)
            } catch let interrupted as ModelFetchInterrupted {
                if let data = interrupted.resumeData { storeResume(data, offset: offset, at: resumeFile) }
                if interrupted.cancelled || Task.isCancelled { throw CancellationError() }
                // A stale link or a dropped connection: ask for the file again from where it stopped.
                failures += 1
                lastError = ModelDownloadError.server(0, interrupted.underlying)
            } catch let retry as Retry {
                failures += 1
                lastError = retry.error
            }
        }
        throw lastError
    }

    private struct Retry: Error { var error: Error }

    /// A request for the file from Hugging Face, so a fresh signed link comes each time, starting at `offset`.
    private func request(for file: ModelFile, from offset: Int64) -> URLRequest {
        let hub = HuggingFaceHub(host: host, token: token)
        var request = URLRequest(url: hub.resolveURL(repo: manifest.repo, revision: manifest.revision, path: file.path))
        request.httpMethod = "GET"
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    /// Adds what came back to the partial file, or reads the answer as an error.
    private func take(_ result: ModelFetchResult, into part: URL, offset: Int64, file: ModelFile, resumed: Bool) throws {
        defer { try? files.removeItem(at: result.file) }
        switch result.status {
        case 206:
            // The answer must go on exactly where the partial file ends. A download resumed by the system holds
            // everything since this try began, while its Content-Range names only the last stretch; so where the
            // file starts is the range's end less the file's length.
            let length = try ModelChecksum.fileSize(result.file)
            let bounds = Self.rangeBounds(result.contentRange)
            let start = bounds.map { $0.end + 1 - length }
            if let start, start != offset {
                try files.removeItem(at: part)
                throw Retry(error: ModelDownloadError.sizeMismatch(path: file.path, expected: file.size, actual: offset))
            }
            try append(result.file, to: part)
        case 200..<300:
            // The whole file came back; it replaces whatever was there.
            try? files.removeItem(at: part)
            try files.moveItem(at: result.file, to: part)
        case 416:
            try files.removeItem(at: part)
            throw Retry(error: ModelDownloadError.sizeMismatch(path: file.path, expected: file.size, actual: offset))
        case 401:
            throw ModelDownloadError.gated(manifest.repo)
        case 403 where !resumed:
            // A fresh link refused: the model asks for its terms to be accepted with this account. Tried again in case
            // it was a passing fault, but reported as such if it stays.
            throw Retry(error: ModelDownloadError.gated(manifest.repo))
        case 403, 410:
            // The signed link inside the resume data ran out; the next try asks Hugging Face for a new one.
            throw Retry(error: ModelDownloadError.server(result.status, ""))
        case 404:
            throw ModelDownloadError.missingFile(file.path)
        case 429:
            throw EngineError.rateLimited(result.retryAfter)
        default:
            throw Retry(error: ModelDownloadError.server(result.status, ""))
        }
    }

    /// "bytes 100-999/1000" → 100.
    static func rangeStart(_ header: String?) -> Int64? {
        rangeBounds(header)?.start
    }

    /// "bytes 100-999/1000" → 100 and 999.
    static func rangeBounds(_ header: String?) -> (start: Int64, end: Int64)? {
        guard let header, let range = header.range(of: "bytes ") else { return nil }
        let spec = header[range.upperBound...].prefix { $0 != "/" }
        let pieces = spec.split(separator: "-").map { $0.trimmingCharacters(in: .whitespaces) }
        guard pieces.count == 2, let start = Int64(pieces[0]), let end = Int64(pieces[1]), end >= start else { return nil }
        return (start, end)
    }

    private func append(_ source: URL, to target: URL) throws {
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        let writer = try FileHandle(forWritingTo: target)
        defer { try? writer.close() }
        try writer.seekToEnd()
        while let piece = try reader.read(upToCount: ModelChecksum.chunk), !piece.isEmpty {
            try writer.write(contentsOf: piece)
        }
    }

    private struct SavedResume: Codable {
        var offset: Int64
        var data: Data
    }

    private func storeResume(_ data: Data, offset: Int64, at url: URL) {
        guard let encoded = try? PropertyListEncoder().encode(SavedResume(offset: offset, data: data)) else { return }
        try? encoded.write(to: url, options: .atomic)
    }

    private func loadResume(_ url: URL, offset: Int64) -> Data? {
        guard let data = try? Data(contentsOf: url),
              let saved = try? PropertyListDecoder().decode(SavedResume.self, from: data), saved.offset == offset else { return nil }
        return saved.data
    }
}
