// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-agents/livekit/agents/tokenize/utils.py (replace_words).

import Foundation

/// `utils.replace_words`: case-insensitive whole-word replacement. Keys are compared by their code points
/// after `lower()`, as a Python `dict` compares them (Swift's `String` would also match canonically equivalent
/// spellings).
public struct ReplaceWords: Sendable {
    private let replacements: [PyString.Key: String]

    public init(_ replacements: [String: String]) {
        var lowered: [PyString.Key: String] = [:]
        for (key, value) in replacements { lowered[PyString.Key(PyString.lower(key))] = value }
        self.replacements = lowered
    }

    /// For tests that pass the pairs in Python's dict order, where a later key with the same lower form wins.
    public init(pairs: [(String, String)]) {
        var lowered: [PyString.Key: String] = [:]
        for (key, value) in pairs { lowered[PyString.Key(PyString.lower(key))] = value }
        self.replacements = lowered
    }

    private func lookup(_ word: [Unicode.Scalar]) -> String? {
        replacements[PyString.Key(PyString.lower(PyString.string(word)))]
    }

    /// `_process_words`.
    func process(_ input: [Unicode.Scalar], _ words: [TokenSpan]) -> ([Unicode.Scalar], Int) {
        var text = input
        var offset = 0
        var processedIndex = 0
        for span in words {
            let word = PyString.scalars(span.text)
            // a key may itself end in punctuation (Hebrew "ג׳"), so trailing punctuation is taken off one
            // character at a time and the longest matching key wins
            var noPunctuation = word
            var replacement = lookup(noPunctuation)
            while replacement == nil, let last = noPunctuation.last, LiveKitTokenizer.isPunctuation(last) {
                noPunctuation.removeLast()
                replacement = lookup(noPunctuation)
            }
            let punctuationOff = word.count - noPunctuation.count
            if let replacement {
                let r = PyString.scalars(replacement)
                text = PyString.slice(text, 0, span.start + offset) + r + PyString.slice(text, span.end + offset - punctuationOff)
                offset += r.count - word.count + punctuationOff
            }
            processedIndex = span.end + offset
        }
        return (text, processedIndex)
    }

    /// `replace_words(text=str, ...)`.
    public func callAsFunction(_ text: String) -> String {
        let words = BasicWord.split(text, ignorePunctuation: false)
        return PyString.string(process(PyString.scalars(text), words).0)
    }

    /// `replace_words(text=AsyncIterable[str], ...)`: feed the pieces in order; each call returns what the
    /// generator yields for that piece, or nil where it yields nothing.
    public struct Stream: Sendable {
        let owner: ReplaceWords
        var buffer: [Unicode.Scalar] = []

        public mutating func push(_ chunk: String) -> String? {
            buffer += chunk.unicodeScalars
            let words = BasicWord.split(PyString.string(buffer), ignorePunctuation: false)
            if words.count <= 1 { return nil }
            let (replaced, processedIndex) = owner.process(buffer, Array(words.dropLast()))
            buffer = PyString.slice(replaced, processedIndex)
            return PyString.string(PyString.slice(replaced, 0, processedIndex))
        }

        public mutating func finish() -> String? {
            guard !buffer.isEmpty else { return nil }
            let words = BasicWord.split(PyString.string(buffer), ignorePunctuation: false)
            let (replaced, _) = owner.process(buffer, words)
            buffer = []
            return PyString.string(replaced)
        }
    }

    public func stream() -> Stream { Stream(owner: self) }

    /// The streaming form over an async sequence of pieces.
    public func callAsFunction<S: AsyncSequence & Sendable>(_ chunks: S) -> AsyncThrowingStream<String, Error> where S.Element == String {
        AsyncThrowingStream { continuation in
            let task = Task {
                var stream = self.stream()
                do {
                    for try await chunk in chunks {
                        if let out = stream.push(chunk) { continuation.yield(out) }
                    }
                    if let out = stream.finish() { continuation.yield(out) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
