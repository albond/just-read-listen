import Foundation
import ReaderCore

// The shelf as registers and back. A book is its `life`, a few book registers, one register per mark and
// text replacement, and the registers of its files; its place is one register per device. Places and marks are
// kept inside one file (FilePos), and turned back into the book-wide chapter numbers the reader uses here, at this
// boundary.

/// The parts of a book a sync carries, as the options choose them.
struct SyncParts: OptionSet, Sendable, Hashable {
    let rawValue: Int
    static let meta = SyncParts(rawValue: 1 << 0)
    static let layout = SyncParts(rawValue: 1 << 1)
    static let status = SyncParts(rawValue: 1 << 2)
    /// The reading place, bookmarks and highlights.
    static let places = SyncParts(rawValue: 1 << 3)
    static let replacements = SyncParts(rawValue: 1 << 4)
    static let all: SyncParts = [.meta, .layout, .status, .places, .replacements]

    /// The part a register of a book belongs to.
    static func of(_ key: String) -> SyncParts {
        switch SyncKey.parse(key) {
        case .book(_, "st"): .status
        case .book(_, "opt"): [.meta, .layout]
        case .book(_, "pl"), .book(_, "pgs"): .layout
        case .book: .meta
        case .replacement: .replacements
        case .mark, .position, .furthest, .history: .places
        case .file: .layout
        default: []
        }
    }
}

/// What a device knows of the hashes of its book files and covers, which the shelf itself does not keep.
struct LocalHashes: Sendable, Hashable {
    /// The SHA-256 of each file, by file id.
    var files: [UUID: String] = [:]
    /// The SHA-256 of each cover, by its name on this device.
    var covers: [String: String] = [:]

    /// The hash of a cover: known, or carried in its name.
    func cover(_ name: String) -> String? { covers[name] ?? BlobName.sha(ofCoverFile: name) }
}

enum Projection {
    // MARK: Values

    static func ms(_ date: Date) -> JSONValue { .date(date) }

    static func date(_ value: JSONValue?) -> Date? {
        guard let value, case .int(let ms) = value else { return nil }
        return Date(timeIntervalSince1970: Double(ms) / 1000)
    }

    /// A 64-bit digest of a value, to tell whether a register changed.
    static func digest(_ value: JSONValue) -> UInt64 {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(128)
        value.write(into: &bytes)
        return FNV1a.hash(bytes)
    }

    /// A value as compared with what the shelf holds: the hand-edited flag of `meta` is the sync's own.
    static func comparable(_ key: String, _ value: JSONValue) -> JSONValue {
        guard case .object(var o) = value else { return value }
        switch SyncKey.parse(key) {
        case .book(_, "meta") where o["ed"] != nil: o["ed"] = nil
        // The edit level's fields (`Head.editLevel`) tell how and when, not what.
        case .book(_, "st") where o["imp"] != nil: o["imp"] = nil
        case .mark where o["et"] != nil: o["et"] = nil
        default: return value
        }
        return .object(o)
    }

    /// The fractional order of the item at `index`: fixed width, so it sorts as text.
    static func order(_ index: Int) -> String { String(format: "%08d", (index + 1) * 1024) }

    /// The name of a book file's bytes before they are hashed: its stored name in the old layout.
    static func legacy(_ name: String) -> String { "v1:" + name }

    static func unlegacy(_ h: String) -> String? { h.hasPrefix("v1:") ? String(h.dropFirst(3)) : nil }

    // MARK: Page settings

    /// How a book of fixed pages is shown, as `b.<B>.opt` carries it in `pg`: only the fields chosen. `layout` is not
    /// one of them: it goes under `b.<B>.pl` (`SyncKey.pageLayout`).
    static func pageSettingsValue(_ settings: PageSettings) -> JSONValue {
        var o: [String: JSONValue] = [:]
        if let direction = settings.direction { o["direction"] = .string(direction.rawValue) }
        if let fit = settings.fit { o["fit"] = .string(fit.rawValue) }
        if let spread = settings.spread { o["spread"] = .string(spread.rawValue) }
        if let coverAlone = settings.coverAlone { o["coverAlone"] = .bool(coverAlone) }
        if let cropMargins = settings.cropMargins { o["cropMargins"] = .bool(cropMargins) }
        if let textLanguage = settings.textLanguage { o["textLanguage"] = .string(textLanguage) }
        if let translate = settings.translate { o["translate"] = .bool(translate) }
        if let matchTheme = settings.matchTheme { o["matchTheme"] = .bool(matchTheme) }
        if let mode = settings.mode { o["mode"] = .string(mode.rawValue) }
        if let split = settings.split { o["split"] = .bool(split) }
        return .object(o)
    }

