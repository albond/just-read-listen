import Foundation

/// One file header as it appears in one volume; a split file has one per volume.
struct RARFilePart: Sendable {
    var name: String
    var dataOffset: Int
    var packedSize: Int
    var unpackedSize: Int          // -1 when the archive does not know it
    var crc: UInt32?
    var isDirectory: Bool
    var isEncrypted: Bool
    var isSolid: Bool
    var splitBefore: Bool
    var splitAfter: Bool
    var method: Int                // 0 = stored
    var version: Int               // RAR 4: unpack version (15...36); RAR 5: algorithm version (0, 1)
    var dictionarySize: Int
    var hostOS: Int
    var attributes: Int
    var modified: Date?
    var isSymbolicLink: Bool
    var linkTarget: String?
    var redirection: Int           // RAR 5: 4 = hard link, 5 = file copy; 0 = none
    var blake2: [UInt8]?
}

/// What one volume holds.
struct RARVolumeInfo: Sendable {
    var isRAR5: Bool
    var isVolume = false
    var isSolid = false
    var hasNextVolume = false
    var parts: [RARFilePart] = []
}

enum RARHeaderParser {
    static let maxSFXSearch = 0x40_0000

    /// Finds the signature: at the start, or inside a self-extracting stub.
    static func findSignature(_ b: UnsafeRawBufferPointer) -> (offset: Int, isRAR5: Bool)? {
        func match(_ at: Int) -> Bool? {
            guard at + 7 <= b.count, b[at] == 0x52, b[at + 1] == 0x61, b[at + 2] == 0x72, b[at + 3] == 0x21,
                  b[at + 4] == 0x1A, b[at + 5] == 0x07 else { return nil }
            if b[at + 6] == 0x00 { return false }
            if b[at + 6] == 0x01, at + 8 <= b.count, b[at + 7] == 0x00 { return true }
            return nil
        }
        if let v5 = match(0) { return (0, v5) }
        let limit = min(b.count - 7, maxSFXSearch)
        var i = 1
        while i < limit {
            if b[i] == 0x52, let v5 = match(i) { return (i, v5) }
            i += 1
        }
        return nil
    }

    /// `verifyChecksums` is off only in tests that feed deliberately broken archives to the decoders.
    static func parse(_ data: Data, verifyChecksums: Bool = true) throws -> RARVolumeInfo {
        try data.withUnsafeBytes { b in
            guard let (start, isRAR5) = findSignature(b) else { throw RARError.notARARArchive }
            return isRAR5 ? try parse5(b, start + 8, verify: verifyChecksums) : try parse4(b, start + 7, verify: verifyChecksums)
        }
    }

    // MARK: RAR 1.5 - 4.x

    private static func u16(_ b: UnsafeRawBufferPointer, _ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 }
    private static func u32(_ b: UnsafeRawBufferPointer, _ o: Int) -> UInt32 {
        UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
    }

