import Foundation

extension LetterLanguage.Options {
    /// The share of the taking-part letters by which a chapter's text must contradict the language its book names
    /// before the text wins (`forBook`). A clear signal, so a name with `é` repeated in an English chapter does not
    /// make it Italian, while a Ukrainian chapter tagged `ru` still reads as Ukrainian.
    public static let bookMargin = 0.03

    /// The options for detecting a book's text: with the book's metadata language, the text overrides it only by
    /// `margin` (`bookMargin` by default); without metadata, the defaults.
    public static func forBook(metadata: String?, margin: Double = bookMargin) -> Self {
        metadata == nil ? Self() : Self(margin: margin)
    }
}
