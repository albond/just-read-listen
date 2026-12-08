import AVFoundation
import MediaPlayer
import NaturalLanguage
import Observation
import ReaderCore
import SwiftUI
import Voices
import WatchLink
#if os(iOS) || os(visionOS) || os(tvOS)
import UIKit
private typealias PlatformImage = UIImage
#else
import AppKit
private typealias PlatformImage = NSImage
#endif

/// Reads the book aloud, sentence by sentence, from wherever the reader asks: with the system's voices, or with
/// speech made by a connected service or a model on the device. The text
/// follows the voice: the sentence being read is marked, and the page turns or the column scrolls when the voice
/// reaches the end of the screen. It goes on with the screen off and answers the lock screen and headphones.
@Observable
final class Narrator: NSObject {
    #if DEBUG && os(iOS)
    @ObservationIgnored private(set) var finishedPiecesForTests = 0
    #endif
    /// True from "Listen from here" until it is stopped, paused or not.
    private(set) var speaking = false {
        didSet {
            #if DEBUG
            if speaking != oldValue, UITestMode.isOn { UITestVoices.shared.speaking += speaking ? 1 : -1 }
            #endif
        }
    }
    private(set) var paused = false
    /// The sentence being read, and the same as a passage to mark in the text.
    private(set) var current: SpokenSentence?
    private(set) var currentMark: Highlight?
    /// The part of `currentMark` the voice has said, through the word it is on: it grows word by word, so the mark
    /// moves with the voice instead of standing still for a whole sentence. Nil before the first word.
    private(set) var currentSaid: Highlight?
    @ObservationIgnored private var lastWord: Int?
    /// The voice that is reading.
    private(set) var voiceName = ""
    /// What went wrong the last time a service or a model was asked for speech while reading; cleared by the next start.
    private(set) var problem: String?
    /// What went wrong when a voice was to be heard in the Listen sheet.
    private(set) var previewProblem: String?
    /// The sleep timer, nil when none is set. One set before the reading starts counts from the start. Set it with
    /// `setSleep(_:settings:)`, which also keeps a custom one as the last custom choice.
    private(set) var sleep: SleepChoice? { didSet { armSleep() } }
    /// When the sleep timer stops the voice, for the timers that count minutes.
    private(set) var sleepEnds: Date?
    /// The chapters a timer that counts chapters leaves the voice to read.
    private(set) var sleepChapters: SleepChapters?

    @ObservationIgnored weak var model: ReaderModel?
    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    /// The sentences of the chapters being read, by chapter.
    @ObservationIgnored private var chapters: [Int: [SpokenSentence]] = [:]
    /// The next sentence to hand to the voice: its chapter and its place among that chapter's sentences.
    @ObservationIgnored private var cursor = (chapter: 0, index: 0)
    /// The chapter whose first sentence was said already, carried with the last of the page before: the voice
    /// starts that page at its second sentence.
    @ObservationIgnored private var carriedInto: Int?
    /// Sentences handed to the voice and not finished yet, by their number: each with its place among its chapter's
    /// sentences, and where the words the voice says (the rules for speech applied) came from in its text.
    @ObservationIgnored private var queued: [Int: (sentence: SpokenSentence, index: Int, said: ReplacementMap)] = [:]
    /// The place of `current` among its chapter's sentences, as it was handed to the voice.
    @ObservationIgnored private var currentIndex: Int?
    /// The system may announce the next utterance while finishing a word-boundary pause.
    @ObservationIgnored private var startWhilePaused: Int?
    /// The number of each sentence handed to the system's voice.
    @ObservationIgnored private var utterances: [ObjectIdentifier: Int] = [:]
    @ObservationIgnored private var nextToken = 0
    /// Plays speech made by a service or a model on the device.
    @ObservationIgnored private let audio = AudioSpeaker()
    /// The voice of a service or a model to read with; nil when the system's voice reads.
    @ObservationIgnored private var other: VoiceInfo?
    /// The chosen voice failed and the system's voice reads on, as the fallback setting asks, until reading stops.
    @ObservationIgnored private var fellBack = false
    @ObservationIgnored private var otherLanguage = "en"
    @ObservationIgnored private var otherPitch = 0
    @ObservationIgnored private var otherLimit = 1000
    @ObservationIgnored private var loading = false
    @ObservationIgnored private var voice: AVSpeechSynthesisVoice?
    /// The language is Auto: a sentence the book says is in another language is read by a voice of that language, the
    /// best one the system has for it.
    @ObservationIgnored private var followsBookLanguage = false
    @ObservationIgnored private var voicesByLanguage: [String: AVSpeechSynthesisVoice?] = [:]

