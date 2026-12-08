import Dispatch
import Foundation
#if os(iOS) || os(visionOS) || os(tvOS)
import UIKit
#endif

/// Tells the caches of the reader when the system runs short of memory, so they can let go of what can be made
/// again. A cache registers a purge once; a memory warning (iOS, tvOS: the app nearing its own limit) or a memory-pressure event (macOS, watchOS) runs
/// every purge registered.
public final class MemoryPressure: @unchecked Sendable {
    public static let shared = MemoryPressure()

    /// Posted on the main thread after the registered purges have run.
    public static let purged = Notification.Name("MemoryPressure.purged")

    private let lock = NSLock()
    private var purges: [UUID: @Sendable () -> Void] = [:]
    private var started = false
    #if os(iOS) || os(visionOS) || os(tvOS)
    private var observer: (any NSObjectProtocol)?
    #else
    private var source: (any DispatchSourceMemoryPressure)?
    #endif

    private init() {}

    /// Starts listening to the system; registering a purge does it too. `purged` is posted only once started.
    public func start() {
        lock.lock()
        let start = !started
        started = true
        lock.unlock()
        if start { listen() }
    }

    /// Registers what to do when memory runs short; the token keeps it registered until it is released.
    public func register(_ purge: @escaping @Sendable () -> Void) -> Registration {
        let id = UUID()
        lock.lock()
        purges[id] = purge
        lock.unlock()
        start()
        return Registration { [weak self] in
            guard let self else { return }
            lock.lock()
            purges[id] = nil
            lock.unlock()
        }
    }

    /// Runs every registered purge now, as a memory warning would.
    public func purgeAll() {
        lock.lock()
        let all = Array(purges.values)
        lock.unlock()
        for purge in all { purge() }
        // Views listen on the main thread.
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.purged, object: nil) }
    }

    @inline(never)
    private func listen() {
        #if os(iOS) || os(visionOS) || os(tvOS)
        observer = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil,
                                                          queue: nil) { [weak self] _ in self?.purgeAll() }
        #else
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler { [weak self] in self?.purgeAll() }
        source.activate()
        self.source = source
        #endif
    }

    /// Keeps a purge registered for as long as it lives.
    public final class Registration: @unchecked Sendable {
        private let cancel: () -> Void
        init(_ cancel: @escaping () -> Void) { self.cancel = cancel }
        deinit { cancel() }
    }
}

/// Memory the process uses, as the system counts it against its limit.
public enum ProcessMemory {
    /// The physical footprint of this process in bytes: what a memory budget is measured with.
    public static var footprint: Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }

    /// A byte budget for one kind of cache: a share of the device's memory, kept within bounds.
    public static func budget(share: Int, lower: Int, upper: Int) -> Int {
        min(max(Int(ProcessInfo.processInfo.physicalMemory / UInt64(max(share, 1))), lower), upper)
    }
}