    private static func parse4(_ b: UnsafeRawBufferPointer, _ first: Int, verify: Bool) throws -> RARVolumeInfo {
        var info = RARVolumeInfo(isRAR5: false)
        var pos = first
        let count = b.count
        while pos + 7 <= count {
            // After the first file, a broken header ends the listing instead of failing it.
            do {
                let headCRC = u16(b, pos)
                let type = Int(b[pos + 2])
                let flags = u16(b, pos + 3)
                let headSize = u16(b, pos + 5)
                guard headSize >= 7, headSize <= count - pos else {
                    if info.parts.isEmpty && type != 0x7B { throw RARError.damaged("truncated header") }
                    break
                }
                var dataSize64: UInt64 = 0
                if flags & 0x8000 != 0 || type == 0x74 || type == 0x7A {
                    guard headSize >= 11 else { throw RARError.damaged("short header") }
                    dataSize64 = UInt64(u32(b, pos + 7))
                }
                switch type {
                case 0x73:
                    info.isVolume = flags & 0x0001 != 0
                    info.isSolid = flags & 0x0008 != 0
                    if flags & 0x0080 != 0 { throw RARError.encryptedHeaders }
                case 0x74:
                    guard headSize >= 32 else { throw RARError.damaged("short file header") }
                    if verify {
                        let crc = CRC32.update(0, UnsafeRawBufferPointer(rebasing: b[(pos + 2)..<(pos + headSize)]))
                        // RAR 1.5-2.x leave a file comment embedded after the name out of the checksum.
                        let nameEnd = min(pos + headSize, pos + 32 + (flags & 0x0100 != 0 ? 8 : 0) + u16(b, pos + 26))
                        let core = flags & 0x0008 != 0
                            ? CRC32.update(0, UnsafeRawBufferPointer(rebasing: b[(pos + 2)..<nameEnd])) : crc
                        guard Int(crc & 0xFFFF) == headCRC || Int(core & 0xFFFF) == headCRC else {
                            throw RARError.damaged("file header checksum")
                        }
                    }
                    var part = try fileHeader4(b, pos, flags: flags, headSize: headSize)
                    if flags & 0x0100 != 0 { dataSize64 |= UInt64(u32(b, pos + 32)) << 32 }
                    guard let packedSize = Int(exactly: dataSize64) else { break }
                    part.packedSize = packedSize
                    info.parts.append(part)
                case 0x7A:
                    if flags & 0x0100 != 0, headSize >= 36 { dataSize64 |= UInt64(u32(b, pos + 32)) << 32 }
                case 0x7B:
                    info.hasNextVolume = flags & 0x0001 != 0
                    return info
                default:
                    break
                }
                // Sizes come from the file: never let them overflow or point past the end.
                guard let dataSize = Int(exactly: dataSize64), dataSize >= 0, dataSize <= count - (pos + headSize) else { break }
                pos += headSize + dataSize
            } catch let error as RARError {
                if error == .encryptedHeaders || info.parts.isEmpty { throw error }
                break
            }
        }
        if let last = info.parts.last, last.splitAfter { info.hasNextVolume = true }
        return info
    }

    private static func fileHeader4(_ b: UnsafeRawBufferPointer, _ pos: Int, flags: Int, headSize: Int) throws -> RARFilePart {
        let o = pos + 7
        var unpacked64 = UInt64(u32(b, o + 4))
        let hostOS = Int(b[o + 8])
        let crc = u32(b, o + 9)
        let dosTime = Int(truncatingIfNeeded: u32(b, o + 13))
        let version = Int(b[o + 17])
        let method = Int(b[o + 18])
        let nameSize = u16(b, o + 19)
        let attributes = Int(truncatingIfNeeded: u32(b, o + 21))
        var p = o + 25
        if flags & 0x0100 != 0 {
            guard p + 8 <= pos + headSize else { throw RARError.damaged("short file header") }
            unpacked64 |= UInt64(u32(b, p + 4)) << 32
            p += 8
        }
        guard p + nameSize <= pos + headSize else { throw RARError.damaged("file name") }
        let nameBytes = UnsafeRawBufferPointer(rebasing: b[p..<(p + nameSize)])
        // The RAR 4 format separates path parts with backslashes on every host.
        let name = decodeName4(nameBytes, unicode: flags & 0x0200 != 0, hostOS: hostOS)
            .replacingOccurrences(of: "\\", with: "/")

        let isDirectory = flags & 0x00E0 == 0x00E0
            || (hostOS <= 2 && attributes & 0x10 != 0)
            || (hostOS == 3 && attributes & 0xF000 == 0x4000)
        let isLink = hostOS == 3 && attributes & 0xF000 == 0xA000
        let dictionary = isDirectory ? 0 : 0x10000 << ((flags >> 5) & 7)
        // All ones in both size halves (or bit 63 set) means "unknown" (-1).
        let unpacked: Int
        if Int64(bitPattern: unpacked64) < 0 {
            unpacked = -1
        } else {
            unpacked = Int(exactly: unpacked64) ?? Int.max
        }
        return RARFilePart(
            name: name, dataOffset: pos + headSize, packedSize: 0, unpackedSize: unpacked,
            crc: crc, isDirectory: isDirectory, isEncrypted: flags & 0x0004 != 0, isSolid: flags & 0x0010 != 0,
            splitBefore: flags & 0x0001 != 0, splitAfter: flags & 0x0002 != 0,
            method: method == 0x30 ? 0 : method, version: version, dictionarySize: dictionary,
            hostOS: hostOS, attributes: attributes, modified: dosDate(dosTime),
            isSymbolicLink: isLink, linkTarget: nil, redirection: 0, blake2: nil)
    }

