import Foundation

extension ClaimPlanner {
    /// `decide`, with `actions` holding the slow work this pass's reconcile scheduled. A warm
    /// simulator whose window ended is free to match, as if reconcile had not marked it: the one
    /// the claim takes keeps running, and the others are marked and shut down as scheduled.
    /// One the claim shuts down for room drops reconcile's shutdown, so
    /// it is shut down once. The budget counts the ones it does not take as shut down already,
    /// so they neither make a hand-out `overBudget` nor send a fresher warm one down for room.
    func decide(_ state: inout State, _ events: inout [Event], _ actions: inout [PostUnlockAction]) -> ClaimDecision {
        var lifted: [String: BusyMark] = [:]
        for case let .shutdown(udid, _) in actions {
            guard let index = state.simulators.firstIndex(where: { $0.udid == udid }),
                  let busy = state.simulators[index].busy, busy.owner == context.me, busy.step == .shutdown,
                  busy.claimKey == nil
            else { continue }
            lifted[udid] = busy
            state.simulators[index].busy = nil
        }
        var planner = self
        planner.stopping = Set(lifted.keys)
        let decision = planner.decide(&state, &events)
        let claimed = Set(state.claims.map(\.udid))
        var dropped: Set<String> = []
        for (udid, busy) in lifted {
            guard let index = state.simulators.firstIndex(where: { $0.udid == udid }) else { continue }
            if state.simulators[index].busy == nil, !claimed.contains(udid) {
                state.simulators[index].busy = busy
            } else {
                dropped.insert(udid)
            }
        }
        guard !dropped.isEmpty else { return decision }
        actions.removeAll { action in
            if case let .shutdown(udid, _) = action { return dropped.contains(udid) }
            return false
        }
        events.removeAll { $0.isWarmWindowShutdown(of: dropped) }
        return decision
    }
}

extension Event {
    /// Reconcile's `shutdown` event with `"reason":"warm_window"` for one of `udids`.
    func isWarmWindowShutdown(of udids: Set<String>) -> Bool {
        guard kind == .shutdown,
              fields.contains(where: { $0.0 == "reason" && $0.1 == "warm_window" }),
              let udid = fields.first(where: { $0.0 == "udid" })?.1, case let .string(text) = udid
        else { return false }
        return udids.contains(text)
    }
}
