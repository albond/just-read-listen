import Foundation

/// A bilevel picture as JB2 keeps it: rows from the bottom up, as DjVu counts them, one byte a pixel (0 or 1).
struct JB2Bitmap: Sendable {
    var width: Int
    var height: Int
    var bits: [UInt8]

    init(width: Int, height: Int, bits: [UInt8]) {
        self.width = width
        self.height = height
        self.bits = bits
    }

    func pixel(_ x: Int, _ y: Int) -> UInt8 {
        x >= 0 && y >= 0 && x < width && y < height ? bits[y * width + x] : 0
    }

    /// Where the ink is: the first and last columns and rows (from the bottom) with a black pixel. An empty
    /// bitmap gives right = top = -1 and left = bottom = 0, as the format reckons it.
    var bounds: JB2Bounds {
        var left = width, right = -1, bottom = height, top = -1
        bits.withUnsafeBufferPointer { pixels in
            for y in 0..<height {
                let row = y * width
                for x in 0..<width where pixels[row + x] != 0 {
                    if x < left { left = x }
                    if x > right { right = x }
                    if y < bottom { bottom = y }
                    top = y
                }
            }
        }
        if right < 0 { return JB2Bounds(left: 0, right: -1, bottom: 0, top: -1) }
        return JB2Bounds(left: left, right: right, bottom: bottom, top: top)
    }
}

struct JB2Bounds: Sendable, Equatable {
    var left: Int
    var right: Int
    var bottom: Int
    var top: Int
    var width: Int { right - left + 1 }
    var height: Int { top - bottom + 1 }
}

/// A shape drawn on the page: its lower left pixel, counted from the lower left of the page.
struct JB2Blit: Sendable, Equatable {
    var shape: Int32
    var left: Int32
    var bottom: Int32
}

/// The shapes a page library shares between pages (a Djbz chunk).
struct JB2Dictionary: Sendable {
    var shapes: [JB2Bitmap]
    var bounds: [JB2Bounds]
    var byteCount: Int { shapes.reduce(0) { $0 + $1.bits.count } + 64 }
}

/// A decoded bilevel page (an Sjbz chunk): its shapes and where they go. The page bitmap itself is never made;
/// a render draws only the shapes over the part it shows.
struct JB2Image: Sendable {
    var width: Int
    var height: Int
    var shapes: [JB2Bitmap]
    var blits: [JB2Blit]
    var byteCount: Int { shapes.reduce(0) { $0 + $1.bits.count } + blits.count * 12 + 64 }
}

/// The JB2 decoder: records of shapes coded pixel by pixel in a context of their neighbours (or of a shape they
/// refine), placed relative to the previous shape, with numbers in adaptive binary trees.
struct JB2Decoder {
    static let bigPositive = 262_142
    static let bigNegative = -262_143
    /// Pixels a single shape and all of a page's shapes may hold.
    static let maxShapePixels = 1 << 26
    static let maxPixels = 1 << 27
    /// Records and shapes one stream may hold, and the comment bytes it may carry: a few bits of input can repeat
    /// an empty record for ever, so their number is bounded as well as their pixels.
    static let maxRecords = 1 << 21
    static let maxShapes = 1 << 20
    static let maxCommentBytes = 1 << 20
    /// What an empty shape counts toward the pixels, so empty shapes cost something too.
    static let emptyShapeCost = 16

    private enum Number: Int {
        case recordType, matchIndex, commentByte, commentLength, absoluteX, absoluteY, absoluteWidth, absoluteHeight,
             imageSize, inheritedCount, relativeXCurrent, relativeXLast, relativeYCurrent, relativeYLast,
             relativeWidth, relativeHeight
    }

    private var zp: ZPDecoder
    private var cells: [UInt8] = [0]
    private var leftCells: [Int32] = [0]
    private var rightCells: [Int32] = [0]
    private var roots = [Int32](repeating: 0, count: 16)
    private var refinementFlag: UInt8 = 0
    private var offsetType: UInt8 = 0
    private var direct = [UInt8](repeating: 0, count: 1024)
    private var cross = [UInt8](repeating: 0, count: 2048)