    /// The system voice for a sentence: the chosen one, unless the book says the sentence is in another language and
    /// the language is Auto.
    private func voice(for sentence: SpokenSentence) -> AVSpeechSynthesisVoice? {
        guard followsBookLanguage, let language = sentence.language,
              let code = Locale.Language(identifier: language).languageCode?.identifier,
              let own = voice.flatMap({ Locale.Language(identifier: $0.language).languageCode?.identifier }), code != own else { return voice }
        if let known = voicesByLanguage[language] { return known ?? voice }
        let found = Self.voices(for: language).first ?? AVSpeechSynthesisVoice(language: language)
        voicesByLanguage[language] = found
        return found ?? voice
    }
    @ObservationIgnored private var rate: Float = AVSpeechUtteranceDefaultSpeechRate
    @ObservationIgnored private var pitch: Float = 1
    @ObservationIgnored private var pause: TimeInterval = 0.2
    /// Silence after the last piece of a paragraph.
    @ObservationIgnored private var paragraphPause: TimeInterval = 0.6
    /// How much is read at a time; the chapters are cut again when it changes.
    @ObservationIgnored private var unit: SpeechUnit = .sentence
    /// In a book of pages, the running heads, running feet and page numbers are passed over.
    @ObservationIgnored private var skipsPageLines = true
    @ObservationIgnored private var otherSounds = OtherSounds.pause
    /// Whether the reading was paused by an audio interruption, so its end may resume it.
    @ObservationIgnored private var interruption = InterruptionPause()
    /// Waits for the system to let the audio session go active again; cancelled by a pause, a start or a stop.
    @ObservationIgnored private var activation: Task<Void, Never>?
    /// Where the last reading was when it stopped: the start of the sentence being read. "Listen from here" goes
    /// on from it when it is on the screen. Kept while the book is open.
    @ObservationIgnored private(set) var lastStopped: (chapter: Int, place: (block: Int, offset: Int))?
    @ObservationIgnored private var sleepPauses = false
    /// The sleep timer has run out: the reading ends when the piece being read is over.
    @ObservationIgnored private var endAfterPiece = false
    /// Counts the times the chapters' pieces were thrown away, so a cut made before that is not kept.
    @ObservationIgnored private var cutVersion = 0
    /// Times in a row the watch had to start the system's voice again; it gives up after a few.
    @ObservationIgnored private var revivals = 0
    /// Watches the system's voice: it can fall silent without a word, and the reading then starts the piece again.
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    @ObservationIgnored private var lastVoiceSignal = ContinuousClock.now
    @ObservationIgnored private var speed: Double = 1
    /// The book is read in translation and the next sentence's paragraph has no translation yet: the voice waits
    /// for it (`translationArrived`) rather than read the original.
    @ObservationIgnored private var waitsForTranslation = false
    /// Where the next sentence to hand to the voice starts, to find it again in a chapter cut anew from its
    /// translation.
    @ObservationIgnored private var seek: (chapter: Int, block: Int, offset: Int)?
    @ObservationIgnored private var sleepTask: Task<Void, Never>?
    @ObservationIgnored private var artwork: MPMediaItemArtwork?
    @ObservationIgnored private var lastNowPlaying: (chapter: Int, at: ContinuousClock.Instant)?
    @ObservationIgnored private var artworkURL: URL?
    @ObservationIgnored private var artworkCache: [URL: MPMediaItemArtwork] = [:]
    @ObservationIgnored private var artworkOrder: [URL] = []
    @ObservationIgnored private var artworkTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    /// Counts starts and stops, so a start that waited for a chapter does nothing when another came meanwhile.
    @ObservationIgnored private var generation = 0
    /// The last sentences handed to the voice, kept alive so a late word from a stopped one is never taken for a new one.
    @ObservationIgnored private var recent: [AVSpeechUtterance] = []

    /// How many sentences wait with the voice, so it never stops to wait for the next one.
    private static let ahead = 3
    private static let maxCachedArtworks = 8

