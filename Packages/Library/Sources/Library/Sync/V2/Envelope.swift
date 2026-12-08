import Compression
import CryptoKit
import Foundation

// The envelope of every `.jr*` file: a short header, the zlib-compressed JSON, and a checksum of the raw JSON.
// A file that fails any check is "not readable yet": the reader retries later and infers nothing from it.

public enum Envelope {
    public enum Kind: UInt8, Sendable, CaseIterable {
        case head = 1
        case segment = 2
        case snapshot = 3
        case presence = 4
    }

    public enum Failure: Error, Sendable, Equatable {
        case tooShort
        case badMagic
        case unknownKind(UInt8)
        case wrongKind(Kind)
        case tooLarge(Int)
        case badPayload
        case badChecksum
    }

    static let magic = Array("JRL2".utf8)
    static let headerSize = 10
    static let checksumSize = 8
    /// The largest raw JSON accepted, far above the biggest snapshot (~3.5 MB for 3000 books). It bounds the
    /// memory a damaged length field could ask for.
    public static let maxRawLength = 64 << 20

    /// Wraps raw JSON bytes.
    public static func seal(_ raw: Data, kind: Kind, flags: UInt8 = 0) throws -> Data {
        guard raw.count <= maxRawLength else { throw Failure.tooLarge(raw.count) }
        var out = Data(magic)
        out.append(kind.rawValue)
        out.append(flags)
        withUnsafeBytes(of: UInt32(raw.count).littleEndian) { out.append(contentsOf: $0) }
        out.append(try deflate(raw))
        out.append(checksum(raw))
        return out
    }

    /// Unwraps a file, checking everything. Returns the kind, the flags and the raw JSON.
    public static func open(_ data: Data) throws -> (kind: Kind, flags: UInt8, raw: Data) {
        let bytes = [UInt8](data)
        guard bytes.count >= headerSize + checksumSize else { throw Failure.tooShort }
        guard Array(bytes[0..<4]) == magic else { throw Failure.badMagic }
        guard let kind = Kind(rawValue: bytes[4]) else { throw Failure.unknownKind(bytes[4]) }
        let flags = bytes[5]
        let rawLength = Int(bytes[6]) | Int(bytes[7]) << 8 | Int(bytes[8]) << 16 | Int(bytes[9]) << 24
        guard rawLength <= maxRawLength else { throw Failure.tooLarge(rawLength) }
        let payload = bytes[headerSize..<(bytes.count - checksumSize)]
        let raw = try inflate(Array(payload), rawLength: rawLength)
        guard Array(bytes[(bytes.count - checksumSize)...]) == Array(checksum(raw)) else { throw Failure.badChecksum }
        return (kind, flags, raw)
    }

    /// Unwraps a file that must be of `kind`.
    public static func open(_ data: Data, expecting kind: Kind) throws -> Data {
        let opened = try open(data)
        guard opened.kind == kind else { throw Failure.wrongKind(opened.kind) }
        return opened.raw
    }

    /// The first 8 bytes of the SHA-256 of the raw JSON.
    static func checksum(_ raw: Data) -> Data { Data(SHA256.hash(data: raw).prefix(checksumSize)) }

    /// The first 8 hex characters of the SHA-256 of a file's bytes, used in immutable file names.
    public static func h8(_ file: Data) -> String {
        SHA256Hex.of(file, prefixBytes: 4)
    }

    static func deflate(_ raw: Data) throws -> Data {
        if raw.isEmpty { return Data() }
        // Deflate never grows data by more than a few bytes per 16 KB block.
        let capacity = raw.count + raw.count / 8 + 64
        var out = [UInt8](repeating: 0, count: capacity)
        let written = raw.withUnsafeBytes { src in
            compression_encode_buffer(&out, capacity, src.bindMemory(to: UInt8.self).baseAddress!, raw.count, nil,
                                      COMPRESSION_ZLIB)
        }
        guard written > 0 else { throw Failure.badPayload }
        return Data(out[0..<written])
    }

    static func inflate(_ payload: [UInt8], rawLength: Int) throws -> Data {
        if rawLength == 0 {
            guard payload.isEmpty else { throw Failure.badPayload }
            return Data()
        }
        guard !payload.isEmpty else { throw Failure.badPayload }
        // One spare byte tells a payload that inflates to more than the header says from one that fits exactly.
        var out = [UInt8](repeating: 0, count: rawLength + 1)
        let written = payload.withUnsafeBufferPointer { src in
            compression_decode_buffer(&out, rawLength + 1, src.baseAddress!, payload.count, nil, COMPRESSION_ZLIB)
        }
        guard written == rawLength else { throw Failure.badPayload }
        return Data(out[0..<rawLength])
    }
}