    /// The fields of `pg` build 5ed301a0 does not know, as `b.<B>.pgs` carries them; nil when none is chosen.
    static func newerPageFieldsValue(_ settings: PageSettings) -> JSONValue? {
        guard case .object(let all) = pageSettingsValue(settings) else { return nil }
        let newer = all.filter { newerPageFields.contains($0.key) }
        return newer.isEmpty ? nil : .object(newer)
    }

    /// The fields of `pg` that build 5ed301a0 does not know: it writes `pg` back without them.
    static let newerPageFields: Set<String> = ["textLanguage", "translate", "matchTheme", "mode", "split"]

    /// The page settings of `opt` and `pgs` together. The fields an older build knows come from `pg`. Each newer one
    /// comes from `pgs` when that is the later write; from `pg` when `opt` is later and `pg` carries the field (a build
    /// that writes them only there); else from `pgs` (an edit of `opt` by build 5ed301a0, which drops them).
    static func pageSettings(options: Reg?, newer: Reg?) -> PageSettings? {
        let pg = options?.v["pg"]
        guard let newer, case .object(let extra) = newer.v else { return pageSettings(pg) }
        let optionsLater = options.map { $0.isNewer(than: newer) } ?? false
        var fields = pg?.object ?? [:]
        for name in newerPageFields {
            if optionsLater, fields[name] != nil { continue }
            fields[name] = extra[name]
        }
        return pageSettings(.object(fields))
    }

    /// The page settings `pg` carries, read field by field: a value a newer version knows and this one does not
    /// leaves that field open, never the others. Nil when nothing readable is chosen.
    static func pageSettings(_ value: JSONValue?) -> PageSettings? {
        guard let o = value?.object else { return nil }
        let settings = PageSettings(direction: o["direction"]?.string.flatMap(PageDirection.init(rawValue:)),
                                    fit: o["fit"]?.string.flatMap(PageFit.init(rawValue:)),
                                    spread: o["spread"]?.string.flatMap(PageSpread.init(rawValue:)),
                                    coverAlone: o["coverAlone"]?.bool, cropMargins: o["cropMargins"]?.bool,
                                    textLanguage: o["textLanguage"]?.string.flatMap { $0.isEmpty ? nil : $0 },
                                    translate: o["translate"]?.bool, matchTheme: o["matchTheme"]?.bool,
                                    mode: o["mode"]?.string.flatMap(PageMode.init(rawValue:)), split: o["split"]?.bool)
        return settings.isEmpty ? nil : settings
    }

    // MARK: Places

    /// A place of the whole book as a place in one of its files.
    static func filePos(_ p: ReadingPosition, lastRead: Date, in files: [BookFile], move: PlaceMove? = nil) -> FilePos? {
        guard !files.isEmpty else { return nil }
        let count = files.reduce(0) { $0 + $1.visibleCount }
        let chapter = min(max(p.chapter, 0), max(count - 1, 0))
        let owner = LibraryStore.owner(of: chapter, in: files) ?? (files[files.count - 1].id, max(files[files.count - 1].chapterCount - 1, 0))
        let bf = p.bookFraction ?? (count > 0 ? (Double(p.chapter) + p.fractionInChapter) / Double(count) : 0)
        return FilePos(f: owner.file, c: owner.local, k: p.block, x: p.fractionInChapter, o: p.offset, bf: min(max(bf, 0), 1),
                       sn: p.snippet, ct: p.chapterTitle, lr: lastRead, h: move, ci: p.char)
    }

