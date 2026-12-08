import Foundation
import ReaderCore

/// What a comic book says about itself in ComicInfo.xml, the file comic library tools write into archives.
struct ComicInfo: Sendable, Equatable {
    var title: String?
    var series: String?
    var number: String?
    var volume: String?
    var writer: String?
    var penciller: String?
    var summary: String?
    var language: String?
    /// "YesAndRightToLeft": a manga read from right to left. "Yes" alone only says it is manga.
    var rightToLeft = false
    /// The page marked as the front cover, counted from 0 in reading order.
    var frontCover: Int?
    /// Pages marked as holding two printed pages.
    var doublePages: Set<Int> = []

    init() {}

    /// Reads the XML; nil when it is not ComicInfo at all.
    init?(data: Data) {
        let reader = Reader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        parser.shouldResolveExternalEntities = false
        // A file cut short still gives what came before the break.
        _ = parser.parse()
        guard reader.sawRoot else { return nil }
        let field = { (name: String) -> String? in
            let value = reader.fields[name].map(TextTidy.text) ?? ""
            return value.isEmpty ? nil : value
        }
        title = field("title")
        series = field("series")
        number = field("number")
        volume = field("volume")
        writer = field("writer")
        penciller = field("penciller")
        summary = field("summary")
        language = field("languageiso")
        rightToLeft = field("manga")?.lowercased() == "yesandrighttoleft"
        frontCover = reader.pages.first { $0.type.contains("frontcover") }?.image
        doublePages = Set(reader.pages.filter(\.double).map(\.image))
    }

    private final class Reader: NSObject, XMLParserDelegate {
        struct Page {
            var image: Int
            var type: String
            var double: Bool
        }

        var sawRoot = false
        var fields: [String: String] = [:]
        var pages: [Page] = []
        private var depth = 0
        private var current: String?
        private var text = ""

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            depth += 1
            let name = elementName.lowercased()
            if depth == 1 {
                sawRoot = name == "comicinfo"
                if !sawRoot { parser.abortParsing() }
            } else if depth == 2 {
                current = name
                text = ""
            } else if depth == 3, current == "pages", name == "page" {
                let keys = Dictionary(attributes.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
                guard let image = keys["image"].flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }), image >= 0 else { return }
                let double = ["true", "1", "yes"].contains(keys["doublepage"]?.lowercased().trimmingCharacters(in: .whitespaces) ?? "")
                pages.append(Page(image: image, type: keys["type"]?.lowercased() ?? "", double: double))
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if depth == 2 { text += string }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
            if depth == 2, let current, fields[current] == nil { fields[current] = text }
            if depth == 2 { current = nil }
            depth -= 1
        }
    }
}

/// What a comic book's file name says when it has no ComicInfo.xml.
enum ComicName {
    /// The name without the group and source tags scans carry: "Lantern Road 003 (2021) (Digital) [Group]".
    static func cleaned(_ stem: String) -> String {
        var name = stem.replacingOccurrences(of: "_", with: " ")
        name = name.replacing(/\s*[\(\[\{][^\)\]\}]*[\)\]\}]/, with: "")
        name = name.replacing(/\s+/, with: " ")
        let tidy = name.trimmingCharacters(in: .whitespaces)
        return tidy.isEmpty ? stem : tidy
    }

    /// The series and the number of the issue or volume: "Name v03", "Name Vol. 3", "Name #12", "Name 012".
    static func series(_ title: String) -> (name: String, index: Double)? {
        let patterns: [Regex<(Substring, Substring, Substring)>] = [
            /(?i)^(.+?)[\s,\-]*(?:v|vol\.?|volume|tome|t\.|#|no\.?|issue|ch\.?|chapter)\s*(\d+(?:[.,]\d+)?)\b.*$/,
            /^(.*?\D)\s+(\d{1,4}(?:[.,]\d+)?)$/,
        ]
        for pattern in patterns {
            guard let match = title.wholeMatch(of: pattern) else { continue }
            let name = match.1.trimmingCharacters(in: CharacterSet(charactersIn: " -,."))
            guard !name.isEmpty, let index = BookMetadata.seriesIndex(String(match.2)) else { continue }
            return (name, index)
        }
        return nil
    }

    /// Metadata from ComicInfo, else from the file name.
    static func metadata(info: ComicInfo?, fileName: String) -> BookMetadata {
        let stem = cleaned(fileName)
        var metadata = DocumentSupport.metadata(title: nil, author: nil, language: nil, cover: nil, fileName: stem)
        if let guess = series(metadata.title) {
            metadata.series = guess.name
            metadata.seriesIndex = guess.index
        }
        guard let info else { return metadata }
        if let series = info.series {
            metadata.series = series
            metadata.seriesIndex = BookMetadata.seriesIndex(info.number) ?? BookMetadata.seriesIndex(info.volume)
        }
        if let title = info.title {
            metadata.title = title
            metadata.titleFromFile = false
        } else if let series = info.series {
            if let number = info.number { metadata.title = "\(series) #\(number)" }
            else if let volume = info.volume { metadata.title = "\(series) Vol. \(volume)" }
            else { metadata.title = series }
            metadata.titleFromFile = false
        }
        if let author = info.writer ?? info.penciller { metadata.author = author }
        if let language = info.language { metadata.language = language }
        return metadata
    }
}
