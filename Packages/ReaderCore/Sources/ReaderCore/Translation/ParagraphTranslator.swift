import Foundation

/// Turns paragraphs of one language into another, for a book read in translation. One translator
/// serves one pair of languages for the whole book. The app's is Apple's on-device translator; the package knows
/// only this protocol, so it has no tie to Apple's Translation framework and the tests use fakes.
public protocol ParagraphTranslator: Sendable {
    /// Names the engine and its version. Translations cached under another identity are made again, so a newer
    /// system translator replaces what an older one wrote.
    var identity: String { get }

    /// Translates `texts`, handing each translation to `each` with its index as soon as it is made, in any order.
    /// A text that gets no call was not translated; the book keeps its original there. Cancellation is honoured
    /// where the engine can stop; results that still come in after it are kept.
    func translate(_ texts: [String], each: @escaping @Sendable (Int, String) async -> Void) async throws
}

/// How the translated layer works: the window it keeps translated around the reader and the voice, and what it
/// may hold. Every value is a setting with a default, not a rule.
public struct TranslationTuning: Sendable, Hashable {
    /// Translator calls under way at once.
    public var concurrency: Int
    /// UTF-16 units of text one translator call carries at most; one paragraph longer than that goes alone.
    public var batchCharacters: Int
    /// Paragraphs one translator call carries at most.
    public var batchItems: Int
    /// A text longer than this, in UTF-16 units, is cut at sentence ends into pieces the translator handles well.
    public var chunkCharacters: Int
    /// Lines of a plain text file that are joined into one paragraph for the translator, at most.
    public var groupLines: Int
    /// Seconds of reading the window ahead covers at the reader's speed and the voice's rate: the step ahead grows
    /// with both.
    public var horizon: Double
    /// UTF-16 units kept translated ahead of the screen even when it stands still: about two screens of a phone.
    public var minimumAhead: Int
    /// The window ahead never grows past this, however fast the reader flings.
    public var maximumAhead: Int
    /// UTF-16 units the voice has translated ahead of the paragraph it reads, at the least.
    public var minimumVoiceAhead: Int
    /// UTF-16 units translated behind the screen, for a step back.
    public var behind: Int
    /// A translator call that gives nothing for this long is given up; its paragraphs keep their original.
    public var timeout: Duration
    /// Bytes the translations of chapters not near the reader may hold in memory; the rest stay on disk.
    public var memoryLimit: Int
    /// Bytes the original chapters the layer reads may hold in memory, besides those near the reader.
    public var sourceLimit: Int

    public init(concurrency: Int = 2, batchCharacters: Int = 1800, batchItems: Int = 12, chunkCharacters: Int = 1500,
                groupLines: Int = 40, horizon: Double = 12, minimumAhead: Int = 3000, maximumAhead: Int = 60000,
                minimumVoiceAhead: Int = 800, behind: Int = 1200, timeout: Duration = .seconds(45),
                memoryLimit: Int = ProcessMemory.budget(share: 1000, lower: 1 << 20, upper: 4 << 20),
                sourceLimit: Int = ProcessMemory.budget(share: 800, lower: 2 << 20, upper: 8 << 20)) {
        self.concurrency = max(concurrency, 1)
        self.batchCharacters = max(batchCharacters, 1)
        self.batchItems = max(batchItems, 1)
        self.chunkCharacters = max(chunkCharacters, 64)
        self.groupLines = max(groupLines, 1)
        self.horizon = max(horizon, 0)
        self.minimumAhead = max(minimumAhead, 0)
        self.maximumAhead = max(maximumAhead, minimumAhead)
        self.minimumVoiceAhead = max(minimumVoiceAhead, 0)
        self.behind = max(behind, 0)
        self.timeout = timeout
        self.memoryLimit = max(memoryLimit, 0)
        self.sourceLimit = max(sourceLimit, 0)
    }
}
