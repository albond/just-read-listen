import Foundation
import Observation

/// One press of the Sync button, in order: the open book's place goes out, a pass with the storage
/// runs and is waited for, the watched folders are checked and waited for (joining a check already running), and when
/// they brought books, one more pass sends them. A second press while a run goes on joins it. The caller waits at most
/// `cap`; what is still going on after that goes on, and the result says it is not finished.
@MainActor
@Observable
public final class SyncButtonRun {
    /// The steps, given by the app.
    public struct Steps {
        /// The places of the books being read are due to go out with the next pass.
        public var publishPlaces: @MainActor () -> Void
        /// Whether the library syncs here at all; when it does not, only the folders are checked.
        public var syncs: @MainActor () -> Bool
        /// Runs a pass with the storage (or joins the one running) and returns once it is over.
        public var corePass: @MainActor () async -> Void
        /// Checks the watched folders (or joins the check running) and returns how many books they brought.
        public var checkFolders: @MainActor () async -> Int

        public init(publishPlaces: @escaping @MainActor () -> Void, syncs: @escaping @MainActor () -> Bool,
                    corePass: @escaping @MainActor () async -> Void, checkFolders: @escaping @MainActor () async -> Int) {
            self.publishPlaces = publishPlaces
            self.syncs = syncs
            self.corePass = corePass
            self.checkFolders = checkFolders
        }
    }

    /// What one run did.
    public struct Outcome: Sendable, Equatable {
        /// Books the watched folders brought.
        public var imported = 0
        /// Passes with the storage the run made (0 when the library does not sync here).
        public var passes = 0
        /// The run was over within the cap.
        public var finished = true

        public init(imported: Int = 0, passes: Int = 0, finished: Bool = true) {
            self.imported = imported
            self.passes = passes
            self.finished = finished
        }
    }

    @ObservationIgnored private let steps: Steps
    /// How long a press waits before it shows what is left as waiting.
    @ObservationIgnored public var cap: Duration
    @ObservationIgnored private var running: Task<Outcome, Never>?
    /// A run is going on (it may go on past the cap).
    public private(set) var isRunning = false
    /// Presses still waiting for their answer: the button spins only while one waits, so the spinner stops at the
    /// cap even though the run goes on.
    public private(set) var waiting = 0
    /// The button spins: a press waits for the run, and the cap is not over yet.
    public var isSpinning: Bool { waiting > 0 }
    /// What the last run that ended did.
    public private(set) var lastOutcome: Outcome?
    /// Runs started; a press that joins a run does not count.
    public private(set) var started = 0

    public init(steps: Steps, cap: Duration = .seconds(60)) {
        self.steps = steps
        self.cap = cap
    }

    /// Runs, or joins the run going on, and returns its outcome, or `finished: false` once `cap` is over; the run
    /// itself goes on.
    public func run() async -> Outcome {
        let work = running ?? start()
        let cap = cap
        let answer = Answer()
        waiting += 1
        defer { waiting -= 1 }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Outcome, Never>) in
            answer.continuation = continuation
            Task { @MainActor in answer.give(await work.value) }
            Task { @MainActor in
                try? await Task.sleep(for: cap)
                answer.give(Outcome(finished: false))
            }
        }
    }

    /// Waits, without a cap, for the run going on to end and returns what it did; with no run going on, what the
    /// last one did. After a press gave up at the cap, its result is made true with this once the run is over.
    public func untilOver() async -> Outcome {
        if let running { return await running.value }
        return lastOutcome ?? Outcome()
    }

    /// The first of the run's end and the cap, given once.
    @MainActor
    private final class Answer {
        var continuation: CheckedContinuation<Outcome, Never>?

        func give(_ outcome: Outcome) {
            continuation?.resume(returning: outcome)
            continuation = nil
        }
    }

    private func start() -> Task<Outcome, Never> {
        started += 1
        isRunning = true
        let steps = steps
        let task = Task { @MainActor [weak self] in
            var outcome = Outcome()
            let syncs = steps.syncs()
            if syncs {
                steps.publishPlaces()
                await steps.corePass()
                outcome.passes += 1
            }
            outcome.imported = await steps.checkFolders()
            // What the folders brought goes out at once, not with the next pass.
            if syncs, outcome.imported > 0 {
                await steps.corePass()
                outcome.passes += 1
            }
            self?.running = nil
            self?.isRunning = false
            self?.lastOutcome = outcome
            return outcome
        }
        running = task
        return task
    }
}

/// What the Sync button tells after a run, honestly: a plain checkmark only when nothing the
/// user added is still on its way and nothing went wrong.
public struct SyncResult: Sendable, Equatable {
    public enum Mark: Sendable, Equatable {
        /// Everything went through.
        case done
        /// It went through so far; files are still going up, or the run is still going on.
        case moving
        /// Something needs the user: an error, a full storage, a folder that can't be reached.
        case problem
    }

    public var date: Date
    /// The run was over within the cap.
    public var finished = true
    /// The library syncs here; when it does not, only folders were checked.
    public var syncs = true
    /// Books the watched folders brought.
    public var imported = 0
    /// Covers that came down in the passes of this run.
    public var coversFetched = 0
    /// Books whose files have not reached the storage yet (`SyncEngine.booksStillGoingUp`).
    public var stillGoingUp = 0
    /// The storage refuses uploads for lack of room (a full iCloud).
    public var storageFull = false
    /// What went wrong with the library, in plain words.
    public var problem: String?
    /// Watched folders that could not be read.
    public var foldersUnreachable = 0

    public init(date: Date, finished: Bool = true, syncs: Bool = true, imported: Int = 0, coversFetched: Int = 0, stillGoingUp: Int = 0,
                storageFull: Bool = false, problem: String? = nil, foldersUnreachable: Int = 0) {
        self.date = date
        self.finished = finished
        self.syncs = syncs
        self.imported = imported
        self.coversFetched = coversFetched
        self.stillGoingUp = stillGoingUp
        self.storageFull = storageFull
        self.problem = problem
        self.foldersUnreachable = foldersUnreachable
    }

    public var mark: Mark {
        if problem != nil || storageFull || foldersUnreachable > 0 { return .problem }
        if !finished || stillGoingUp > 0 { return .moving }
        return .done
    }
}
