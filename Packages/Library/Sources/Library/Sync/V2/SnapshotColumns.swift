import Foundation

// The columnar form a snapshot file carries (`"tabs"`): registers grouped into tables by key shape, with ids
// interned and values stored column by column. Readers also accept the older forms.

enum SnapshotColumns {
    struct Encoded {
        var ids: String
        var tabs: [JSONValue]
    }

    /// The fewest values written as columns; below this a plain list is smaller.
    static let minimumColumnRows = 8
    /// The most fields a value column splits into; a mask holds one bit per field.
    static let maximumFields = 62

    // MARK: Encoding

    static func encode(_ regs: [String: Reg], devIndex: [Dev: Int]) -> Encoded {
        let keys = regs.keys.sorted()
        var ids = IdTable()
        var tables: [String: [(key: String, parts: [Substring])]] = [:]
        for key in keys {
            let parts = key.split(separator: ".", omittingEmptySubsequences: false)
            for part in parts where isUUID(part.utf8) { _ = ids.index(of: String(part)) }
            tables[shape(of: parts), default: []].append((key, parts))
        }
        var lastT: [Int: UInt64] = [:]
        var lastS: [EntityDev: UInt64] = [:]
        var lastDevS: [Int: UInt64] = [:]
        var tabs: [JSONValue] = []
        for shape in tables.keys.sorted(by: shapeOrder) {
            let rows = tables[shape]!
            let comps = shape.split(separator: ".", omittingEmptySubsequences: false)
            let refSlots = comps.indices.filter { comps[$0] == "*" }
            let textSlots = comps.indices.filter { comps[$0] == "?" }
            var refs = Array(repeating: [JSONValue](), count: refSlots.count)
            var previous = Array(repeating: 0, count: refSlots.count)
            var texts = Array(repeating: [JSONValue](), count: textSlots.count)
            var ts: [JSONValue] = [], ds: [JSONValue] = [], ss: [JSONValue] = [], values: [JSONValue] = []
            ts.reserveCapacity(rows.count)
            var tableT: UInt64 = 0
            for row in rows {
                let reg = regs[row.key]!
                var entity: Int?
                for (n, slot) in refSlots.enumerated() {
                    let i = ids.index(of: String(row.parts[slot]))
                    if n == 0 { entity = i }
                    refs[n].append(.int(Int64(i - previous[n])))
                    previous[n] = i
                }
                for (n, slot) in textSlots.enumerated() { texts[n].append(.string(String(row.parts[slot]))) }
                let dev = devIndex[reg.d]!
                let baseT = entity.flatMap { lastT[$0] } ?? tableT
                ts.append(.int(Int64(bitPattern: reg.t.raw &- baseT)))
                tableT = reg.t.raw
                if let entity { lastT[entity] = reg.t.raw }
                let baseS = entity.flatMap { lastS[EntityDev(entity: $0, dev: dev)] } ?? lastDevS[dev] ?? 0
                ss.append(.int(Int64(bitPattern: reg.s &- baseS)))
                if let entity { lastS[EntityDev(entity: entity, dev: dev)] = reg.s }
                lastDevS[dev] = reg.s
                ds.append(.int(Int64(dev)))
                values.append(encodeValue(reg.v, entity: entity, &ids))
            }
            var table: [String: JSONValue] = ["k": .string(shape), "t": .array(ts), "d": .array(ds), "s": .array(ss),
                                              "v": column(values)]
            if !refs.isEmpty { table["r"] = .array(refs.map(JSONValue.array)) }
            if !texts.isEmpty { table["x"] = .array(texts.map(JSONValue.array)) }
            tabs.append(.object(table))
        }
        return Encoded(ids: ids.packed, tabs: tabs)
    }

    struct EntityDev: Hashable {
        var entity: Int
        var dev: Int
    }

    struct IdTable {
        var order: [String] = []
        var index: [String: Int] = [:]

        mutating func index(of uuid: String) -> Int {
            if let i = index[uuid] { return i }
            index[uuid] = order.count
            order.append(uuid)
            return order.count - 1
        }

        var packed: String {
            var data = Data(capacity: order.count * 16)
            for text in order {
                let u = UUID(uuidString: text)!.uuid
                withUnsafeBytes(of: u) { data.append(contentsOf: $0) }
            }
            return data.base64EncodedString()
        }
    }

