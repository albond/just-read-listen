import Foundation
import ReaderCore

// Moving to a new device: a device that turns out to be a copy of another says so, and
// the reader keeps or forgets the device it was copied from; the books only one other device holds can be asked for
// all at once, before that device is forgotten or given away.

/// The device this one was copied from: its id before the copy, its name, and when the copy was
/// found.
public struct CopiedDevice: Sendable, Hashable {
    public var device: String
    public var name: String
    public var at: Date
}

extension SyncEngine {
    /// A pull found this device to be a copy and gave it a new id: the old id never confirms a copy here again (it
    /// may be a device wiped since), and the reader is asked about it.
    func noteCopied(_ restamp: Restamp?, session: EngineSession) async {
        if let restamp {
            let name = deviceInfo.nm ?? deviceInfo.name
            session.memory.copiedFrom = EngineMemory.CopiedFrom(device: restamp.old.text, name: name, at: clock())
            session.memory.unableToAck.insert(restamp.old.text)
            try? session.save()
        }
        // The name the other devices know that device by, once its head is read (this device may have a new name).
        if let origin = session.memory.copiedFrom, let dev = Dev(origin.device), let head = await session.replica.devices[dev],
           !head.shownName.isEmpty, head.shownName != origin.name {
            session.memory.copiedFrom?.name = head.shownName
            try? session.save()
        }
        let shown = session.memory.copiedFrom.map { CopiedDevice(device: $0.device, name: $0.name, at: $0.at) }
        if shown != copiedFrom { copiedFrom = shown }
    }

    /// Whether a device id is one this device was copied from, or one it used under an account it left
    /// (`unableToAck`, written by `archiveAccount`): it never confirms a copy.
    func isUnableToAck(_ dev: Dev, session: EngineSession) -> Bool {
        session.memory.unableToAck.contains(dev.text) || unableToAck.contains(dev.text)
    }

    /// "Keep": the device this one was copied from is still in use; the question goes. Its id still never confirms a
    /// copy here, as nothing tells the copy from the original by its id.
    public func keepCopiedOrigin() {
        guard let session = v2 else { return }
        session.memory.copiedFrom = nil
        try? session.save()
        copiedFrom = nil
    }

    /// "Forget": the device this one was copied from is gone (or wiped): it is forgotten in the library, as
    /// "Forget device" does. Nothing on any device is deleted.
    public func forgetCopiedOrigin() async throws {
        guard let session = v2, let origin = session.memory.copiedFrom else { return }
        try await forget(device: origin.device)
        session.memory.copiedFrom = nil
        try? session.save()
        copiedFrom = nil
    }

    /// Asks the devices that hold them for the files of these books, in the order of
    /// `SyncPriority`; the reader asked, so a relay may carry them. Returns how many files were asked for.
    @discardableResult
    public func requestAll(_ ids: [Book.ID]) async throws -> Int {
        let books = SyncPriority().sorted(ids.compactMap(store.book))
        var asked = 0
        for book in books { asked += try await request(book, userAsked: true) }
        return asked
    }
}
