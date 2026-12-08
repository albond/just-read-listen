import Foundation

// Taking in the other devices' heads. The hot path lists `heads/` only (or, on iCloud, reads only the heads the
// provider reported changed), reads the heads whose signature changed, fetches the immutable segments they name
// that are not covered yet, and applies everything. A device's ops are covered only through a range read in full;
// anything that cannot be read yet is tried again on the next pull and never covered meanwhile.

extension SyncReplica {
    /// Takes in what changed. `changed` holds the paths a pushing backend reported ("heads/<dev>.jrh"); without it,
    /// or before the first full pass, `heads/` is listed. One pull runs at a time.
    @discardableResult
    public func pull(changed: Set<String>? = nil) async throws -> PullReport {
        guard !pulling else { return PullReport(complete: false) }
        pulling = true
        snapListing = nil
        defer { pulling = false }
        return try await pullOnce(changed)
    }

    /// The device of a head path, or nil for anything else.
    static func headDevice(_ path: String) -> Dev? {
        let parts = path.split(separator: "/")
        guard parts.count == 2, parts[0] == "heads", parts[1].hasSuffix(".jrh") else { return nil }
        let name = String(parts[1].dropLast(4))
        guard let dev = Dev(name), dev.text == name else { return nil }
        return dev
    }

    private struct Fetched: Sendable {
        var dev: Dev
        var item: RemoteItem?
        var result: ReadResult
        var conflicts: [Data]
    }

    private func pullOnce(_ hint: Set<String>?) async throws -> PullReport {
        var report = PullReport()
        polls += 1
        if restoredCopy {
            // A record that could not be read (no inst): the old id is left for good.
            if copyInst == nil { try await removeTornOwnHead() }
            restoredCopy = false
            try restampAfterCopy(&report, backup: copyBoundary ?? 0)
        }
        if let hint, firstPassDone {
            // Heads still unresolved are tried again with every pull.
            let devices = Set(hint.compactMap(Self.headDevice)).union(peers.filter { $0.value.signature == nil }.keys)
            _ = try await take(Array(devices), listing: nil, full: false, report: &report)
            lastPullComplete = false
            return report
        }
        var listing: [Dev: RemoteItem] = [:]
        for item in try await library.list("heads") where !item.isFolder {
            if let dev = Self.headDevice("heads/" + item.name) { listing[dev] = item }
        }
        // Without tags a share may report a changed file as unchanged for a while, so every fifth poll reads every
        // head.
        let full = !firstPassDone || (!library.caps.contains(.etags) && polls % 5 == 0)

        // This device's own head first: a copy of this device (a restored backup) must take a new id before it
        // takes in anything else.
        let own = listing[me]
        if let own, !own.uploaded { report.ownHeadWaiting = PullReport.OwnHeadWaiting(path: "heads/\(own.name)", error: own.uploadError) }
        var checkOwn = !firstPassDone || full
        if let own, !checkOwn {
            if ownWriteUnseen {
                ownSignature = own.signature
                ownWriteUnseen = false
            } else if own.signature != ownSignature, !unstableSignatures {
                checkOwn = true
            }
        }
        if own == nil, lastHead != nil { republish = true }
        var ownResolved = true
        if checkOwn, let own { ownResolved = try await checkOwnHead(own, signatureChanged: firstPassDone && !full, &report) }

        let devices = listing.keys.filter { $0 != me }.filter { dev in
            full || peers[dev]?.signature == nil || peers[dev]?.signature != listing[dev]?.signature
        }
        let headsResolved = try await take(devices, listing: listing, full: full, report: &report)
        if headsResolved, ownResolved { firstPassDone = true }
        lastPullComplete = headsResolved && ownResolved && report.complete && peers.values.allSatisfy { $0.signature != nil }
        lastPullAt = env.now()
        return report
    }

