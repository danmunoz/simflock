import Foundation

/// A recorded simulator a command deletes outside an eviction (`doctor --fix`, `uninstall`):
/// marked `busy` for this process under the lock, then shut down (when up) and deleted after the
/// unlock by `MarkedDeleteWork`. The mark is an eviction's (`evict` until its own `simctl delete`
/// is about to run, then `delete`, no claim key), so reconcile treats a killed command as a
/// killed evictor.
enum MarkedDelete {
    struct Target: Sendable, Equatable {
        var udid: String
        var name: String
        var up: Bool
    }

    /// Marks the record at `index` for the delete that follows the unlock. The step is `evict`
    /// even for one that is shut down: `delete` says its `simctl delete` began, and reconcile
    /// keeps a record with a dead `delete` mark out of the pool for good (`evicting`). A command
    /// that marks many and is killed before it reaches them must leave marks reconcile clears,
    /// or a dedicated simulator that still exists, sign-in and all, could never be claimed again.
    static func mark(_ state: inout State, at index: Int, listed: ListedSimulator?, context: CommandSkeleton.Context) -> Target? {
        guard let udid = state.simulators[index].udid else { return nil }
        let up = listed?.state.isRunning == true
        state.simulators[index].busy = BusyMark(owner: context.me, step: .evict, prepare: false, started: context.now)
        state.simulators[index].warmSince = nil
        return Target(udid: udid, name: state.simulators[index].name, up: up)
    }
}

/// The slow part of a `MarkedDelete`, after the unlock: shuts the simulator down when it is up,
/// deletes it, then drops its record and logs a `delete` event with `reason`.
struct MarkedDeleteWork {
    enum Result: Sendable, Equatable {
        case deleted
        /// `simctl` no longer knew it: deleted by someone else.
        case notFound
        case failed(String)
        /// Another simflock took the mark first; nothing was deleted.
        case skipped(String)
    }

    let store: StateStore
    let simctl: Simctl
    let clock: any Clock
    let me: ProcessRef
    /// The `delete` event's `reason`: `runtime_missing`, `uninstall`.
    let reason: String

    func run(_ target: MarkedDelete.Target) -> Result {
        let started = clock.now()
        var deleteBegan = false
        do {
            if target.up { _ = try simctl.shutdown(target.udid) }
            // Only now, for this simulator alone: see `MarkedDelete.mark`.
            guard try mark(target.udid, step: .delete) else { return .skipped("its mark was lost to another simflock") }
            deleteBegan = true
            let outcome = try simctl.delete(target.udid)
            let elapsed = StepTimer.seconds(from: started, to: clock.now())
            try store.withLock { state, events in
                guard let index = mine(target.udid, in: state) else { return }
                state.simulators.remove(at: index)
                events.append(event(target, result: outcome == .deleted ? "deleted" : "not_found", seconds: elapsed, message: nil))
            }
            return outcome == .deleted ? .deleted : .notFound
        } catch {
            let failure = Output.simflockError(for: error)
            let elapsed = StepTimer.seconds(from: started, to: clock.now())
            // A delete that began may still land: the record never returns to the pool.
            let began = deleteBegan
            try? store.withLock { state, events in
                guard let index = mine(target.udid, in: state) else { return }
                state.simulators[index].busy = nil
                if began { state.simulators[index].evicting = true }
                events.append(event(target, result: "failed", seconds: elapsed, message: failure.message))
            }
            return .failed(failure.message)
        }
    }

    private func mark(_ udid: String, step: BusyStep) throws -> Bool {
        let now = Milliseconds.canonical(clock.now())
        return try store.withLock { state, _ -> Bool in
            guard let index = mine(udid, in: state) else { return false }
            state.simulators[index].busy?.step = step
            state.simulators[index].busy?.started = now
            return true
        }
    }

    private func mine(_ udid: String, in state: State) -> Int? {
        state.simulators.firstIndex { record in
            record.udid == udid && record.busy?.owner == me && record.busy?.claimKey == nil
                && (record.busy?.step == .evict || record.busy?.step == .delete)
        }
    }

    /// `delete`: `udid`, `name`, `reason`, `result` (`deleted`, `not_found`, `failed` with
    /// `message`), `seconds`.
    private func event(_ target: MarkedDelete.Target, result: String, seconds: Double, message: String?) -> Event {
        var fields: [(String, JSONValue)] = [
            ("udid", .string(target.udid)), ("name", .string(target.name)), ("reason", .string(reason)), ("result", .string(result)),
        ]
        if let message { fields.append(("message", .string(message))) }
        fields.append(("seconds", .double(seconds)))
        return Event(.delete, fields: fields)
    }
}