    override init() {
        super.init()
        synthesizer.delegate = self
        audio.onStart = { [weak self] token in self?.started(token) }
        audio.onWord = { [weak self] token, location in self?.speaking(token, at: location) }
        audio.onFinish = { [weak self] token in self?.finished(token) }
        audio.onError = { [weak self] token, error in self?.failed(error, token: token) }
        // A book is open: the system's voices are read now, away from the main thread, so they are there by the time
        // Listen is tapped.
        SystemVoices.shared.load()
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: Voices

    /// The language to read in: the one chosen, or the book's own, or the one its text is written in. A book read in
    /// translation is read in the language it is translated into, by a voice of that language.
    func language(settings: AppSettings) -> String {
        if let target = model?.translated?.target { return target }
        return settings.speechLanguage.isEmpty ? autoLanguage() : settings.speechLanguage
    }

    /// The last automatic language, by the book's language and the sampled text, so a view that asks many times
    /// does not run the detection each time.
    @ObservationIgnored private var autoLanguageCache: (metadata: String?, sample: String, language: String)?

    /// The language the text is written in, detected from its letters, falling back to the book's language.
    func autoLanguage() -> String {
        // A translation is in its target language, though some paragraphs may still show their original.
        if let target = model?.translated?.target { return target }
        let book = model?.content?.metadata.language?.trimmingCharacters(in: .whitespaces)
        let metadata = book?.isEmpty == false ? book : nil
        // A few thousand letters, more than the detector samples, so headings and numbers do not leave it short.
        var sample = ""
        for block in model?.blocks ?? [] {
            sample += block.plainText
            sample += " "
            if sample.utf16.count > 8000 { break }
        }
        if let cached = autoLanguageCache, cached.metadata == metadata, cached.sample == sample { return cached.language }
        let language: String
        let found = LetterLanguage.detect(sample, metadata: metadata, options: .forBook(metadata: metadata))
        let text = found.map { Locale.Language(identifier: $0.language) }
        let named = metadata.map(Locale.Language.init(identifier:))
        // A tag that names no language (no script resolves for it, or `und` and its kin) does not hold the text back.
        let bookScript = named?.script.flatMap { script in
            ["und", "mul", "zxx", "mis"].contains(named?.languageCode?.identifier ?? "") ? nil : script
        }
        if let found, let text, bookScript == nil || bookScript == text.script {
            if let metadata, metadata.contains(where: { $0 == "-" || $0 == "_" }), named?.languageCode == text.languageCode {
                language = metadata
            } else {
                // The detector's codes as the system voices name them.
                language = switch found.language {
                case "zh": "zh-CN"
                case "zh-Hant": "zh-TW"
                case "yue-Hans": "yue"
                case "no", "nn": "nb"
                default: found.language
                }
            }
        } else if let metadata {
            language = metadata
        } else {
            let recognizer = NLLanguageRecognizer()
            recognizer.processString(sample)
            language = recognizer.dominantLanguage?.rawValue ?? Locale.current.language.languageCode?.identifier ?? "en"
        }
        autoLanguageCache = (metadata, sample, language)
        // The book's language is one of the reader's own: voices are offered for it first (Settings, Voices).
        if !sample.isEmpty { VoiceLibrary.noteBookLanguage(language) }
        return language
    }

    /// The voices that speak a language, the best sounding first; none while the system's list is still being read
    /// (`SystemVoices`).
    static func voices(for language: String) -> [AVSpeechSynthesisVoice] {
        let shared = SystemVoices.shared
        return SystemVoicePick.speaking(language, among: shared.list ?? []).compactMap { shared.voice(id: $0.id) }
    }

    /// The voice to read with: the one chosen when it speaks the language, otherwise the best one that does, the
    /// system's own for the language first (`SystemVoicePick`). Nil while the system's list is still being read.
    func chosenVoice(settings: AppSettings) -> AVSpeechSynthesisVoice? {
        let language = language(settings: settings)
        let choice = SystemVoicePick.choose(language: language, chosen: settings.speechVoice,
                                            systemDefault: { AVSpeechSynthesisVoice(language: language)?.identifier },
                                            region: Locale.current.region?.identifier, among: SystemVoices.shared.list)
        return switch choice {
        case .waiting: nil
        case .voice(let voice): SystemVoices.shared.voice(id: voice.id)
        case .languageDefault: AVSpeechSynthesisVoice(language: language)
        }
    }

    /// The voice of a service or a model chosen for the language, when one is chosen and still offered.
    func chosenOther(settings: AppSettings) -> VoiceInfo? {
        #if DEBUG
        if VoiceLibrary.beatVoice != nil { return BeatVoice.voice }
        #endif
        guard let voice = VoiceLibrary.shared.voice(id: settings.speechVoice), voice.speaks(language(settings: settings)) else { return nil }
        return voice
    }

    /// The name of the voice that will read: a service's or a model's, or the system's.
    func chosenName(settings: AppSettings) -> String? {
        chosenOther(settings: settings)?.name ?? chosenVoice(settings: settings)?.name
    }

    /// Says a few words in a voice of a service or a model: its own sample when it has one, otherwise the sentence
    /// being read or the voice's name.
    func preview(_ voice: VoiceInfo, settings: AppSettings) {
        guard !speaking else { return }
        activateSession()
        synthesizer.stopSpeaking(at: .immediate)
        audio.stop()
        previewProblem = nil
        audio.rate = Float(min(max(settings.speechSpeed, 0.5), 3))
        let text = current?.text ?? voice.name
        let request = SynthesisRequest(text: text, voice: voice, language: language(settings: settings), pitch: settings.speechPitch)
        nextToken += 1
        audio.enqueue(token: -nextToken, requests: [(0, request)])
    }

    /// Says a few words in a voice, so it can be heard before it is chosen.
    func preview(_ voice: AVSpeechSynthesisVoice, settings: AppSettings) {
        guard !speaking else { return }
        activateSession()
        synthesizer.stopSpeaking(at: .immediate)
        audio.stop()
        let utterance = AVSpeechUtterance(string: current?.text ?? voice.name)
        utterance.voice = voice
        apply(settings)
        utterance.rate = rate
        utterance.pitchMultiplier = pitch
        synthesizer.speak(utterance)
    }

    private func apply(_ settings: AppSettings) {
        other = fellBack ? nil : chosenOther(settings: settings)
        otherLanguage = language(settings: settings)
        otherPitch = settings.speechPitch
        voice = chosenVoice(settings: settings)
        followsBookLanguage = settings.speechLanguage.isEmpty
        voicesByLanguage = [:]
        voiceName = other?.name ?? voice?.name ?? ""
        // Speech that is already made plays faster or slower, from half to three times the pace, as the Listen sheet offers.
        audio.rate = Float(min(max(settings.speechSpeed, 0.5), 3))
        audio.pause = TimeInterval(settings.speechPause) / 1000
        syncUnit(settings)
        paragraphPause = TimeInterval(settings.speechParagraphPause) / 1000
        otherSounds = settings.speechOtherSounds
        sleepPauses = settings.sleepPauses
        self.speed = settings.speechSpeed
        let speed = Float(settings.speechSpeed)
        // The usual pace at 1×; slower down to the slowest the system speaks, faster up to its fastest at 3×.
        if speed <= 1 {
            rate = AVSpeechUtteranceMinimumSpeechRate + (AVSpeechUtteranceDefaultSpeechRate - AVSpeechUtteranceMinimumSpeechRate) * speed
        } else {
            rate = AVSpeechUtteranceDefaultSpeechRate + (AVSpeechUtteranceMaximumSpeechRate - AVSpeechUtteranceDefaultSpeechRate) * (speed - 1) / 2
        }
        pitch = min(max(pow(2, Float(settings.speechPitch) / 10), 0.5), 2)
        pause = TimeInterval(settings.speechPause) / 1000
        #if DEBUG
        if other == BeatVoice.voice {
            // The clip itself holds the configured time between phrase starts.
            pause = 0
            paragraphPause = 0
        }
        #endif
    }

    /// A new way of cutting the text, or of passing over a page's running heads and numbers: the chapters are cut
    /// again, and a cut still being made is not kept.
    @discardableResult
    private func syncUnit(_ settings: AppSettings) -> Bool {
        guard unit != settings.speechUnit || skipsPageLines != settings.speechSkipsPageLines else { return false }
        unit = settings.speechUnit
        skipsPageLines = settings.speechSkipsPageLines
        forgetCuts()
        return true
    }

    private func forgetCuts() {
        chapters = [:]
        cutVersion += 1
    }

    // MARK: Reading

    /// How a start ended: the reader's model gives back the auto-scroll a start stopped only when there was nothing
    /// to read, not when a stop or a newer start overtook it.
    enum StartOutcome {
        case started, nothingToRead, overtaken
    }

    /// Starts reading at a place of a chapter: the sentence that holds it, or the first one after it.
    /// Starts reading at a place of a chapter. With `whole`, a sentence that began before the place is passed
    /// over, so the voice starts with words that are on the screen.
    @discardableResult
    func start(chapter: Int, block: Int, offset: Int, settings: AppSettings, whole: Bool = false) async -> StartOutcome {
        // Started, moved or skipped by the reader: the sleep timer's margin of speech counts from here.
        model?.voiceTouched?()
        generation += 1
        let mine = generation
        seek = nil
        waitsForTranslation = false
        // The place is looked up in the pieces the reading will use, so a new way of cutting is taken first.
        // The pieces being said belong to the old cut, so the voice stops before the chapter is cut again.
        if syncUnit(settings) { halt() }
        guard let sentences = await sentences(of: chapter), !sentences.isEmpty else {
            // Nothing to read there (past the end of the book): the reading ends rather than falling silent.
            guard mine == generation else { return .overtaken }
            if speaking { stop() }
            return .nothingToRead
        }
        // A newer start, or a stop, came while the chapter was read.
        guard mine == generation else { return .overtaken }
        // A service may first have to be asked how much text it takes; that is done before the voice is stopped
        // and changed, so a pause meanwhile pauses the reading that is still going on.
        if !fellBack, let upcoming = chosenOther(settings: settings) {
            // The voice's connection is opened while the rest is got ready.
            VoiceLibrary.shared.prewarm(upcoming, language: language(settings: settings))
            let limit = await VoiceLibrary.shared.maxCharacters(forReading: upcoming, language: language(settings: settings))
            guard mine == generation else { return .overtaken }
            otherLimit = limit
        }
        // The system's voice reads: it waits for the system's list, read away from the main thread, rather than
        // speak in whatever voice the system takes for a voiceless utterance, which can be of another language.
        if fellBack || chosenOther(settings: settings) == nil, SystemVoices.shared.list == nil {
            await SystemVoices.shared.loaded()
            guard mine == generation else { return .overtaken }
        }
        halt()
        apply(settings)
        problem = nil
        var index = SpeechText.start(in: sentences, block: block, offset: offset)
        if whole, (sentences[index].block, sentences[index].offset) < (block, offset), index + 1 < sentences.count { index += 1 }
        let from = current?.chapter ?? cursor.chapter
        cursor = (chapter, index)
        carriedInto = nil
        current = nil
        currentIndex = nil
        // A new reading: a stop before its first sentence begins must not go back to an older stop.
        lastStopped = nil
        let fresh = !speaking
        if fresh { endAfterPiece = false }
        if fresh || paused { model?.playbackBegan?() }
        speaking = true
        paused = false
        // A timer set before the reading counts from its start. While reading, a running minute timer keeps going,
        // and a jump to another chapter leaves as many chapters as before.
        if fresh {
            armSleep()
        } else {
            sleepChapters?.moved(from: from, to: chapter)
        }
        interruption.userActed()
        registerRemote()
        loadArtwork()
        whenSessionActive { [weak self] in
            self?.feed()
            self?.watch()
        }
        return .started
    }

    /// Starts again from the sentence being read, with the voice, speed and pauses as they are set now.
    func restart(settings: AppSettings) async {
        guard let current else { return }
        fellBack = false
        await start(chapter: current.chapter, block: current.block, offset: current.offset, settings: settings)
    }

    /// The words of the book changed: sentences are cut again from the new text. `map` gives the offset in the new
    /// text of an offset in the old one, where they differ (a translation switched on or off).
    func textChanged(map: ((_ chapter: Int, _ block: Int, _ offset: Int) -> Int)? = nil) {
        guard let map else {
            textMoved(nil)
            return
        }
        textMoved { chapter, block, offset in (block: block, offset: map(chapter, block, offset)) }
    }

    /// The words of the book changed and their blocks with them: sentences are cut again from the new text, and a
    /// voice that is reading starts again at `place` of its sentence, the block and offset in the new text of a place
    /// in the old one (a book of pages switched between Original and Adapted). Without `place`, at the same block and
    /// offset.
    func textMoved(_ place: ((_ chapter: Int, _ block: Int, _ offset: Int) -> (block: Int, offset: Int))?) {
        forgetCuts()
        // A voice that is reading starts its sentence again in the new words, so the text and the voice agree.
        guard speaking, let settings = settingsForRemote else { return }
        guard let place, let current else {
            Task { await restart(settings: settings) }
            return
        }
        let moved = place(current.chapter, current.block, current.offset)
        fellBack = false
        Task { await start(chapter: current.chapter, block: moved.block, offset: moved.offset, settings: settings) }
    }

    /// Translations came in for blocks of these chapters: their sentences are cut again from the new text,
    /// and the sentences not handed to the voice yet come from the new cut, from the same place (`shownOffset`
    /// maps an offset of a block that was shown as written). A voice that waited for them reads on.
    func translationArrived(_ changed: [Int: Set<Int>], shownOffset: (_ chapter: Int, _ block: Int, _ offset: Int) -> Int) {
        guard !changed.isEmpty else { return }
        if let blocks = changed[cursor.chapter], let old = chapters[cursor.chapter] {
            if old.indices.contains(cursor.index) {
                let next = old[cursor.index]
                let offset = blocks.contains(next.block) ? shownOffset(cursor.chapter, next.block, next.offset) : next.offset
                seek = (cursor.chapter, next.block, offset)
            } else {
                // The chapter was read to its end: the voice goes on into the next one, however it is cut now.
                cursor.index = .max
            }
        }
        for chapter in changed.keys { chapters[chapter] = nil }
        cutVersion += 1
        if waitsForTranslation {
            waitsForTranslation = false
            feed()
        }
    }

    /// Where the voice reads, or waits to read: for the translation to translate around it first.
    var voicePlace: (chapter: Int, block: Int)? {
        guard speaking else { return nil }
        if waitsForTranslation, let next = chapters[cursor.chapter], next.indices.contains(cursor.index) {
            return (cursor.chapter, next[cursor.index].block)
        }
        if let current { return (current.chapter, current.block) }
        return seek.map { ($0.chapter, $0.block) }
    }

    /// UTF-16 units of text the voice reads in a second, roughly; 0 while it is silent.
    var charactersPerSecond: Double {
        speaking && !paused ? 15 * max(speed, 0.5) : 0
    }

    /// The reader's Play or Pause: an interruption that ends later never resumes what the reader decided.
    func togglePause() {
        guard speaking else { return }
        interruption.userActed()
        model?.voiceTouched?()
        if paused { resume() } else { pauseVoice() }
    }

    private func resume() {
        guard speaking, paused else { return }
        model?.playbackBegan?()
        paused = false
        // The choice may have changed in Settings while the reading was paused.
        if let settings = settingsForRemote {
            otherSounds = settings.speechOtherSounds
            // So may the passing over a page's running lines: the sentence is read again from a new cut of its page.
            if settings.speechSkipsPageLines != skipsPageLines {
                Task { await restart(settings: settings) }
                updateNowPlaying()
                return
            }
        }
        whenSessionActive { [weak self] in
            guard let self else { return }
            if let id = startWhilePaused {
                startWhilePaused = nil
                started(id)
                guard !paused else { return }
            }
            if other != nil {
                if !audio.continueSpeaking() { feed() }
            } else if !synthesizer.continueSpeaking() { feed() }
            watch()
        }
        updateNowPlaying()
    }

    private func pauseVoice() {
        guard speaking, !paused else { return }
        model?.voiceStopped(bySleep: false)
        paused = true
        activation?.cancel()
        activation = nil
        watchdog?.cancel()
        if other != nil { audio.pauseSpeaking() } else { synthesizer.pauseSpeaking(at: .word) }
        releaseQuieter()
        updateNowPlaying()
    }

    /// Runs `go` once the audio session is active. Right after another app's sound the system can refuse for a
    /// moment: it is asked again for a short, bounded time, and if it still refuses the reading pauses and says why,
    /// never a silent Play.
    private func whenSessionActive(_ go: @escaping () -> Void) {
        activation?.cancel()
        activation = nil
        if activateSession() {
            go()
            return
        }
        let mine = generation
        activation = Task { [weak self] in
            let active = await SessionActivation.retry { self?.activateSession() ?? false }
            guard let self, !Task.isCancelled, mine == generation, speaking, !paused else { return }
            activation = nil
            if active {
                go()
            } else {
                pauseVoice()
                problem = String(localized: "Another app is using sound.")
            }
        }
    }

    /// Goes to the sentence before or after the one being read, or with `paragraph` to the start of the
    /// paragraph after it or of the one before (the start of its own paragraph when the voice is inside it).
    func skip(_ direction: Int, settings: AppSettings, paragraph: Bool = false) async {
        // Found by its place: a sentence carried over a page break says more than the piece it was cut as.
        guard let current, let sentences = chapters[current.chapter],
              let index = SpeechText.index(of: current, in: sentences, hint: currentIndex) else { return }
        var target = index + direction
        if paragraph {
            if direction > 0 {
                target = sentences[index...].firstIndex { $0.block != current.block } ?? sentences.count
            } else {
                let first = (sentences[..<index].lastIndex { $0.block != current.block }).map { $0 + 1 } ?? 0
                // Well into its paragraph, the voice goes back to the paragraph's start; at its start, to the one before.
                if first < index {
                    target = first
                } else if first > 0 {
                    let previous = sentences[first - 1].block
                    target = (sentences[..<(first - 1)].lastIndex { $0.block != previous }).map { $0 + 1 } ?? 0
                } else {
                    target = -1
                }
            }
        }
        if sentences.indices.contains(target) {
            let next = sentences[target]
            await start(chapter: next.chapter, block: next.block, offset: next.offset, settings: settings)
        } else if direction > 0 {
            await start(chapter: current.chapter + 1, block: 0, offset: 0, settings: settings)
        } else if current.chapter > 0, let previous = await self.sentences(of: current.chapter - 1), let last = previous.last {
            await start(chapter: last.chapter, block: last.block, offset: last.offset, settings: settings)
        }
    }

    func stop() { stop(bySleep: false) }

    private func stop(bySleep: Bool) {
        if speaking, !paused { model?.voiceStopped(bySleep: bySleep) }
        generation += 1
        fellBack = false
        artworkTask?.cancel()
        artworkTask = nil
        sleepTask?.cancel()
        sleepTask = nil
        watchdog?.cancel()
        activation?.cancel()
        activation = nil
        interruption.userActed()
        endAfterPiece = false
        halt()
        if let current { lastStopped = (current.chapter, (current.block, current.offset)) }
        speaking = false
        paused = false
        current = nil
        currentIndex = nil
        currentMark = nil
        currentSaid = nil
        sleep = nil
        deactivateSession()
        lastNowPlaying = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        #endif
        MediaKeys.shared.narratorStopped()
    }

    /// Stops the voice and forgets what was handed to it, keeping the session as it is.
    private func halt() {
        startWhilePaused = nil
        queued = [:]
        utterances = [:]
        synthesizer.stopSpeaking(at: .immediate)
        audio.stop()
    }

    /// The user has read what went wrong.
    func dismissProblem() {
        problem = nil
        previewProblem = nil
    }

    /// A service or a model could not make the speech of a sentence: the reading stops and says why.
    private func failed(_ error: Error, token: Int? = nil) {
        // With the system's voice as the fallback, the reading goes on in it from the sentence that failed: the
        // one named, else the first not yet heard. The one last heard is only taken when none is waiting.
        let failedSentence = token.flatMap { queued[$0]?.sentence } ?? queued.min(by: { $0.key < $1.key })?.value.sentence ?? current
        if speaking, other != nil, !fellBack, UserDefaults.standard.string(forKey: VoiceLibrary.fallbackKey) == "apple",
           let settings = settingsForRemote, let again = failedSentence {
            fellBack = true
            let note = String(localized: "\(voiceName) stopped: \(error.localizedDescription) Reading on with the Apple voice.")
            Task {
                await start(chapter: again.chapter, block: again.block, offset: again.offset, settings: settings)
                problem = note
            }
            return
        }
        if speaking {
            stop()
            problem = error.localizedDescription
        } else {
            previewProblem = error.localizedDescription
        }
    }

    private func sentences(of chapter: Int) async -> [SpokenSentence]? {
        if let known = chapters[chapter] { return known }
        guard let model, model.chapters.indices.contains(chapter) else { return nil }
        let version = cutVersion, unit = unit, skipsPageLines = skipsPageLines
        // The language the text is written in, so its abbreviations do not cut sentences ("Mrs.", "Т. Г.").
        let bookLanguage = autoLanguage()
        let blocks = await model.spokenBlocks(of: chapter, skippingRunningLines: skipsPageLines)
        let found = await Task.detached(priority: .userInitiated) {
            SpeechText.sentences(in: blocks, chapter: chapter, language: bookLanguage, unit: unit)
        }.value
        // The text or the way of cutting it changed meanwhile: this cut is out of date.
        guard version == cutVersion else { return await sentences(of: chapter) }
        // Only the chapters around the one being read are kept.
        chapters = chapters.filter { abs($0.key - chapter) <= 2 }
        chapters[chapter] = found
        return found
    }

    /// Hands sentences to the voice until a few are waiting, reading on into the next chapters.
    private func feed() {
        guard speaking, !paused, !loading else { return }
        while queued.count < Self.ahead {
            guard let sentences = chapters[cursor.chapter] else {
                load(cursor.chapter)
                return
            }
            if cursor.index >= sentences.count {
                guard let model, cursor.chapter + 1 < model.chapters.count else {
                    if queued.isEmpty { stop() }
                    return
                }
                cursor = (cursor.chapter + 1, carriedInto == cursor.chapter + 1 ? 1 : 0)
                carriedInto = nil
                continue
            }
            var sentence = sentences[cursor.index]
            // A book read in translation: a paragraph whose translation has not come yet is not read in the original;
            // the voice waits for it, and the translation is asked for it first.
            if let model, model.voiceWaits(chapter: cursor.chapter, block: sentence.block) {
                waitsForTranslation = true
                model.translationFocus(force: true)
                return
            }
            // A book of pages: a sentence that goes on over the page break is one sentence.
            if cursor.index == sentences.count - 1, let model, model.content?.parts.allSatisfy(\.chaptersArePages) == true,
               cursor.chapter + 1 < model.chapters.count {
                guard let next = chapters[cursor.chapter + 1] else {
                    lookAhead(cursor.chapter + 1)
                    return
                }
                let flows = model.cachedBlocks(of: cursor.chapter)?.last { !$0.plainText.isEmpty }?.style?.flowsOn == true
                if let joined = SpeechText.carried(sentence, into: next.first, flowsOn: flows) {
                    sentence = joined
                    carriedInto = cursor.chapter + 1
                }
            }
            // The sentence already has the page's words; the rules for speech change what the voice says on top.
            // The map from the words said back to the sentence's own keeps the mark on the word the voice is on when a
            // rule makes a word longer or shorter.
            let rules = model?.book?.replacements ?? []
            var said = sentence.text, map = ReplacementMap.identity
            if !rules.isEmpty {
                let mapped = rules.applyMapped(to: sentence.text, scopes: [.speech])
                said = mapped.text
                map = mapped.map
            }
            // A service is never sent empty words: the sentence as it is then.
            if other != nil, said.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                said = sentence.text
                map = .identity
            }
            nextToken += 1
            let token = nextToken
            queued[token] = (sentence, cursor.index, map)
            cursor.index += 1
            if let other {
                let text = said
                let requests = AudioSpeaker.parts(of: text, limit: otherLimit).map { part in
                    (offset: part.offset, request: SynthesisRequest(text: part.text, voice: other, language: otherLanguage, pitch: otherPitch))
                }
                audio.enqueue(token: token, requests: requests, pause: sentence.endsParagraph ? paragraphPause : pause)
                continue
            }
            let utterance = AVSpeechUtterance(string: said.isEmpty ? " " : said)
            utterance.voice = voice(for: sentence)
            utterance.rate = rate
            utterance.pitchMultiplier = pitch
            // The pause is the app's own, the same whatever the voice: longer after a paragraph than between pieces.
            utterance.postUtteranceDelay = sentence.endsParagraph ? paragraphPause : pause
            utterances[ObjectIdentifier(utterance)] = token
            recent.append(utterance)
            if recent.count > 40 { recent.removeFirst(recent.count - 40) }
            synthesizer.speak(utterance)
        }
    }

