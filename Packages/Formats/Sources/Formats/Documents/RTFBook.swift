import Foundation
import ReaderCore

/// A Rich Text Format file (`.rtf`), read by an RTF tokenizer of its own: text styling, structure, footnotes and hyperlinks.
/// Pictures, objects, headers, footers and hidden text are skipped.
public struct RTFBook: BookContent {
    public let metadata: BookMetadata
    public let chapters: [ChapterInfo]
    private let parts: DocumentSupport.Parts

    public init(url: URL, options: OpenOptions = OpenOptions(), context: OpenContext = OpenContext()) throws {
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe), fallbackTitle: context.stem(of: url),
                      options: options)
    }

    /// `options.encoding` replaces the code page the document names, for files that name the wrong one.
    public init(data: Data, fallbackTitle: String, options: OpenOptions = OpenOptions()) throws {
        guard let document = RTF.parse(data, encoding: options.encoding?.stringEncoding) else { throw FormatError.unreadableText }
        let blocks = DocumentSupport.appendingNotes(document.notes, to: document.blocks)
        metadata = DocumentSupport.metadata(title: document.info["title"], author: document.info["author"], language: nil,
                                            cover: nil, fileName: fallbackTitle)
        parts = try DocumentSupport.parts(of: blocks, title: metadata.title, options: options)
        chapters = parts.chapters
    }

    public func blocks(inChapter index: Int) throws -> [Block] { try parts.blocks(index) }

    public func resource(at path: String) -> Data? { nil }
}

enum RTF {
    struct Document {
        var blocks: [Block]
        var notes: [Block]
        /// "title", "author", "subject" and the like from the `\info` group.
        var info: [String: String]
    }

    /// Nil when the bytes are not RTF. `encoding`, when given, is used for every 8-bit character.
    static func parse(_ data: Data, encoding: String.Encoding? = nil) -> Document? {
        let start = data.prefix(16).firstIndex(of: 0x7B).map { $0 - data.startIndex } ?? -1
        guard start >= 0, data.count >= start + 5 else { return nil }
        let head = data.subdata(in: (data.startIndex + start)..<(data.startIndex + start + 5))
        guard head == Data("{\\rtf".utf8) else { return nil }
        return data.withUnsafeBytes { raw in
            var parser = Parser(bytes: raw.bindMemory(to: UInt8.self), forced: encoding)
            parser.index = start
            return parser.run()
        }
    }

    /// Where text goes in the group being read.
    enum Destination: Equatable {
        case body
        case skip
        case fontTable
        case styleSheet
        case info(String)
        case infoGroup
        case footnote
        /// The instruction of a field (`\fldinst`), read for the address of a `HYPERLINK`.
        case fieldInstruction
        /// The name of a bookmark (`\bkmkstart`), where a `HYPERLINK \l` may lead.
        case bookmark
    }

    struct State {
        var destination = Destination.body
        var bold = false
        var italic = false
        var underline = false
        var raised = 0
        var hidden = false
        var font: Int?
        var skipAfterUnicode = 1
        var align: TextAlign?
        var indent: Double?
        var style = 0
        var outline: Int?
        var listLevel = 0
        var inTable = false
        var strike = false
        var smallCaps = false
        /// `\rtlch`: the characters run right to left; `\rtlpar`: the paragraph does.
        var rightToLeft = false
        var rightToLeftParagraph = false
        /// `\lang`: a Windows language id.
        var language: Int?
        /// Inside `\listtext` or `\pntext`: the list item's number or bullet.
        var marker = false
        /// Where the result of the `HYPERLINK` field being read leads.
        var link: Link?
    }

    /// Paragraphs being built for one stream: the body or the footnotes.
    struct Output {
        var blocks: [Block] = []
        var runs: [TextRun] = []
        /// The next paragraph goes on from the last one after a `\line`.
        var continues = false
        /// The id of the note whose body is being read, in the notes stream.
        var note: String?
        /// Bookmarks met since the last paragraph with text: they point at the next one.
        var anchors: [String] = []

        mutating func append(_ text: String, style: TextRun) {
            guard !text.isEmpty else { return }
            if let last = runs.indices.last, runs[last].sameStyle(as: style) {
                runs[last].text += text
            } else {
                var run = style
                run.text = text
                runs.append(run)
            }
        }

