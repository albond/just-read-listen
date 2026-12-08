import Foundation

/// The reader's first frame, as the shelf waits for it: the picture of the open page
/// dissolves into the reader only once the reader has drawn its own first screen, or after a cap (250 ms by
/// default), whichever comes first. A dissolve over a reader that has not drawn yet shows the paper, or what the
/// view showed before, through the fading picture.
@MainActor
public final class FirstFrameGate {
    /// How long the opening dissolve waits for the reader's first frame at most.
    public static let standardCap: Duration = .milliseconds(250)

    public private(set) var isOpen = false
    private var waiters: [Int: CheckedContinuation<Bool, Never>] = [:]
    private var nextWaiter = 0

    public init() {}

    /// The reader has drawn its first screen. Later calls do nothing.
    public func open() {
        guard !isOpen else { return }
        isOpen = true
        let waiting = waiters
        waiters = [:]
        for waiter in waiting.values { waiter.resume(returning: true) }
    }

    /// Waits for the first frame, at most `cap`. True when the frame came in time. Each waiter keeps its own cap.
    @discardableResult
    public func wait(upTo cap: Duration) async -> Bool {
        if isOpen { return true }
        let id = nextWaiter
        nextWaiter += 1
        let timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: cap)
            self?.release(id)
        }
        let came = await withCheckedContinuation { waiters[id] = $0 }
        timeout.cancel()
        return came
    }

    private func release(_ id: Int) {
        waiters.removeValue(forKey: id)?.resume(returning: false)
    }
}
