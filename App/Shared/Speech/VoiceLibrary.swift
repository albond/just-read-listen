import Foundation
import Library
import Observation
import ReaderCore
import Synchronization
import Voices
#if os(iOS) || os(visionOS) || os(tvOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// The voices beyond the system's: which services are connected, the voices each one offers, the models on the
/// device, and the speech already made, kept on disk so nothing is paid for or worked out twice.
@Observable
final class VoiceLibrary {
    static let shared = VoiceLibrary()
    #if DEBUG
    static let beatVoice = BeatVoice(arguments: ProcessInfo.processInfo.arguments)
    #endif

    /// How a service stands for the user.
    struct ServiceState: Equatable {
        var connected = false
        var checking = false
        /// The last word from a key check or a failed call: "Key works", "Wrong key".
        var message = ""
        var ok = false
    }

    private(set) var services: [EngineKind: ServiceState] = [:]
    /// The voices each connected service offers, as last loaded.
    private(set) var voices: [EngineKind: [VoiceInfo]] = [:]
    /// Models whose files are on the device.
    private(set) var installed: [InstalledModel] = []
    /// Downloads going on: model id → share done, 0 to 1.
    private(set) var downloads: [String: Double] = [:]
    /// Models being timed after their download.
    private(set) var measuring: Set<String> = []
    /// Bytes of speech kept on disk, as last counted.
    private(set) var cacheSize: Int64 = 0

    /// The UserDefaults key of how much speech this device keeps, in bytes; 0 keeps none. Kept on this device only:
    /// devices differ in room.
    nonisolated static let cacheLimitKey = "speech.cacheLimit"
    /// The sizes offered in Settings, Voices.
    nonisolated static let cacheLimits: [Int] = [0, 250_000_000, 500_000_000, 1_000_000_000, 2_000_000_000]
    nonisolated static let defaultCacheLimit = 500_000_000

    /// Speech kept on disk beyond this is let go, the longest unheard first.
    nonisolated static var cacheLimit: Int {
        guard let chosen = UserDefaults.standard.object(forKey: cacheLimitKey) as? Int, cacheLimits.contains(chosen) else {
            return defaultCacheLimit
        }
        return chosen
    }

    /// Whether speech of this engine is kept: a service's or a server's costs money or time to make again; a model on
    /// the device says it again for free, so its speech would only take room.
    nonisolated static func keepsSpeech(of kind: EngineKind) -> Bool {
        kind != .local && cacheLimit > 0
    }

    @ObservationIgnored let cache: AudioCache
    @ObservationIgnored private let transport = URLSessionTransport()
    @ObservationIgnored private let sockets = URLSessionWebSocketTransport()
    @ObservationIgnored private let registry = EngineRegistry.shared
    /// One lasting session per voice and language, so a service that streams keeps its connection between
    /// sentences. What it says is kept in the cache, also a sentence nobody waits for any more. Made with the
    /// first sentence a service says, not at launch.
    @ObservationIgnored private lazy var hub: SessionHub = { [cache] in
        SessionHub(store: { request, clip in
            guard VoiceLibrary.keepsSpeech(of: request.voice.engine) else { return }
            let extra = await VoiceLibrary.cacheExtra(for: request.voice.engine)
            try? await cache.store(clip, key: AudioCache.key(for: request, extra: extra))
        })
    }()
    @ObservationIgnored private var servers: [String: OpenTTSEngine] = [:]
    @ObservationIgnored private var downloaders: [String: (downloader: ModelDownloader, folder: URL)] = [:]
    /// Counts connects and removes of each service, so a check that was running meanwhile drops its result.
    @ObservationIgnored private var changes: [EngineKind: Int] = [:]
    /// Runs the models on the device; set by the app where the runtime is available, or made by `makeLocal`
    /// with the first sentence a model says.
    @ObservationIgnored var local: (any LocalSynthesizing)?
    /// Makes the runner of the models on the device when it is first needed, so it is not made at launch.
    @ObservationIgnored var makeLocal: (() -> any LocalSynthesizing)?
    /// Times a model on the device: seconds of speech per second of work.
    @ObservationIgnored var benchmark: (@Sendable (InstalledModel, String) async throws -> Double)?
    @ObservationIgnored private var activeLocalUsers = 0
    @ObservationIgnored private var memoryRegistration: MemoryPressure.Registration?