    /// A place in a file as a place of the whole book. A file that is no longer part of the book but holds the same
    /// bytes as one of its files (`hash` gives the hash the library names for a file: a book merged into this one) is
    /// read as that file, with its share worked out again here. Any other file is placed by the share of the book it
    /// was at.
    static func position(_ pos: FilePos, in files: [BookFile], hash: ((UUID) -> String?)? = nil) -> ReadingPosition {
        if let chapter = LibraryStore.chapter(of: (pos.f, pos.c), in: files) {
            var p = ReadingPosition(chapter: chapter, block: pos.k, fractionInChapter: pos.x, chapterTitle: pos.ct, snippet: pos.sn,
                                    offset: pos.o, char: pos.ci)
            p.bookFraction = pos.bf
            return p
        }
        if let hash, let h = hash(pos.f), let same = files.first(where: { $0.id != pos.f && hash($0.id) == h }),
           let chapter = LibraryStore.chapter(of: (same.id, pos.c), in: files) {
            return ReadingPosition(chapter: chapter, block: pos.k, fractionInChapter: pos.x, chapterTitle: pos.ct, snippet: pos.sn,
                                   offset: pos.o, char: pos.ci)
        }
        let count = files.reduce(0) { $0 + $1.visibleCount }
        let at = pos.bf * Double(count)
        let chapter = count > 0 ? min(Int(at), count - 1) : 0
        var p = ReadingPosition(chapter: chapter, block: 0, fractionInChapter: min(max(at - Double(chapter), 0), 1), chapterTitle: pos.ct,
                                snippet: pos.sn)
        p.bookFraction = pos.bf
        return p
    }

    /// A place in a file as a place of the whole book and its share of the book, reading a file of a book merged into
    /// this one as the file of the same bytes (`position(_:in:hash:)`).
    static func place(_ pos: FilePos, in files: [BookFile], state: ReplicaState) -> (position: ReadingPosition, fraction: Double) {
        let position = position(pos, in: files, hash: state.fileHash)
        guard position.bookFraction == nil, LibraryStore.chapter(of: (pos.f, pos.c), in: files) == nil,
              let share = filePos(position, lastRead: pos.lr, in: files)?.bf else { return (position, pos.bf) }
        return (position, share)
    }

    /// What the shelf holds of a book's place, as compared between syncs.
    static func placeValue(of book: Book) -> JSONValue {
        var o: [String: JSONValue] = [:]
        if let position = book.position, let pos = filePos(position, lastRead: book.lastRead ?? .distantPast, in: book.files),
           let value = pos.jsonOrNil {
            o["pos"] = value
        }
        if let lastRead = book.lastRead { o["lr"] = ms(lastRead) }
        return .object(o)
    }

    // MARK: Book to registers