    /// RAR 3+ names: plain, UTF-8, or an OEM name followed by a compact UTF-16 encoding.
    static func decodeName4(_ bytes: UnsafeRawBufferPointer, unicode: Bool, hostOS: Int) -> String {
        let all = Array(bytes)
        if unicode {
            if let zero = all.firstIndex(of: 0) {
                let ascii = Array(all[..<zero])
                let encoded = Array(all[(zero + 1)...])
                let units = decodeUnicodeName(ascii: ascii, encoded: encoded)
                if !units.isEmpty { return String(decoding: units, as: UTF16.self) }
                return legacyName(ascii, hostOS: hostOS)
            }
            return String(decoding: all, as: UTF8.self)
        }
        return legacyName(all, hostOS: hostOS)
    }

    private static func legacyName(_ bytes: [UInt8], hostOS: Int) -> String {
        if let utf8 = String(validating: bytes, as: UTF8.self) { return utf8 }
        if hostOS <= 2, let s = String(bytes: bytes, encoding: FormatSupport.dosCyrillic) { return s }
        return String(bytes: bytes, encoding: .isoLatin1) ?? String(decoding: bytes, as: UTF8.self)
    }

    private static func decodeUnicodeName(ascii: [UInt8], encoded: [UInt8]) -> [UInt16] {
        var out: [UInt16] = []
        guard !encoded.isEmpty else { return out }
        let maxLength = 2048
        var pos = 0
        let high = UInt16(encoded[pos]) << 8
        pos += 1
        var flags = 0, flagBits = 0
        while pos < encoded.count && out.count < maxLength {
            if flagBits == 0 {
                flags = Int(encoded[pos])
                pos += 1
                flagBits = 8
            }
            switch flags >> 6 {
            case 0:
                guard pos < encoded.count else { return out }
                out.append(UInt16(encoded[pos]))
                pos += 1
            case 1:
                guard pos < encoded.count else { return out }
                out.append(UInt16(encoded[pos]) | high)
                pos += 1
            case 2:
                guard pos + 1 < encoded.count else { return out }
                out.append(UInt16(encoded[pos]) | UInt16(encoded[pos + 1]) << 8)
                pos += 2
            default:
                guard pos < encoded.count else { return out }
                var length = Int(encoded[pos])
                pos += 1
                if length & 0x80 != 0 {
                    guard pos < encoded.count else { return out }
                    let correction = encoded[pos]
                    pos += 1
                    length = (length & 0x7F) + 2
                    while length > 0 && out.count < maxLength {
                        let c = out.count < ascii.count ? ascii[out.count] : 0
                        out.append(UInt16(c &+ correction) | high)
                        length -= 1
                    }
                } else {
                    length += 2
                    while length > 0 && out.count < maxLength {
                        out.append(UInt16(out.count < ascii.count ? ascii[out.count] : 0))
                        length -= 1
                    }
                }
            }
            flags = (flags << 2) & 0xFF
            flagBits -= 2
        }
        return out
    }