    private var imageWidth = 0
    private var imageHeight = 0
    private var lastLeft = 0
    private var lastRowLeft = 0
    private var lastRowBottom = 0
    private var lastRight = 0
    private var lastBottom = 0
    private var shortList = [0, 0, 0]
    private var shortListPosition = 0

    private var shapes: [JB2Bitmap] = []
    private var library: [Int] = []
    private var libraryBounds: [JB2Bounds] = []
    private var blits: [JB2Blit] = []
    private var pixels = 0

    private init(_ data: [UInt8]) {
        zp = ZPDecoder(data)
    }

    /// Decodes a page. `dictionary` gives the shared shapes the page names (its INCL), asked for only when the
    /// page says it needs them.
    static func image(_ data: [UInt8], dictionary: () throws -> JB2Dictionary?) throws -> JB2Image {
        var decoder = JB2Decoder(data)
        try decoder.run(isDictionary: false, dictionary: dictionary)
        return JB2Image(width: decoder.imageWidth, height: decoder.imageHeight, shapes: decoder.shapes, blits: decoder.blits)
    }

    /// Decodes a library of shared shapes.
    static func dictionary(_ data: [UInt8], inherited: () throws -> JB2Dictionary? = { nil }) throws -> JB2Dictionary {
        var decoder = JB2Decoder(data)
        try decoder.run(isDictionary: true, dictionary: inherited)
        return JB2Dictionary(shapes: decoder.library.map { decoder.shapes[$0] }, bounds: decoder.libraryBounds)
    }

    // MARK: Records

    private mutating func run(isDictionary: Bool, dictionary: () throws -> JB2Dictionary?) throws {
        var started = false
        var records = 0
        var comments = 0
        while true {
            if zp.exhausted { throw PageBookError.damaged }
            records += 1
            guard records <= Self.maxRecords else { throw PageBookError.damaged }
            if records & 255 == 0 { try Task.checkCancellation() }
            let type = try number(0, 11, .recordType)
            switch type {
            case 0:
                guard !started else { throw PageBookError.damaged }
                let width = try number(0, Self.bigPositive, .imageSize)
                let height = try number(0, Self.bigPositive, .imageSize)
                _ = zp.decode(&refinementFlag)
                if isDictionary {
                    guard width == 0, height == 0 else { throw PageBookError.damaged }
                } else {
                    guard width > 0, height > 0 else { throw PageBookError.damaged }
                }
                imageWidth = width
                imageHeight = height
                lastLeft = 1 + width
                lastRowLeft = 0
                lastRowBottom = height
                lastRight = 0
                fillShortList(height)
                started = true
            case 9:
                if started {
                    resetNumbers()
                } else {
                    let count = try number(0, Self.bigPositive, .inheritedCount)
                    guard shapes.isEmpty else { throw PageBookError.damaged }
                    if count > 0 {
                        guard let shared = try dictionary(), shared.shapes.count >= count else { throw PageBookError.damaged }
                        shapes = Array(shared.shapes[0..<count])
                        library = Array(0..<count)
                        libraryBounds = Array(shared.bounds[0..<count])
                    }
                }
            case 1, 2, 3:
                guard started, !isDictionary || type == 2 else { throw PageBookError.damaged }
                let width = try number(0, Self.bigPositive, .absoluteWidth)
                let height = try number(0, Self.bigPositive, .absoluteHeight)
                let bitmap = try directBitmap(width: width, height: height)
                let shape = try add(bitmap)
                if type != 2 { try place(shape, rows: height, columns: width) }
                if type != 3 { addToLibrary(shape) }
            case 4, 5, 6:
                guard started, !isDictionary || type == 5 else { throw PageBookError.damaged }
                let match = try number(0, library.count - 1, .matchIndex)
                guard library.indices.contains(match) else { throw PageBookError.damaged }
                let bounds = libraryBounds[match]
                let width = bounds.width + (try number(Self.bigNegative, Self.bigPositive, .relativeWidth))
                let height = bounds.height + (try number(Self.bigNegative, Self.bigPositive, .relativeHeight))
                guard width >= 0, height >= 0 else { throw PageBookError.damaged }
                let bitmap = try refinedBitmap(width: width, height: height, reference: shapes[library[match]], bounds: bounds)
                let shape = try add(bitmap)
                if type != 5 { try place(shape, rows: height, columns: width) }
                if type != 6 { addToLibrary(shape) }
            case 7:
                guard started, !isDictionary else { throw PageBookError.damaged }
                let match = try number(0, library.count - 1, .matchIndex)
                guard library.indices.contains(match) else { throw PageBookError.damaged }
                let bounds = libraryBounds[match]
                let place = try relativeLocation(rows: bounds.height, columns: bounds.width)
                blits.append(JB2Blit(shape: Int32(library[match]), left: Int32(clamping: place.left - bounds.left),
                                     bottom: Int32(clamping: place.bottom - bounds.bottom)))
            case 8:
                guard started, !isDictionary else { throw PageBookError.damaged }
                let width = try number(0, Self.bigPositive, .absoluteWidth)
                let height = try number(0, Self.bigPositive, .absoluteHeight)
                let shape = try add(try directBitmap(width: width, height: height))
                let left = try number(1, imageWidth, .absoluteX)
                let top = try number(1, imageHeight, .absoluteY)
                blits.append(JB2Blit(shape: Int32(shape), left: Int32(left - 1), bottom: Int32(top - height)))
            case 10:
                let length = try number(0, Self.bigPositive, .commentLength)
                comments += length
                guard comments <= Self.maxCommentBytes else { throw PageBookError.damaged }
                for _ in 0..<length {
                    _ = try number(0, 255, .commentByte)
                    if zp.exhausted { throw PageBookError.damaged }
                }
            case 11:
                guard started || isDictionary else { throw PageBookError.damaged }
                return
            default:
                throw PageBookError.damaged
            }
            guard blits.count < 4_000_000 else { throw PageBookError.damaged }
        }
    }