    @ObservationIgnored private var activeObserver: (any NSObjectProtocol)?

    /// Credentials read from the Keychain, kept a short while so a sentence does not read the Keychain four
    /// times. The keys are synchronizable, so another device can change them at any time: entries expire, are
    /// dropped when the app comes to the front, and a read that found nothing is never kept.
    private struct CachedCredentials: Sendable {
        var credentials: Credentials
        var read: ContinuousClock.Instant
    }
    private nonisolated static let credentialCache = Mutex<[EngineKind: CachedCredentials]>([:])
    nonisolated static let credentialLifetime: Duration = .seconds(30)

    /// The engines a user can connect, in the order they are listed.
    static let cloud: [EngineKind] = EngineRegistry.services + [.server]

    /// The UserDefaults key of the voice that reads on when the chosen one fails: a voice id, `apple` for the
    /// system's voice, or empty to stop and say why.
    static let fallbackKey = "speech.fallbackVoice"

    /// The UserDefaults key of the languages of the books read lately on this device, the latest first. Kept on
    /// this device only; voices are offered for these languages first.
    nonisolated static let bookLanguagesKey = "voices.bookLanguages"

    nonisolated static func noteBookLanguage(_ language: String) {
        let defaults = UserDefaults.standard
        let known = defaults.stringArray(forKey: bookLanguagesKey) ?? []
        let updated = VoiceLanguages.remembering(language, in: known)
        if updated != known { defaults.set(updated, forKey: bookLanguagesKey) }
    }

    /// The reader's own languages: the system's, then those of the books read lately.
    nonisolated static var myLanguages: [String] {
        VoiceLanguages.mine(system: Locale.preferredLanguages, books: UserDefaults.standard.stringArray(forKey: bookLanguagesKey) ?? [])
    }

