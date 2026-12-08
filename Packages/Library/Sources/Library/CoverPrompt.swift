import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// What "Create a cover with Image Playground" asks for, decided without the system frameworks that make the
/// picture: whether the book's title must be translated first, the concepts sent, and the 2:3 crop of the result.
public enum CoverPrompt {
    /// Whether a prompt is sent as it is or translated to English first.
    public enum Plan: Equatable, Sendable {
        case asIs
        case translate
    }

    /// Letters of scripts Image Playground doesn't take a prompt in.
    public static let untakenScripts: [ClosedRange<UInt32>] = [
        0x0370...0x03FF, 0x1F00...0x1FFF,                  // Greek
        0x0400...0x052F, 0x1C80...0x1C8F,                  // Cyrillic
        0x2DE0...0x2DFF, 0xA640...0xA69F,                  // Cyrillic extended
        0x0530...0x058F,                                   // Armenian
        0x0590...0x05FF, 0xFB1D...0xFB4F,                  // Hebrew
        0x0600...0x06FF, 0x0750...0x077F, 0x08A0...0x08FF, // Arabic
        0xFB50...0xFDFF, 0xFE70...0xFEFF,                  // Arabic presentation forms
        0x0900...0x0DFF,                                   // Devanagari and the other Indic scripts, to Sinhala
        0x0E00...0x0E7F,                                   // Thai
        0x10A0...0x10FF, 0x1C90...0x1CBF, 0x2D00...0x2D2F, // Georgian
    ]

    /// Whether the text has a letter of a script Image Playground doesn't take.
    public static func hasUntakenScript(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in untakenScripts.contains { $0.contains(scalar.value) } }
    }

    /// Translate when the title or author has a letter Image Playground doesn't take; otherwise send them as they are.
    public static func plan(title: String, author: String) -> Plan {
        hasUntakenScript(title) || hasUntakenScript(author) ? .translate : .asIs
    }

    /// A part of the prompt that may need translating.
    public enum Part: String, CaseIterable, Sendable {
        case title
        case author
    }

    /// The parts with a letter Image Playground doesn't take, trimmed: only these go to the translator, so a
    /// part it already takes is never changed by a translation.
    public static func partsToTranslate(title: String, author: String) -> [Part: String] {
        var parts: [Part: String] = [:]
        for (part, text) in [(Part.title, title), (.author, author)] where hasUntakenScript(text) {
            parts[part] = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return parts
    }

    /// The parts to translate together, for asking the translator which language they are in.
    public static func languageText(title: String, author: String) -> String {
        let parts = partsToTranslate(title: title, author: author)
        return Part.allCases.compactMap { parts[$0] }.joined(separator: ". ")
    }

    /// What is done once the translator has had its go.
    public enum Outcome: Equatable, Sendable {
        /// Image Playground is opened with this title and author (the author may be empty).
        case generate(title: String, author: String)
        /// The title can't be put in a language Image Playground takes: it isn't opened, and the book keeps the
        /// cover it has.
        case keepCover
    }

    /// The title and author Image Playground gets: each part it takes as it is, the others as translated.
    /// `translated` is the translator's English per part, empty when there was nothing to translate with or the
    /// translation failed. A translation that is empty or still has a letter Image Playground doesn't take counts
    /// as failed. Without a usable title there is no picture; an author without one is left out.
    public static func outcome(title: String, author: String, translated: [Part: String]) -> Outcome {
        func usable(_ text: String?) -> String? {
            guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty, !hasUntakenScript(text)
            else { return nil }
            return text
        }
        let promptTitle: String
        if hasUntakenScript(title) {
            guard let english = usable(translated[.title]) else { return .keepCover }
            promptTitle = english
        } else {
            promptTitle = title
        }
        let promptAuthor = hasUntakenScript(author) ? usable(translated[.author]) ?? "" : author
        return .generate(title: promptTitle, author: promptAuthor)
    }

    /// The shape and look asked for. Image Playground draws a photo of a physical book for "book cover", so the
    /// picture is asked for as a poster that fills the frame, with no lettering: the app draws the title itself.
    public static let style = "Tall 2:3 portrait poster, full-bleed artwork filling the frame, no mockup, no physical book, no frame or border, no text"

    /// What the picture is about. Kept short: Image Playground works best with brief concepts.
    public static func subject(title: String, author: String) -> String {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let author = author.trimmingCharacters(in: .whitespacesAndNewlines)
        return "Poster illustration for the book “\(title)”" + (author.isEmpty ? "" : " by \(author)")
    }

    /// The text concepts, subject first.
    public static func concepts(title: String, author: String) -> [String] {
        [subject(title: title, author: author), style]
    }

    // MARK: - The 2:3 crop

    /// The largest centred 2:3 portrait rectangle inside a picture of this size, in whole pixels. The whole
    /// picture when it is already within a pixel of 2:3.
    public static func portraitCrop(width: Int, height: Int) -> CGRect {
        guard width > 0, height > 0 else { return .zero }
        // Too wide: keep the height, narrow the width.
        let fitWidth = Int((Double(height) * 2 / 3).rounded())
        if fitWidth < width - 1 {
            return CGRect(x: (width - fitWidth) / 2, y: 0, width: fitWidth, height: height)
        }
        // Too tall: keep the width, shorten the height.
        let fitHeight = Int((Double(width) * 3 / 2).rounded())
        if fitHeight < height - 1 {
            return CGRect(x: 0, y: (height - fitHeight) / 2, width: width, height: fitHeight)
        }
        return CGRect(x: 0, y: 0, width: width, height: height)
    }

    /// The picture cropped to 2:3 portrait around its centre at full resolution, in the same file type where that
    /// can be written (JPEG otherwise). The data unchanged when it is already 2:3; nil when it is not a picture.
    /// Slow for a big picture: call it off the main actor.
    public static func croppedToPortrait(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let pixelWidth = properties[kCGImagePropertyPixelWidth] as? Int,
              let pixelHeight = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? UInt32 ?? 1
        // Orientations 5–8 turn the picture a quarter: its upright width is the stored height.
        let turned = (5...8).contains(orientation)
        let (width, height) = turned ? (pixelHeight, pixelWidth) : (pixelWidth, pixelHeight)
        let rect = portraitCrop(width: width, height: height)
        if rect.width == CGFloat(width), rect.height == CGFloat(height) { return data }

        // Decoded upright, at full size, so the crop is taken from what is seen.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let upright = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let cropped = upright.cropping(to: rect)
        else { return nil }

        let type = CGImageSourceGetType(source) ?? UTType.jpeg.identifier as CFString
        return encode(cropped, as: type) ?? encode(cropped, as: UTType.jpeg.identifier as CFString)
    }

    /// The cover made from the file Image Playground returned: cropped to 2:3 where that works, as it came
    /// otherwise. Nil when the file is not a picture, so the book keeps the cover it has. Slow for a big picture:
    /// call it off the main actor.
    public static func cover(fromGenerated data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              (properties[kCGImagePropertyPixelWidth] as? Int ?? 0) > 0,
              (properties[kCGImagePropertyPixelHeight] as? Int ?? 0) > 0
        else { return nil }
        return croppedToPortrait(data) ?? data
    }

    private static func encode(_ image: CGImage, as type: CFString) -> Data? {
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, type, 1, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.95]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        return CGImageDestinationFinalize(destination) ? out as Data : nil
    }
}
