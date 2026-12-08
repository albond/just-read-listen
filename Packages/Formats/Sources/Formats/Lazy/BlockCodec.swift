import Foundation
import ReaderCore

/// Writes blocks as compact bytes and reads them back exactly: about the size of their text, where the blocks
/// themselves take several times that in memory. Chapters of a book kept out of memory are stored this way.
enum BlockCodec {
    /// The layout of the bytes. 2: headings as runs, pictures with their facts, the structure fields of runs
    /// and styles. Packs of another layout are never read: the caches that keep them are named by their version.
    static let version: UInt8 = 2

    static func encode(_ blocks: [Block], into out: inout [UInt8]) {
        var writer = Writer(bytes: out)
        writer.bytes.append(version)
        writer.varint(blocks.count)
        for block in blocks { writer.block(block) }
        out = writer.bytes
    }

    static func encode(_ blocks: [Block]) -> [UInt8] {
        var out: [UInt8] = []
        encode(blocks, into: &out)
        return out
    }

    static func decode(_ bytes: UnsafeRawBufferPointer) throws -> [Block] {
        var reader = Reader(bytes: bytes)
        guard try reader.byte() == version else { throw FormatError.unreadableText }
        let count = try reader.varint()
        guard count <= bytes.count else { throw FormatError.unreadableText }
        var blocks: [Block] = []
        blocks.reserveCapacity(count)
        for _ in 0..<count { blocks.append(try reader.block()) }
        return blocks
    }

    static func decode(_ data: Data) throws -> [Block] {
        try data.withUnsafeBytes { try decode($0) }
    }

    private static let aligns: [TextAlign] = [.left, .center, .right, .justify, .start, .end]
    private static let roles: [RunRole] = [.marker, .noteRef, .cellBreak, .generated, .wrap, .wrapHyphen, .hidden]

    struct Writer {
        var bytes: [UInt8]

        mutating func varint(_ value: Int) {
            var rest = UInt64(bitPattern: Int64(value))
            while rest >= 0x80 {
                bytes.append(UInt8(rest & 0x7F) | 0x80)
                rest >>= 7
            }
            bytes.append(UInt8(rest))
        }

        mutating func signed(_ value: Int) { varint(Int(bitPattern: UInt((value << 1) ^ (value >> (Int.bitWidth - 1))))) }

        mutating func double(_ value: Double) {
            var bits = value.bitPattern
            for _ in 0..<8 {
                bytes.append(UInt8(bits & 0xFF))
                bits >>= 8
            }
        }

        mutating func string(_ value: String) {
            var value = value
            value.withUTF8 { utf8 in
                varint(utf8.count)
                bytes.append(contentsOf: utf8)
            }
        }

        mutating func strings(_ values: [String]) {
            varint(values.count)
            for value in values { string(value) }
        }

        mutating func block(_ block: Block) {
            switch block {
            case .heading(let runs, let level, let style):
                bytes.append(6)
                varint(runs.count)
                for run in runs { self.run(run) }
                signed(level)
                self.style(style)
            case .paragraph(let runs, let style):
                bytes.append(1)
                varint(runs.count)
                for run in runs { self.run(run) }
                self.style(style)
            case .image(let picture):
                bytes.append(5)
                string(picture.path)
                var mask = 0
                if !picture.alt.isEmpty { mask |= 1 }
                if picture.size != nil { mask |= 2 }
                if picture.inline { mask |= 4 }
                if picture.tone != .unknown { mask |= 8 }
                if picture.role != .body { mask |= 16 }
                varint(mask)
                if !picture.alt.isEmpty { string(picture.alt) }
                if let size = picture.size {
                    double(Double(size.width))
                    double(Double(size.height))
                }
                if picture.tone != .unknown { bytes.append(picture.tone.rawValue) }
                if picture.role != .body { bytes.append(picture.role.rawValue) }
            case .separator:
                bytes.append(3)
            case .blank:
                bytes.append(4)
            }
        }

        mutating func run(_ run: TextRun) {
            var mask: UInt8 = 0
            if run.bold { mask |= 1 }
            if run.italic { mask |= 2 }
            if run.underline { mask |= 4 }
            if run.scale != 1 { mask |= 8 }
            if !run.family.isEmpty { mask |= 16 }
            if run.raised != 0 { mask |= 32 }
            var more = 0
            if run.strike { more |= 1 }
            if run.smallCaps { more |= 2 }
            if run.code { more |= 4 }
            if run.role != nil { more |= 8 }
            if run.direction != nil { more |= 16 }
            if run.link != nil { more |= 32 }
            if run.language != nil { more |= 64 }
            if run.ruby != nil { more |= 128 }
            if run.anchor != nil { more |= 256 }
            if more != 0 { mask |= 64 }
            bytes.append(mask)
            string(run.text)
            if run.scale != 1 { double(run.scale) }
            if !run.family.isEmpty { strings(run.family) }
            if run.raised != 0 { signed(run.raised) }
            guard more != 0 else { return }
            varint(more)
            if let role = run.role { bytes.append(UInt8(BlockCodec.roles.firstIndex(of: role) ?? 0)) }
            if let direction = run.direction { bytes.append(direction.rawValue) }
            if let link = run.link { self.link(link) }
            if let language = run.language { string(language) }
            if let ruby = run.ruby { string(ruby) }
            if let anchor = run.anchor { string(anchor) }
        }