    /// Every register of a book but its `life` and its places, for the parts given. Files and covers are named by
    /// their hash once it is known, by their format 1 name before.
    static func registers(of book: Book, parts: SyncParts = .all, hashes: LocalHashes = LocalHashes()) -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        let b = book.id
        if parts.contains(.meta) {
            out[SyncKey.meta(b)] = .object(["t": .string(book.title), "a": .string(book.author), "u": .bool(book.untitled),
                                            "ids": .array(book.identifiers.map(JSONValue.string)), "ad": ms(book.added)])
            out[SyncKey.series(b)] = .object(["n": book.series.map(JSONValue.string) ?? .null,
                                              "i": book.seriesIndex.map(JSONValue.double) ?? .null])
            var cover: [String: JSONValue] = ["h": book.coverName.map { .string(hashes.cover($0) ?? legacy($0)) } ?? .null,
                                              "p": book.coverPrint.map { .string(String($0)) } ?? .null,
                                              "sd": .string(String(book.coverSeed))]
            // Only a cover that has them carries its likeness (`th`) and where it came from (`src`), so the register
            // of every other book stays as it was. Value fields: a version that does not know them passes them by.
            if book.coverName != nil {
                if let thumb = book.coverThumb { cover["th"] = .string(thumb) }
                if let source = book.coverSource { cover["src"] = .string(source.rawValue) }
            }
            out[SyncKey.cover(b)] = .object(cover)
        }
        if parts.contains(.meta) || parts.contains(.layout) {
            var options: [String: JSONValue] = ["ap": .bool(book.apart), "man": .bool(book.manualLayout)]
            // Only a book that chose how its pages are shown carries `pg`, so the register of every other book
            // stays as it was.
            if let settings = book.pageSettings, !settings.isEmpty, case .object(let pg) = pageSettingsValue(settings), !pg.isEmpty {
                options["pg"] = .object(pg)
            }
            out[SyncKey.options(b)] = .object(options)
        }
        // The fields build 5ed301a0 does not know go under a key of their own too, only for a book that chose one;
        // `pg` keeps carrying them for the builds that read them there.
        if parts.contains(.layout), let settings = book.pageSettings, let newer = newerPageFieldsValue(settings) {
            out[SyncKey.pageSettings(b)] = newer
        }
        // Original or Adapted goes under a key of its own, only for a book that chose.
        if parts.contains(.layout), let layout = book.pageSettings?.layout {
            out[SyncKey.pageLayout(b)] = .object(["m": .string(layout.rawValue)])
        }
        if parts.contains(.status) {
            out[SyncKey.status(b)] = .object(["s": .string(book.status.rawValue), "f": book.finished.map(ms) ?? .null])
        }
        if parts.contains(.replacements) {
            for (i, rule) in book.replacements.enumerated() {
                out[SyncKey.replacement(b, rule.id)] = .object(["f": .string(rule.find), "r": .string(rule.replace),
                                                                "sc": .string(rule.scope.rawValue), "en": .bool(rule.enabled),
                                                                "o": .string(order(i))])
            }
        }
        if parts.contains(.places) {
            for mark in book.bookmarks {
                guard let pos = filePos(mark.position, lastRead: mark.created, in: book.files), let value = pos.jsonOrNil
                else { continue }
                out[SyncKey.mark(b, mark.id)] = .object(["k": "bm", "pos": value, "tx": .string(mark.text), "cr": ms(mark.created)])
            }
            for mark in book.highlights {
                guard let pos = filePos(mark.position, lastRead: mark.created, in: book.files), let value = pos.jsonOrNil
                else { continue }
                out[SyncKey.mark(b, mark.id)] = .object(["k": "hl", "pos": value, "len": .int(Int64(mark.length)), "tx": .string(mark.text),
                                                         "nt": .string(mark.note), "cl": .int(Int64(mark.colour)), "cr": ms(mark.created)])
            }
        }
        if parts.contains(.layout) {
            for (i, file) in book.files.enumerated() {
                let f = file.id
                out[SyncKey.blob(f)] = .object(["h": .string(hashes.files[f] ?? legacy(file.storedName)), "x": .string(file.format.fileExtension),
                                                "fmt": .string(file.format.rawValue), "n": .string(file.originalName),
                                                "b": .int(Int64(file.byteCount)), "ch": .int(Int64(file.chapterCount)), "ad": ms(file.added)])
                out[SyncKey.fileBook(f)] = .string(b.uuidString)
                out[SyncKey.order(f)] = .string(order(i))
                out[SyncKey.hidden(f)] = .array([.int(Int64(file.hiddenLeading)), .int(Int64(file.hiddenTrailing))])
                out[SyncKey.titles(f)] = .object(Dictionary(uniqueKeysWithValues: file.titles.map { (String($0.key), JSONValue.string($0.value)) }))
                out[SyncKey.fileOptions(f)] = .object(["o": (try? JSONValue(encoding: file.options)) ?? .null, "au": .bool(file.automatic)])
            }
        }
        return out
    }

    // MARK: Registers to books

    /// One pass over the state, grouped by the book each register ends up in after merges.
    struct Shelf {
        let state: ReplicaState
        let index: ReplicaState.Index
        var hashes = LocalHashes()
        var bookRegs: [UUID: [String: Reg]] = [:]
        var files: [UUID: [UUID]] = [:]
        var fileRegs: [UUID: [String: Reg]] = [:]
        var marks: [UUID: [UUID: Reg]] = [:]
        var replacements: [UUID: [UUID: Reg]] = [:]
        var places: [UUID: [ReplicaState.Place]] = [:]
        /// The books merged into each book.
        var mergedInto: [UUID: [UUID]] = [:]

        init(_ state: ReplicaState, hashes: LocalHashes = LocalHashes()) {
            self.state = state
            self.hashes = hashes
            index = ReplicaState.Index(state)
            var resolved: [UUID: UUID] = [:]
            func target(_ b: UUID) -> UUID {
                if let r = resolved[b] { return r }
                let r = state.resolve(b, index)
                resolved[b] = r
                return r
            }
            func keep(_ r: Reg, over old: Reg?) -> Bool { old.map { r.isNewer(than: $0) } ?? true }
            for (k, r) in state.regs {
                switch SyncKey.parse(k) {
                case .book(let b, let field):
                    bookRegs[b, default: [:]][field] = r
                case .replacement(let b, let id):
                    let t = target(b)
                    if keep(r, over: replacements[t]?[id]) { replacements[t, default: [:]][id] = r }
                case .mark(let b, let id):
                    let t = target(b)
                    if keep(r, over: marks[t]?[id]) { marks[t, default: [:]][id] = r }
                case .position(let b, let d):
                    guard !r.v.isNull, !ReplicaState.Index.isForgotten(r, of: d, index.forgotten),
                          let pos = FilePos(json: r.v) else { continue }
                    places[target(b), default: []].append(ReplicaState.Place(dev: d, book: b, pos: pos, t: r.t))
                case .file(let f, let field):
                    fileRegs[f, default: [:]][field] = r
                default:
                    continue
                }
            }
            for (b, life) in index.life where life.s == .into {
                let t = target(b)
                if t != b { mergedInto[t, default: []].append(b) }
            }
            for (f, b) in index.fileBook { files[target(b), default: []].append(f) }
            for (b, list) in files {
                files[b] = list.sorted { (index.fileOrder[$0] ?? "", $0.uuidString) < (index.fileOrder[$1] ?? "", $1.uuidString) }
            }
            for (b, list) in places { places[b] = list.sorted { ($0.t, $0.dev) > ($1.t, $1.dev) } }
        }

        func life(_ b: UUID) -> BookLife? { index.life[b] }
        var visible: Set<UUID> { Set(index.life.filter { $0.value.s == .live }.keys) }

        /// The book a file belongs to now, after merges.
        func book(ofFile f: UUID) -> UUID? { index.fileBook[f].map { state.resolve($0, index) } }

        /// Whether book `b`, merged into another (`into`), is still held there: the book it ends up in is on the shelf
        /// and holds each of `files`, listed under it or as a file of the same bytes. A merge whose keeper is gone, or
        /// no longer holds the files, is over: the book can be put back. `localHashes`: the hashes known on this
        /// device, for a file the library names none for.
        func mergeHolds(_ b: UUID, files: [UUID], localHashes: [UUID: String] = [:]) -> Bool {
            guard life(b)?.s == .into else { return false }
            let keeper = state.resolve(b, index)
            guard keeper != b, life(keeper)?.s == .live else { return false }
            let held = files.contains { book(ofFile: $0) != keeper }
                ? Set((self.files[keeper] ?? []).compactMap { fileHash($0) ?? localHashes[$0] }) : []
            return files.allSatisfy { f in
                book(ofFile: f) == keeper || (fileHash(f) ?? localHashes[f]).map(held.contains) ?? false
            }
        }

        /// A register of a book's own (`st`, `ser`, `cov`): the book's, or one a device set on a book merged into it
        /// after the merge, before it heard of it, when that is newer.
        func bookField(_ b: UUID, _ field: String) -> Reg? {
            var best = bookRegs[b]?[field]
            for m in mergedInto[b] ?? [] {
                guard let r = bookRegs[m]?[field], let merge = bookRegs[m]?["life"], r.t > merge.t,
                      best.map({ r.isNewer(than: $0) }) ?? true else { continue }
                best = r
            }
            return best
        }

        /// The hash the library names for a file's bytes.
        func fileHash(_ f: UUID) -> String? { fileRegs[f]?["blob"]?.v["h"]?.string.flatMap { BlobName.isSHA($0) ? $0 : nil } }

        /// The current place of a book: the rule of `ReplicaState.currentPlace(in:)`.
        func currentPlace(_ b: UUID) -> ReplicaState.Place? { ReplicaState.current(of: places[b] ?? []) }

        /// The file as the state describes it; nil when its registers are not all readable. A file named by its hash
        /// keeps the name `local` stores it under here.
        func file(_ f: UUID, local: BookFile? = nil) -> BookFile? {
            let regs = fileRegs[f] ?? [:]
            guard let blob = regs["blob"]?.v.object, let h = blob["h"]?.string else { return nil }
            let ext = blob["x"]?.string ?? ""
            guard let format = blob["fmt"]?.string.flatMap(BookFormat.init(rawValue:)) ?? BookFormat(fileName: "f." + ext) else { return nil }
            let stored = unlegacy(h) ?? local?.storedName ?? "\(f.uuidString).\(format.fileExtension)"
            var file = BookFile(id: f, originalName: blob["n"]?.string ?? stored, storedName: stored, format: format,
                                chapterCount: Int(blob["ch"]?.int ?? 0), byteCount: Int(blob["b"]?.int ?? 0),
                                added: Projection.date(blob["ad"]) ?? Date(timeIntervalSince1970: 0))
            if let hide = regs["hide"]?.v.array, hide.count == 2 {
                file.hiddenLeading = Int(hide[0].int ?? 0)
                file.hiddenTrailing = Int(hide[1].int ?? 0)
            }
            if let titles = regs["ttl"]?.v.object {
                file.titles = Dictionary(uniqueKeysWithValues: titles.compactMap { key, value in
                    Int(key).flatMap { index in value.string.map { (index, $0) } }
                })
            }
            if let opt = regs["opt"]?.v.object {
                if let options = opt["o"], !options.isNull, let decoded = try? options.decode(as: OpenOptions.self) { file.options = decoded }
                file.automatic = opt["au"]?.bool ?? false
            }
            return file
        }

        /// The book as the state describes it, with the parts not synced taken from `local`. Nil when it is not on
        /// the shelf, or not readable whole yet (a file or its details missing): the shelf keeps what it has then.
        func book(_ b: UUID, local: Book?, parts: SyncParts) -> Book? {
            guard life(b)?.s == .live, let regs = bookRegs[b], let meta = regs["meta"]?.v.object else { return nil }
            let ids = files[b] ?? []
            var bookFiles: [BookFile] = []
            for f in ids {
                guard let file = file(f, local: local?.files.first { $0.id == f }) else { return nil }
                bookFiles.append(file)
            }
            guard !bookFiles.isEmpty else { return nil }
            var book = local ?? Book(id: b, title: "", author: "", files: [])
            book.id = b
            if parts.contains(.meta) {
                book.title = meta["t"]?.string ?? ""
                book.author = meta["a"]?.string ?? ""
                book.untitled = meta["u"]?.bool ?? false
                book.identifiers = (meta["ids"]?.array ?? []).compactMap(\.string)
                book.added = Projection.date(meta["ad"]) ?? book.added
                let series = bookField(b, "ser")?.v.object
                book.series = series?["n"]?.string
                book.seriesIndex = series?["i"]?.double
                let cover = bookField(b, "cov")?.v.object
                if let h = cover?["h"] {
                    if h.isNull {
                        book.coverName = nil
                    } else if let name = h.string.flatMap(unlegacy) {
                        book.coverName = name
                    } else if let sha = h.string, BlobName.isSHA(sha) {
                        // The cover this device has under another name when it is the same picture.
                        if let mine = local?.coverName, hashes.cover(mine) == sha { book.coverName = mine } else {
                            book.coverName = BlobName.coverFile(sha)
                        }
                    }
                }
                if cover?["h"] != nil {
                    book.coverThumb = book.coverName == nil ? nil : cover?["th"]?.string
                    book.coverSource = book.coverName == nil ? nil : cover?["src"]?.string.flatMap(CoverSource.init(rawValue:))
                }
                book.coverPrint = cover?["p"]?.string.flatMap { UInt64($0) }
                if let seed = cover?["sd"]?.string.flatMap({ UInt64($0) }) { book.coverSeed = seed }
                book.apart = regs["opt"]?.v["ap"]?.bool ?? false
            }
            if parts.contains(.layout) {
                book.files = bookFiles
                book.manualLayout = regs["opt"]?.v["man"]?.bool ?? false
                var settings = Projection.pageSettings(options: regs["opt"], newer: regs["pgs"])
                if let layout = regs["pl"]?.v["m"]?.string.flatMap(PageLayoutMode.init(rawValue:)) {
                    settings = settings ?? PageSettings()
                    settings?.layout = layout
                }
                book.pageSettings = settings
            } else if local == nil {
                book.files = bookFiles
            }
            if parts.contains(.status), let st = bookField(b, "st")?.v.object {
                let status = st["s"]?.string.flatMap(ReadingStatus.init(rawValue:)) ?? book.status
                // A status from another device is not one this device set by reading.
                if status != book.status { book.edited[LibraryStore.implicitStatusPart] = nil }
                book.status = status
                book.finished = Projection.date(st["f"])
            }
            if parts.contains(.replacements) {
                let rules = (replacements[b] ?? [:]).compactMap { id, r -> (String, TextReplacement)? in
                    guard let o = r.v.object, let find = o["f"]?.string,
                          let scope = o["sc"]?.string.flatMap(TextReplacement.Scope.init(rawValue:)) else { return nil }
                    return (o["o"]?.string ?? "", TextReplacement(id: id, find: find, replace: o["r"]?.string ?? "", scope: scope,
                                                                  enabled: o["en"]?.bool ?? true))
                }
                book.replacements = rules.sorted { ($0.0, $0.1.id.uuidString) < ($1.0, $1.1.id.uuidString) }.map(\.1)
            }
            if parts.contains(.places) {
                var bookmarks: [Bookmark] = []
                var highlights: [Highlight] = []
                for (id, r) in marks[b] ?? [:] {
                    guard let o = r.v.object, let posVal = o["pos"], let pos = FilePos(json: posVal) else { continue }
                    let position = Projection.position(pos, in: book.files, hash: fileHash)
                    let created = Projection.date(o["cr"]) ?? pos.lr
                    if o["k"]?.string == "hl" {
                        highlights.append(Highlight(id: id, position: position, length: Int(o["len"]?.int ?? 0), text: o["tx"]?.string ?? "",
                                                    colour: Int(o["cl"]?.int ?? 0), note: o["nt"]?.string ?? "", created: created))
                    } else {
                        bookmarks.append(Bookmark(id: id, position: position, text: o["tx"]?.string ?? "", created: created))
                    }
                }
                book.bookmarks = Self.ordered(bookmarks, like: local?.bookmarks)
                book.highlights = Self.ordered(highlights, like: local?.highlights)
                if let place = currentPlace(b) {
                    book.position = Projection.position(place.pos, in: book.files, hash: fileHash)
                    book.lastRead = (places[b] ?? []).map(\.pos.lr).max()
                } else {
                    book.position = nil
                    book.lastRead = nil
                }
            } else if let local, local.files != book.files {
                LibraryStore.relayout(&book, from: local.files)
            }
            return book
        }

        /// Marks in the order the shelf already shows them when it shows the same ones; newest first otherwise.
        static func ordered<Item: SyncMark>(_ items: [Item], like local: [Item]?) -> [Item] {
            if let local, Set(local.map(\.id)) == Set(items.map(\.id)) {
                let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
                return local.compactMap { byID[$0.id] }
            }
            return items.sorted { $0.created != $1.created ? $0.created > $1.created : $0.id.uuidString < $1.id.uuidString }
        }
    }

    /// Whether two versions of a book are the same as far as a sync of `parts` can tell.
    static func same(_ a: Book, _ b: Book, parts: SyncParts, hashes: LocalHashes = LocalHashes()) -> Bool {
        guard registers(of: a, parts: parts, hashes: hashes) == registers(of: b, parts: parts, hashes: hashes) else { return false }
        return !parts.contains(.places) || placeValue(of: a) == placeValue(of: b)
    }
}