    /// Cuts the next chapter's sentences before the voice reaches it, so the last sentence of a page can carry on into it.
    private func lookAhead(_ chapter: Int) {
        loading = true
        Task {
            if await sentences(of: chapter) == nil { chapters[chapter] = [] }
            loading = false
            feed()
        }
    }

    private func load(_ chapter: Int) {
        loading = true
        Task {
            let found = await sentences(of: chapter)
            loading = false
            if found == nil { cursor = (chapter + 1, 0) }
            // The chapter was cut anew from its translation: the voice goes on from the same place in the new cut.
            if let seek, let found, seek.chapter == chapter, cursor.chapter == chapter {
                cursor.index = SpeechText.start(in: found, block: seek.block, offset: seek.offset)
                self.seek = nil
            }
            feed()
        }
    }

    fileprivate func started(_ id: Int) {
        guard let entry = queued[id] else { return }
        let sentence = entry.sentence
        if let sleepChapters, sleepChapters.isOver(at: sentence.chapter) {
            endBySleep(at: (sentence.chapter, entry.index))
            return
        }
        guard !paused else {
            startWhilePaused = id
            return
        }
        startWhilePaused = nil
        current = sentence
        currentIndex = entry.index
        lastWord = nil
        revivals = 0
        watch()
        if model?.drawsSpeech == true { refreshHighlight() }
        model?.heard(sentence, at: 0)
        model?.follow(chapter: sentence.chapter, block: sentence.block, offset: sentence.offset,
                      end: sentence.offset + sentence.length)
        if let lastNowPlaying, lastNowPlaying.chapter == sentence.chapter, .now - lastNowPlaying.at < .seconds(5) { return }
        updateNowPlaying()
    }