    static func dosDate(_ t: Int) -> Date? {
        guard t != 0 else { return nil }
        var c = DateComponents()
        c.year = ((t >> 25) & 0x7F) + 1980
        c.month = (t >> 21) & 0xF
        c.day = (t >> 16) & 0x1F
        c.hour = (t >> 11) & 0x1F
        c.minute = (t >> 5) & 0x3F
        c.second = (t & 0x1F) * 2
        return Calendar(identifier: .gregorian).date(from: c)
    }

    // MARK: RAR 5

    static func vintU64(_ b: UnsafeRawBufferPointer, _ p: inout Int, _ end: Int) throws -> UInt64 {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            guard p < end, shift < 64 else { throw RARError.damaged("header number") }
            let byte = b[p]
            p += 1
            let payload = UInt64(byte & 0x7F)
            if shift == 63, payload > 1 { throw RARError.damaged("header number") }
            value |= payload << shift
            if byte & 0x80 == 0 { return value }
            shift += 7
        }
    }

    static func vint(_ b: UnsafeRawBufferPointer, _ p: inout Int, _ end: Int) throws -> Int {
        let value = try vintU64(b, &p, end)
        guard let exact = Int(exactly: value) else { throw RARError.damaged("header number") }
        return exact
    }

    private static func parse5(_ b: UnsafeRawBufferPointer, _ first: Int, verify: Bool) throws -> RARVolumeInfo {
        var info = RARVolumeInfo(isRAR5: true)
        var pos = first
        let count = b.count
        while pos + 6 <= count {
            do {
                let storedCRC = u32(b, pos)
                var c = pos + 4
                let headerSize = try vint(b, &c, min(count, pos + 7))
                guard headerSize > 0, headerSize <= 0x20_0000, headerSize <= count - c else {
                    if info.parts.isEmpty { throw RARError.damaged("truncated header") }
                    break
                }
                let end = c + headerSize
                let crc = CRC32.update(0, UnsafeRawBufferPointer(rebasing: b[(pos + 4)..<end]))
                guard !verify || crc == storedCRC else {
                    if info.parts.isEmpty { throw RARError.damaged("header checksum") }
                    break
                }
                let type = try vint(b, &c, end)
                let flags = try vint(b, &c, end)
                let extraSize = flags & 0x1 != 0 ? try vint(b, &c, end) : 0
                let dataSize = flags & 0x2 != 0 ? try vint(b, &c, end) : 0
                guard extraSize >= 0, extraSize <= end - c else { throw RARError.damaged("extra area") }
                switch type {
                case 1:
                    let archiveFlags = try vint(b, &c, end)
                    info.isVolume = archiveFlags & 0x1 != 0
                    info.isSolid = archiveFlags & 0x4 != 0
                case 2:
                    var part = try fileHeader5(b, &c, end: end, extraSize: extraSize, flags: flags)
                    part.dataOffset = end
                    part.packedSize = dataSize
                    info.parts.append(part)
                case 4:
                    throw RARError.encryptedHeaders
                case 5:
                    let endFlags = c < end ? try vint(b, &c, end) : 0
                    info.hasNextVolume = endFlags & 0x1 != 0
                    return info
                default:
                    break
                }
                guard dataSize >= 0, dataSize <= count - end else { break }
                pos = end + dataSize
            } catch let error as RARError {
                if error == .encryptedHeaders || info.parts.isEmpty { throw error }
                break
            }
        }
        if let last = info.parts.last, last.splitAfter { info.hasNextVolume = true }
        return info
    }

    private static func fileHeader5(_ b: UnsafeRawBufferPointer, _ c: inout Int, end: Int, extraSize: Int, flags: Int) throws -> RARFilePart {
        let fileFlags = try vint(b, &c, end)
        let rawUnpacked = try vintU64(b, &c, end)
        let rawAttributes = try vintU64(b, &c, end)
        let attributes = Int(truncatingIfNeeded: rawAttributes)
        var modified: Date?
        if fileFlags & 0x2 != 0 {
            guard c + 4 <= end else { throw RARError.damaged("file header") }
            modified = Date(timeIntervalSince1970: TimeInterval(u32(b, c)))
            c += 4
        }
        var crc: UInt32?
        if fileFlags & 0x4 != 0 {
            guard c + 4 <= end else { throw RARError.damaged("file header") }
            crc = u32(b, c)
            c += 4
        }
        let unpacked: Int
        if fileFlags & 0x8 != 0 {
            unpacked = -1
        } else {
            guard let exact = Int(exactly: rawUnpacked) else { throw RARError.damaged("header number") }
            unpacked = exact
        }
        let compression = try vint(b, &c, end)
        let hostOS = try vint(b, &c, end)
        let nameLength = try vint(b, &c, end)
        guard nameLength >= 0, nameLength <= end - c else { throw RARError.damaged("file name") }
        let name = String(decoding: UnsafeRawBufferPointer(rebasing: b[c..<(c + nameLength)]), as: UTF8.self)
        c += nameLength

        let version = compression & 0x3F
        let method = (compression >> 7) & 0x7
        let dictBits = (compression >> 10) & 0x1F
        var dict64: UInt64 = dictBits < 31 ? (UInt64(0x20000) << UInt64(dictBits)) : (UInt64(1) << 48)
        if version == 1 {
            dict64 += (dict64 / 32) * UInt64((compression >> 15) & 0x1F)
        }
        let dictionary = Int(min(dict64, UInt64(Int.max / 2)))
        var part = RARFilePart(
            name: name, dataOffset: 0, packedSize: 0, unpackedSize: unpacked, crc: crc,
            isDirectory: fileFlags & 0x1 != 0, isEncrypted: false, isSolid: compression & 0x40 != 0,
            splitBefore: flags & 0x08 != 0, splitAfter: flags & 0x10 != 0,
            method: method, version: version, dictionarySize: fileFlags & 0x1 != 0 ? 0 : dictionary,
            hostOS: hostOS, attributes: attributes, modified: modified,
            isSymbolicLink: false, linkTarget: nil, redirection: 0, blake2: nil)

        // Extra records: size, type, body.
        var e = end - extraSize
        while e < end {
            let size = try vint(b, &e, end)
            guard size > 0, size <= end - e else { break }
            let recordEnd = e + size
            var r = e
            let type = try vint(b, &r, recordEnd)
            switch type {
            case 0x01:
                part.isEncrypted = true
            case 0x02:
                let hashType = try vint(b, &r, recordEnd)
                if hashType == 0, r + 32 <= recordEnd { part.blake2 = Array(UnsafeRawBufferPointer(rebasing: b[r..<(r + 32)])) }
            case 0x03:
                let timeFlags = try vint(b, &r, recordEnd)
                if timeFlags & 0x2 != 0 {
                    if timeFlags & 0x1 != 0, r + 4 <= recordEnd {
                        part.modified = Date(timeIntervalSince1970: TimeInterval(u32(b, r)))
                    } else if timeFlags & 0x1 == 0, r + 8 <= recordEnd {
                        let fileTime = UInt64(u32(b, r)) | UInt64(u32(b, r + 4)) << 32
                        part.modified = Date(timeIntervalSince1970: Double(fileTime) / 10_000_000 - 11_644_473_600)
                    }
                }
            case 0x05:
                let redirectType = try vint(b, &r, recordEnd)
                _ = try vint(b, &r, recordEnd)
                let length = try vint(b, &r, recordEnd)
                if length >= 0, length <= recordEnd - r {
                    var target = String(decoding: UnsafeRawBufferPointer(rebasing: b[r..<(r + length)]), as: UTF8.self)
                    if redirectType == 2 || redirectType == 3 { target = target.replacingOccurrences(of: "\\", with: "/") }
                    part.linkTarget = target
                }
                if redirectType <= 3 { part.isSymbolicLink = true } else { part.redirection = redirectType }
            default:
                break
            }
            e = recordEnd
        }
        if part.unpackedSize < 0, part.isDirectory || part.isSymbolicLink { part.unpackedSize = 0 }
        return part
    }
}
