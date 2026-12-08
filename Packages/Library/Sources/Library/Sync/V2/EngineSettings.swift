import Foundation

// The synced settings, one register per setting: the provider's JSON object is taken apart into its leaves,
// `s.<group>.<name>`, so two devices that change different settings both keep their change. The library's settings
// are put together again from those registers, over the single `s._blob` that earlier builds and the migration from
// format 1 wrote; per setting the newer edit wins. Settings that are not a JSON object travel as that blob.

extension SyncEngine {
    /// Names under `s.` that are not settings of the provider.
    nonisolated static func isReservedSetting(_ name: String) -> Bool {
        name == settingsBlob || SyncKey.forgotten(inSetting: name) != nil || name.hasPrefix("forgot.")
    }

    /// The leaves of a settings object by their dotted path. An empty object, an array, or an object with a name
    /// that cannot be part of a path is one leaf.
    nonisolated static func settingLeaves(_ value: JSONValue, path: String = "") -> [String: JSONValue] {
        if case .object(let fields) = value, !fields.isEmpty,
           fields.keys.allSatisfy({ !$0.isEmpty && !$0.contains(".") && $0.utf8.count <= 64 }) {
            var out: [String: JSONValue] = [:]
            for (name, field) in fields {
                out.merge(settingLeaves(field, path: path.isEmpty ? name : path + "." + name)) { a, _ in a }
            }
            return out
        }
        return path.isEmpty ? [:] : [path: value]
    }

    /// Puts leaves back together into one object.
    nonisolated static func assembleSettings(_ leaves: [String: JSONValue]) -> JSONValue {
        func put(_ value: JSONValue, at path: ArraySlice<Substring>, into object: inout [String: JSONValue]) {
            guard let first = path.first else { return }
            let name = String(first)
            if path.count == 1 {
                object[name] = value
                return
            }
            var inner = object[name]?.object ?? [:]
            put(value, at: path.dropFirst(), into: &inner)
            object[name] = .object(inner)
        }
        var out: [String: JSONValue] = [:]
        // Shorter paths first, so a leaf never replaces an object built under it.
        for (path, value) in leaves.sorted(by: { ($0.key.count, $0.key) < ($1.key.count, $1.key) }) {
            put(value, at: path.split(separator: ".")[...], into: &out)
        }
        return .object(out)
    }

    /// The library's settings by their path: the blob's leaves, each replaced by a newer register of its own.
    nonisolated static func librarySettingRegs(_ state: ReplicaState) -> [String: Reg] {
        var leaves: [String: Reg] = [:]
        if let blob = state.regs[SyncKey.setting(settingsBlob)], let text = blob.v.string, let data = Data(base64Encoded: text),
           let json = try? JSONValue(parsing: data), case .object = json {
            for (path, value) in settingLeaves(json) { leaves[path] = Reg(v: value, t: blob.t, d: blob.d, s: blob.s) }
        }
        for (key, reg) in state.regs where key.hasPrefix("s.") {
            let name = String(key.dropFirst(2))
            // `s.` alone is a key a newer build may write, not a setting.
            guard !name.isEmpty, !isReservedSetting(name) else { continue }
            if let old = leaves[name], !reg.isNewer(than: old) { continue }
            // A setting cleared after the blob was written is gone from the settings.
            leaves[name] = reg.v.isNull ? nil : reg
        }
        return leaves
    }

    /// The library's settings as one object, with the newest register among them. Nil when the library holds
    /// none, or only a blob that is not an object.
    nonisolated static func librarySettings(_ state: ReplicaState) -> (value: JSONValue, newest: Reg)? {
        let leaves = librarySettingRegs(state)
        guard let newest = leaves.values.max(by: { $1.isNewer(than: $0) }) else { return nil }
        return (assembleSettings(leaves.mapValues(\.v)), newest)
    }