    /// The voice is at a word: when the word is past the screen, the text moves on.
    fileprivate func speaking(_ id: Int, at place: Int) {
        guard let entry = queued[id] else { return }
        let sentence = entry.sentence
        // The place in the words the voice says, as a place in the sentence's own words (before the rules for speech).
        let location = entry.said.source(of: place)
        lastVoiceSignal = .now
        guard sentence == current, !paused else { return }
        lastWord = location
        if model?.drawsSpeech == true { highlightWord(in: sentence) }
        let offset = sentence.originalOffset(ofSaid: location)
        if sentence.carriesNext, let next = chapters[sentence.chapter + 1]?.first,
           location >= sentence.text.utf16.count - next.text.utf16.count {
            let nextOffset = location - (sentence.text.utf16.count - next.text.utf16.count)
            model?.heard(next, at: next.originalOffset(ofSaid: nextOffset))
        } else {
            model?.heard(sentence, at: offset)
        }
        model?.follow(chapter: sentence.chapter, block: sentence.block, offset: sentence.offset + offset)
    }

    func refreshHighlight() {
        guard let sentence = current, let model, model.drawsSpeech, model.chapters.indices.contains(sentence.chapter) else { return }
        currentSaid = nil
        let place = ReadingPosition(chapter: sentence.chapter, block: sentence.block, fractionInChapter: 0,
                                    chapterTitle: model.chapters[sentence.chapter].title, offset: sentence.offset)
        currentMark = Highlight(position: place, length: sentence.length, text: sentence.original)
        highlightWord(in: sentence)
    }