        mutating func link(_ link: Link) {
            switch link {
            case .external(let address):
                bytes.append(0)
                string(address)
            case .inside(let path, let fragment):
                bytes.append(fragment == nil ? 1 : 2)
                string(path)
                if let fragment { string(fragment) }
            case .note(let id):
                bytes.append(3)
                string(id)
            }
        }

        mutating func style(_ style: BlockStyle) {
            var mask = 0
            if style.align != nil { mask |= 1 }
            if style.indent != nil { mask |= 2 }
            if !Self.isPlain(style.left) { mask |= 4 }
            if !Self.isPlain(style.right) { mask |= 8 }
            if style.top != nil { mask |= 16 }
            if style.bottom != nil { mask |= 32 }
            if style.scale != 1 { mask |= 64 }
            if !style.family.isEmpty { mask |= 128 }
            if style.hardLine { mask |= 256 }
            if style.listLevel != 0 { mask |= 512 }
            if style.continues { mask |= 1024 }
            if style.verse { mask |= 2048 }
            if style.direction != nil { mask |= 4096 }
            if style.flowsOn { mask |= 8192 }
            if style.language != nil { mask |= 16384 }
            if style.role != nil { mask |= 32768 }
            if style.table != nil { mask |= 65536 }
            if !style.anchors.isEmpty { mask |= 131072 }
            varint(mask)
            if let align = style.align { bytes.append(UInt8(BlockCodec.aligns.firstIndex(of: align) ?? 0)) }
            if let indent = style.indent { double(indent) }
            if mask & 4 != 0 { double(style.left.em); double(style.left.part) }
            if mask & 8 != 0 { double(style.right.em); double(style.right.part) }
            if let top = style.top { double(top) }
            if let bottom = style.bottom { double(bottom) }
            if style.scale != 1 { double(style.scale) }
            if !style.family.isEmpty { strings(style.family) }
            if style.listLevel != 0 { signed(style.listLevel) }
            if let direction = style.direction { bytes.append(direction.rawValue) }
            if let language = style.language { string(language) }
            if let role = style.role {
                switch role {
                case .quote(let depth):
                    bytes.append(0)
                    signed(depth)
                case .code(let group, let language):
                    bytes.append(language == nil ? 1 : 2)
                    signed(group)
                    if let language { string(language) }
                case .caption: bytes.append(3)
                case .noteBody(let id):
                    bytes.append(4)
                    string(id)
                case .titlePage: bytes.append(5)
                case .signature: bytes.append(6)
                }
            }
            if let cell = style.table {
                for value in [cell.table, cell.row, cell.column, cell.rowSpan, cell.columnSpan] { signed(value) }
                bytes.append(cell.header ? 1 : 0)
                bytes.append(cell.align.map { UInt8((BlockCodec.aligns.firstIndex(of: $0) ?? 0) + 1) } ?? 0)
            }
            if !style.anchors.isEmpty { strings(style.anchors) }
        }

        /// Zero insets are written as nothing; a negative zero is still written, so it reads back the same.
        private static func isPlain(_ inset: Inset) -> Bool {
            inset.em.bitPattern == 0 && inset.part.bitPattern == 0
        }
    }

    struct Reader {
        let bytes: UnsafeRawBufferPointer
        var position = 0

        mutating func byte() throws -> UInt8 {
            guard position < bytes.count else { throw FormatError.unreadableText }
            defer { position += 1 }
            return bytes[position]
        }

        mutating func varint() throws -> Int {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            while true {
                let next = try byte()
                guard shift < 64 else { throw FormatError.unreadableText }
                value |= UInt64(next & 0x7F) << shift
                if next & 0x80 == 0 { break }
                shift += 7
            }
            return Int(Int64(bitPattern: value))
        }

        mutating func signed() throws -> Int {
            let raw = UInt(bitPattern: try varint())
            return Int(bitPattern: raw >> 1) ^ -Int(bitPattern: raw & 1)
        }

        mutating func double() throws -> Double {
            guard position + 8 <= bytes.count else { throw FormatError.unreadableText }
            var bits: UInt64 = 0
            for index in 0..<8 { bits |= UInt64(bytes[position + index]) << (8 * UInt64(index)) }
            position += 8
            return Double(bitPattern: bits)
        }

        mutating func string() throws -> String {
            let count = try varint()
            guard count >= 0, position + count <= bytes.count else { throw FormatError.unreadableText }
            defer { position += count }
            return String(decoding: UnsafeRawBufferPointer(rebasing: bytes[position..<(position + count)]), as: UTF8.self)
        }

        mutating func strings() throws -> [String] {
            let count = try varint()
            guard count >= 0, count <= bytes.count - position else { throw FormatError.unreadableText }
            return try (0..<count).map { _ in try string() }
        }

