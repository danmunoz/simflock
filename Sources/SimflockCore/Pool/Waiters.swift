import Foundation

/// Claims waiting for room (`State.waiters`). A claim blocked on the memory budget, the ceiling,
/// `maxSimulators` or memory pressure records itself on its first blocked pass and refreshes the
/// entry as it keeps waiting, and across the agent's retries; it leaves when it gets a simulator,
/// and reconcile drops it `expiry` after its last blocked pass.
///
/// A `release` that finds a waiter skips its reset (`ReleasePlanner`): the simulator stays up,
/// warm and `dirty`, so the waiter's next pass can shut it down for room at once, or take it and
/// reset it first as every claim does a dirty simulator. Without this the room freed only after
/// the reset, 35 s on a slowed Mac (2026-12-02).
public enum Waiters {
    /// How long a waiter stays after its last blocked pass: an agent's retry comes 3 to 10 s
    /// after a refusal, and a claim's own passes up to its 30 s wait apart under load.
    public static let expiry: TimeInterval = 120
    /// A waiting claim rewrites `lastSeen` at most this often, so its passes do not each write
    /// the state.
    public static let refresh: TimeInterval = 10

    /// The `blocker` name of a limit that waits for room, or nil for one that does not.
    static func name(_ blocker: Blocker) -> String? {
        switch blocker {
        case .budget: "budget"
        case .count: "count"
        case .pressure: "pressure"
        case .prepares, .resetting, .dedicated: nil
        }
    }

    /// Records or refreshes `key` as a waiter blocked by `blocker`, when that limit waits for room.
    static func note(_ blocker: Blocker, key: ClaimKey, now: Date, in state: inout State) {
        guard let blocker = name(blocker) else { return }
        var waiters = state.waiters ?? []
        if let index = waiters.firstIndex(where: { $0.key == key }) {
            let stale = Milliseconds.of(now) - Milliseconds.of(waiters[index].lastSeen) >= Int64(refresh * 1000)
            if stale { waiters[index].lastSeen = now }
            if waiters[index].blocker != blocker { waiters[index].blocker = blocker }
        } else {
            waiters.append(Waiter(key: key, blocker: blocker, since: now, lastSeen: now))
        }
        state.waiters = waiters
    }

    /// Removes `key`'s entry: its claim got a simulator, or work that brings one up.
    static func remove(_ key: ClaimKey, from state: inout State) {
        guard let waiters = state.waiters else { return }
        let kept = waiters.filter { $0.key != key }
        state.waiters = kept.isEmpty ? nil : kept
    }

    /// Drops the waiters whose last blocked pass is `expiry` old. A `lastSeen` later than now
    /// (the clock was set back) becomes now, so it cannot outstay its expiry.
    @discardableResult
    static func expire(_ state: inout State, now: Date) -> [Waiter] {
        guard var waiters = state.waiters else { return [] }
        let nowMilliseconds = Milliseconds.of(now)
        for index in waiters.indices where Milliseconds.of(waiters[index].lastSeen) > nowMilliseconds {
            waiters[index].lastSeen = now
        }
        let gone = waiters.filter { nowMilliseconds >= Milliseconds.of($0.lastSeen) + Int64(expiry * 1000) }
        waiters.removeAll { nowMilliseconds >= Milliseconds.of($0.lastSeen) + Int64(expiry * 1000) }
        state.waiters = waiters.isEmpty ? nil : waiters
        return gone
    }

    /// The name of a simulator a live `release` is resetting, whose room frees when the reset
    /// ends; nil when there is none.
    static func roomComing(_ state: State, processes: any ProcessTable) -> String? {
        state.simulators.first { record in
            guard let busy = record.busy, busy.step == .reset, busy.releasedKey != nil else { return false }
            return processes.liveness(of: busy.owner) != .gone
        }?.name
    }
}