    private func highlightWord(in sentence: SpokenSentence) {
        guard let lastWord, let mark = currentMark, let said = sentence.said(throughWordAt: lastWord),
              said.length != currentSaid?.length else { return }
        currentSaid = Highlight(id: mark.id, position: mark.position, length: said.length, text: said.text)
    }

    fileprivate func finished(_ id: Int) {
        guard let entry = queued.removeValue(forKey: id) else { return }
        #if DEBUG && os(iOS)
        finishedPiecesForTests += 1
        #endif
        if !paused, entry.sentence == current {
            let last = entry.sentence.carriesNext ? chapters[entry.sentence.chapter + 1]?.first ?? entry.sentence : entry.sentence
            model?.heard(last, at: last.length)
        }
        if endAfterPiece {
            endBySleep(at: (entry.sentence.chapter, entry.index + 1))
            return
        }
        watch()
        feed()
    }

    /// The sleep timer has run out at the end of a piece: the reading stops, or pauses so a tap goes on from the
    /// next piece.
    private func endBySleep(at next: (chapter: Int, index: Int)) {
        endAfterPiece = false
        watchdog?.cancel()
        // The choice is read as it is now: it can be changed while the timer runs.
        guard settingsForRemote?.sleepPauses ?? sleepPauses else {
            stop(bySleep: true)
            return
        }
        model?.voiceStopped(bySleep: true)
        halt()
        cursor = next
        paused = true
        sleep = nil
        releaseQuieter()
        updateNowPlaying()
    }