    /// Reads the heads of `devices` and takes them in. Returns whether every head could be read.
    private func take(_ devices: [Dev], listing: [Dev: RemoteItem]?, full: Bool, report: inout PullReport) async throws -> Bool {
        let library = self.library
        let caps = library.caps
        let jobs: [(Dev, RemoteItem?, String?)] = devices.filter { $0 != me }.sorted().map { dev in
            (dev, listing?[dev], full ? nil : peers[dev]?.tag)
        }
        let fetched = try await SyncEngine.concurrently(jobs, limit: env.parallel) { dev, item, tag -> Fetched in
            let path = Pusher.headPath(dev)
            let result = try await library.read(path, ifNot: tag)
            var conflicts: [Data] = []
            if case .data = result, caps.contains(.versions) { conflicts = try await library.conflictVersions(path) }
            return Fetched(dev: dev, item: item, result: result, conflicts: conflicts)
        }.sorted { $0.dev < $1.dev }

        var heads: [(dev: Dev, item: RemoteItem?, tag: String?, head: Head, file: Data?)] = []
        var headsResolved = true
        for f in fetched {
            switch f.result {
            case .unchanged:
                if let head = peers[f.dev]?.head { heads.append((f.dev, f.item, peers[f.dev]?.tag, head, nil)) }
            case .missing:
                continue
            case .pending:
                headsResolved = false
                report.waiting = true
            case .data(let data, let tag):
                report.headsRead += 1
                let versions = ([data] + f.conflicts).compactMap { file in (try? Head(file: file)).map { ($0, file) } }
                    .filter { $0.0.dev == f.dev }
                guard let newest = versions.max(by: { $0.0.seq < $1.0.seq }) else {
                    // Not readable: a torn file, tried again next time. It does not hold up the first pass, or two
                    // devices whose heads were both torn would each wait for the other to write again.
                    report.complete = false
                    continue
                }
                heads.append((f.dev, f.item, tag, newest.0, newest.1))
            }
        }

        // Another device has seen more of this device's ops than this device remembers making: its local state was
        // lost or restored. It takes a new id rather than reuse numbers others have covered.
        if heads.contains(where: { $0.head.seen[me, default: 0] > highWater }) { try restampAfterCopy(&report) }

        // The snapshots the heads build on, each read once: a new device starts from one of them.
        let snapshotsBefore = report.snapshotsRead
        try await joinSnapshots(of: heads.map(\.head), &report)

        // The first pass always saves, so the record (and the inst in it) exists from then on.
        var dirty = report.restamp != nil || !firstPassDone || report.snapshotsRead > snapshotsBefore
        for entry in heads where entry.dev != me {
            let changed = try await takeIn(entry.head, file: entry.file, from: entry.dev, item: entry.item, tag: entry.tag,
                                           among: heads.map(\.head), report: &report)
            dirty = dirty || changed
        }
        if !headsResolved { report.complete = false }
        // A forgotten device's head counts only once it moves past what was forgotten of it.
        if dropForgottenHeads() { dirty = true }
        if dirty { try save() }
        return headsResolved
    }

