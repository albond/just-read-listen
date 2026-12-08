import Foundation

/// The one place that lists every engine: the one-clip engine of each service and the way it streams.
/// Engines are created lazily by factories and kept.
public final class EngineRegistry: Sendable {
    public static let shared = EngineRegistry()

    /// Every service a user can connect with a key, in the order they are offered.
    public static let services: [EngineKind] = [
        .elevenLabs, .openAI, .google, .gemini, .polly, .azure, .deepgram, .cartesia, .inworld,
        .xAI, .groq, .rime, .hume, .lmnt, .fishAudio, .miniMax, .speechify, .resemble, .neuphonic, .sarvam, .liveKit,
    ]

    /// Services whose one engine both makes clips and streams.
    static let combined: Set<EngineKind> = [.xAI, .rime, .fishAudio, .miniMax, .speechify, .resemble, .neuphonic, .sarvam, .liveKit]

    private let clouds = LazyRegistry<EngineKind>(name: "cloud")
    private let streams = LazyRegistry<EngineKind>(name: "stream")

    public init() {
        Self.registerClouds(clouds)
        let clouds = clouds
        // A combined engine streams as itself, so it has no streaming entry of its own.
        for kind in Self.services where !Self.combined.contains(kind) {
            if let dedicated = Self.dedicatedStream(kind) {
                streams.register(kind, dedicated)
            } else {
                // Google streams only over gRPC, and OpenAI, Groq, Hume and LMNT answer one request per clip; a
                // few sentences at once, as the reader keeps a few ahead.
                streams.register(kind) { () -> (any StreamingEngine)? in
                    clouds.value(kind, as: (any CloudEngine).self).map { ChunkedStreamingEngine($0, maxInFlight: 3) }
                }
            }
        }
    }

    private static func registerClouds(_ registry: LazyRegistry<EngineKind>) {
        func add(_ kind: EngineKind, _ make: @escaping @Sendable () -> any CloudEngine) {
            registry.register(kind) { () -> (any CloudEngine)? in make() }
        }
        add(.elevenLabs) { ElevenLabsEngine() }
        add(.google) { GoogleEngine() }
        add(.gemini) { GeminiEngine() }
        add(.polly) { PollyEngine() }
        add(.azure) { AzureEngine() }
        add(.deepgram) { DeepgramEngine() }
        add(.cartesia) { CartesiaEngine() }
        add(.inworld) { InworldEngine() }
        add(.openAI) { OpenAIEngine() }
        add(.groq) { GroqEngine() }
        add(.hume) { HumeEngine() }
        add(.lmnt) { LMNTEngine() }
        add(.xAI) { XAIEngine() }
        add(.rime) { RimeEngine() }
        add(.fishAudio) { FishAudioEngine() }
        add(.miniMax) { MiniMaxEngine() }
        add(.speechify) { SpeechifyEngine() }
        add(.resemble) { ResembleEngine() }
        add(.neuphonic) { NeuphonicEngine() }
        add(.sarvam) { SarvamEngine() }
        add(.liveKit) { LiveKitInferenceEngine() }
    }

    private static func dedicatedStream(_ kind: EngineKind) -> (@Sendable () -> (any StreamingEngine)?)? {
        switch kind {
        case .elevenLabs: { ElevenLabsStreamingEngine() }
        case .cartesia: { CartesiaStreamingEngine() }
        case .deepgram: { DeepgramStreamingEngine() }
        case .inworld: { InworldStreamingEngine() }
        case .azure: { AzureStreamingEngine() }
        case .polly: { PollyStreamingEngine() }
        case .gemini: { GeminiStreamingEngine() }
        default: nil
        }
    }

    /// The engine that makes one clip per request, built when first asked for; nil for a service switched off.
    public func cloud(_ kind: EngineKind) -> (any CloudEngine)? { clouds.value(kind) }

    /// The engine that keeps a connection and speaks segment after segment, built when first asked for; nil for
    /// a service switched off.
    public func streaming(_ kind: EngineKind) -> (any StreamingEngine)? {
        guard clouds.isEnabled(kind) else { return nil }
        // the same engine as the clip one, so both share its pooled sockets
        if Self.combined.contains(kind) { return cloud(kind) as? any StreamingEngine }
        return streams.value(kind)
    }

    /// Closes the connections and clients kept for a service, as when its key is removed or changed. An engine
    /// never built has nothing to close and is not built for it.
    public func forget(_ kind: EngineKind) async {
        let engine: (any StreamingEngine)? = Self.combined.contains(kind)
            ? clouds.existing(kind, as: (any CloudEngine).self) as? any StreamingEngine
            : streams.existing(kind)
        await engine?.forget()
    }

    public func isEnabled(_ kind: EngineKind) -> Bool { clouds.isEnabled(kind) }

    /// Switches a service on or off. Off closes what its engines hold and lets go of them; they are not built
    /// again until it is on and asked for.
    public func setEnabled(_ on: Bool, for kind: EngineKind) async {
        guard !on else {
            clouds.setEnabled(true, for: kind)
            streams.setEnabled(true, for: kind)
            return
        }
        await forget(kind)
        clouds.setEnabled(false, for: kind)
        streams.setEnabled(false, for: kind)
    }

    /// The services whose engines are built now, as a debug count of what is in memory.
    public var builtServices: Set<EngineKind> { clouds.builtKeys.union(streams.builtKeys) }

    /// Engine values in memory now, clip and streaming ones; a combined engine is one value used both ways.
    public var builtEngines: Int { clouds.builtCount + streams.builtCount }

    /// How many times engine factories ran, over the registry's life.
    public var engineBuilds: Int { clouds.totalBuilds + streams.totalBuilds }

    /// How many times one service's engines were built.
    public func buildCount(_ kind: EngineKind) -> (cloud: Int, streaming: Int) {
        (clouds.buildCount(kind), streams.buildCount(kind))
    }

    /// Builds every engine of every service that is on, as the registry once did at launch. For the debug count
    /// and tests only.
    public func buildAll() {
        for kind in Self.services {
            _ = cloud(kind)
            _ = streaming(kind)
        }
    }
}
