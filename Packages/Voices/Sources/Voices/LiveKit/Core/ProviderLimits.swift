// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-agents/livekit/agents/tts/_provider_format.py (_MAX_INPUT_LEN, max_input_len,
// sentence_tokenizer). The expressive markup lowering in that file is not ported.

import Foundation

public enum ProviderLimits {
    /// `_MAX_INPUT_LEN`: the hard chunk length per provider, in characters. Providers absent here are uncapped.
    public static let maxInputLength: [String: Int] = [
        "inworld": 900,
        "cartesia": 400,
        "xai": 1000,
    ]

    /// `max_input_len(provider)`.
    public static func maxInputLength(_ provider: String) -> Int? { maxInputLength[provider] }

    /// `sentence_tokenizer(provider, expressive=)`: the provider's cap limits every token; with `expressive`
    /// it is also the minimum, so sentences are batched up to it.
    public static func sentenceTokenizer(provider: String, expressive: Bool,
                                         boundaries: @escaping SentenceBoundaries = BlingfireSentence.systemBoundaries) -> BlingfireSentenceTokenizer {
        let max = maxInputLength[provider]
        return BlingfireSentenceTokenizer(maxTokenLength: max, minTokenLength: expressive ? max : nil, xmlAware: expressive,
                                          boundaries: boundaries)
    }
}