        mutating func endParagraph(_ state: State, heading: Int?, lineBreak: Bool = false, table: TableCell? = nil) {
            let clean = TextTidy.runs(runs)
            runs.removeAll(keepingCapacity: true)
            guard !clean.isEmpty else {
                if !lineBreak { blocks.append(.blank) }
                continues = false
                return
            }
            var style = BlockStyle(align: state.align, indent: state.indent)
            style.listLevel = state.listLevel
            style.continues = continues
            if continues { style.top = 0; if style.indent != nil { style.indent = 0 } }
            continues = lineBreak
            if state.rightToLeftParagraph { style.direction = .rtl }
            style.table = table
            if let note { style.role = .noteBody(id: note) }
            if !anchors.isEmpty {
                style.anchors = anchors
                anchors.removeAll()
            }
            if let heading {
                blocks.append(.heading(clean, level: heading, style: style))
            } else {
                blocks.append(.paragraph(clean, style: style))
            }
        }
    }

    /// Destinations whose text is never shown.
    static let skipped: Set<String> = [
        "pict", "object", "colortbl", "header", "headerl", "headerr", "headerf", "footer", "footerl", "footerr", "footerf",
        "fldinst", "xe", "tc", "tcn", "bkmkend", "listtable", "listoverridetable", "rsidtbl", "generator",
        "themedata", "colorschememapping", "datastore", "latentstyles", "mmathPr", "pgdsctbl", "revtbl", "filetbl",
        "nonshppict", "shpinst", "sp", "sn", "sv", "userprops", "xmlnstbl", "wgrffmtfilter", "pnseclvl", "pn", "pntxta",
        "pntxtb", "atnid", "atnauthor", "annotation", "atrfstart", "atrfend", "atndate", "objdata", "objclass", "template",
        "docvar", "fchars", "lchars", "private", "ftnsep", "ftnsepc", "aftnsep", "aftnsepc", "ftncn", "aftncn", "protusertbl",
        "passwordhash", "blipuid", "bliptag", "picprop", "listpicture", "stylesheet_skip", "operator", "printim", "buptim",
        "revtim", "creatim", "version", "vern", "edmins", "nofpages", "nofwords", "nofchars", "nofcharsws", "id",
    ]
    static let infoKeys: Set<String> = ["title", "author", "subject", "keywords", "company", "category", "comment", "doccomm"]

    /// The id of the `number`th footnote: its reference links to "#" and this, its body is marked with it.
    static func noteID(_ number: Int) -> String { "footnote-\(number)" }

    /// The BCP 47 tag of a Windows language id (`\lang`), for the common languages; nil for the rest and for "none".
    static func languageTag(_ id: Int) -> String? {
        switch id {
        case 1025: "ar-SA"
        case 1026: "bg-BG"
        case 1027: "ca-ES"
        case 1028: "zh-TW"
        case 1029: "cs-CZ"
        case 1030: "da-DK"
        case 1031: "de-DE"
        case 1032: "el-GR"
        case 1033: "en-US"
        case 1035: "fi-FI"
        case 1036: "fr-FR"
        case 1037: "he-IL"
        case 1038: "hu-HU"
        case 1040: "it-IT"
        case 1041: "ja-JP"
        case 1042: "ko-KR"
        case 1043: "nl-NL"
        case 1044: "nb-NO"
        case 1045: "pl-PL"
        case 1046: "pt-BR"
        case 1048: "ro-RO"
        case 1049: "ru-RU"
        case 1050: "hr-HR"
        case 1051: "sk-SK"
        case 1053: "sv-SE"
        case 1054: "th-TH"
        case 1055: "tr-TR"
        case 1056: "ur-PK"
        case 1057: "id-ID"
        case 1058: "uk-UA"
        case 1059: "be-BY"
        case 1060: "sl-SI"
        case 1061: "et-EE"
        case 1062: "lv-LV"
        case 1063: "lt-LT"
        case 1065: "fa-IR"
        case 1066: "vi-VN"
        case 1067: "hy-AM"
        case 1079: "ka-GE"
        case 1081: "hi-IN"
        case 1087: "kk-KZ"
        case 2052: "zh-CN"
        case 2057: "en-GB"
        case 2070: "pt-PT"
        case 3082, 1034: "es-ES"
        case 3084: "fr-CA"
        default: nil
        }
    }

