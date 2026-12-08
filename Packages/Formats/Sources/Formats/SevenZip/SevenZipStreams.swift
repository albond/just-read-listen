import Compression
import Foundation

/// Why a 7z archive could not be listed or an entry could not be read.
public enum SevenZipError: Error, Equatable, Sendable {
    /// The data does not start with the 7z signature.
    case notASevenZipArchive
    /// The archive structure or a compressed stream is broken.
    case damaged(String)
    /// The archive (or this entry) is protected with a password.
    case encrypted
    /// A coder or feature this reader does not implement.
    case unsupported(String)
    /// The decoded bytes do not match the stored CRC32.
    case checksumMismatch(String)
    /// No entry with that name.
    case missingEntry(String)
}

// MARK: - Pull streams

/// A pull stream of bytes: the decoders of a 7z folder are chained out of these.
protocol SevenZipInStream: AnyObject {
    /// Fills up to `count` bytes and returns how many were written; 0 means the stream has ended.
    func read(_ buffer: UnsafeMutablePointer<UInt8>, _ count: Int) throws -> Int
}

extension SevenZipInStream {
    /// Reads exactly `count` bytes or throws when the stream ends early.
    func readFully(_ buffer: UnsafeMutablePointer<UInt8>, _ count: Int) throws {
        var done = 0
        while done < count {
            let n = try read(buffer + done, count - done)
            guard n > 0 else { throw SevenZipError.damaged("stream ended early") }
            done += n
        }
    }

    /// Reads and drops `count` bytes.
    func skip(_ count: Int) throws {
        guard count > 0 else { return }
        let size = min(count, 1 << 16)
        let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { scratch.deallocate() }
        var left = count
        while left > 0 {
            let n = try read(scratch, min(left, size))
            guard n > 0 else { throw SevenZipError.damaged("stream ended early") }
            left -= n
        }
    }
}

/// One packed stream: a byte range of the archive itself.
final class SevenZipPackedSource: SevenZipInStream {
    private let data: Data
    private var position: Int
    private let end: Int

    init(data: Data, range: Range<Int>) {
        self.data = data
        position = data.startIndex + range.lowerBound
        end = data.startIndex + range.upperBound
    }

    func read(_ buffer: UnsafeMutablePointer<UInt8>, _ count: Int) throws -> Int {
        let n = min(count, end - position)
        guard n > 0 else { return 0 }
        data.copyBytes(to: buffer, from: position..<(position + n))
        position += n
        return n
    }
}

/// Byte-level buffered input for decoders that consume one byte or bit at a time.
final class SevenZipInput {
    let source: SevenZipInStream
    let buffer: UnsafeMutablePointer<UInt8>
    let capacity = 1 << 16
    /// The next unread byte in `buffer`.
    var position = 0
    /// How many bytes of `buffer` are valid.
    var end = 0
    /// Bytes delivered by earlier fills, for counting consumption across refills.
    private(set) var delivered = 0
    private(set) var exhausted = false
    /// A source error caught during a non-throwing refill; decoders rethrow it.
    private(set) var failure: Error?

    init(_ source: SevenZipInStream) {
        self.source = source
        buffer = .allocate(capacity: capacity)
    }

    deinit { buffer.deallocate() }

    /// How many bytes have been consumed so far.
    var consumed: Int { delivered + position }

    /// Replaces the buffer with fresh bytes; false at the end of the source.
    @discardableResult
    func refill() -> Bool {
        delivered += end
        position = 0
        end = 0
        guard !exhausted else { return false }
        do {
            let n = try source.read(buffer, capacity)
            end = n
            if n == 0 { exhausted = true }
            return n > 0
        } catch {
            failure = error
            exhausted = true
            return false
        }
    }

    func checkFailure() throws {
        if let failure { throw failure }
    }

    /// One byte, or nil at the end.
    func byte() -> UInt8? {
        if position == end, !refill() { return nil }
        let value = buffer[position]
        position += 1
        return value
    }

    /// Copies exactly `count` bytes out.
    func copy(into destination: UnsafeMutablePointer<UInt8>, count: Int) throws {
        var done = 0
        while done < count {
            if position == end, !refill() {
                try checkFailure()
                throw SevenZipError.damaged("stream ended early")
            }
            let n = min(count - done, end - position)
            (destination + done).update(from: buffer + position, count: n)
            position += n
            done += n
        }
    }

    /// Drops `count` bytes.
    func skip(_ count: Int) throws {
        var left = count
        while left > 0 {
            if position == end, !refill() {
                try checkFailure()
                throw SevenZipError.damaged("stream ended early")
            }
            let n = min(left, end - position)
            position += n
            left -= n
        }
    }
}

/// The "Copy" coder: passes bytes through, cut at the declared size.
final class SevenZipCopyStream: SevenZipInStream {
    private let source: SevenZipInStream
    private var remaining: Int

    init(_ source: SevenZipInStream, size: Int) {
        self.source = source
        remaining = size
    }

    func read(_ buffer: UnsafeMutablePointer<UInt8>, _ count: Int) throws -> Int {
        guard remaining > 0 else { return 0 }
        let n = try source.read(buffer, min(count, remaining))
        guard n > 0 else { throw SevenZipError.damaged("copy stream ended early") }
        remaining -= n
        return n
    }
}

/// Raw Deflate through Apple's Compression framework (COMPRESSION_ZLIB is raw RFC 1951).
final class SevenZipDeflateStream: SevenZipInStream {
    private let source: SevenZipInStream
    private let stream: UnsafeMutablePointer<compression_stream>
    private let input: UnsafeMutablePointer<UInt8>
    private let inputCapacity = 1 << 16
    private var sourceEnded = false
    private var finished = false
    private var remaining: Int

    init(_ source: SevenZipInStream, size: Int) throws {
        self.source = source
        remaining = size
        stream = .allocate(capacity: 1)
        input = .allocate(capacity: inputCapacity)
        stream.initialize(to: compression_stream(dst_ptr: input, dst_size: 0, src_ptr: input, src_size: 0, state: nil))
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            stream.deallocate()
            input.deallocate()
            throw SevenZipError.damaged("deflate init")
        }
    }

    deinit {
        compression_stream_destroy(stream)
        stream.deallocate()
        input.deallocate()
    }

    func read(_ buffer: UnsafeMutablePointer<UInt8>, _ count: Int) throws -> Int {
        guard remaining > 0, !finished else { return 0 }
        let want = min(count, remaining)
        while true {
            if stream.pointee.src_size == 0, !sourceEnded {
                let n = try source.read(input, inputCapacity)
                if n == 0 { sourceEnded = true }
                stream.pointee.src_ptr = UnsafePointer(input)
                stream.pointee.src_size = n
            }
            let beforeSrc = stream.pointee.src_size
            stream.pointee.dst_ptr = buffer
            stream.pointee.dst_size = want
            let flags = sourceEnded ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
            let status = compression_stream_process(stream, flags)
            let produced = want - stream.pointee.dst_size
            switch status {
            case COMPRESSION_STATUS_OK: break
            case COMPRESSION_STATUS_END: finished = true
            default: throw SevenZipError.damaged("deflate data")
            }
            if produced > 0 {
                remaining -= produced
                return produced
            }
            if finished || (sourceEnded && stream.pointee.src_size == 0) {
                throw SevenZipError.damaged("deflate stream ended early")
            }
            if stream.pointee.src_size == beforeSrc {
                throw SevenZipError.damaged("deflate data")
            }
        }
    }
}
