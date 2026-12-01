import Foundation

/// A simulator a claim deletes to make room under `maxSimulators` before it creates one.
struct EvictionTarget: Sendable, Equatable {
    var udid: String
    var name: String
    /// Listed up when it was chosen: it is shut down before it is deleted.
    var up: Bool
}

/// An eviction's call failed. In the shutdown phase the victim is back in the pool; in the
/// delete phase it is `evicting`. Either way the claim skips it and starts over.
struct EvictionFailed: Error {
    let udid: String
    let error: SimflockError
}

/// Eviction under the count cap, in the pass that decides to create. The victim is an `evicting`
/// record first, then a simulator this claim failed to reset, then the least recently used
/// unclaimed, non-`busy`, non-dedicated pool simulator. It is marked `busy` (step `evict`,
/// `prepare` true, this claim's key), which holds the prepare slot, the budget room and the
/// record's place under the cap. After the unlock (`EvictionWork`) it is shut down if up, step
/// `delete` is written just before `simctl delete`, and the record is replaced by the new
/// simulator's name-only record, so the count never passes the cap.
///
/// Killed or failed in the `evict` phase, the simulator returns to the pool (after the orphan
/// grace for a killed one). Once `delete` began it never does: nothing bounds an orphaned
/// `simctl delete`, and CoreSimulator may still carry out a timed-out one. A dead `delete` mark,
/// or a failed or timed-out delete, leaves the record `evicting`; reconcile drops it once gone.
enum Eviction {
    static func victim(
        in state: State, listed: [String: ListedSimulator], prefer: Set<String> = [], avoid: Set<String> = []
    ) -> Int? {
        let claimed = Set(state.claims.map(\.udid))
        return state.simulators.indices.filter { index in
            let record = state.simulators[index]
            guard let udid = record.udid, record.busy == nil, record.dedicatedProject == nil, !claimed.contains(udid),
                  !avoid.contains(udid), let entry = listed[udid]
            else { return false }
            return entry.state == .shutdown || entry.state.isUp
        }.min { left, right in
            let leftRecord = state.simulators[left]
            let rightRecord = state.simulators[right]
            if leftRecord.isEvicting != rightRecord.isEvicting { return leftRecord.isEvicting }
            let leftPreferred = prefer.contains(leftRecord.udid!)
            if leftPreferred != prefer.contains(rightRecord.udid!) { return leftPreferred }
            let leftUsed = leftRecord.lastUsed.map(Milliseconds.of) ?? .min
            let rightUsed = rightRecord.lastUsed.map(Milliseconds.of) ?? .min
            return leftUsed != rightUsed ? leftUsed < rightUsed : left < right
        }
    }
}

/// The slow part of an eviction, after the unlock, on the victim this claim marked `busy`.
struct EvictionWork {
    let store: StateStore
    let simctl: Simctl
    let clock: any Clock
    let me: ProcessRef
    let key: ClaimKey

    /// Shuts the victim down if needed, deletes it and replaces its record with the new
    /// simulator's name-only record (`create` mark). Returns that name. `PrepareLost` when the
    /// mark was lost; `EvictionFailed` when a call failed.
    func run(_ target: EvictionTarget, newName: (State) -> String, kind: SimulatorKind) throws -> String {
        let started = clock.now()
        if target.up {
            do {
                try mark(target.udid, step: .evict)
                _ = try simctl.shutdown(target.udid)
            } catch let error as SimflockError {
                fail(target, error, started: started) { record in record.busy = nil }
                throw EvictionFailed(udid: target.udid, error: error)
            }
        }
        let outcome: Simctl.DeleteOutcome
        do {
            try mark(target.udid, step: .delete)
            outcome = try simctl.delete(target.udid)
        } catch let error as SimflockError {
            // The delete began: it may still land, so the record never returns to the pool.
            fail(target, error, started: started) { record in
                record.busy = nil
                record.evicting = true
            }
            throw EvictionFailed(udid: target.udid, error: error)
        }
        let elapsed = seconds(since: started)
        let now = Milliseconds.canonical(clock.now())
        let name = try store.withLock { state, events -> String? in
            guard let index = mine(target.udid, in: state), state.simulators[index].busy?.step == .delete else { return nil }
            state.simulators.remove(at: index)
            events.append(event(target, result: outcome == .deleted ? "deleted" : "not_found", seconds: elapsed, message: nil))
            let name = newName(state)
            var record = SimulatorRecord(
                name: name, set: kind.set, deviceType: kind.deviceType, runtime: kind.runtime, lastUsed: now,
                lastCheckout: key.checkout, slimmed: false
            )
            record.busy = BusyMark(owner: me, claimKey: key, step: .create, prepare: true, started: now)
            state.simulators.append(record)
            return name
        }
        guard let name else { throw PrepareLost() }
        return name
    }

    /// Writes `step` with a fresh start on this process's mark, before the call it names.
    private func mark(_ udid: String, step: BusyStep) throws {
        let now = Milliseconds.canonical(clock.now())
        let kept = try store.withLock { state, _ -> Bool in
            guard let index = mine(udid, in: state) else { return false }
            state.simulators[index].busy?.step = step
            state.simulators[index].busy?.started = now
            return true
        }
        guard kept else { throw PrepareLost() }
    }

    private func fail(_ target: EvictionTarget, _ error: SimflockError, started: Date, _ change: (inout SimulatorRecord) -> Void) {
        let elapsed = seconds(since: started)
        try? store.withLock { state, events in
            guard let index = mine(target.udid, in: state) else { return }
            change(&state.simulators[index])
            events.append(event(target, result: "failed", seconds: elapsed, message: error.message))
        }
    }

    private func mine(_ udid: String, in state: State) -> Int? {
        state.simulators.firstIndex { record in
            record.udid == udid && record.busy?.owner == me && record.busy?.claimKey == key
                && (record.busy?.step == .evict || record.busy?.step == .delete)
        }
    }

    private func seconds(since start: Date) -> Double { StepTimer.seconds(from: start, to: clock.now()) }

    /// `delete`: `udid`, `name`, `reason` (`evict`), `result` (`deleted`, `not_found`, `failed`
    /// with `message`), `seconds`.
    private func event(_ target: EvictionTarget, result: String, seconds: Double, message: String?) -> Event {
        var fields: [(String, JSONValue)] = [
            ("udid", .string(target.udid)), ("name", .string(target.name)), ("reason", "evict"), ("result", .string(result)),
        ]
        if let message { fields.append(("message", .string(message))) }
        fields.append(("seconds", .double(seconds)))
        return Event(.delete, fields: fields)
    }
}