    private mutating func add(_ bitmap: JB2Bitmap) throws -> Int {
        guard shapes.count < Self.maxShapes else { throw PageBookError.damaged }
        shapes.append(bitmap)
        return shapes.count - 1
    }

    private mutating func addToLibrary(_ shape: Int) {
        library.append(shape)
        libraryBounds.append(shapes[shape].bounds)
    }

    private mutating func place(_ shape: Int, rows: Int, columns: Int) throws {
        let place = try relativeLocation(rows: rows, columns: columns)
        blits.append(JB2Blit(shape: Int32(shape), left: Int32(clamping: place.left), bottom: Int32(clamping: place.bottom)))
    }

    // MARK: Places

    private mutating func relativeLocation(rows: Int, columns: Int) throws -> (left: Int, bottom: Int) {
        let newRow = zp.decode(&offsetType) == 1
        let left: Int, bottom: Int
        if newRow {
            let dx = try number(Self.bigNegative, Self.bigPositive, .relativeXLast)
            let dy = try number(Self.bigNegative, Self.bigPositive, .relativeYLast)
            left = lastRowLeft + dx
            let top = lastRowBottom + dy
            bottom = top - rows + 1
            lastLeft = left
            lastRowLeft = left
            lastRight = left + columns - 1
            lastBottom = bottom
            lastRowBottom = bottom
            fillShortList(bottom)
        } else {
            let dx = try number(Self.bigNegative, Self.bigPositive, .relativeXCurrent)
            let dy = try number(Self.bigNegative, Self.bigPositive, .relativeYCurrent)
            left = lastRight + dx
            bottom = lastBottom + dy
            lastLeft = left
            lastRight = left + columns - 1
            lastBottom = updateShortList(bottom)
        }
        return (left - 1, bottom - 1)
    }

    private mutating func fillShortList(_ value: Int) {
        shortList = [value, value, value]
        shortListPosition = 0
    }

