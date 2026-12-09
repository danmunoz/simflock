import Foundation
import Synchronization

/// Runs the slow work reconcile decided, after the unlock. Reconcile already recorded each
/// simulator `busy` under this process, so no other command touches it meanwhile.
///
/// A shutdown logs `started` under the lock, runs `simctl shutdown` after the unlock, then clears
/// the mark and logs the result. If killed in between, the next reconcile clears the dead mark
/// and schedules the shutdown again when the simulator is still up. `simctl` runs in a process
/// group of its own, so a kill of simflock's group lets a started shutdown finish.
public struct PostUnlockWork: Sendable {
    let simctl: Simctl
    let store: StateStore
    let clock: any Clock
    let me: ProcessRef

    public init(simctl: Simctl, store: StateStore, clock: any Clock, me: ProcessRef) {
        self.simctl = simctl
        self.store = store
        self.clock = clock
        self.me = me
    }

    /// Runs the shutdowns all at once (each within its limit, `Timing.shutdownTimeout`, so they take as long as the
    /// slowest, not their sum), then the resets in order. A failure is logged, not thrown: the
    /// command's own result stands, and the next command tries again.
    public func run(_ actions: [PostUnlockAction]) {
        let shutdowns = actions.compactMap { action -> (String, String)? in
            if case let .shutdown(udid, name) = action { return (udid, name) }
            return nil
        }
        _ = shutDownAll(shutdowns)
        for case let .reset(udid, name) in actions {
            reset(udid: udid, name: name)
        }
    }

    /// Shuts down each simulator (marked `busy`, step `shutdown`, for this process) at once, and
    /// returns the UDIDs that are down after it (shut down, already down or gone).
    func shutDownAll(_ targets: [(udid: String, name: String)]) -> Set<String> {
        let down = Mutex<Set<String>>([])
        DispatchQueue.concurrentPerform(iterations: targets.count) { index in
            let target = targets[index]
            if shutdown(udid: target.udid, name: target.name) { _ = down.withLock { $0.insert(target.udid) } }
        }
        return down.withLock { $0 }
    }

    /// A released simulator's reset, under the `reset` mark `release` wrote. Each changing call
    /// restamps the mark's `started` first. Killed anywhere, the simulator stays `dirty`, so the
    /// next claim resets it in full. Reconcile keeps the dead mark for `Timing.resetGrace` after
    /// the last call began, so an orphaned `terminate` or setting never lands on the next
    /// claimant's app. A record dropped meanwhile ends the reset quietly.
    private func reset(udid: String, name: String) {
        let started = clock.now()
        let outcome: Result<ResetWork.Report, SimflockError>
        do {
            outcome = .success(try ResetWork(simctl: simctl).run(udid) { try restamp(udid, step: .reset) })
        } catch let error as SimflockError {
            outcome = .failure(error)
        } catch {
            // The mark is no longer this process's, or the record is gone: nothing to write.
            return
        }
        let seconds = StepTimer.seconds(from: started, to: clock.now())
        try? store.withLock { state, events in
            guard let index = mine(udid, step: .reset, in: state) else { return }
            state.simulators[index].busy = nil
            if case let .success(report) = outcome {
                state.simulators[index].dirty = false
                state.simulators[index].record(apps: report.installed)
            }
            events.append(Event.reset(udid: udid, name: name, reason: "release", outcome: outcome, seconds: seconds))
        }
    }

    /// The mark of `udid` lost to this process: reconcile dropped the record, or the mark is
    /// another process's.
    struct MarkLost: Error {}

    /// Restarts the step's time on this process's mark of `udid`, so reconcile's orphan grace
    /// counts from the call about to run.
    func restamp(_ udid: String, step: BusyStep) throws {
        let now = Milliseconds.canonical(clock.now())
        let kept = try store.withLock { state, _ -> Bool in
            guard let index = mine(udid, step: step, in: state) else { return false }
            state.simulators[index].busy?.started = now
            return true
        }
        guard kept else { throw MarkLost() }
    }

    private func mine(_ udid: String, step: BusyStep, in state: State) -> Int? {
        state.simulators.firstIndex { record in
            record.udid == udid && record.busy?.owner == me && record.busy?.step == step
        }
    }

    /// Returns whether the simulator is down.
    private func shutdown(udid: String, name: String) -> Bool {
        let started = clock.now()
        var fields: [(String, JSONValue)] = [("udid", .string(udid)), ("name", .string(name))]
        let down: Bool
        do {
            let outcome = try simctl.shutdown(udid)
            let result = switch outcome {
            case .shutDown: "shut_down"
            case .alreadyShutDown: "already_shut_down"
            case .notFound: "not_found"
            }
            fields.append(("result", .string(result)))
            down = true
        } catch {
            fields.append(("result", "failed"))
            fields.append(("message", .string(error.message)))
            down = false
        }
        // Never negative, also when the clock steps back during the shutdown.
        let seconds = max(0, (clock.now().timeIntervalSince(started) * 10).rounded() / 10)
        fields.append(("seconds", .double(seconds)))
        // A lock that cannot be had leaves the mark to the next reconcile, once this process ends.
        try? store.withLock { state, events in
            guard let index = mine(udid, step: .shutdown, in: state) else { return }
            state.simulators[index].busy = nil
            if down { state.simulators[index].warmSince = nil }
            events.append(Event(.shutdown, fields: fields))
        }
        return down
    }
}