    /// Where a field instruction such as `HYPERLINK "https://example.com"` or `HYPERLINK \l "place"` leads; nil
    /// for any other field.
    static func hyperlink(_ instruction: String) -> Link? {
        var words: [(text: String, quoted: Bool)] = []
        var characters = instruction[...]
        while let first = characters.first {
            if first.isWhitespace {
                characters = characters.dropFirst()
            } else if first == "\"" {
                let rest = characters.dropFirst()
                let end = rest.firstIndex(of: "\"") ?? rest.endIndex
                words.append((String(rest[..<end]), true))
                characters = end < rest.endIndex ? rest[rest.index(after: end)...] : rest[end...]
            } else {
                let end = characters.firstIndex(where: \.isWhitespace) ?? characters.endIndex
                words.append((String(characters[..<end]), false))
                characters = characters[end...]
            }
        }
        guard let name = words.first, !name.quoted, name.text.uppercased() == "HYPERLINK" else { return nil }
        var address: String?
        var fragment: String?
        var index = 1
        while index < words.count {
            let word = words[index]
            if !word.quoted, word.text.hasPrefix("\\") {
                // `\l` names a place in the document; `\o` and `\t` take a tip and a frame, of no use here.
                let switchName = word.text.lowercased()
                if ["\\l", "\\o", "\\t"].contains(switchName), index + 1 < words.count {
                    if switchName == "\\l" { fragment = words[index + 1].text }
                    index += 1
                }
            } else if address == nil {
                address = word.text
            }
            index += 1
        }
        if let address, !address.isEmpty {
            return DocumentSupport.link(fragment.map { address + "#" + $0 } ?? address)
        }
        return fragment.flatMap { $0.isEmpty ? nil : .inside(path: "", fragment: $0) }
    }

    /// The code page of an RTF `\fcharset`.
    static func codePage(charset: Int) -> Int? {
        switch charset {
        case 77: 10000
        case 128: 932
        case 129: 949
        case 130: 1361
        case 134: 936
        case 136: 950
        case 161: 1253
        case 162: 1254
        case 163: 1258
        case 177: 1255
        case 178: 1256
        case 186: 1257
        case 204: 1251
        case 222: 874
        case 238: 1250
        case 254: 437
        case 255: 850
        default: nil
        }
    }

    struct Parser {
        let bytes: UnsafeBufferPointer<UInt8>
        let forced: String.Encoding?
        var index = 0
        var state = State()
        var stack: [State] = []
        var body = Output()
        var notes = Output()
        var info: [String: String] = [:]

        var codePage = 1252
        var defaultFont: Int?
        var fontCharset: [Int: Int] = [:]
        var fontCodePage: [Int: Int] = [:]
        var definingFont: Int?
        var styles: [Int: (name: String, outline: Int?)] = [:]
        var definingStyle: (number: Int, outline: Int?, name: String) = (0, nil, "")
        var footnotes = 0
        /// `\deflang`: the document's own language, which runs do not repeat.
        var defaultLanguage: Int?
        var fieldInstruction = ""
        var bookmark = ""
        /// Tables so far, the rows of the last one, whether a row of it was the last paragraph and whether the row
        /// being read repeats as a header (`\trhdr`).
        var tables = 0
        var rows = 0
        var inRows = false
        var headerRow = false

        var pending: [UInt8] = []
        var pendingUnits: [UInt16] = []
        /// Characters still to skip after a `\uN`.
        var fallback = 0
        /// The group just opened, so the next control word may name its destination.
        var groupStart = false
        var starred = false

        init(bytes: UnsafeBufferPointer<UInt8>, forced: String.Encoding?) {
            self.bytes = bytes
            self.forced = forced
        }

        mutating func run() -> Document {
            let count = bytes.count
            while index < count {
                let byte = bytes[index]
                switch byte {
                case 0x7B: // {
                    flush()
                    fallback = 0
                    stack.append(state)
                    groupStart = true
                    starred = false
                    index += 1
                case 0x7D: // }
                    flush()
                    fallback = 0
                    closeGroup()
                    index += 1
                case 0x5C: // \
                    controlWord()
                case 0x0D, 0x0A:
                    index += 1
                default:
                    groupStart = false
                    if fallback > 0 { fallback -= 1; index += 1; continue }
                    if byte == 0x09 { flush(); emit("\t"); index += 1; continue }
                    pending.append(byte)
                    index += 1
                }
            }
            flush()
            endParagraph(lineBreak: false)
            notesEnd()
            return Document(blocks: body.blocks, notes: notes.blocks, info: info)
        }