    /// Starts the watch over the system's voice again: if it says nothing for much longer than the piece should
    /// take, the piece is started again from its beginning.
    private func watch() {
        watchdog?.cancel()
        guard speaking, !paused, other == nil else { return }
        lastVoiceSignal = .now
        // The piece the voice is on, or, before it has begun, the first one handed to it.
        let waiting = queued.min { $0.key < $1.key }?.value.sentence
        let piece = current ?? waiting
        let length = Double(piece?.text.count ?? 200)
        let seconds = length * 0.1 / max(speed, 0.5) + paragraphPause + 8
        let mine = generation
        watchdog = Task {
            while !Task.isCancelled {
                let deadline = lastVoiceSignal.advanced(by: .seconds(seconds))
                if deadline <= .now { break }
                try? await Task.sleep(until: deadline, clock: .continuous)
            }
            // A voice waiting for a translation is silent on purpose.
            guard !Task.isCancelled, mine == generation, speaking, !paused, other == nil, !waitsForTranslation || !queued.isEmpty,
                  let settings = settingsForRemote,
                  let again = current ?? queued.min(by: { $0.key < $1.key })?.value.sentence else { return }
            revivals += 1
            guard revivals <= 3 else {
                revivals = 0
                stop()
                problem = String(localized: "The voice stopped answering. Try another voice.")
                return
            }
            await start(chapter: again.chapter, block: again.block, offset: again.offset, settings: settings)
        }
    }

    /// The number of a sentence handed to the system's voice.
    fileprivate func token(of utterance: ObjectIdentifier) -> Int? { utterances[utterance] }

    /// The system's voice is done with a sentence.
    fileprivate func finished(utterance: ObjectIdentifier) {
        guard let token = utterances.removeValue(forKey: utterance) else { return }
        finished(token)
    }

    // MARK: Sleep timer

    /// Sets the sleep timer, or turns it off with nil; a custom timer set is kept as the last custom choice.
    func setSleep(_ choice: SleepChoice?, settings: AppSettings) {
        let choice = choice?.clamped
        sleep = choice
        if let choice {
            let custom = SleepChoice.custom(after: choice, was: settings.sleepLast)
            if custom != settings.sleepLast { settings.sleepLast = custom }
        }
    }

    /// For a timer that counts chapters, the chapters left, the one being read counted in.
    var sleepChaptersLeft: Int? {
        guard let sleepChapters else { return nil }
        return sleepChapters.left(at: current?.chapter ?? cursor.chapter)
    }

    private func armSleep() {
        sleepTask?.cancel()
        sleepEnds = nil
        endAfterPiece = false
        sleepTask = nil
        // The chapter being read counts as the first.
        sleepChapters = sleep?.chapters.map { SleepChapters(from: current?.chapter ?? cursor.chapter, count: $0) }
        guard let minutes = sleep?.minutes.map(Double.init), speaking else { return }
        let end = Date.now.addingTimeInterval(minutes * 60)
        sleepEnds = end
        sleepTask = Task {
            try? await Task.sleep(for: .seconds(minutes * 60))
            guard !Task.isCancelled else { return }
            sleepEnds = nil
            if paused {
                // Nothing is being said: a paused reading stays paused, or ends, at once.
                if settingsForRemote?.sleepPauses ?? sleepPauses {
                    sleep = nil
                    updateNowPlaying()
                } else {
                    stop()
                }
                return
            }
            // The piece being read is finished first, so the voice never stops in the middle of a word.
            endAfterPiece = true
        }
    }