    /// The settings this sync records, and among them `fills`: settings of this device the library lacks that the
    /// reader did not change, recorded as older than any edit (`SyncReplica.oldestStamp`).
    struct SettingsEdits {
        var edits: [(key: String, value: JSONValue)] = []
        var fills: Set<String> = []
    }

    func settingsEdits(_ options: SyncOptions, state: ReplicaState, memory: inout EngineMemory) -> SettingsEdits {
        guard options.settings, let local = options.settingsProvider?() else { return SettingsEdits() }
        guard let json = try? JSONValue(parsing: local), case .object(let groups) = json, !Self.settingLeaves(json).isEmpty else {
            return SettingsEdits(edits: blobSettingsEdits(local, options, state: state, memory: &memory))
        }
        let told = options.settingChanges?()
        // The groups this device syncs itself. The provider passes the others on as this device last took them; they
        // are remembered as taken all the same, as builds up to 202612050225 remember them, so such a build never
        // reads one of them as a change of this device's.
        let own = told?.groups ?? Set(groups.keys)
        let leaves = Self.settingLeaves(json)
        // What the app tells may be older than the engine's memory: a sync that recorded the reader's changes and then
        // stopped (the app left the front, a transfer failed) before the app heard they went out. A change whose value
        // the memory holds already, in a group this device synced itself, went out or was taken then: no change of the
        // reader's now, or it would go out again over another device's newer one.
        let ownBefore = memory.ownSettingGroups ?? []
        let toldPaths = (told?.paths ?? []).filter { path in
            guard !SettingChangeLog.isGroupJoined(path), ownBefore.contains(Self.settingGroup(path)), let value = leaves[path],
                  let known = memory.settingLeaves[path] else { return true }
            return known != Projection.digest(value)
        }
        // A group that became this device's own since the last sync (switched on, whether or not a sync ran while it
        // was off) takes the library's settings: each of its settings is weighed as one never synced here. A group
        // told as switched on that the last sync synced as this device's own already, its settings as the memory holds
        // them but for the reader's changes, was switched on before that sync: there is nothing to take.
        var joined = own.subtracting(memory.ownSettingGroups ?? own)
        for path in toldPaths where SettingChangeLog.isGroupJoined(path) {
            let group = Self.settingGroup(path)
            let untouched = ownBefore.contains(group) && Set(leaves.keys).union(memory.settingLeaves.keys).allSatisfy { leaf in
                Self.settingGroup(leaf) != group || toldPaths.contains(leaf)
                    || memory.settingLeaves[leaf] == leaves[leaf].map(Projection.digest)
            }
            if !untouched { joined.insert(group) }
        }
        joined.formIntersection(own)
        memory.ownSettingGroups = own
        // Nothing changed here since the last sync: the library is not looked at at all.
        let digest = Projection.digest(json)
        if memory.settings == digest {
            if memory.settingLeaves.isEmpty { memory.settingLeaves = leaves.mapValues(Projection.digest) }
            return SettingsEdits()
        }
        let known = !memory.settingLeaves.isEmpty
        var readers = toldPaths
        // A setting this sync took or sent before that changed here since is a change: it goes out, ordered after
        // everything this device has seen. Another device's change to another setting meanwhile is kept, and comes
        // onto this device right after.
        let changed = leaves.filter { path, value in
            !joined.contains(Self.settingGroup(path))
                && (memory.settingLeaves[path].map { $0 != Projection.digest(value) } ?? false)
        }
        let unknown = leaves.filter { memory.settingLeaves[$0.key] == nil || joined.contains(Self.settingGroup($0.key)) }
        var library: [String: Reg] = [:]
        if !unknown.isEmpty || !joined.isEmpty {
            library = Self.librarySettingRegs(state)
            if !known, !library.isEmpty, Projection.digest(Self.assembleSettings(library.mapValues(\.v))) == digest {
                memory.settings = digest
                memory.settingLeaves = leaves.mapValues(Projection.digest)
                return SettingsEdits()
            }
            if !known { readers.formUnion(changedBeforeLeaves(leaves, library: library, local: local, state: state, memory: memory)) }
        }
        // A setting this sync never took or sent here: a new install, a setting an update adds, a group switched on,
        // an optional setting chosen the first time. The reader's change goes out; else the library's value is taken;
        // else the setting only fills the gap, older than any edit, so every device's edit of it wins, seen or not.
        var out = SettingsEdits()
        var send = changed
        var taking = false
        for (path, value) in unknown {
            if readers.contains(path) {
                send[path] = value
            } else if let theirs = library[path] {
                if theirs.v == value { memory.settingLeaves[path] = Projection.digest(value) } else { taking = true }
            } else {
                send[path] = value
                out.fills.insert(SyncKey.setting(path))
            }
        }
        // A setting of a group switched on that this device lacks: the library's is taken, nothing is cleared.
        for path in memory.settingLeaves.keys where leaves[path] == nil && joined.contains(Self.settingGroup(path)) {
            if library[path] != nil { taking = true } else { memory.settingLeaves[path] = nil }
        }
        for (path, value) in send { memory.settingLeaves[path] = Projection.digest(value) }
        // Not the digest of these settings while the library's values are still to be taken: the sync applies them.
        memory.settings = taking ? nil : digest
        out.edits = send.sorted { $0.key < $1.key }.map { (key: SyncKey.setting($0.key), value: $0.value) }
        guard known else { return out }
        // A setting that is not there any more (an optional one back to automatic, an entry taken out of a list by
        // name) is cleared, so the library does not give it back. Only within the groups this device syncs: a group
        // it leaves out is not taken out of the library. The provider is expected to send back, as it took them, the
        // settings of its groups that it cannot hold itself.
        let removed = memory.settingLeaves.keys.filter { path in
            let group = Self.settingGroup(path)
            return leaves[path] == nil && own.contains(group) && groups[group] != nil && !joined.contains(group)
        }.sorted()
        if !removed.isEmpty {
            for path in removed { memory.settingLeaves[path] = nil }
            out.edits += Self.promoteBlob(state: state, keeping: Set(send.keys).union(removed))
            out.edits += removed.map { (SyncKey.setting($0), JSONValue.null) }
        }
        return out
    }