        mutating func closeGroup() {
            let closing = state
            guard let previous = stack.popLast() else { return }
            if closing.destination == .styleSheet, previous.destination == .styleSheet { finishStyle() }
            if closing.destination == .footnote, previous.destination != .footnote {
                // The note's last paragraph may have no \par.
                if !notes.runs.isEmpty { notes.endParagraph(closing, heading: nil) }
            }
            state = previous
            // The field's result, read next in a group of the same field, goes where the instruction says.
            if closing.destination == .fieldInstruction, previous.destination != .fieldInstruction {
                state.link = RTF.hyperlink(fieldInstruction)
            }
            if closing.destination == .bookmark, previous.destination != .bookmark {
                let name = bookmark.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty {
                    switch previous.destination {
                    case .body: body.anchors.append(name)
                    case .footnote: notes.anchors.append(name)
                    default: break
                    }
                }
            }
            groupStart = false
        }

        // MARK: Control words

        mutating func controlWord() {
            let count = bytes.count
            var cursor = index + 1
            guard cursor < count else { index = count; return }
            let first = bytes[cursor]
            guard isLetter(first) else {
                index = cursor + 1
                controlSymbol(first)
                return
            }
            let nameStart = cursor
            while cursor < count, isLetter(bytes[cursor]), cursor - nameStart < 32 { cursor += 1 }
            let name = String(decoding: UnsafeBufferPointer(rebasing: bytes[nameStart..<cursor]), as: UTF8.self)
            var parameter: Int?
            if cursor < count, bytes[cursor] == 0x2D || isDigit(bytes[cursor]) {
                let negative = bytes[cursor] == 0x2D
                if negative { cursor += 1 }
                var value = 0
                var digits = 0
                while cursor < count, isDigit(bytes[cursor]), digits < 10 {
                    value = value * 10 + Int(bytes[cursor] - 0x30)
                    cursor += 1
                    digits += 1
                }
                parameter = negative ? -value : value
            }
            // One space after a control word belongs to it.
            if cursor < count, bytes[cursor] == 0x20 { cursor += 1 }
            index = cursor
            if name == "bin" {
                flush()
                index = min(count, index + max(0, parameter ?? 0))
                return
            }
            if fallback > 0, name != "u" {
                fallback -= 1
                return
            }
            if name != "u" { flush() }
            let opensGroup = groupStart
            groupStart = false
            if state.destination == .skip { return }
            if opensGroup, destination(name, starred: starred) { return }
            word(name, parameter)
        }

        /// Handles a control word that names the destination of the group it opens; false when it is not one.
        mutating func destination(_ name: String, starred: Bool) -> Bool {
            switch name {
            case "fonttbl": state.destination = .fontTable
            case "stylesheet":
                state.destination = .styleSheet
                definingStyle = (0, nil, "")
            case "info": state.destination = .infoGroup
            case "footnote":
                footnotes += 1
                state.destination = .footnote
                notes.endParagraphIfNeeded(state)
                notes.note = RTF.noteID(footnotes)
            case "fldinst":
                state.destination = .fieldInstruction
                fieldInstruction = ""
            case "bkmkstart":
                state.destination = .bookmark
                bookmark = ""
            case "listtext", "pntext":
                state.marker = true
                return false
            case "fldrslt", "field", "shppict", "result", "upr", "ud":
                return false
            default:
                if state.destination == .infoGroup, RTF.infoKeys.contains(name) {
                    state.destination = .info(name)
                    return true
                }
                if starred || RTF.skipped.contains(name) {
                    state.destination = .skip
                    return true
                }
                return false
            }
            return true
        }

        mutating func controlSymbol(_ symbol: UInt8) {
            switch symbol {
            case 0x27: // \'hh
                let count = bytes.count
                guard index + 1 < count, let high = hex(bytes[index]), let low = hex(bytes[index + 1]) else { return }
                index += 2
                groupStart = false
                if fallback > 0 { fallback -= 1; return }
                pending.append(high << 4 | low)
            case 0x2A: // \*
                starred = true
            case 0x5C, 0x7B, 0x7D:
                if fallback > 0 { fallback -= 1; return }
                groupStart = false
                pending.append(symbol)
            case 0x7E: flush(); emit("\u{A0}")
            case 0x5F: flush(); emit("\u{2011}")
            case 0x2D: break // an optional hyphen
            case 0x0A, 0x0D:
                flush()
                endParagraph(lineBreak: false)
            case 0x7C, 0x3A: break
            default:
                break
            }
        }

