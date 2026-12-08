import AVFoundation
import Foundation

/// Our bridge between the ported LiveKit pieces and the rest of the package: errors, clip lengths, times and
/// the Retry-After wait. Nothing here is from LiveKit.
public enum ClipBridge {
    /// An engine's error as the `APIError` the retry loop reads. Cancellation and errors that already are
    /// `APIError` pass through.
    public static func apiError(_ error: any Error) -> any Error {
        switch error {
        case is APIError, is CancellationError:
            return error
        case let engine as EngineError:
            switch engine {
            case .unauthorized(let message):
                return APIError.status(message.isEmpty ? "unauthorized" : message, statusCode: 401, cause: engine)
            case .rateLimited(let wait):
                var api = APIError.status("rate limited", statusCode: 429, cause: engine)
                api.retryAfter = wait
                return api
            case .service(let code, let message):
                return APIError.status(message, statusCode: code, cause: engine)
            case .badResponse(let message):
                return APIError(message, cause: engine)
            case .notConfigured, .unsupported:
                return APIError(engine.localizedDescription, retryable: false, cause: engine)
            }
        case let url as URLError:
            return apiError(url)
        default:
            return error
        }
    }

    /// A URL error as the retry loop reads it. With no network at all the request is not tried again: the
    /// retries would only wait, and the fallback voice should take over at once.
    public static func apiError(_ url: URLError) -> any Error {
        switch url.code {
        case .cancelled: return CancellationError()
        case .timedOut: return APIError.timeout(cause: url)
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
            return APIError.connection("No connection to the internet.", retryable: false, cause: url)
        default: return APIError.connection(cause: url)
        }
    }

    /// The longest `Retry-After` that is waited for, in seconds. A longer one is ignored and LiveKit's interval is
    /// waited instead, so a sentence never waits minutes in silence.
    public static let longestRetryAfter = 30.0

    /// The retry wait: the service's `Retry-After` when it gave a usable one, otherwise LiveKit's interval.
    public static let honouringRetryAfter: RetryLoop.Delay = { error, interval in
        guard let wait = error.retryAfter, wait.isFinite, wait >= 0, wait <= longestRetryAfter else { return interval }
        return wait
    }

    /// True when a clip has some audio: the retry loop's "no audio" check, without decoding anything.
    public static func hasAudio(_ clip: SpeechClip) -> Bool {
        if clip.audio.isEmpty { return false }
        // a WAV header with no samples
        if clip.audio.prefix(4) == Data("RIFF".utf8), let length = Audio.wavDuration(clip.audio) { return length > 0 }
        if clip.audio.count <= 44, clip.audio.prefix(4) == Data("RIFF".utf8) { return false }
        return true
    }

    /// A clip's length in seconds: from a WAV header, from the decoder for other formats, else from the last
    /// word time. Audio whose length cannot be read still counts as some audio, so the retry loop's "no audio"
    /// check fails only for an empty clip.
    public static func duration(of clip: SpeechClip) -> Double {
        if clip.audio.isEmpty { return 0 }
        if let wav = Audio.wavDuration(clip.audio) { return wav }
        // a WAV header with no samples
        if clip.audio.count <= 44, clip.audio.prefix(4) == Data("RIFF".utf8) { return 0 }
        if clip.format != "wav", let player = try? AVAudioPlayer(data: clip.audio), player.duration > 0 {
            return player.duration
        }
        if let end = clip.timings.map(\.end).max(), end > 0 { return end }
        return .leastNonzeroMagnitude
    }

    /// The encoding of a whole clip.
    public static func encoding(of clip: SpeechClip) -> AudioEncoding {
        switch clip.format {
        case "mp3": .mp3
        case "opus", "ogg": .opus
        case "aac", "m4a": .aac
        case "flac": .flac
        default: .wav
        }
    }

    /// One synthesis of a cloud engine with LiveKit's retry loop (`ChunkedStream._main_task`).
    public static func synthesize(_ engine: any CloudEngine, _ request: SynthesisRequest, credentials: Credentials,
                                  transport: any HTTPTransport, options: APIConnectOptions = .default,
                                  sleep: @escaping RetryLoop.Sleep = RetryLoop.taskSleep,
                                  delay: @escaping RetryLoop.Delay = ClipBridge.honouringRetryAfter,
                                  onError: RetryLoop.ErrorHandler? = nil) async throws -> SpeechClip {
        try await synthesize(text: request.text, options: options, sleep: sleep, delay: delay, onError: onError) {
            try await engine.synthesize(request, credentials: credentials, transport: transport)
        }
    }