    /// Takes in one head: the snapshot it builds on if this device lags behind it, the segments not yet covered,
    /// and the tail. Returns whether anything this device keeps changed.
    private func takeIn(_ given: Head, file: Data?, from dev: Dev, item: RemoteItem?, tag: String?, among heads: [Head],
                        report: inout PullReport) async throws -> Bool {
        let library = self.library
        var peer = peers[dev] ?? Peer()
        let before = peer
        let changedBefore = report.changedKeys.count
        var head = given
        if let old = peer.head, old.inst == head.inst, head.seq < old.seq {
            // An older version than one already taken in, seen through a delayed copy or a conflict version.
            head = old
        }
        var resolved = true

        // A device that lags behind what the head's snapshot holds of `dev` takes it from a snapshot.
        if let base = head.base, replica.state.vv[dev, default: 0] < base.vvMe {
            if try await !joinCovering(dev, through: base.vvMe, preferring: base.snap, among: heads, &report) { resolved = false }
        }

        var covered = replica.state.vv[dev, default: 0]
        var contiguous = resolved
        let needed = head.segs.sorted { $0.from < $1.from }.filter { $0.to > covered }
        let missing = needed.filter { segmentCache[$0.path] == nil }
        let got = try await SyncEngine.concurrently(missing, limit: env.parallel) { seg in
            (seg, try await library.read(seg.path, ifNot: nil))
        }
        for (seg, result) in got {
            if result == .pending { report.waiting = true }
            guard case .data(let data, _) = result, let segment = try? Segment(file: data), segment.dev == dev,
                  segment.from == seg.from, segment.to == seg.to else { continue }
            segmentCache[seg.path] = segment
            report.segmentsRead += 1
        }
        let wall = wallMs()
        // Ops already covered here (by a snapshot, say) are taken in only to keep a purge a purge.
        let held = replica.state.vv[dev, default: 0]
        let pendingKeys = Set(journal.pending.map(\.k))
        // Only copies not yet published settle: one this device already published stands as an edit of its own,
        // and the order of edits decides between the two, as on every other device.
        let published = lastHead?.seq ?? 0
        let copies: [UInt64: UInt64] = copied.map { c in
            c.old == dev ? Dictionary(uniqueKeysWithValues: c.seqs.filter { $0.key > published }.map { ($0.value, $0.key) }) : [:]
        } ?? [:]
        func take(_ op: Op) {
            // The original's own version of an op this restored copy made again: the copy's register becomes it.
            if let mine = copies[op.s], replica.settleCopy(op.k, seq: mine, as: Reg(v: op.v, t: op.t, d: dev, s: op.s)) {
                report.changedKeys.insert(op.k)
                noteStoredKeyChanged(op.k)
            }
            if op.s <= held {
                let before = replica.state.regs[op.k]
                guard replica.receiveCovered(op, from: dev, wallMs: wall) else { return }
                report.changedKeys.insert(op.k)
                noteStoredKeyChanged(op.k)
                if replica.state.regs[op.k] == nil, before != nil, pendingKeys.contains(op.k) {
                    purged[op.k] = Reg(v: op.v, t: op.t, d: dev, s: op.s)
                }
            } else if replica.receive(op, from: dev, wallMs: wall).changed {
                report.changedKeys.insert(op.k)
                noteStoredKeyChanged(op.k)
            }
        }
        for seg in needed {
            guard let segment = segmentCache[seg.path] else {
                contiguous = false
                resolved = false
                continue
            }
            for op in segment.ops { take(op) }
            if contiguous {
                if seg.from <= covered + 1 { covered = max(covered, seg.to) } else { contiguous = false; resolved = false }
            }
        }
        for op in head.tail.ops { take(op) }
        if contiguous, head.tail.from <= covered + 1 { covered = max(covered, head.seq) } else { resolved = false }
        let coveredBefore = replica.state.vv[dev, default: 0]
        replica.cover(dev, through: covered)
        for seg in needed where seg.to <= covered { segmentCache[seg.path] = nil }

        if peer.head == nil || peer.head!.inst != head.inst || peer.head!.seq < head.seq || (peer.head!.seq == head.seq && file != nil) {
            if peer.head.map({ $0.inst != head.inst || $0.seq != head.seq || $0.at != head.at }) ?? true { peer.heard = env.now() }
            peer.head = head
            if let file, head == given { files[dev] = file }
        }
        // Without a listing (a pushed change) there is no signature; any value tells the version was taken in.
        peer.signature = resolved ? (item?.signature ?? "pushed") : nil
        peer.tag = resolved ? tag : nil
        if !resolved { report.complete = false }
        peers[dev] = peer
        // A new signature or tag alone is not worth writing the record for: at worst the head is read once more.
        return peer.head != before.head || covered > coveredBefore || report.changedKeys.count > changedBefore
    }