        mutating func word(_ name: String, _ parameter: Int?) {
            let on = (parameter ?? 1) != 0
            switch name {
            case "u":
                guard let parameter else { return }
                let unit = UInt16(truncatingIfNeeded: parameter < 0 ? parameter + 65_536 : parameter)
                flushBytes()
                pendingUnits.append(unit)
                fallback = state.skipAfterUnicode
            case "uc": state.skipAfterUnicode = max(0, parameter ?? 1)
            case "ansicpg": if let parameter, parameter > 0 { codePage = parameter }
            case "ansi": codePage = 1252
            case "mac": codePage = 10000
            case "pc": codePage = 437
            case "pca": codePage = 850
            case "deff": defaultFont = parameter
            case "f":
                if state.destination == .fontTable {
                    definingFont = parameter
                } else {
                    state.font = parameter
                }
            case "fcharset": if let font = definingFont, let parameter { fontCharset[font] = parameter }
            case "cpg": if let font = definingFont, let parameter { fontCodePage[font] = parameter }
            case "s":
                if state.destination == .styleSheet {
                    definingStyle.number = parameter ?? 0
                } else {
                    state.style = parameter ?? 0
                }
            case "outlinelevel":
                if state.destination == .styleSheet {
                    definingStyle.outline = parameter
                } else {
                    state.outline = parameter
                }
            case "par":
                endParagraph(lineBreak: false)
            case "sect", "page", "column":
                endParagraph(lineBreak: false)
            case "line":
                endParagraph(lineBreak: true)
            case "row":
                trimCellMark()
                guard state.destination == .body else { endParagraph(lineBreak: false); break }
                if !inRows {
                    tables += 1
                    rows = 0
                    inRows = true
                }
                flush()
                body.endParagraph(state, heading: headingLevel(), table: TableCell(table: tables - 1, row: rows, column: -1, header: headerRow))
                rows += 1
            case "nestrow":
                trimCellMark()
                endParagraph(lineBreak: false)
            case "cell", "nestcell":
                emit(" | ", role: .cellBreak)
            case "trowd": headerRow = false
            case "trhdr": headerRow = true
            case "pard":
                state.align = nil
                state.indent = nil
                state.style = 0
                state.outline = nil
                state.listLevel = 0
                state.inTable = false
                state.rightToLeftParagraph = false
            case "plain":
                state.bold = false
                state.italic = false
                state.underline = false
                state.raised = 0
                state.hidden = false
                state.font = nil
                state.strike = false
                state.smallCaps = false
                state.rightToLeft = false
                state.language = nil
            case "strike", "striked": state.strike = on
            case "scaps": state.smallCaps = on
            case "rtlch": state.rightToLeft = true
            case "ltrch": state.rightToLeft = false
            case "rtlpar": state.rightToLeftParagraph = true
            case "ltrpar": state.rightToLeftParagraph = false
            case "lang": state.language = parameter
            case "deflang": defaultLanguage = parameter
            case "b": state.bold = on
            case "i": state.italic = on
            case "ul", "uld", "uldb", "ulw", "uldash", "ulth", "ulwave", "ulhwave", "uldashd", "uldashdd", "ulthd":
                state.underline = on
            case "ulnone": state.underline = false
            case "super": state.raised = 1
            case "sub": state.raised = -1
            case "nosupersub": state.raised = 0
            case "up": state.raised = on ? 1 : 0
            case "dn": state.raised = on ? -1 : 0
            case "v": state.hidden = on
            case "qc": state.align = .center
            case "qr": state.align = .right
            case "qj", "qd": state.align = .justify
            case "ql": state.align = .left
            case "fi":
                if let parameter { state.indent = (Double(parameter) / 240 * 100).rounded() / 100 }
            case "ilvl": state.listLevel = (parameter ?? 0) + 1
            case "ls": if state.listLevel == 0 { state.listLevel = 1 }
            case "intbl": state.inTable = true
            case "tab": emit("\t")
            case "emdash": emit("\u{2014}")
            case "endash": emit("\u{2013}")
            case "emspace": emit("\u{2003}")
            case "enspace": emit("\u{2002}")
            case "qmspace": emit("\u{2005}")
            case "bullet": emit("\u{2022}")
            case "lquote": emit("\u{2018}")
            case "rquote": emit("\u{2019}")
            case "ldblquote": emit("\u{201C}")
            case "rdblquote": emit("\u{201D}")
            case "zwj": emit("\u{200D}")
            case "zwnj": emit("\u{200C}")
            case "ltrmark", "rtlmark": break
            case "chftn":
                if state.destination == .footnote {
                    // The note's own number, on the line, not raised.
                    notes.append("\(footnotes).\u{A0}", style: DocumentSupport.run("", role: .marker))
                } else {
                    var style = runStyle()
                    style.raised = 1
                    style.role = .noteRef
                    style.link = .note(id: "#" + RTF.noteID(footnotes + 1))
                    body.append("\(footnotes + 1)", style: style)
                }
            case "pict", "object":
                // A picture or object that did not open its group: skip the rest of the group.
                state.destination = .skip
            default:
                break
            }
        }

