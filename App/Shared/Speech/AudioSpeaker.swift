import AVFoundation
import Foundation
import Voices

/// Plays speech from a service or an on-device model sentence by sentence, prefetching the next ones, and reports
/// sentence and word progress to the narrator.
final class AudioSpeaker: NSObject, AVAudioPlayerDelegate {
    /// One part's speech with its player, decoded and ready to start.
    private nonisolated struct Ready: @unchecked Sendable {
        let clip: SpeechClip
        let player: AVAudioPlayer?
    }

    /// One part being fetched: its speech as it comes, and the player made once it came whole; nil when it
    /// streams and is played as it comes.
    private struct Fetch {
        let speech: LiveSpeech
        let ready: Task<Ready?, Error>

        func cancel() {
            ready.cancel()
            speech.cancel()
        }
    }

    /// One sentence: the parts it was cut into for the engine, each fetched on its own.
    private struct Item {
        var token: Int
        /// The silence after it: longer after a paragraph.
        var pause: TimeInterval
        /// Where each part starts in the sentence's text, and its speech being fetched and readied.
        var parts: [(offset: Int, text: String, fetch: Fetch)]
    }

    var onStart: (Int) -> Void = { _ in }
    /// A sentence and the place in its text of the word being said.
    var onWord: (Int, Int) -> Void = { _, _ in }
    var onFinish: (Int) -> Void = { _ in }
    /// The speech of a sentence could not be made: its token and why.
    var onError: (Int, Error) -> Void = { _, _ in }
    /// Playback speed, 0.5 to 3.
    var rate: Float = 1 {
        didSet {
            player?.rate = rate
            streamOutput?.rate = rate
        }
    }
    /// Silence after each sentence.
    var pause: TimeInterval = 0.2

    private var queue: [Item] = []
    private var player: AVAudioPlayer?
    /// The audio engine streamed parts play through, made with the first one and kept.
    private var streamOutput: EnginePCMOutput?
    /// The part playing as it streams, and the task that feeds it.
    private var streamer: ChunkPlayer?
    private var streaming: Task<Void, Never>?
    /// The part of the first sentence being played.
    private var part = 0
    private var timings: [WordTiming] = []
    private var lastWord = -1
    /// True from the moment a sentence is taken up until its silence after it is over.
    private var busy = false
    private var paused = false
    private var ticker: Task<Void, Never>?
    private var gap: Task<Void, Never>?
    /// Counts stops, so speech that arrives after a stop is not played.
    private var generation = 0

    /// Starts fetching the speech for a sentence and plays it in its turn.
    func enqueue(token: Int, requests: [(offset: Int, request: SynthesisRequest)], pause: TimeInterval? = nil) {
        let parts = requests.map { entry in
            (offset: entry.offset, text: entry.request.text, fetch: Self.fetch(entry.request))
        }
        queue.append(Item(token: token, pause: pause ?? self.pause, parts: parts))
        if !busy, !paused { playNext() }
    }

    private func playNext() {
        guard let first = queue.first, part < first.parts.count else { return }
        busy = true
        let mine = generation, token = first.token, index = part
        Task {
            do {
                guard let ready = try await first.parts[index].fetch.ready.value else {
                    guard mine == generation, queue.first?.token == token, part == index else { return }
                    stream(first.parts[index], token: token, index: index)
                    return
                }
                guard mine == generation, queue.first?.token == token, part == index else { return }
                start(ready.clip, player: ready.player, offset: first.parts[index].offset, text: first.parts[index].text,
                      token: token, index: index)
            } catch {
                guard mine == generation, !(error is CancellationError) else { return }
                failCurrent(token: token, error: error)
            }
        }
    }

    /// Plays a part's whole clip through its player and follows its words.
    private func start(_ clip: SpeechClip, player: AVAudioPlayer?, offset: Int, text: String, token: Int, index: Int) {
        if index == 0 {
            onStart(token)
            guard queue.first?.token == token else { return } // The chapter timer may have stopped playback.
        }
        guard !clip.audio.isEmpty, let player, player.duration > 0 else {
            self.player = nil
            finishedPart()
            return
        }
        player.rate = rate
        player.delegate = self
        self.player = player
        // An engine that says nothing of its words is followed by a guess from the words' lengths.
        let words = clip.timings.isEmpty ? Timings.estimated(text: text, duration: player.duration) : clip.timings
        timings = words.map { WordTiming(offset: $0.offset + offset, length: $0.length, start: $0.start, end: $0.end) }
        lastWord = -1
        if !paused {
            guard player.play() else {
                self.player = nil
                finishedPart()
                return
            }
        }
        tick()
    }

    /// How many times a part is played again from its start after the audio route or format changed under it.
    private static let replays = 3