    private init() {
        let root = Self.folder
        cache = AudioCache(root: root.appending(path: "Speech", directoryHint: .isDirectory))
        // Services or voices this version does not know (from a newer version) are skipped, not the whole list.
        voices = (try? Data(contentsOf: Self.voicesFile)).map(EngineKind.tolerantVoiceMap) ?? [:]
        installed = (try? JSONDecoder().decode([InstalledModel].self, from: Data(contentsOf: Self.modelsFile))) ?? []
        // The app's own folder can move between launches (an update, a restore), so each model is looked for by its
        // folder's name inside today's models folder. A model whose files went missing is no longer offered.
        installed = installed.map { model in
            var moved = model
            moved.folder = Self.modelsFolder.appending(path: model.folder.lastPathComponent, directoryHint: .isDirectory)
            return moved
        }
        .filter { FileManager.default.fileExists(atPath: $0.folder.path) }
        for kind in Self.cloud {
            services[kind] = ServiceState(connected: !(voices[kind] ?? []).isEmpty)
        }
        memoryRegistration = MemoryPressure.shared.register { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.activeLocalUsers == 0, let local = self.local else { return }
                await local.unload()
            }
        }
        refreshConnected()
        #if os(iOS) || os(visionOS)
        let becameActive = UIApplication.didBecomeActiveNotification
        #elseif os(macOS)
        let becameActive = NSApplication.didBecomeActiveNotification
        #endif
        #if os(iOS) || os(macOS) || os(visionOS)
        // Keys changed on another device, or a Keychain that was locked at launch, are read again here.
        activeObserver = NotificationCenter.default.addObserver(forName: becameActive, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.keysMayHaveChanged() }
        }
        #endif
        Task { await trimCache() }
    }

    /// Forgets the credentials read so far and asks the Keychain again which services are connected.
    func keysMayHaveChanged() {
        Self.invalidateCachedCredentials()
        refreshConnected()
    }

    /// Reads off the main actor which services have credentials, and keeps the answer unless the user
    /// connected or removed that service meanwhile.
    private func refreshConnected() {
        let kinds = Self.cloud
        let started = changes
        Task.detached(priority: .utility) { [weak self] in
            var states: [(EngineKind, Bool)] = []
            states.reserveCapacity(kinds.count)
            for kind in kinds {
                states.append((kind, Self.isConnected(kind)))
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                for (kind, connected) in states where self.changes[kind] == started[kind] {
                    if self.services[kind]?.connected != connected {
                        self.services[kind]?.connected = connected
                    }
                }
            }
        }
    }

    // MARK: Places

    static var folder: URL {
        let url = StorageFolder.base.appending(path: "Voices", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var marked = url
        try? marked.setResourceValues(values)
        return url
    }

    static var modelsFolder: URL { folder.appending(path: "Models", directoryHint: .isDirectory) }
    private static var voicesFile: URL { folder.appending(path: "voices.json") }
    private static var modelsFile: URL { folder.appending(path: "models.json") }

    private func saveVoices() {
        try? JSONEncoder().encode(voices).write(to: Self.voicesFile, options: .atomic)
    }

    private func saveModels() {
        try? JSONEncoder().encode(installed).write(to: Self.modelsFile, options: .atomic)
    }

    // MARK: Credentials

    /// The Keychain name of one part of a service's credentials.
    nonisolated private static func account(_ kind: EngineKind, _ part: String) -> String { "\(kind.rawValue).\(part)" }

    nonisolated private static func invalidateCachedCredentials(for kind: EngineKind? = nil) {
        credentialCache.withLock { cache in
            if let kind { cache[kind] = nil } else { cache.removeAll() }
        }
    }

    nonisolated static func credentials(for kind: EngineKind) -> Credentials {
        let now = ContinuousClock.now
        if let cached = credentialCache.withLock({ $0[kind] }), now - cached.read < credentialLifetime {
            return cached.credentials
        }
        let loaded = Credentials(key: KeyStore.get(account(kind, "key")) ?? "",
                                 keyID: KeyStore.get(account(kind, "keyID")) ?? "",
                                 region: KeyStore.get(account(kind, "region")) ?? "",
                                 address: KeyStore.get(account(kind, "address")) ?? "")
        // Nothing found may mean a Keychain not yet unlocked, so the next call asks again.
        let found = !loaded.key.isEmpty || !loaded.address.isEmpty
        credentialCache.withLock { $0[kind] = found ? CachedCredentials(credentials: loaded, read: now) : nil }
        return loaded
    }

    nonisolated static func isConnected(_ kind: EngineKind) -> Bool {
        if let cached = credentialCache.withLock({ $0[kind] }), ContinuousClock.now - cached.read < credentialLifetime {
            return kind == .server ? !cached.credentials.address.isEmpty : !cached.credentials.key.isEmpty
        }
        return kind == .server ? KeyStore.has(account(kind, "address")) : KeyStore.has(account(kind, "key"))
    }

    /// Keeps a service's credentials in the Keychain, then checks them and loads its voices.
    func connect(_ kind: EngineKind, credentials: Credentials) async {
        KeyStore.set(credentials.key, for: Self.account(kind, "key"))
        KeyStore.set(credentials.keyID, for: Self.account(kind, "keyID"))
        KeyStore.set(credentials.region, for: Self.account(kind, "region"))
        KeyStore.set(credentials.address, for: Self.account(kind, "address"))
        Self.invalidateCachedCredentials(for: kind)
        servers = [:]
        changes[kind, default: 0] += 1
        services[kind] = ServiceState(connected: Self.isConnected(kind))
        trouble[kind] = nil
        await hub.closeAll(prefix: kind.rawValue + ":")
        await registry.forget(kind)
        await check(kind)
    }

    /// Keeps another address for a connected service, with the key it has.
    func setAddress(_ address: String, for kind: EngineKind) async {
        Self.invalidateCachedCredentials(for: kind)
        var credentials = Self.credentials(for: kind)
        credentials.address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        await connect(kind, credentials: credentials)
    }

    /// Forgets a service: its credentials and its voices. Speech already made stays in the cache.
    func disconnect(_ kind: EngineKind) {
        for part in ["key", "keyID", "region", "address"] { KeyStore.remove(Self.account(kind, part)) }
        Self.invalidateCachedCredentials(for: kind)
        servers = [:]
        changes[kind, default: 0] += 1
        services[kind] = ServiceState()
        voices[kind] = nil
        trouble[kind] = nil
        saveVoices()
        let hub = hub, registry = registry
        // The sessions, sockets and clients that hold the old key are closed and let go.
        Task {
            await hub.closeAll(prefix: kind.rawValue + ":")
            await registry.forget(kind)
        }
    }

    /// Loads the voices of connected services that have none yet: keys reach a new device through iCloud
    /// Keychain, while the lists of voices stay on the device that loaded them.
    func loadMissingVoices() {
        for kind in Self.cloud where isOn(kind) && services[kind]?.connected == true && (voices[kind] ?? []).isEmpty
            && services[kind]?.checking != true {
            Task { await check(kind) }
        }
    }

    /// Checks the key and, when it works, loads the voices again.
    func check(_ kind: EngineKind) async {
        guard isOn(kind), Self.isConnected(kind) else { return }
        let change = changes[kind, default: 0]
        // A service removed or connected again while this check ran keeps what that change made.
        var current: Bool { changes[kind, default: 0] == change }
        services[kind, default: ServiceState()].checking = true
        defer { if current { services[kind]?.checking = false } }
        do {
            let engine = try await engine(for: kind)
            let credentials = Self.credentials(for: kind)
            let status = try await engine.check(credentials, transport: transport)
            guard current else { return }
            services[kind]?.ok = status.ok
            services[kind]?.message = Self.localizedStatus(status.message)
            if status.ok {
                let found = try await engine.voices(credentials, transport: transport)
                guard current else { return }
                voices[kind] = found
                saveVoices()
            }
        } catch {
            guard current else { return }
            services[kind]?.ok = false
            services[kind]?.message = error.localizedDescription
        }
    }

    private func engine(for kind: EngineKind) async throws -> any CloudEngine {
        guard isOn(kind) else { throw EngineError.notConfigured }
        switch kind {
        case .server:
            let credentials = Self.credentials(for: .server)
            if let known = servers[credentials.address] { return known }
            let server = try await OpenTTSEngine.connect(credentials, transport: transport)
            servers[credentials.address] = server
            return server
        case .local:
            throw EngineError.notConfigured
        default:
            guard let engine = registry.cloud(kind) else { throw EngineError.notConfigured }
            return engine
        }
    }

    // MARK: Voices

    /// Every voice of the connected services and the device's models that speaks a language.
    func voices(for language: String) -> [(EngineKind, [VoiceInfo])] {
        var result: [(EngineKind, [VoiceInfo])] = []
        let local = isOn(.local) ? installed.flatMap(\.voices).filter { $0.speaks(language) } : []
        if !local.isEmpty { result.append((.local, local)) }
        for kind in Self.cloud where isOn(kind) && services[kind]?.connected == true {
            let found = (voices[kind] ?? []).filter { $0.speaks(language) }
                .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
            if !found.isEmpty { result.append((kind, found)) }
        }
        return result
    }

    /// The voice with this id, among the services' and the models' voices.
    func voice(id: String) -> VoiceInfo? {
        if isOn(.local), let found = installed.lazy.flatMap(\.voices).first(where: { $0.id == id }) { return found }
        // A service that was removed or switched off no longer reads, though its list of voices may still be on disk.
        return voices.lazy.filter { self.isOn($0.key) && self.services[$0.key]?.connected == true }.flatMap(\.value).first { $0.id == id }
    }

    // MARK: Features

    /// True unless the service or the models on the device were switched off in Settings, Features.
    func isOn(_ kind: EngineKind) -> Bool { Features.shared.isOn(.voice(kind)) }

    /// The engines a user can connect and has not switched off, in the order they are listed.
    var offered: [EngineKind] { Self.cloud.filter(isOn) }

    /// Closes the sessions of a service being switched off, so its sockets and clients are let go.
    func closeSessions(of kind: EngineKind) async {
        await hub.closeAll(prefix: kind.rawValue + ":")
    }

    /// Lets go of what a server or the models on the device hold, as they were switched off.
    func featureTurnedOff(_ kind: EngineKind) {
        switch kind {
        case .local:
            let local = local
            Task { await local?.unload() }
            if makeLocal != nil { self.local = nil }
        case .server:
            servers = [:]
        default:
            break
        }
    }

    /// The runner of the models on the device, made now when it is made on demand.
    func ensureLocal() -> (any LocalSynthesizing)? {
        localRunner
    }

    private var localRunner: (any LocalSynthesizing)? {
        guard isOn(.local) else { return nil }
        if local == nil, let makeLocal { local = makeLocal() }
        return local
    }

    /// The longest text one request may carry for a voice.
    func maxCharacters(for voice: VoiceInfo) async -> Int {
        guard voice.engine != .local else { return 400 }
        return (try? await engine(for: voice.engine).maxCharacters) ?? 1000
    }

    /// The longest text one request may carry when reading with a voice: also within the fallback voice's
    /// limit, so the fallback can say the same parts when the voice fails.
    func maxCharacters(forReading voice: VoiceInfo, language: String) async -> Int {
        #if DEBUG
        if Self.beatVoice != nil, voice == BeatVoice.voice { return .max }
        #endif
        let limit = await maxCharacters(for: voice)
        guard let fallback = fallbackVoice(for: SynthesisRequest(text: "", voice: voice, language: language)) else { return limit }
        return min(limit, await maxCharacters(for: fallback))
    }

    // MARK: Speech

    /// The speech for a request: from the cache when it was made before, otherwise from the engine, then kept.
    /// When the voice fails and a fallback voice of a service or a model is chosen for the language, that voice
    /// says it instead.
    func clip(for request: SynthesisRequest) async throws -> SpeechClip {
        try await clip(for: request, live: nil)
    }

    /// The speech for a request as it is made: a service that streams raw samples hands them to `live` as they
    /// come, so the sound can start with the first piece. Once some of a sentence was heard it is not said again
    /// by the fallback voice.
    func clip(for request: SynthesisRequest, live: LiveSink?) async throws -> SpeechClip {
        #if DEBUG
        if let beat = Self.beatVoice, request.voice == BeatVoice.voice { return beat.clip }
        #endif
        do {
            return try await make(request, live: live)
        } catch {
            if error is CancellationError || Task.isCancelled || live?.heard == true { throw error }
            guard let fallback = fallbackVoice(for: request) else { throw error }
            var other = request
            other.voice = fallback
            return try await make(other, live: live)
        }
    }

    /// The fallback voice for a request, when it is another voice of a service or a model that speaks its language.
    private func fallbackVoice(for request: SynthesisRequest) -> VoiceInfo? {
        let id = UserDefaults.standard.string(forKey: Self.fallbackKey) ?? ""
        guard !id.isEmpty, id != request.voice.id, let voice = voice(id: id), voice.speaks(request.language) else { return nil }
        return voice
    }

    /// What keeps one service's speech apart in the cache beyond the voice: the address of a server, or of a
    /// compatible server a service was pointed at, whose voices may be named like the usual service's.
    static func cacheExtra(for kind: EngineKind) -> String {
        guard kind == .server || kind.defaultAddress != nil else { return "" }
        let address = credentials(for: kind).address.trimmingCharacters(in: .whitespacesAndNewlines)
        if kind == .server { return address }
        guard let usual = kind.defaultAddress, !address.isEmpty, address != usual else { return "" }
        return address
    }

    // MARK: Failing services

    /// A service that failed this many sentences in a row is not asked again for `troublePause` seconds: the
    /// sentences go straight to the fallback voice, or fail at once, instead of each waiting out the retries.
    static let troubleLimit = 2
    static let troublePause: TimeInterval = 30

    private struct Trouble {
        var failures = 0
        var until: Date?
        var error: (any Error)?
    }

    @ObservationIgnored private var trouble: [EngineKind: Trouble] = [:]

    private func checkTrouble(_ kind: EngineKind) throws {
        guard let known = trouble[kind], let until = known.until, until > Date(), let error = known.error else { return }
        throw error
    }

    private func noteFailure(_ kind: EngineKind, _ error: any Error) {
        var known = trouble[kind] ?? Trouble()
        known.failures += 1
        known.error = error
        if known.failures >= Self.troubleLimit { known.until = Date().addingTimeInterval(Self.troublePause) }
        trouble[kind] = known
    }

    private func make(_ request: SynthesisRequest, live: LiveSink? = nil) async throws -> SpeechClip {
        let kind = request.voice.engine
        let key = AudioCache.key(for: request, extra: Self.cacheExtra(for: kind))
        if let kept = await cache.clip(for: key) { return kept }
        try checkTrouble(kind)
        do {
            let clip = try await made(request, live: live)
            // An answer with no audio for words to say is a failure, not speech to keep.
            if clip.audio.isEmpty, !request.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw EngineError.badResponse(String(localized: "The voice gave no audio."))
            }
            trouble[kind] = nil
            return clip
        } catch {
            if !(error is CancellationError), !Task.isCancelled { noteFailure(kind, error) }
            throw error
        }
    }

    /// The speech made by the voice's engine. A streamed clip is kept by the session hub; any other is kept here.
    private func made(_ request: SynthesisRequest, live: LiveSink?) async throws -> SpeechClip {
        let clip: SpeechClip
        switch request.voice.engine {
        case .local:
            guard let local = localRunner, let (model, speaker) = model(for: request.voice) else { throw EngineError.notConfigured }
            activeLocalUsers += 1
            defer { activeLocalUsers -= 1 }
            clip = try await local.synthesize(text: request.text, language: request.language, speaker: speaker, model: model)
        case .server:
            let engine = try await engine(for: .server)
            clip = try await ClipBridge.synthesize(engine, request, credentials: Self.credentials(for: .server), transport: transport)
        default:
            // Streamed through the voice's lasting session, which keeps what it made. A session that ended on its
            // own (closed, dropped) is followed by one request on its own; a failure that already went through
            // LiveKit's retries is not tried again.
            do {
                return try await streamed(request, live: live)
            } catch {
                if error is CancellationError || Task.isCancelled || error is APIError || error is EngineError { throw error }
                // part of the sentence was heard: it cannot be started again
                if live?.heard == true { throw error }
                let engine = try await engine(for: request.voice.engine)
                clip = try await ClipBridge.synthesize(engine, request, credentials: Self.credentials(for: request.voice.engine), transport: transport)
            }
        }
        // Speech that could not be kept is still read; it is only made again next time. A clip another voice said
        // is kept under that voice. A model's speech is not kept (`keepsSpeech`).
        var spoken = request
        if let other = clip.spokenBy { spoken.voice = other }
        if !clip.audio.isEmpty, Self.keepsSpeech(of: spoken.voice.engine) {
            try? await cache.store(clip, key: AudioCache.key(for: spoken, extra: Self.cacheExtra(for: spoken.voice.engine)))
        }
        counted()
        return clip
    }

    private func streamed(_ request: SynthesisRequest, live: LiveSink?) async throws -> SpeechClip {
        let voice = request.voice, language = request.language
        guard isOn(voice.engine), let engine = registry.streaming(voice.engine) else { throw EngineError.notConfigured }
        let credentials = Self.credentials(for: voice.engine)
        let http = transport, ws = sockets
        let open: SessionHub.Open = {
            try await engine.open(voice: voice, language: language, credentials: credentials, http: http, ws: ws, options: .default)
        }
        let segment = TextSegment(request: request), key = Self.sessionKey(voice, language, credentials)
        let clip: SpeechClip
        if let live {
            clip = try await LiveSpeech.forward(hub.events(for: segment, key: key, open: open), emit: live.emit)
        } else {
            clip = try await hub.clip(for: segment, key: key, open: open)
        }
        counted()
        return clip
    }

    /// A session belongs to one voice, language and key.
    private static func sessionKey(_ voice: VoiceInfo, _ language: String, _ credentials: Credentials) -> String {
        [voice.id, language, StreamClients.fingerprint(credentials.key + "\u{1F}" + credentials.keyID + "\u{1F}" + credentials.address)]
            .joined(separator: "|")
    }

    /// Opens the voice's connection and session ahead of the first sentence, so reading starts without the wait.
    func prewarm(_ voice: VoiceInfo, language: String) {
        guard voice.engine != .local, voice.engine != .server, isOn(voice.engine), let engine = registry.streaming(voice.engine),
              services[voice.engine]?.connected == true else { return }
        let credentials = Self.credentials(for: voice.engine)
        let http = transport, ws = sockets, hub = hub
        Task {
            await engine.prewarm(voice: voice, language: language, credentials: credentials, ws: ws)
            await hub.prepare(key: Self.sessionKey(voice, language, credentials)) {
                try await engine.open(voice: voice, language: language, credentials: credentials, http: http, ws: ws, options: .default)
            }
        }
    }

    /// A short sample of a service: its first voice in the app's language, or its first voice, saying a line.
    func sample(_ kind: EngineKind) async throws -> SpeechClip {
        let all = voices[kind] ?? []
        let mine = LanguageTag.base(Locale.current.language.languageCode?.identifier ?? "en")
        guard let voice = all.first(where: { $0.speaks(mine) }) ?? all.first else {
            throw EngineError.badResponse(String(localized: "This service offers no voices yet."))
        }
        let language = voice.speaks(mine) ? mine : (voice.languages.first.map(LanguageTag.base) ?? "en")
        let text = language == mine ? String(localized: "Hello! This is how this voice reads your books.")
            : "Hello! This is how this voice reads your books."
        return try await make(SynthesisRequest(text: text, voice: voice, language: language))
    }

    private func counted() {
        stored += 1
        if stored % 200 == 0 { Task { await trimCache() } }
    }

    @ObservationIgnored private var stored = 0
    /// Downloads the user stopped.
    @ObservationIgnored private var cancelled: Set<String> = []

    /// Lets go of the speech heard longest ago when the cache is over its limit, and counts what is left.
    func trimCache() async {
        cacheSize = await cache.trim(toBytes: Int64(Self.cacheLimit))
    }

    /// Forgets all speech kept on disk; it is made again when it is next read.
    func clearCache() async {
        await cache.removeAll()
        cacheSize = await cache.totalSize()
    }

    private func model(for voice: VoiceInfo) -> (InstalledModel, Int)? {
        let parts = voice.voiceID.split(separator: "#")
        guard let id = parts.first, let model = installed.first(where: { $0.id == id }) else { return nil }
        return (model, parts.count > 1 ? Int(parts[1]) ?? 0 : 0)
    }

    // MARK: Models

    /// Fetches a model's files, then times it on this device.
    func download(_ manifest: ModelManifest) {
        guard downloads[manifest.id] == nil, !installed.contains(where: { $0.id == manifest.id }) else { return }
        downloads[manifest.id] = 0
        lastModelError = nil
        let folder = Self.modelsFolder.appending(path: manifest.repo.replacingOccurrences(of: "/", with: "--") + "@" + manifest.revision.prefix(12),
                                                 directoryHint: .isDirectory)
        let downloader = ModelDownloader()
        downloaders[manifest.id] = (downloader, folder)
        Task {
            defer {
                downloads[manifest.id] = nil
                downloaders[manifest.id] = nil
            }
            do {
                let model = try await downloader.download(manifest, to: folder) { done, total in
                    let share = total > 0 ? Double(done) / Double(total) : 0
                    Task { @MainActor in if self.downloads[manifest.id] != nil { self.downloads[manifest.id] = share } }
                }
                installed.append(model)
                saveModels()
                await measure(model)
            } catch {
                if cancelled.remove(manifest.id) != nil {
                    // Stopped by the user: what it fetched is removed once the download has let go of it.
                    try? FileManager.default.removeItem(at: ModelDownloader.workFolder(for: folder))
                } else if !(error is CancellationError) {
                    lastModelError = error.localizedDescription
                }
            }
        }
    }

    /// The last thing that went wrong with a model, for the settings to show.
    var lastModelError: String?

    /// Stops a download the user no longer wants and removes what it fetched. A download that failed by itself
    /// keeps its files, so trying again goes on from there.
    func cancelDownload(_ id: String) {
        guard let (downloader, _) = downloaders[id] else { return }
        cancelled.insert(id)
        Task { await downloader.cancel() }
    }

    func remove(_ model: InstalledModel) {
        installed.removeAll { $0.id == model.id }
        saveModels()
        let local = local
        let folder = model.folder
        Task {
            await local?.unload()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// Times a model on this device, so the user knows whether it keeps up with reading.
    func measure(_ model: InstalledModel) async {
        guard let benchmark else { return }
        measuring.insert(model.id)
        activeLocalUsers += 1
        defer {
            activeLocalUsers -= 1
            measuring.remove(model.id)
        }
        let language = model.manifest.languages.first { LanguageTag.base($0) == LanguageTag.base(Locale.current.language.languageCode?.identifier ?? "en") }
            ?? model.manifest.languages.first ?? "en"
        guard let speed = try? await benchmark(model, language), let index = installed.firstIndex(where: { $0.id == model.id }) else { return }
        installed[index].speed = speed
        saveModels()
    }

    /// Translates status lines returned by `Voices` engines without changing the package's wire strings.
    static func localizedStatus(_ message: String) -> String {
        if message == "Key works" { return String(localized: "Key works") }
        if message == "Key and secret saved; checked when a voice first speaks" {
            return String(localized: "Key and secret saved; checked when a voice first speaks")
        }
        if message == "The server follows a newer version of the Open TTS Contract. Update the app to use it." {
            return String(localized: "The server follows a newer version of the Open TTS Contract. Update the app to use it.")
        }
        if let match = message.wholeMatch(of: /Key works, (\d+) voices?/), let count = Int(match.1) {
            return String(localized: "Key works, ^[\(count) voice](inflect: true)")
        }
        if let match = message.wholeMatch(of: /(.+) of (.+) characters left/) {
            return String(localized: "\(String(match.1)) of \(String(match.2)) characters left")
        }
        if let match = message.wholeMatch(of: /Key works · credit (.+)/) {
            return String(localized: "Key works · credit \(String(match.1))")
        }
        if let match = message.wholeMatch(of: /(.+) works, follows words/) {
            return String(localized: "\(String(match.1)) works, follows words")
        }
        if let match = message.wholeMatch(of: /(.+) works/) {
            return String(localized: "\(String(match.1)) works")
        }
        return message
    }

    /// Reads a Hugging Face link and makes a model of it when its files are of a kind the device can run.
    func manifest(fromLink link: String) async throws -> ModelManifest {
        guard let reference = HuggingFaceHub.parse(link) else {
            throw EngineError.badResponse(String(localized: "This is not a Hugging Face model link."))
        }
        return try await HuggingFaceHub(transport: transport).manifest(reference.repo, revision: reference.revision)
    }
}

/// Hands a sentence's raw samples on as they come and remembers whether any were, since a sentence partly
/// heard cannot be said again from its start by another voice.
nonisolated final class LiveSink: Sendable {
    private let target: @Sendable (SpeechPiece) -> Void
    private let state = Mutex(false)

    init(_ target: @escaping @Sendable (SpeechPiece) -> Void) {
        self.target = target
    }

    var heard: Bool { state.withLock { $0 } }

    var emit: @Sendable (SpeechPiece) -> Void {
        { [self] piece in
            if case .pcm = piece { state.withLock { $0 = true } }
            target(piece)
        }
    }
}