        // MARK: Text

        func runStyle() -> TextRun {
            var run = TextRun("", bold: state.bold, italic: state.italic, underline: state.underline, raised: state.raised)
            run.strike = state.strike
            run.smallCaps = state.smallCaps
            if state.rightToLeft { run.direction = .rtl }
            if let language = state.language, language != defaultLanguage {
                run.language = DocumentSupport.language(RTF.languageTag(language), around: defaultLanguage.flatMap(RTF.languageTag))
            }
            run.link = state.link
            if state.marker { run.role = .marker }
            return run
        }

        /// Text for the stream being read; `role` marks text the reader made up.
        mutating func emit(_ text: String, role: RunRole? = nil) {
            switch state.destination {
            case .body:
                guard !state.hidden else { return }
                var style = runStyle()
                if let role { style.role = role }
                body.append(text, style: style)
            case .footnote:
                guard !state.hidden else { return }
                var style = runStyle()
                if let role { style.role = role }
                notes.append(text, style: style)
            case .fieldInstruction:
                fieldInstruction += text
            case .bookmark:
                bookmark += text
            case .info(let key):
                info[key, default: ""] += text
            case .styleSheet:
                for character in text {
                    if character == ";" { finishStyle() } else { definingStyle.name.append(character) }
                }
            case .fontTable, .infoGroup, .skip:
                break
            }
        }

        mutating func finishStyle() {
            let name = definingStyle.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty || definingStyle.outline != nil, styles[definingStyle.number] == nil {
                styles[definingStyle.number] = (name, definingStyle.outline)
            }
            definingStyle = (0, nil, "")
        }

        /// The heading level of the paragraph being ended, by its outline level or its style.
        func headingLevel() -> Int? {
            var outline = state.outline
            if outline == nil, let style = styles[state.style] {
                outline = style.outline
                if outline == nil {
                    let name = style.name.lowercased()
                    if name.hasPrefix("heading "), let level = Int(name.dropFirst(8).prefix(1)) { outline = level - 1 }
                    if name == "title" { outline = 0 }
                }
            }
            guard let outline, outline >= 0, outline < 9 else { return nil }
            return min(6, outline + 1)
        }

        mutating func endParagraph(lineBreak: Bool) {
            flush()
            switch state.destination {
            case .body:
                if !state.inTable { inRows = false }
                body.endParagraph(state, heading: lineBreak ? nil : headingLevel(), lineBreak: lineBreak)
            case .footnote: notes.endParagraph(state, heading: nil, lineBreak: lineBreak)
            default: break
            }
        }

        mutating func notesEnd() {
            if !notes.runs.isEmpty { notes.endParagraph(State(), heading: nil) }
            notes.blocks = notes.blocks.filter { $0 != .blank }.map { block in
                // "1." and the note's own space after it are one gap.
                guard case .paragraph(var runs, let style) = block else { return block }
                if let mark = runs[0].text.range(of: ".\u{A0} "), runs[0].text[..<mark.lowerBound].allSatisfy(\.isNumber) {
                    runs[0].text.replaceSubrange(mark, with: ".\u{A0}")
                } else if runs.count > 1, runs[0].text.hasSuffix(".\u{A0}"), runs[1].text.hasPrefix(" ") {
                    runs[1].text.removeFirst()
                }
                return .paragraph(runs.filter { !$0.text.isEmpty }, style: style)
            }
        }