    /// With nothing known here of each setting, what earlier formats knew tells the settings changed here since
    /// their last sync: format 1's hash of the settings, or the blob of builds that kept the settings as one, when
    /// this device last took or sent it and it is still the library's. Those whose library value only the blob
    /// gives count as the reader's changes.
    private func changedBeforeLeaves(_ leaves: [String: JSONValue], library: [String: Reg], local: Data, state: ReplicaState,
                                     memory: EngineMemory) -> Set<String> {
        if memory.settings == nil, !memory.legacyAbsorbed, let section = self.state.settings {
            guard section.hash != SyncCoding.hash(local) else { return [] }
            return Set(leaves.filter { path, value in library[path].map { $0.v != value } ?? false }.keys)
        }
        guard let blob = state.regs[SyncKey.setting(Self.settingsBlob)], let known = memory.settings,
              Projection.digest(blob.v) == known, let text = blob.v.string, let data = Data(base64Encoded: text),
              let parsed = try? JSONValue(parsing: data) else { return [] }
        let base = Self.settingLeaves(parsed)
        return Set(leaves.filter { path, value in
            guard let was = base[path], was != value, let theirs = library[path] else { return false }
            return theirs.v != value && theirs.t == blob.t && theirs.d == blob.d
        }.keys)
    }