    /// Plays a part as its samples arrive. Its words are followed once its whole clip is in. `attempt` counts the
    /// times it was played again after an interruption.
    private func stream(_ entry: (offset: Int, text: String, fetch: Fetch), token: Int, index: Int, attempt: Int = 0) {
        let output = streamOutput ?? EnginePCMOutput()
        streamOutput = output
        output.rate = rate
        let streamer = ChunkPlayer(output: output)
        self.streamer = streamer
        let mine = generation
        timings = []
        lastWord = -1
        streamer.onFirstSound = { [weak self] in
            guard let self, mine == generation else { return }
            // a part played again after an interruption had its start told already
            if index == 0, attempt == 0 { onStart(token) }
        }
        streamer.onClip = { [weak self] clip in
            guard let self, mine == generation else { return }
            let words = clip.timings.isEmpty ? Timings.estimated(text: entry.text, duration: ClipBridge.duration(of: clip)) : clip.timings
            timings = words.map { WordTiming(offset: $0.offset + entry.offset, length: $0.length, start: $0.start, end: $0.end) }
            tick()
        }
        if paused { streamer.pause() }
        streaming = Task {
            do {
                let outcome = try await streamer.play(entry.fetch.speech.pieces())
                guard mine == generation, self.streamer === streamer else { return }
                self.streamer = nil
                if case .whole(let clip) = outcome {
                    // no samples came before the clip: it is played as a clip instead of being skipped
                    let player = try Self.player(for: clip)
                    start(clip, player: player, offset: entry.offset, text: entry.text, token: token, index: index)
                    return
                }
                finishedPart()
            } catch is PCMOutputInterrupted where attempt < Self.replays {
                guard mine == generation, self.streamer === streamer else { return }
                self.streamer = nil
                // The route or format changed and the rest of the part was lost: it is played again from its
                // start, since its pieces are kept, and stays paused if it was.
                stream(entry, token: token, index: index, attempt: attempt + 1)
            } catch {
                guard mine == generation, !(error is CancellationError) else { return }
                self.streamer = nil
                failCurrent(token: token, error: error)
            }
        }
    }

    private func failCurrent(token: Int, error: Error) {
        ticker?.cancel()
        gap?.cancel()
        player?.stop()
        player = nil
        if queue.first?.token == token {
            let failed = queue.removeFirst()
            for entry in failed.parts { entry.fetch.cancel() }
            part = 0
        }
        busy = false
        onError(token, error)
        if !paused, !busy, !queue.isEmpty { playNext() }
    }