        /// Drops the mark after the last cell of a row. The runs that only the new fields part (a role, a link, a
        /// direction) are trimmed as one, as they were before they had those fields, so the text stays the same.
        mutating func trimCellMark() {
            flush()
            guard state.destination == .body else { return }
            func sameLook(_ a: TextRun, _ b: TextRun) -> Bool {
                a.bold == b.bold && a.italic == b.italic && a.underline == b.underline && a.raised == b.raised
                    && a.scale == b.scale && a.family == b.family
            }
            while let last = body.runs.last {
                var start = body.runs.count - 1
                while start > 0, sameLook(body.runs[start - 1], last) { start -= 1 }
                var text = body.runs[start...].map(\.text).joined()
                while text.hasSuffix(" ") { text.removeLast() }
                if text.hasSuffix("|") { text.removeLast() }
                while text.hasSuffix(" ") { text.removeLast() }
                var kept = text.unicodeScalars.count
                var cut = body.runs.count
                for index in start..<body.runs.count {
                    let count = body.runs[index].text.unicodeScalars.count
                    if kept >= count {
                        kept -= count
                        continue
                    }
                    if kept > 0 {
                        body.runs[index].text = String(body.runs[index].text.unicodeScalars.prefix(kept))
                        cut = index + 1
                    } else {
                        cut = index
                    }
                    break
                }
                body.runs.removeSubrange(cut...)
                if !text.isEmpty { break }
            }
        }

        /// Turns the bytes and UTF-16 units collected so far into text.
        mutating func flush() {
            flushBytes()
            if !pendingUnits.isEmpty {
                let text = String(decoding: pendingUnits, as: UTF16.self)
                pendingUnits.removeAll(keepingCapacity: true)
                emit(text)
            }
        }

        mutating func flushBytes() {
            guard !pending.isEmpty else { return }
            defer { pending.removeAll(keepingCapacity: true) }
            if !pendingUnits.isEmpty {
                let text = String(decoding: pendingUnits, as: UTF16.self)
                pendingUnits.removeAll(keepingCapacity: true)
                emit(text)
            }
            guard state.destination != .skip, state.destination != .fontTable else { return }
            let font = state.font ?? defaultFont
            if let font, fontCharset[font] == 2 {
                emit(String(pending.map(Self.symbol)))
                return
            }
            let page = forced == nil ? (font.flatMap { fontCodePage[$0] ?? fontCharset[$0].flatMap(RTF.codePage(charset:)) } ?? codePage) : 0
            let encoding = forced ?? DocumentSupport.encoding(codePage: page) ?? .windowsCP1252
            if pending.allSatisfy({ $0 < 0x80 }) {
                emit(String(decoding: pending, as: UTF8.self))
            } else if let text = String(bytes: pending, encoding: encoding) {
                emit(text)
            } else {
                emit(String(bytes: pending, encoding: .windowsCP1252) ?? String(decoding: pending, as: UTF8.self))
            }
        }

        /// A character of the Symbol and Wingdings fonts, which lists use for their bullets.
        static func symbol(_ byte: UInt8) -> Character {
            switch byte {
            case 0xB7, 0x6C, 0x9F: "\u{2022}"
            case 0xA7, 0x6E: "\u{25AA}"
            case 0xD8: "\u{27A2}"
            case 0xFC: "\u{2713}"
            case 0x6F: "\u{25E6}"
            case 0x76: "\u{2756}"
            default: byte < 0x80 ? Character(Unicode.Scalar(byte)) : "\u{2022}"
            }
        }

        func isLetter(_ byte: UInt8) -> Bool { (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x41 && byte <= 0x5A) }
        func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }
        func hex(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 0x30...0x39: byte - 0x30
            case 0x41...0x46: byte - 0x41 + 10
            case 0x61...0x66: byte - 0x61 + 10
            default: nil
            }
        }
    }
}

extension RTF.Output {
    /// A note starts a paragraph of its own.
    mutating func endParagraphIfNeeded(_ state: RTF.State) {
        if !runs.isEmpty { endParagraph(state, heading: nil) }
    }
}