    // MARK: System

    /// Sets the session up as the reader chose for other apps' sound and makes it active. False when the system
    /// refuses (another app's session holds the sound); there is no session to set up on the Mac.
    @discardableResult
    private func activateSession() -> Bool {
        #if os(iOS) || os(visionOS) || os(tvOS)
        observeSession()
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio, options: otherSounds.sessionOptions)
            try session.setActive(true)
            return true
        } catch {
            return false
        }
        #else
        return true
        #endif
    }

    #if os(iOS) || os(visionOS) || os(tvOS)
    private func observeSession() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        // A call or another app's sound pauses the reading, and its end resumes it when the system says the reading
        // may go on and the reader did not pause or play meanwhile. Unplugged headphones pause it too, so it never
        // goes on aloud.
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            let options = AVAudioSession.InterruptionOptions(rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            MainActor.assumeIsolated { self?.interrupted(type, options: options) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let gone = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
            MainActor.assumeIsolated { if gone, let self, self.speaking, !self.paused { self.togglePause() } }
        })
    }

    private func interrupted(_ type: AVAudioSession.InterruptionType?, options: AVAudioSession.InterruptionOptions) {
        switch type {
        case .began:
            if interruption.began(playing: speaking && !paused) { pauseVoice() }
        case .ended:
            if interruption.ended(shouldResume: options.contains(.shouldResume), stillPaused: speaking && paused) { resume() }
        default:
            break
        }
    }
    #endif

    /// Other sound made quieter goes back to its own level while nothing is being read.
    private func releaseQuieter() {
        #if os(iOS) || os(visionOS) || os(tvOS)
        if otherSounds.ducks { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        #endif
    }

    private func deactivateSession() {
        #if os(iOS) || os(visionOS) || os(tvOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    /// The lock screen, Control Centre, headphones and media keys reach the reader through `MediaKeys`, which
    /// answers for every open reader at once: Play starts reading from the place on screen, Next and Previous step.
    private func registerRemote() {
        MediaKeys.shared.register()
    }

    @ObservationIgnored var settingsForRemote: AppSettings?

    private nonisolated struct LoadedArtwork: @unchecked Sendable {
        let value: MPMediaItemArtwork
    }

    private nonisolated struct SendableImage: @unchecked Sendable {
        let value: PlatformImage
    }

    private func loadArtwork() {
        artworkTask?.cancel()
        artworkTask = nil
        guard let url = model?.coverURL else {
            artworkURL = nil
            artwork = nil
            return
        }
        artworkURL = url
        if let cached = artworkCache[url] {
            artwork = cached
            return
        }
        artwork = nil
        artworkTask = Task { [weak self] in
            let loaded = await Task.detached(priority: .utility) { Self.makeArtwork(from: url) }.value
            guard !Task.isCancelled, let self else { return }
            if let item = loaded?.value {
                if self.artworkCache[url] == nil {
                    self.artworkOrder.append(url)
                    while self.artworkOrder.count > Self.maxCachedArtworks {
                        let oldest = self.artworkOrder.removeFirst()
                        self.artworkCache.removeValue(forKey: oldest)
                    }
                }
                self.artworkCache[url] = item
            }
            guard self.artworkURL == url else { return }
            self.artwork = loaded?.value
            if self.speaking { self.updateNowPlaying() }
        }
    }

    /// The system asks for the picture from its own threads, so the handler belongs to no actor.
    nonisolated private static func makeArtwork(from url: URL) -> LoadedArtwork? {
        guard let data = try? Data(contentsOf: url),
              let image = PlatformImage(data: data),
              image.size.width > 0, image.size.height > 0 else { return nil }
        let held = SendableImage(value: image)
        let item = MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in held.value }
        return LoadedArtwork(value: item)
    }

    private func updateNowPlaying() {
        guard speaking else { return }
        lastNowPlaying = (current?.chapter ?? -1, .now)
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: current.flatMap { sentence in
                model?.chapters.indices.contains(sentence.chapter) == true ? model?.chapters[sentence.chapter].title : nil
            } ?? model?.book?.title ?? "",
            MPMediaItemPropertyAlbumTitle: model?.book?.title ?? "",
            MPMediaItemPropertyArtist: model?.book?.author ?? "",
            MPNowPlayingInfoPropertyPlaybackRate: paused ? 0.0 : 1.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        // Where the voice is in the book, for Now Playing on the lock screen and the watch: the chapter among the
        // chapters, and how much of the book is read. Speech has no length in time, so no elapsed time is given.
        if let model, !model.chapters.isEmpty {
            info[MPNowPlayingInfoPropertyChapterNumber] = current?.chapter ?? model.chapter
            info[MPNowPlayingInfoPropertyChapterCount] = model.chapters.count
            info[MPNowPlayingInfoPropertyPlaybackProgress] = Float(min(max(model.playbackProgress, 0), 1))
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = paused ? .paused : .playing
        #endif
    }
}

extension Narrator: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in if let token = self.token(of: id) { self.started(token) } }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString characterRange: NSRange,
                                       utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance), location = characterRange.location
        Task { @MainActor in if let token = self.token(of: id) { self.speaking(token, at: location) } }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.finished(utterance: id) }
    }
}

#if os(iOS) || os(visionOS) || os(tvOS)
extension OtherSounds {
    /// The category options for the reader's choice: none pauses other apps' sound (and theirs pauses the reading),
    /// `.duckOthers` (mixable) makes it quieter, `.mixWithOthers` leaves it playing and the reading too.
    var sessionOptions: AVAudioSession.CategoryOptions {
        switch self {
        case .pause: []
        case .quieter: [.duckOthers]
        case .playAlong: [.mixWithOthers]
        }
    }
}
#endif