    /// A player handed to the main actor; it is only compared there, never used from another thread.
    private nonisolated struct Held: @unchecked Sendable { let player: AVAudioPlayer }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        // The player is held until the main actor looks at it, so it cannot be mistaken for a newer one.
        let held = Held(player: player)
        Task { @MainActor in self.finishedPart(of: held.player) }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let held = Held(player: player)
        Task { @MainActor in self.finishedPart(of: held.player) }
    }

    /// A player is done. Only the one playing now counts: a player stopped before its word arrived belongs to
    /// speech that is gone.
    private func finishedPart(of finished: AVAudioPlayer) {
        guard player === finished else { return }
        player = nil
        finishedPart()
    }

    /// The part playing now is over: the next part, or the silence after the sentence and the next one.
    private func finishedPart() {
        ticker?.cancel()
        guard let first = queue.first else {
            busy = false
            return
        }
        part += 1
        if part < first.parts.count {
            playNext()
            return
        }
        // The sentence is over: the silence after it, then the next one.
        let mine = generation
        gap = Task {
            try? await Task.sleep(for: .seconds(first.pause))
            guard mine == generation, !Task.isCancelled else { return }
            queue.removeFirst()
            part = 0
            busy = false
            onFinish(first.token)
            if !paused, !busy { playNext() }
        }
    }

    /// Follows the voice word by word while a part plays.
    private func tick() {
        ticker?.cancel()
        let clipPlayer = player
        guard !paused, clipPlayer != nil || !timings.isEmpty, let token = queue.first?.token else { return }
        let end = clipPlayer?.duration ?? .infinity
        ticker = Task {
            while !Task.isCancelled, let time = clipPlayer?.currentTime ?? streamer?.output.currentTime {
                if let index = timings.lastIndex(where: { $0.start <= time }), index != lastWord {
                    lastWord = index
                    onWord(token, timings[index].offset)
                }
                // A player resumed at the end can keep reporting playback without sending its finish callback.
                if let clipPlayer, time >= end {
                    try? await Task.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled, !paused, player === clipPlayer else { return }
                    if clipPlayer.currentTime >= end {
                        clipPlayer.stop()
                        finishedPart(of: clipPlayer)
                        return
                    }
                }
                // Check every 60 ms of clip time so short words are followed at higher rates.
                try? await Task.sleep(for: .milliseconds(60) / Double(max(rate, 1)))
            }
        }
    }

    func pauseSpeaking() {
        paused = true
        ticker?.cancel()
        player?.pause()
        streamer?.pause()
    }

    /// Goes on after a pause; false when there was nothing to go on with.
    @discardableResult
    func continueSpeaking() -> Bool {
        paused = false
        if let player {
            guard player.duration > 0, player.play() else {
                self.player = nil
                finishedPart()
                return true
            }
            tick()
            return true
        }
        if let streamer {
            streamer.resume()
            tick()
            return true
        }
        if !busy, !queue.isEmpty {
            playNext()
            return true
        }
        return busy
    }

    func stop() {
        generation += 1
        ticker?.cancel()
        gap?.cancel()
        player?.stop()
        player = nil
        streaming?.cancel()
        streaming = nil
        streamer = nil
        streamOutput?.stop()
        for item in queue { for part in item.parts { part.fetch.cancel() } }
        queue = []
        part = 0
        busy = false
        paused = false
    }

    var isEmpty: Bool { queue.isEmpty }

    nonisolated static func typeHint(_ format: String) -> String? {
        switch format.lowercased() {
        case "mp3": AVFileType.mp3.rawValue
        case "wav": AVFileType.wav.rawValue
        case "m4a", "aac": AVFileType.m4a.rawValue
        case "caf": AVFileType.caf.rawValue
        default: nil
        }
    }

    /// Starts fetching a part, and makes its player off the main actor once its speech is there whole, decoding
    /// its start so it plays without stalling scrolling. Speech that streams has no player: it is played as it comes.
    private static func fetch(_ request: SynthesisRequest) -> Fetch {
        let speech = speech(request)
        let ready = Task.detached(priority: .userInitiated) { () -> Ready? in
            let first = try await withTaskCancellationHandler {
                try await Self.firstPiece(of: speech)
            } onCancel: { speech.cancel() }
            guard case .clip(let clip) = first else { return nil }
            return Ready(clip: clip, player: try Self.player(for: clip))
        }
        return Fetch(speech: speech, ready: ready)
    }

    /// A player for a whole clip, its start decoded; nil for a clip with no audio.
    private nonisolated static func player(for clip: SpeechClip) throws -> AVAudioPlayer? {
        guard !clip.audio.isEmpty else { return nil }
        let player = try AVAudioPlayer(data: clip.audio, fileTypeHint: Self.typeHint(clip.format))
        player.enableRate = true
        player.prepareToPlay()
        return player
    }

    private nonisolated static func firstPiece(of speech: LiveSpeech) async throws -> SpeechPiece {
        for try await piece in speech.pieces() { return piece }
        throw CancellationError()
    }

    /// The speech for a request as it is made. A failure that is not a service's answer (a model on the device,
    /// a session that ended) before anything was heard is asked again once after a moment, so one dropped answer
    /// does not stop the book. A service's failure already went through its retries, so it is not tried again.
    private static func speech(_ request: SynthesisRequest) -> LiveSpeech {
        LiveSpeech { emit in
            let live = LiveSink(emit)
            let clip: SpeechClip
            do {
                clip = try await VoiceLibrary.shared.clip(for: request, live: live)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error where error is APIError || error is EngineError || live.heard {
                throw error
            } catch {
                try await Task.sleep(for: .seconds(1))
                clip = try await VoiceLibrary.shared.clip(for: request, live: live)
            }
            emit(.clip(clip))
        }
    }

    private nonisolated static let clausePunctuation = CharacterSet(charactersIn: ",;:—–、，；：。！？")

    /// Cuts a sentence that is too long for one request at the last space or clause punctuation before the limit,
    /// aligning any fallback cut to a composed character boundary so surrogate pairs and combining marks stay whole.
    nonisolated static func parts(of text: String, limit: Int) -> [(offset: Int, text: String)] {
        let source = text as NSString
        guard limit > 0, source.length > limit else { return [(0, text)] }
        var result: [(Int, String)] = []
        var start = 0
        while source.length - start > limit {
            let window = NSRange(location: start, length: limit)
            let punctuation = source.rangeOfCharacter(from: clausePunctuation, options: .backwards, range: window)
            var cut = punctuation
            if cut.location == NSNotFound || cut.location < start + limit / 2 {
                let space = source.rangeOfCharacter(from: .whitespaces, options: .backwards, range: window)
                if space.location != NSNotFound, space.location >= start + limit / 4 {
                    cut = space
                } else if punctuation.location != NSNotFound, punctuation.location >= start + limit / 4 {
                    cut = punctuation
                } else {
                    cut = NSRange(location: NSNotFound, length: 0)
                }
            }
            let end: Int
            if cut.location != NSNotFound, NSMaxRange(cut) > start {
                let boundary = NSMaxRange(cut)
                if boundary < source.length {
                    let composed = source.rangeOfComposedCharacterSequence(at: boundary - 1)
                    end = max(boundary, NSMaxRange(composed))
                } else {
                    end = source.length
                }
            } else {
                let target = start + limit
                let composed = source.rangeOfComposedCharacterSequence(at: target)
                end = composed.location > start ? composed.location : NSMaxRange(composed)
            }
            result.append((start, source.substring(with: NSRange(location: start, length: end - start))))
            start = end
        }
        if start < source.length {
            result.append((start, source.substring(from: start)))
        }
        return result
    }
}