    /// The settings a device sends: `local`, the groups it syncs as this build holds them, over `base`, the
    /// library's settings it last took. From `base` come the groups `local` leaves out, and, within the groups it
    /// has, the settings this build cannot hold: those `held`, `base` passed through this build's model, lacks.
    /// They are another build's (a field or a value it added) and go back as they came, so they are neither
    /// lost nor taken out of the library. A setting of `base` inside an entry `local` took out goes with it.
    public nonisolated static func settingsToSend(local: Data, base: Data?, held: Data?) -> Data {
        guard let base, let baseJSON = try? JSONValue(parsing: base), case .object(let baseGroups) = baseJSON,
              let localJSON = try? JSONValue(parsing: local), case .object(var out) = localJSON else { return local }
        let heldLeaves = held.flatMap { try? JSONValue(parsing: $0) }.map { settingLeaves($0) } ?? [:]
        let localLeaves = settingLeaves(localJSON)
        // Every object path of the local settings, so a setting of the base is kept only under an object still here.
        var objects: Set<String> = Set(localLeaves.filter { $0.value == .object([:]) }.keys)
        for path in localLeaves.keys {
            var parts = path.split(separator: ".").dropLast()
            while !parts.isEmpty {
                objects.insert(parts.joined(separator: "."))
                parts = parts.dropLast()
            }
        }
        var keep: [String: JSONValue] = [:]
        for (group, value) in baseGroups {
            guard out[group] != nil else {
                out[group] = value
                continue
            }
            for (path, leaf) in settingLeaves(value, path: group) where heldLeaves[path] == nil && localLeaves[path] == nil {
                let parent = path.split(separator: ".").dropLast().joined(separator: ".")
                if objects.contains(parent) { keep[path] = leaf }
            }
        }
        guard !keep.isEmpty || out.count != localJSON.object?.count else { return local }
        let leaves = settingLeaves(.object(out)).merging(keep) { mine, _ in mine }
        return assembleSettings(leaves).canonicalData
    }

    /// The group of a setting: the first name of its path.
    nonisolated static func settingGroup(_ path: String) -> String {
        String(path.prefix { $0 != "." })
    }

    /// Before a setting is cleared, the blob of earlier builds is taken apart: each setting only the blob holds gets
    /// a register of its own and the blob is cleared, so it cannot bring a cleared setting back once the cleared
    /// register is purged. `keeping` are the paths this sync writes itself.
    nonisolated static func promoteBlob(state: ReplicaState, keeping: Set<String>) -> [(key: String, value: JSONValue)] {
        let key = SyncKey.setting(settingsBlob)
        guard let blob = state.regs[key], let text = blob.v.string, let data = Data(base64Encoded: text),
              let json = try? JSONValue(parsing: data), case .object = json else { return [] }
        var out: [(key: String, value: JSONValue)] = []
        // A setting held by a register of its own already, or cleared since, has nothing to keep from the blob.
        for (path, value) in settingLeaves(json).sorted(by: { $0.key < $1.key })
            where !keeping.contains(path) && state.regs[SyncKey.setting(path)] == nil {
            out.append((SyncKey.setting(path), value))
        }
        out.append((key, .null))
        return out
    }

    /// Settings that are not a JSON object: one register for all of them.
    private func blobSettingsEdits(_ local: Data, _ options: SyncOptions, state: ReplicaState,
                                   memory: inout EngineMemory) -> [(key: String, value: JSONValue)] {
        let key = SyncKey.setting(Self.settingsBlob)
        let digest = Projection.digest(.string(local.base64EncodedString()))
        let theirs = state[key]
        if let known = memory.settings {
            guard known != digest else { return [] }
        } else if let theirs, !theirs.v.isNull {
            if Projection.digest(theirs.v) == digest {
                memory.settings = digest
                return []
            }
            let localWins: Bool
            if !memory.legacyAbsorbed, let section = self.state.settings {
                localWins = section.hash != SyncCoding.hash(local)
            } else {
                localWins = (options.settingsEdited?().map { HybridClock.wallMs($0) } ?? 0) > theirs.t.ms
            }
            guard localWins else { return [] }
        }
        memory.settings = digest
        return [(key, .string(local.base64EncodedString()))]
    }