    /// Keeps the bottoms of the last three shapes of a row and gives their median.
    private mutating func updateShortList(_ value: Int) -> Int {
        shortListPosition += 1
        if shortListPosition == 3 { shortListPosition = 0 }
        shortList[shortListPosition] = value
        let s0 = shortList[0], s1 = shortList[1], s2 = shortList[2]
        return s0 >= s1 ? (s0 > s2 ? (s1 >= s2 ? s1 : s2) : s0) : (s0 < s2 ? (s1 >= s2 ? s2 : s1) : s0)
    }

    // MARK: Numbers

    private mutating func resetNumbers() {
        cells = [0]
        leftCells = [0]
        rightCells = [0]
        for index in roots.indices { roots[index] = 0 }
    }

    private mutating func newCell() throws -> Int32 {
        guard cells.count < 1 << 22 else { throw PageBookError.damaged }
        cells.append(0)
        leftCells.append(0)
        rightCells.append(0)
        return Int32(cells.count - 1)
    }

    /// A number in low...high, decided bit by bit down a tree of contexts that grows as numbers are seen.
    private mutating func number(_ lowest: Int, _ highest: Int, _ which: Number) throws -> Int {
        var low = Int64(lowest), high = Int64(highest)
        var negative = false
        var cutoff: Int64 = 0
        var phase = 1
        var range = Int64.max
        var parent: Int32 = 0
        var right = false
        while range != 1 {
            var node: Int32
            if parent == 0 {
                node = roots[which.rawValue]
                if node == 0 {
                    node = try newCell()
                    roots[which.rawValue] = node
                }
            } else {
                node = right ? rightCells[Int(parent)] : leftCells[Int(parent)]
                if node == 0 {
                    node = try newCell()
                    if right { rightCells[Int(parent)] = node } else { leftCells[Int(parent)] = node }
                }
            }
            let decision = low >= cutoff || (high >= cutoff && zp.decode(&cells[Int(node)]) == 1)
            parent = node
            right = decision
            switch phase {
            case 1:
                negative = !decision
                if negative {
                    let temp = -low - 1
                    low = -high - 1
                    high = temp
                }
                phase = 2
                cutoff = 1
            case 2:
                if !decision {
                    phase = 3
                    range = (cutoff + 1) / 2
                    if range == 1 { cutoff = 0 } else { cutoff -= range / 2 }
                } else {
                    cutoff += cutoff + 1
                    guard cutoff < (Int64(1) << 40) else { throw PageBookError.damaged }
                }
            default:
                range /= 2
                if range != 1 {
                    if !decision { cutoff -= range / 2 } else { cutoff += range / 2 }
                } else if !decision {
                    cutoff -= 1
                }
            }
        }
        let resolved = negative ? -cutoff - 1 : cutoff
        guard let result = Int(exactly: resolved) else { throw PageBookError.damaged }
        return result
    }

    // MARK: Bitmaps

    private mutating func checkSize(width: Int, height: Int) throws {
        guard width >= 0, height >= 0, width <= Self.maxShapePixels, height <= Self.maxShapePixels,
              width * height <= Self.maxShapePixels else { throw PageBookError.damaged }
        pixels += max(width * height, Self.emptyShapeCost)
        guard pixels <= Self.maxPixels else { throw PageBookError.damaged }
    }

    /// A shape coded on its own, each pixel in the context of ten neighbours above and to the left.
    private mutating func directBitmap(width: Int, height: Int) throws -> JB2Bitmap {
        try checkSize(width: width, height: height)
        guard width > 0, height > 0 else { return JB2Bitmap(width: width, height: height, bits: []) }
        // Two columns of blank on each side and blank rows above, so the template never leaves the buffer.
        let pitch = width + 4
        var buffer = [UInt8](repeating: 0, count: pitch * (height + 3))
        buffer.withUnsafeMutableBufferPointer { b in
            direct.withUnsafeMutableBufferPointer { contexts in
                for y in stride(from: height - 1, through: 0, by: -1) {
                    // Past the end of the data every pixel is padding: stop at the first such row.
                    if zp.exhausted { break }
                    let r0 = y * pitch + 2, r1 = r0 + pitch, r2 = r1 + pitch
                    var context = Int(b[r2 - 1]) << 9 | Int(b[r2]) << 8 | Int(b[r2 + 1]) << 7
                        | Int(b[r1 - 2]) << 6 | Int(b[r1 - 1]) << 5 | Int(b[r1]) << 4 | Int(b[r1 + 1]) << 3
                        | Int(b[r1 + 2]) << 2 | Int(b[r0 - 2]) << 1 | Int(b[r0 - 1])
                    for x in 0..<width {
                        let n = zp.decode(&contexts[context])
                        b[r0 + x] = UInt8(n)
                        context = ((context << 1) & 0x37a) | Int(b[r1 + x + 3]) << 2 | Int(b[r2 + x + 2]) << 7 | n
                    }
                }
            }
        }
        if zp.exhausted { throw PageBookError.damaged }
        return JB2Bitmap(width: width, height: height, bits: Self.unpad(buffer, width: width, height: height, pitch: pitch))
    }