    /// Reads this device's own head: a copy of the device takes a new id, a head written just before a crash is
    /// adopted, and a missing or older one is written again.
    private func checkOwnHead(_ item: RemoteItem, signatureChanged: Bool, _ report: inout PullReport) async throws -> Bool {
        let path = Pusher.headPath(me)
        switch try await library.read(path, ifNot: nil) {
        case .data(let data, _):
            report.headsRead += 1
            var files = [data]
            if library.caps.contains(.versions) { files += try await library.conflictVersions(path) }
            let decoded = files.compactMap { file in (try? Head(file: file)).map { ($0, file) } }.filter { $0.0.dev == me }
            let heads = decoded.map(\.0)
            guard let newest = decoded.max(by: { $0.0.seq < $1.0.seq }) else {
                // Torn by a write cut short: written again by the next push.
                republish = true
                break
            }
            if heads.contains(where: { $0.inst != inst }) || newest.0.seq > highWater {
                try restampAfterCopy(&report, backup: copyBoundary ?? 0)
                return true
            }
            // Starting over in another instance of the store: a head of this device found there is from before,
            // and never taken as published; the next push writes the new one.
            if resealPending {
                republish = true
                break
            }
            let published = lastHead?.seq ?? 0
            if newest.0.seq > published {
                lastHead = newest.0
                self.files[me] = newest.1
                // Saved before the journal lets go: the ops may be in the state only through the journal.
                try save()
                try journal.acknowledge(through: newest.0.seq)
            } else if newest.0.seq < published {
                republish = true
            } else if signatureChanged, newest.0 == lastHead {
                unstableSignatures = true
            }
        case .missing:
            if lastHead != nil { republish = true }
        case .pending:
            report.complete = false
            report.waiting = true
            return false
        case .unchanged:
            break
        }
        ownSignature = item.signature
        ownWriteUnseen = false
        return true
    }

    /// Removes this device's head when no version of it can even be opened (a write cut short), before the device
    /// leaves its id for good: nothing would write that head again, and every device would find its pulls
    /// incomplete from then on. A head that opens stays, for the old id's ops to be read like another device's.
    private func removeTornOwnHead() async throws {
        let path = Pusher.headPath(me)
        guard case .data(let data, _) = try await library.read(path, ifNot: nil) else { return }
        var files = [data]
        if library.caps.contains(.versions) { files += try await library.conflictVersions(path) }
        guard files.allSatisfy({ (try? Envelope.open($0, expecting: .head)) == nil }) else { return }
        try await library.remove(path)
    }

    /// Takes a new id and makes the unpublished ops again under it. The old id becomes another device, whose
    /// head is read like any other.
    private func restampAfterCopy(_ report: inout PullReport, backup: UInt64 = 0) throws {
        let old = me
        let new = env.newDevice()
        let published = lastHead?.seq ?? 0
        let unpublished = journal.pending.filter { $0.s > published }
        let (fresh, ops) = replica.restamped(as: new, keepingThrough: published, unpublished: unpublished)
        replica = fresh
        storedIndex = nil
        lastHead = nil
        base = nil
        retired = [:]
        logOrphans = [:]
        ownSignature = nil
        ownWriteUnseen = false
        republish = false
        peers[old] = nil
        files[old] = nil
        report.restamp = Restamp(old: old, new: new, ops: zip(unpublished, ops).map { Restamp.Pair(old: $0, new: $1) })
        // The original may have published some of these under the old id after the backup was made; each such copy
        // is dropped once the old id is seen to cover it.
        let pairs = zip(ops.map(\.s), unpublished.map(\.s)).filter { $0.1 <= backup }
        copied = pairs.isEmpty ? nil : Copied(old: old, seqs: Dictionary(uniqueKeysWithValues: pairs))
        copyBoundary = nil
        report.changedKeys.formUnion(unpublished.map(\.k))
        // The record first, carrying the new ops; then the journal; then the record without them.
        journalRestart = ops
        try save()
        try journal.restart(with: ops)
        journalRestart = nil
        try save()
    }

    static func changedKeys(_ a: ReplicaState, _ b: ReplicaState) -> Set<String> {
        var out: Set<String> = []
        for (k, r) in b.regs where a.regs[k] != r { out.insert(k) }
        for k in a.regs.keys where b.regs[k] == nil { out.insert(k) }
        return out
    }
}