    /// Shorter shapes first, then by text: a book's own registers come before its per-device ones.
    static func shapeOrder(_ a: String, _ b: String) -> Bool {
        let na = a.utf8.count(where: { $0 == UInt8(ascii: ".") }), nb = b.utf8.count(where: { $0 == UInt8(ascii: ".") })
        return na != nb ? na < nb : a < b
    }

    static func shape(of parts: [Substring]) -> String {
        parts.map { part -> Substring in
            if isUUID(part.utf8) { return "*" }
            if isSlotText(part) { return "?" }
            return part
        }.joined(separator: ".")
    }

    static func isSlotText(_ part: Substring) -> Bool {
        if part == "*" || part == "?" || part.utf8.count >= 24 { return true }
        return !part.isEmpty && part.utf8.allSatisfy { $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }
    }

    /// An upper-case UUID as `UUID.uuidString` writes it.
    static func isUUID<C: Collection<UInt8>>(_ bytes: C) -> Bool {
        guard bytes.count == 36 else { return false }
        var n = 0
        for b in bytes {
            if n == 8 || n == 13 || n == 18 || n == 23 {
                guard b == UInt8(ascii: "-") else { return false }
            } else {
                guard (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9")) || (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "F")) else { return false }
            }
            n += 1
        }
        return true
    }

    static let open: [UInt8] = [0xEE, 0x80, 0x80]   // U+E000
    static let close: [UInt8] = [0xEE, 0x80, 0x81]  // U+E001

    static func encodeValue(_ v: JSONValue, entity: Int?, _ ids: inout IdTable) -> JSONValue {
        switch v {
        case .string(let s): .string(encodeString(s, entity: entity, &ids))
        case .array(let items): .array(items.map { encodeValue($0, entity: entity, &ids) })
        case .object(let fields):
            .object(Dictionary(uniqueKeysWithValues: fields.map { (encodeString($0.key, entity: entity, &ids), encodeValue($0.value, entity: entity, &ids)) }))
        default: v
        }
    }

    static func encodeString(_ s: String, entity: Int?, _ ids: inout IdTable) -> String {
        guard s.utf8.contains(0xEE) || (s.utf8.count >= 36 && s.utf8.contains(UInt8(ascii: "-"))) else { return s }
        let u = Array(s.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(u.count)
        var i = 0
        var changed = false
        while i < u.count {
            if u[i] == 0xEE, i + 2 < u.count, u[i + 1] == 0x80, u[i + 2] == 0x80 {
                out += open + close
                i += 3
                changed = true
            } else if i + 36 <= u.count, isUUID(u[i..<i + 36]) {
                let n = ids.index(of: String(decoding: u[i..<i + 36], as: UTF8.self))
                out += open
                if n == entity { out.append(UInt8(ascii: ".")) } else { out += Array(String(n).utf8) }
                out += close
                i += 36
                changed = true
            } else {
                out.append(u[i])
                i += 1
            }
        }
        return changed ? String(decoding: out, as: UTF8.self) : s
    }

    /// A list of values, field by field when most of them are objects.
    static func column(_ values: [JSONValue]) -> JSONValue {
        let objects = values.reduce(0) { $0 + ($1.object == nil ? 0 : 1) }
        guard values.count >= minimumColumnRows, objects * 2 >= values.count else { return .object(["a": .array(values)]) }
        var names: Set<String> = []
        for case .object(let o) in values { names.formUnion(o.keys) }
        guard names.count <= maximumFields else { return .object(["a": .array(values)]) }
        let fields = names.sorted()
        let full = fields.isEmpty ? 0 : Int64((UInt64(1) << UInt64(fields.count)) - 1)
        var columns = Array(repeating: [JSONValue](), count: fields.count)
        var masks: [JSONValue] = []
        masks.reserveCapacity(values.count)
        var allFull = true
        for value in values {
            guard case .object(let o) = value else {
                masks.append(.array([value]))
                allFull = false
                continue
            }
            var mask: Int64 = 0
            for (i, name) in fields.enumerated() {
                if let field = o[name] {
                    mask |= 1 << Int64(i)
                    columns[i].append(field)
                }
            }
            if mask != full { allFull = false }
            masks.append(.int(mask))
        }
        var out: [String: JSONValue] = ["o": .object(Dictionary(uniqueKeysWithValues: zip(fields, columns.map(column))))]
        if !allFull { out["m"] = .array(masks) }
        return .object(out)
    }

    // MARK: Decoding

    static func decode(ids packed: String, tabs: [JSONValue], devs: [Dev]) throws -> [String: Reg] {
        func fail(_ what: String = "") -> RecordError { .malformed("snapshot.tabs" + what) }
        guard let data = Data(base64Encoded: packed), data.count % 16 == 0 else { throw fail(".ids") }
        let bytes = [UInt8](data)
        let ids: [String] = stride(from: 0, to: bytes.count, by: 16).map { i in
            UUID(uuid: (bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3], bytes[i + 4], bytes[i + 5], bytes[i + 6], bytes[i + 7],
                        bytes[i + 8], bytes[i + 9], bytes[i + 10], bytes[i + 11], bytes[i + 12], bytes[i + 13], bytes[i + 14],
                        bytes[i + 15])).uuidString
        }
        var regs: [String: Reg] = [:]
        var lastT: [Int: UInt64] = [:]
        var lastS: [EntityDev: UInt64] = [:]
        var lastDevS: [Int: UInt64] = [:]
        var shapes: Set<String> = []
        for tab in tabs {
            guard case .object(let o) = tab, case .string(let shape)? = o["k"], shapes.insert(shape).inserted,
                  let ts = o["t"]?.array, let ds = o["d"]?.array, let ss = o["s"]?.array, let v = o["v"] else { throw fail() }
            let n = ts.count
            guard ds.count == n, ss.count == n else { throw fail(".rows") }
            let comps = shape.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            let refSlots = comps.indices.filter { comps[$0] == "*" }
            let textSlots = comps.indices.filter { comps[$0] == "?" }
            let refs = try (o["r"]?.array ?? []).map { try ints($0, count: n) }
            let texts: [[String]] = try (o["x"]?.array ?? []).map { column in
                guard let a = column.array, a.count == n else { throw fail(".x") }
                return try a.map { guard let s = $0.string else { throw fail(".x") }; return s }
            }
            guard refs.count == refSlots.count, texts.count == textSlots.count else { throw fail(".slots") }
            let tDeltas = try ints(.array(ts), count: n), sDeltas = try ints(.array(ss), count: n), devIdx = try ints(.array(ds), count: n)
            let values = try decodeColumn(v, count: n)
            var current = Array(repeating: 0, count: refSlots.count)
            var tableT: UInt64 = 0
            var parts = comps
            for row in 0..<n {
                var entity: Int?
                for (k, slot) in refSlots.enumerated() {
                    let (i, overflow) = current[k].addingReportingOverflow(Int(truncatingIfNeeded: refs[k][row]))
                    guard !overflow, i >= 0, i < ids.count else { throw fail(".r") }
                    current[k] = i
                    if k == 0 { entity = i }
                    parts[slot] = ids[i]
                }
                for (k, slot) in textSlots.enumerated() {
                    let text = texts[k][row]
                    guard isSlotText(Substring(text)), !isUUID(text.utf8) else { throw fail(".x") }
                    parts[slot] = text
                }
                let key = parts.joined(separator: ".")
                // Whether a key is valid does not depend on which UUIDs it holds, so a table without text checks
                // its first key only.
                guard (row > 0 && textSlots.isEmpty) || SyncKey.isValid(key), regs[key] == nil else { throw fail(".key") }
                guard devIdx[row] >= 0, devIdx[row] < Int64(devs.count) else { throw fail(".d") }
                let dev = Int(devIdx[row])
                let t = (entity.flatMap { lastT[$0] } ?? tableT) &+ UInt64(bitPattern: tDeltas[row])
                tableT = t
                if let entity { lastT[entity] = t }
                let s = (entity.flatMap { lastS[EntityDev(entity: $0, dev: dev)] } ?? lastDevS[dev] ?? 0) &+ UInt64(bitPattern: sDeltas[row])
                if let entity { lastS[EntityDev(entity: entity, dev: dev)] = s }
                lastDevS[dev] = s
                // As in every other form, a sequence number is a positive JSON integer.
                guard s >= 1, s <= UInt64(Int64.max) else { throw fail(".s") }
                regs[key] = Reg(v: try decodeValue(values[row], entity: entity, ids) ?? values[row], t: HLC(raw: t), d: devs[dev], s: s)
            }
        }
        return regs
    }

    static func ints(_ value: JSONValue, count: Int) throws -> [Int64] {
        guard let a = value.array, a.count == count else { throw RecordError.malformed("snapshot.tabs.column") }
        return try a.map { guard case .int(let i) = $0 else { throw RecordError.malformed("snapshot.tabs.column") }; return i }
    }

    static func decodeColumn(_ c: JSONValue, count: Int) throws -> [JSONValue] {
        func fail() -> RecordError { .malformed("snapshot.tabs.v") }
        guard case .object(let o) = c else { throw fail() }
        if let a = o["a"] {
            guard o.count == 1, let values = a.array, values.count == count else { throw fail() }
            return values
        }
        guard case .object(let fieldColumns)? = o["o"], o.count <= 2, fieldColumns.count <= maximumFields else { throw fail() }
        let fields = fieldColumns.keys.sorted()
        let full = fields.isEmpty ? 0 : Int64((UInt64(1) << UInt64(fields.count)) - 1)
        let masks: [JSONValue]
        if let m = o["m"] {
            guard let a = m.array, a.count == count else { throw fail() }
            masks = a
        } else {
            guard o.count == 1 else { throw fail() }
            masks = Array(repeating: .int(full), count: count)
        }
        var counts = Array(repeating: 0, count: fields.count)
        for mask in masks {
            switch mask {
            case .int(let bits):
                guard bits >= 0, bits & ~full == 0 else { throw fail() }
                for i in fields.indices where bits & (1 << Int64(i)) != 0 { counts[i] += 1 }
            case .array(let one):
                guard one.count == 1 else { throw fail() }
            default: throw fail()
            }
        }
        let columns = try fields.indices.map { try decodeColumn(fieldColumns[fields[$0]]!, count: counts[$0]) }
        var cursors = Array(repeating: 0, count: fields.count)
        return masks.map { mask in
            guard case .int(let bits) = mask else { return mask.array![0] }
            var object: [String: JSONValue] = [:]
            object.reserveCapacity(fields.count)
            for i in fields.indices where bits & (1 << Int64(i)) != 0 {
                object[fields[i]] = columns[i][cursors[i]]
                cursors[i] += 1
            }
            return .object(object)
        }
    }

    /// The value with its UUIDs written out again, or nil when it holds none.
    static func decodeValue(_ v: JSONValue, entity: Int?, _ ids: [String]) throws -> JSONValue? {
        switch v {
        case .string(let s): return try decodeString(s, entity: entity, ids).map(JSONValue.string)
        case .array(var items):
            var changed = false
            for i in items.indices {
                if let item = try decodeValue(items[i], entity: entity, ids) {
                    items[i] = item
                    changed = true
                }
            }
            return changed ? .array(items) : nil
        case .object(let fields):
            var out: [String: JSONValue]?
            for (k, value) in fields {
                let key = try decodeString(k, entity: entity, ids)
                let new = try decodeValue(value, entity: entity, ids)
                guard key != nil || new != nil else { continue }
                if out == nil { out = fields }
                if let key {
                    out![k] = nil
                    guard fields[key] == nil, out![key] == nil else { throw RecordError.malformed("snapshot.tabs.v") }
                    out![key] = new ?? value
                } else {
                    out![k] = new
                }
            }
            return out.map(JSONValue.object)
        default: return nil
        }
    }

    /// The string with its UUIDs written out again, or nil when it holds none.
    static func decodeString(_ s: String, entity: Int?, _ ids: [String]) throws -> String? {
        guard s.utf8.contains(0xEE) else { return nil }
        let u = Array(s.utf8)
        func fail() -> RecordError { .malformed("snapshot.tabs.string") }
        func marker(_ at: Int, _ m: [UInt8]) -> Bool { at + 2 < u.count && u[at] == m[0] && u[at + 1] == m[1] && u[at + 2] == m[2] }
        var out: [UInt8] = []
        out.reserveCapacity(u.count + 36)
        var i = 0
        var changed = false
        while i < u.count {
            guard marker(i, open) else {
                out.append(u[i])
                i += 1
                continue
            }
            var j = i + 3
            while j < u.count, !marker(j, close) { j += 1 }
            guard j < u.count else { throw fail() }
            let token = u[(i + 3)..<j]
            if token.isEmpty {
                out += open
            } else if token.elementsEqual([UInt8(ascii: ".")]) {
                guard let entity else { throw fail() }
                out += Array(ids[entity].utf8)
            } else {
                guard token.count <= 9, token.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }),
                      let n = Int(String(decoding: token, as: UTF8.self)), n < ids.count else { throw fail() }
                out += Array(ids[n].utf8)
            }
            i = j + 3
            changed = true
        }
        return changed ? String(decoding: out, as: UTF8.self) : nil
    }
}
