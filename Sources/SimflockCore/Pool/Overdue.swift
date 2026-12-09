import Foundation

extension Reconcile {
    /// Whether a lockless peek at `state` shows something a reconcile at `now` would act on: a
    /// claim whose lease has ended (rule 2), or an unclaimed, idle simulator whose warm window is
    /// over (rule 3). Both compare in whole milliseconds, as reconcile does. The `SessionEnd`
    /// hook uses it to decide whether an ordinary locked reconcile is worth its listing.
    ///
    /// It reads the state alone: it lists no simulator and looks at no process. So it cannot see
    /// that a claim's owner is gone (rule 2 needs the process table) or that a recorded warm
    /// simulator was shut down by hand (reconcile clears that); the first is left to the next
    /// command, and the second costs one reconcile that clears the mark. A simulator with a `busy`
    /// mark or a claim is skipped, as rule 3 skips it.
    public static func hasOverdue(in state: State, now: Date) -> Bool {
        let nowMS = Milliseconds.of(now)
        if state.claims.contains(where: { Milliseconds.of($0.leaseEnd) <= nowMS }) { return true }
        let claimed = Set(state.claims.map(\.udid))
        return state.simulators.contains { record in
            guard let udid = record.udid, record.busy == nil, !claimed.contains(udid),
                  let since = record.warmSince
            else { return false }
            return warmWindowIsOver(since: since, now: now)
        }
    }
}