    /// The retry loop around any clip-making closure, with its errors mapped to `APIError`. A 499 gives an
    /// empty clip, as upstream gives no audio.
    nonisolated(nonsending) public static func synthesize(text: String, options: APIConnectOptions,
                                  sleep: @escaping RetryLoop.Sleep = RetryLoop.taskSleep,
                                  delay: @escaping RetryLoop.Delay = ClipBridge.honouringRetryAfter,
                                  onError: RetryLoop.ErrorHandler? = nil,
                                  _ make: () async throws -> SpeechClip) async throws -> SpeechClip {
        let clip = try await RetryLoop.chunked(inputText: text, options: options, sleep: sleep, delay: delay, onError: onError,
                                               pushedDuration: { hasAudio($0) ? 1 : 0 }) { _ in
            do {
                return try await make()
            } catch {
                throw apiError(error)
            }
        }
        return clip ?? SpeechClip(audio: Data(), format: "wav")
    }

    // MARK: Times

    /// Words with times (seconds) placed in the text as `WordTiming`, UTF-16 offsets. Words without a start time
    /// are skipped; a word without an end ends where the next one starts.
    public static func wordTimings(_ words: [TimedString], in text: String) -> [WordTiming] {
        let timed = words.enumerated().compactMap { index, word -> (text: String, start: Double, end: Double)? in
            guard let start = word.startTime else { return nil }
            let end = word.endTime ?? words.dropFirst(index + 1).first(where: { $0.startTime != nil })?.startTime ?? start
            return (word.text, start, end)
        }
        return Timings.place(words: timed, in: text)
    }

    /// Characters with times (seconds), as ElevenLabs-style alignments give them, grouped into words.
    public static func characterTimings(_ characters: [TimedString], in text: String) -> [WordTiming] {
        let usable = characters.filter { $0.startTime != nil }
        return Timings.words(text: text, characters: usable.map(\.text), starts: usable.map { $0.startTime ?? 0 },
                             ends: usable.map { $0.endTime ?? $0.startTime ?? 0 })
    }

    /// A code point offset (as the ported tokenizers give) as a UTF-16 offset into the same text.
    public static func utf16Offset(ofScalar offset: Int, in text: String) -> Int {
        guard offset > 0 else { return 0 }
        let scalars = text.unicodeScalars
        guard let index = scalars.index(scalars.startIndex, offsetBy: offset, limitedBy: scalars.endIndex) else { return text.utf16.count }
        return text.utf16.distance(from: text.utf16.startIndex, to: index.samePosition(in: text.utf16) ?? text.utf16.endIndex)
    }

    /// A span from a ported tokenizer as an `NSRange` of the text.
    public static func range(of span: TokenSpan, in text: String) -> NSRange {
        let start = utf16Offset(ofScalar: span.start, in: text)
        let end = utf16Offset(ofScalar: span.end, in: text)
        return NSRange(location: start, length: max(0, end - start))
    }

    // MARK: Clips from pieces

    /// Raw 16-bit samples gathered from a stream, as a WAV clip with its word times.
    public static func clip(pcm: Data, sampleRate: Int, channels: Int = 1, text: String, words: [TimedString] = [],
                            characters: [TimedString] = []) -> SpeechClip {
        let audio = Audio.wav(pcm16: pcm, sampleRate: sampleRate, channels: channels)
        var timings = words.isEmpty ? characterTimings(characters, in: text) : wordTimings(words, in: text)
        if timings.isEmpty, let length = Audio.wavDuration(audio) { timings = Timings.estimated(text: text, duration: length) }
        return SpeechClip(audio: audio, format: "wav", timings: timings)
    }

    /// Encoded pieces (MP3 frames, for example) joined into one clip.
    public static func clip(encoded pieces: [Data], format: String, text: String, words: [TimedString] = [],
                            characters: [TimedString] = []) -> SpeechClip {
        let audio = pieces.reduce(into: Data()) { $0.append($1) }
        var clip = SpeechClip(audio: audio, format: format,
                              timings: words.isEmpty ? characterTimings(characters, in: text) : wordTimings(words, in: text))
        if clip.timings.isEmpty {
            let length = duration(of: clip)
            if length > .leastNonzeroMagnitude { clip.timings = Timings.estimated(text: text, duration: length) }
        }
        return clip
    }
}
