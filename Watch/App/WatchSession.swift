import Observation
import OSLog
import WatchConnectivity
import WatchKit
import WatchLink
import WidgetKit

/// The watch's side of the remote: it keeps the newest state the phone sent, shows it, and sends the phone the
/// commands given here. The last state is kept in the App Group too, for the complications and the next launch.
@Observable
final class WatchSession: NSObject {
    static let shared = WatchSession()

    private(set) var state: RemoteState?
    private(set) var reachable = false
    /// Changes the moment a command is given, before the phone answers, so the buttons react at once. It lasts
    /// a few seconds at most: the phone answers every command, and a guess it did not confirm goes away.
    private var optimistic: (reading: NowReading, until: Date)?

    /// What became of the last command, shown under the title while it matters: `.pending` once it had to be sent
    /// again, `.unanswered` when the phone did not answer within the window. Nil otherwise.
    private(set) var commandStatus: CommandDelivery.Status?

    @ObservationIgnored private var optimisticEnd: Task<Void, Never>?
    @ObservationIgnored private var delivery: CommandDelivery?
    @ObservationIgnored private var deliveryTask: Task<Void, Never>?
    // The watch's own reloads cost no transfer, so play and pause are drawn at once.
    @ObservationIgnored private var throttle = ComplicationThrottle(playingInterval: 0)
    @ObservationIgnored private let defaults = SharedContainer.defaults()
    @ObservationIgnored private var saved: RemoteState?
    @ObservationIgnored private var savedAt = Date.distantPast
    @ObservationIgnored private var started = false
    /// When the phone last spoke, if it only repeated what is shown. Kept out of observation, so a message that
    /// changes nothing on screen draws nothing; the player's timeline reads it as the state's age.
    @ObservationIgnored private var heard: (sentAt: Date, sequence: Int)?
    /// Each command given, for checking the remote from the log.
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "JustReadListenWatch", category: "command")

    /// Called as the app starts, in the foreground or not, so what arrives in the background is taken in.
    func start() {
        guard !started else { return }
        started = true
        if let defaults, let saved = SharedContainer.load(from: defaults) {
            state = saved
            self.saved = saved
        }
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// The reading as it should be shown at `now`: stale "playing" shows paused, a finished timer is off.
    func reading(at now: Date = .now) -> NowReading? {
        if let optimistic, optimistic.until > now { return optimistic.reading }
        return current.flatMap { Freshness.shown($0, now: now) }
    }

    /// The state with the time the phone last spoke.
    private var current: RemoteState? {
        guard var state else { return nil }
        if let heard, heard.sentAt >= state.sentAt {
            state.sentAt = heard.sentAt
            state.sequence = heard.sequence
        }
        return state
    }

    var recent: [RecentBook] { state?.recent ?? [] }
    var look: WatchLook { state?.look ?? .dark }

    func freshness(at now: Date = .now) -> Freshness? {
        current.map { Freshness.of($0, now: now) }
    }

    // MARK: Commands

    func send(_ command: RemoteCommand) {
        Self.log.debug("send \(String(describing: command), privacy: .public)")
        predict(command)
        deliver(CommandEnvelope(command))
    }

    private func deliver(_ envelope: CommandEnvelope) {
        track(envelope)
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else {
            // Not connected yet: kept, and sent once the session is up.
            if envelope.command != .refresh, let defaults { SharedContainer.savePending(envelope, to: defaults) }
            return
        }
        Self.transmit(RemoteCodec.payload(envelope, window: commandWindow))
    }

    /// Sends a payload, as a message when the phone is reachable and queued otherwise. The phone answers a message
    /// with the command's id. Out of the main actor: the message's handlers are called on a queue of
    /// WatchConnectivity's own. A retry is not queued: the first try already waits in the queue if it has to.
    private nonisolated static func transmit(_ payload: [String: Any], queueOnFailure: Bool = true) {
        let session = WCSession.default
        if session.isReachable {
            // Waking the phone app takes a moment; if the message cannot go, it waits in the queue instead.
            session.sendMessage(payload, replyHandler: { reply in
                guard let id = RemoteCodec.ackID(from: reply) else { return }
                Task { @MainActor in WatchSession.shared.acknowledged(id) }
            }, errorHandler: { _ in
                if queueOnFailure { WCSession.default.transferUserInfo(payload) }
            })
        } else if queueOnFailure {
            session.transferUserInfo(payload)
        }
    }

    /// How long a command is tried before the watch says the phone did not answer: the phone's setting, sent beside
    /// its state.
    var commandWindow: TimeInterval {
        let saved = defaults?.double(forKey: RemoteCodec.commandWindowKey) ?? 0
        return saved > 0 ? CommandWindow.clamp(saved) : CommandWindow.standard
    }

    /// Follows a command until the phone answers it: sent again every `CommandWindow.retryInterval` with the same
    /// id (the phone carries it out once), shown as pending once it had to be sent again, and after the window shown
    /// as unanswered, with the guess taken back so the last state the phone sent is what is shown.
    private func track(_ envelope: CommandEnvelope) {
        guard envelope.command != .refresh else { return }
        let tracked = CommandDelivery(envelope, window: commandWindow)
        delivery = tracked
        commandStatus = nil
        deliveryTask?.cancel()
        let payload = RemoteCodec.payload(envelope, window: tracked.window)
        deliveryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self, var current = self.delivery, current.envelope.id == envelope.id else { return }
                let now = Date.now
                switch current.status(at: now) {
                case .confirmed:
                    return
                case .unanswered:
                    self.commandStatus = .unanswered
                    self.optimistic = nil
                    WKInterfaceDevice.current().play(.failure)
                    try? await Task.sleep(for: .seconds(4))
                    guard !Task.isCancelled, self.delivery?.envelope.id == envelope.id else { return }
                    self.commandStatus = nil
                    self.delivery = nil
                    return
                case .pending:
                    guard current.shouldRetry(at: now) else { continue }
                    current.retried(at: now)
                    self.delivery = current
                    self.commandStatus = .pending
                    let session = WCSession.default
                    if session.activationState == .activated, session.isReachable {
                        Self.transmit(payload, queueOnFailure: false)
                    }
                }
            }
        }
    }

    /// The phone has the command: nothing more is shown about it, and its state follows.
    fileprivate func acknowledged(_ id: UUID) {
        guard var current = delivery, current.acknowledge(id) else { return }
        delivery = current
        commandStatus = nil
        deliveryTask?.cancel()
    }

    /// A play or pause given in Control Centre, or one given before the session was up.
    func sendPending() {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated,
              let defaults, var pending = SharedContainer.takePending(from: defaults), pending.isFresh() else { return }
        // The phone takes a command only within the window from when it was sent, so it is stamped as sent now.
        pending.issued = .now
        predict(pending.command)
        track(pending)
        Self.transmit(RemoteCodec.payload(pending, window: commandWindow))
    }

    /// Shows what a command will do before the phone confirms it; the phone's next state replaces the guess.
    private func predict(_ command: RemoteCommand) {
        guard var reading = reading() else { return }
        switch command {
        case .togglePlay:
            if reading.speaking { reading.paused.toggle() } else { reading.speaking = true }
            WKInterfaceDevice.current().play(reading.playing ? .start : .stop)
        case .speed(let speed):
            reading.speed = Speed.clamp(speed)
        case .volume(let level):
            reading.volume = VolumeLevel.clamp(level)
        case .sleep(let setting):
            reading.setSleep(SleepChoice(setting))
            WKInterfaceDevice.current().play(.click)
        case .sleepTimer(let choice):
            reading.setSleep(choice)
            WKInterfaceDevice.current().play(.click)
        case .goToChapter(let chapter):
            reading.chapter = chapter
            reading.chapterTitle = reading.chapters?.first { $0.index == chapter }?.title ?? reading.chapterTitle
            reading.speaking = true
            reading.paused = false
            reading.sentence = ""
            WKInterfaceDevice.current().play(.click)
        case .sentence, .chapter:
            WKInterfaceDevice.current().play(.click)
            return
        case .listen:
            WKInterfaceDevice.current().play(.success)
            return
        case .refresh:
            return
        }
        // The guess lasts while the command is tried; the phone's answer, or the window's end, takes it back.
        let window = commandWindow
        let until = Date.now.addingTimeInterval(window)
        optimistic = (reading, until)
        optimisticEnd?.cancel()
        optimisticEnd = Task {
            try? await Task.sleep(for: .seconds(window + 0.1))
            guard !Task.isCancelled, let optimistic, optimistic.until <= .now else { return }
            self.optimistic = nil
        }
    }

    // MARK: State

    /// Keeps the command window the phone sent beside its state.
    fileprivate func takeWindow(_ seconds: TimeInterval?) {
        // Every state carries it: written only when it changes.
        guard let seconds, let defaults, defaults.double(forKey: RemoteCodec.commandWindowKey) != seconds else { return }
        defaults.set(seconds, forKey: RemoteCodec.commandWindowKey)
    }

    /// Keeps the phone's "player on the watch" setting, for the Smart Stack. A change is drawn at once.
    fileprivate func takeKeepPlayer(_ keep: Bool?) {
        guard let keep, let defaults, defaults.object(forKey: SharedContainer.keepPlayerKey) as? Bool != keep else { return }
        defaults.set(keep, forKey: SharedContainer.keepPlayerKey)
        WidgetCenter.shared.reloadAllTimelines()
    }

    fileprivate func received(_ incoming: RemoteState, forComplication: Bool) {
        guard let merged = StateMerge.merge(incoming, over: current) else { return }
        let now = Date.now
        // Observed properties notify on every write, even of the same value: each one is written only on a change,
        // and a state that only says the phone is still there is kept aside, so the screen is not drawn again.
        if let shown = current, StateMerge.repeats(merged, shown: shown, now: now) {
            heard = (merged.sentAt, merged.sequence)
        } else {
            state = merged
            heard = nil
        }
        if optimistic != nil { optimistic = nil }
        optimisticEnd?.cancel()
        // The stored copy is for the complications and the next launch: a new sentence alone does not need it at
        // once, but it is kept fresh enough that the complications still believe the voice.
        if let defaults, forComplication || saved.map({ !merged.sameExceptLiveDetails(as: $0) }) ?? true
            || now.timeIntervalSince(savedAt) > Freshness.staleAfter {
            SharedContainer.save(merged, to: defaults)
            saved = merged
            savedAt = now
        }
        // The complications are drawn again only for changes worth it: a new book or chapter, play or pause,
        // a whole percent more. A complication update from the phone always counts.
        if throttle.shouldUpdate(.init(merged.reading)) || forComplication {
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    fileprivate func activated() {
        reachable = WCSession.default.isReachable
        let context = WCSession.default.receivedApplicationContext
        takeWindow(RemoteCodec.commandWindow(from: context))
        takeKeepPlayer(RemoteCodec.keepPlayer(from: context))
        if let state = RemoteCodec.state(from: context) { received(state, forComplication: false) }
        sendPending()
        send(.refresh)
    }

    fileprivate func reachabilityChanged(_ value: Bool) {
        reachable = value
        if value { send(.refresh) }
    }

    /// For a background launch by WatchConnectivity: the system waits while what is on its way arrives.
    func waitForContent() async {
        start()
        for _ in 0..<50 {
            let session = WCSession.default
            if session.activationState == .activated, !session.hasContentPending { break }
            try? await Task.sleep(for: .milliseconds(200))
        }
        // The delegate hands each arrival to the main actor; let those run before the app is suspended.
        try? await Task.sleep(for: .milliseconds(300))
    }
}

extension WatchSession: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        guard activationState == .activated else { return }
        Task { @MainActor in self.activated() }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in self.reachabilityChanged(reachable) }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        guard let state = RemoteCodec.state(from: applicationContext) else { return }
        let window = RemoteCodec.commandWindow(from: applicationContext)
        let keep = RemoteCodec.keepPlayer(from: applicationContext)
        Task { @MainActor in
            self.takeWindow(window)
            self.takeKeepPlayer(keep)
            self.received(state, forComplication: false)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let state = RemoteCodec.state(from: message) else { return }
        let window = RemoteCodec.commandWindow(from: message)
        let keep = RemoteCodec.keepPlayer(from: message)
        Task { @MainActor in
            self.takeWindow(window)
            self.takeKeepPlayer(keep)
            self.received(state, forComplication: false)
        }
    }

    /// Complication updates arrive as user info, even while the app is not running.
    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        guard let state = RemoteCodec.state(from: userInfo) else { return }
        let window = RemoteCodec.commandWindow(from: userInfo)
        let keep = RemoteCodec.keepPlayer(from: userInfo)
        Task { @MainActor in
            self.takeWindow(window)
            self.takeKeepPlayer(keep)
            self.received(state, forComplication: true)
        }
    }
}

#if DEBUG
extension WatchSession {
    /// A made-up state from `-demoReading`, shown as if the phone had sent it.
    func showDemo(_ demo: RemoteState) {
        state = demo
    }
}
#endif