    /// A shape coded as a change of a library shape: each pixel in the context of its neighbours and of the
    /// pixels around the same place in the other shape, the two aligned on their centres.
    private mutating func refinedBitmap(width: Int, height: Int, reference: JB2Bitmap, bounds: JB2Bounds) throws -> JB2Bitmap {
        try checkSize(width: width, height: height)
        guard width > 0, height > 0 else { return JB2Bitmap(width: width, height: height, bits: []) }
        let xShift = (width / 2 - width + 1) - (bounds.width / 2 - bounds.right)
        let yShift = (height / 2 - height + 1) - (bounds.height / 2 - bounds.top)
        let pitch = width + 4
        var buffer = [UInt8](repeating: 0, count: pitch * (height + 3))
        // Rows of the reference under the new shape, moved into its columns, padded like the buffer.
        func referenceRow(_ y: Int) -> [UInt8] {
            var row = [UInt8](repeating: 0, count: pitch + 1)
            guard y >= 0, y < reference.height else { return row }
            let base = y * reference.width
            for x in -2..<(width + 2) {
                let source = x + xShift
                if source >= 0 && source < reference.width { row[x + 2] = reference.bits[base + source] }
            }
            return row
        }
        var cy = height - 1 + yShift
        var up = referenceRow(cy + 1), middle = referenceRow(cy), down = referenceRow(cy - 1)
        buffer.withUnsafeMutableBufferPointer { b in
            cross.withUnsafeMutableBufferPointer { contexts in
                for y in stride(from: height - 1, through: 0, by: -1) {
                    if zp.exhausted { break }
                    let r0 = y * pitch + 2, r1 = r0 + pitch
                    up.withUnsafeBufferPointer { xu in
                        middle.withUnsafeBufferPointer { xm in
                            down.withUnsafeBufferPointer { xd in
                                var context = Int(b[r1 - 1]) << 10 | Int(b[r1]) << 9 | Int(b[r1 + 1]) << 8
                                    | Int(b[r0 - 1]) << 7 | Int(xu[2]) << 6
                                    | Int(xm[1]) << 5 | Int(xm[2]) << 4 | Int(xm[3]) << 3
                                    | Int(xd[1]) << 2 | Int(xd[2]) << 1 | Int(xd[3])
                                for x in 0..<width {
                                    let n = zp.decode(&contexts[context])
                                    b[r0 + x] = UInt8(n)
                                    context = ((context << 1) & 0x636) | Int(b[r1 + x + 2]) << 8 | n << 7
                                        | Int(xu[x + 3]) << 6 | Int(xm[x + 4]) << 3 | Int(xd[x + 4])
                                }
                            }
                        }
                    }
                    cy -= 1
                    up = middle
                    middle = down
                    down = referenceRow(cy - 1)
                }
            }
        }
        if zp.exhausted { throw PageBookError.damaged }
        return JB2Bitmap(width: width, height: height, bits: Self.unpad(buffer, width: width, height: height, pitch: pitch))
    }

    private static func unpad(_ buffer: [UInt8], width: Int, height: Int, pitch: Int) -> [UInt8] {
        var bits = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            let from = y * pitch + 2
            bits[(y * width)..<(y * width + width)] = buffer[from..<(from + width)]
        }
        return bits
    }
}