        mutating func block() throws -> Block {
            switch try byte() {
            case 0:
                let text = try string()
                let level = try signed()
                return .heading([TextRun(text)], level: level, style: try style())
            case 1:
                let count = try varint()
                guard count >= 0, count <= bytes.count - position else { throw FormatError.unreadableText }
                var runs: [TextRun] = []
                runs.reserveCapacity(count)
                for _ in 0..<count { runs.append(try run()) }
                return .paragraph(runs, style: try style())
            case 2: return .image(try string())
            case 5:
                var picture = Picture(path: try string())
                let mask = try varint()
                if mask & 1 != 0 { picture.alt = try string() }
                if mask & 2 != 0 { picture.size = CGSize(width: try double(), height: try double()) }
                picture.inline = mask & 4 != 0
                if mask & 8 != 0 { picture.tone = Picture.Tone(rawValue: try byte()) ?? .unknown }
                if mask & 16 != 0 { picture.role = Picture.Role(rawValue: try byte()) ?? .body }
                return .image(picture)
            case 6:
                let count = try varint()
                guard count >= 0, count <= bytes.count - position else { throw FormatError.unreadableText }
                var runs: [TextRun] = []
                runs.reserveCapacity(count)
                for _ in 0..<count { runs.append(try run()) }
                let level = try signed()
                return .heading(runs, level: level, style: try style())
            case 3: return .separator
            case 4: return .blank
            default: throw FormatError.unreadableText
            }
        }

        mutating func run() throws -> TextRun {
            let mask = try byte()
            var run = TextRun(try string(), bold: mask & 1 != 0, italic: mask & 2 != 0, underline: mask & 4 != 0)
            if mask & 8 != 0 { run.scale = try double() }
            if mask & 16 != 0 { run.family = try strings() }
            if mask & 32 != 0 { run.raised = try signed() }
            guard mask & 64 != 0 else { return run }
            let more = try varint()
            run.strike = more & 1 != 0
            run.smallCaps = more & 2 != 0
            run.code = more & 4 != 0
            if more & 8 != 0 {
                let index = Int(try byte())
                run.role = BlockCodec.roles.indices.contains(index) ? BlockCodec.roles[index] : nil
            }
            if more & 16 != 0 { run.direction = TextDirection(rawValue: try byte()) }
            if more & 32 != 0 { run.link = try link() }
            if more & 64 != 0 { run.language = try string() }
            if more & 128 != 0 { run.ruby = try string() }
            if more & 256 != 0 { run.anchor = try string() }
            return run
        }

        mutating func link() throws -> Link {
            switch try byte() {
            case 0: return .external(try string())
            case 1: return .inside(path: try string(), fragment: nil)
            case 2: return .inside(path: try string(), fragment: try string())
            case 3: return .note(id: try string())
            default: throw FormatError.unreadableText
            }
        }

        mutating func style() throws -> BlockStyle {
            let mask = try varint()
            var style = BlockStyle.plain
            if mask & 1 != 0 {
                let index = Int(try byte())
                style.align = BlockCodec.aligns.indices.contains(index) ? BlockCodec.aligns[index] : nil
            }
            if mask & 2 != 0 { style.indent = try double() }
            if mask & 4 != 0 { style.left = Inset(em: try double(), part: try double()) }
            if mask & 8 != 0 { style.right = Inset(em: try double(), part: try double()) }
            if mask & 16 != 0 { style.top = try double() }
            if mask & 32 != 0 { style.bottom = try double() }
            if mask & 64 != 0 { style.scale = try double() }
            if mask & 128 != 0 { style.family = try strings() }
            style.hardLine = mask & 256 != 0
            if mask & 512 != 0 { style.listLevel = try signed() }
            style.continues = mask & 1024 != 0
            style.verse = mask & 2048 != 0
            if mask & 4096 != 0 { style.direction = TextDirection(rawValue: try byte()) }
            style.flowsOn = mask & 8192 != 0
            if mask & 16384 != 0 { style.language = try string() }
            if mask & 32768 != 0 {
                switch try byte() {
                case 0: style.role = .quote(depth: try signed())
                case 1: style.role = .code(group: try signed(), language: nil)
                case 2: style.role = .code(group: try signed(), language: try string())
                case 3: style.role = .caption
                case 4: style.role = .noteBody(id: try string())
                case 5: style.role = .titlePage
                case 6: style.role = .signature
                default: throw FormatError.unreadableText
                }
            }
            if mask & 65536 != 0 {
                var cell = TableCell(table: try signed(), row: try signed(), column: try signed())
                cell.rowSpan = try signed()
                cell.columnSpan = try signed()
                cell.header = try byte() != 0
                let align = Int(try byte())
                cell.align = align > 0 && BlockCodec.aligns.indices.contains(align - 1) ? BlockCodec.aligns[align - 1] : nil
                style.table = cell
            }
            if mask & 131072 != 0 { style.anchors = try strings() }
            return style
        }
    }
}