    /// Takes `settings` (what the provider gives now) as the engine's state after a reset to defaults.
    /// With `everywhere`, the next sync publishes them to all devices. Call it while no sync runs.
    public func adoptSettings(_ settings: Data?, everywhere: Bool) {
        let file = v2Folder.appendingPathComponent("engine.jrm")
        var memory: EngineMemory
        if let session = v2 {
            memory = session.memory
        } else if let data = try? Data(contentsOf: file), let read = try? EngineMemory(data: data) {
            memory = read
        } else {
            // Never synced in format 2: the first sync weighs each setting by itself.
            return
        }
        if let settings, let json = try? JSONValue(parsing: settings), case .object = json, !Self.settingLeaves(json).isEmpty {
            let leaves = Self.settingLeaves(json)
            if everywhere {
                // No digest matches: every setting counts as changed here.
                memory.settings = nil
                memory.settingLeaves = leaves.mapValues { _ in Self.forcedDigest }
            } else {
                memory.settings = Projection.digest(json)
                memory.settingLeaves = leaves.mapValues(Projection.digest)
            }
        } else if let settings {
            memory.settings = everywhere ? Self.forcedDigest : Projection.digest(.string(settings.base64EncodedString()))
        } else {
            return
        }
        if let session = v2 {
            session.memory = memory
            try? session.save()
        } else {
            try? FileManager.default.createDirectory(at: v2Folder, withIntermediateDirectories: true)
            try? memory.data().write(to: file, options: .atomic)
        }
    }

    /// A digest no value has in practice, standing for "send this again".
    nonisolated static let forcedDigest: UInt64 = 0x5EED_0F_0000_0001

    /// `changed` holds the keys this sync changed; when none is a setting and the settings were taken one by one
    /// before, the library's settings are as they were and are not put together again.
    func applySettings(_ options: SyncOptions, state: ReplicaState, session: EngineSession, changed: Set<String>, report: inout SyncReport) {
        guard options.settings else { return }
        if session.memory.settings != nil, !session.memory.settingLeaves.isEmpty, !changed.contains(where: { $0.hasPrefix("s.") }) { return }
        let data: Data
        let digest: UInt64
        if let library = Self.librarySettings(state) {
            digest = Projection.digest(library.value)
            data = library.value.canonicalData
        } else if let value = state.value(SyncKey.setting(Self.settingsBlob)), let text = value.string,
                  let raw = Data(base64Encoded: text) {
            digest = Projection.digest(value)
            data = raw
        } else {
            return
        }
        guard digest != session.memory.settings else { return }
        session.memory.settings = digest
        if let json = try? JSONValue(parsing: data) {
            for (path, value) in Self.settingLeaves(json) { session.memory.settingLeaves[path] = Projection.digest(value) }
        }
        options.settingsApplier?(data)
        report.settingsDown = true
        // Remembered at once: the app holds the settings it took now, and the replica the library that gave them (the
        // pull saved it), so a kill before the sync ends does not leave a taken value read as the reader's change.
        defer { try? session.save() }
        // A setting the app holds otherwise than the library gave it (clamped, a value or a setting this build does
        // not know) is no change of the reader's: it is remembered as held, so it is not sent. One the reader changed
        // by now keeps the library's digest and goes out with the next sync. The settings are read without side effects
        // (`heldSettings`): the provider would hand this sync the reader's changes made meanwhile, as if they went out.
        guard let told = options.settingChanges?(), let json = try? JSONValue(parsing: data), let held = options.heldSettings?(),
              let heldJSON = try? JSONValue(parsing: held), case .object = heldJSON else { return }
        let heldLeaves = Self.settingLeaves(heldJSON)
        for path in Self.settingLeaves(json).keys where !told.paths.contains(path) {
            session.memory.settingLeaves[path] = heldLeaves[path].map(Projection.digest)
        }
    }
}
