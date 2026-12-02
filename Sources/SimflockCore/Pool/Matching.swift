import Foundation

/// The constants of a claim.
public enum ClaimTiming {
    /// The lease: 2 h of wall-clock time after the last `claim`, in whole milliseconds.
    public static let leaseMilliseconds: Int64 = 2 * 60 * 60 * 1000
    /// `leaseMinutes` in the claim's output.
    public static var leaseMinutes: Int { Int(leaseMilliseconds / 60_000) }

    /// The end of a lease taken or renewed at `now`.
    public static func leaseEnd(from now: Date) -> Date {
        Milliseconds.date(Milliseconds.of(now) + leaseMilliseconds)
    }
}

/// What a claim can take: a set, a device type and a runtime, all exact.
public struct SimulatorKind: Sendable, Equatable {
    public var set: String
    public var deviceType: String
    public var runtime: String

    public init(set: String, deviceType: String, runtime: String) {
        self.set = set
        self.deviceType = deviceType
        self.runtime = runtime
    }
}

/// Which free simulator a claim takes, its new name when there is none, and claim IDs.
public enum Matching {
    /// The claim order over the free simulators of exactly `kind`: one that has `app` installed
    /// (when the claim gave `--app`) before one that does not, even a shut-down one before a warm
    /// one, since a boot takes seconds and a missing app a build, an install and perhaps a
    /// sign-in. Then warm before shut down. Within each, in order: last used by this checkout,
    /// last used by this project, slimmed (a simulator whose first `simslim on` never finished
    /// needs a prepare), then the most recently used.
    ///
    /// Free: recorded with a UDID, listed, not dedicated, not `busy`, not claimed, not
    /// `evicting` (its delete may still land). A simulator
    /// that is neither up nor shut down (shutting down, creating) is skipped. Returns indices
    /// into `state.simulators`.
    public static func candidates(
        in state: State, listed: [String: ListedSimulator], kind: SimulatorKind, checkout: String,
        project: String? = nil, app: String? = nil
    ) -> [Int] {
        let claimed = Set(state.claims.map(\.udid))
        let free = state.simulators.indices.compactMap { index -> (index: Int, rank: [Int], record: SimulatorRecord)? in
            let record = state.simulators[index]
            guard let udid = record.udid, let entry = listed[udid], record.busy == nil, record.dedicatedProject == nil,
                  !record.isEvicting,
                  !claimed.contains(udid), record.set == kind.set, record.deviceType == kind.deviceType,
                  record.runtime == kind.runtime
            else { return nil }
            let warm: Int
            if entry.state.isUp {
                warm = 0
            } else if entry.state == .shutdown {
                warm = 1
            } else {
                return nil
            }
            // Lower first; each entry decides only when the ones before it are equal.
            let rank = [
                app.map { record.has(app: $0) ? 0 : 1 } ?? 0,
                warm,
                record.lastCheckout == checkout ? 0 : 1,
                project.map { record.lastProject == $0 ? 0 : 1 } ?? 0,
                record.slimmed ? 0 : 1,
            ]
            return (index, rank, record)
        }
        return free.sorted { left, right in
            if left.rank != right.rank { return left.rank.lexicographicallyPrecedes(right.rank) }
            let leftUsed = left.record.lastUsed.map(Milliseconds.of) ?? .min
            let rightUsed = right.record.lastUsed.map(Milliseconds.of) ?? .min
            if leftUsed != rightUsed { return leftUsed > rightUsed }
            return left.index < right.index
        }.map(\.index)
    }

    /// `simflock <set> <n>` with the lowest positive `n` that no record and no listed simulator
    /// uses.
    public static func newName(set: String, state: State, listed: some Sequence<ListedSimulator>) -> String {
        newName(set: set, state: state, listedNames: listed.map(\.name))
    }

    /// The same from the listed names alone: an eviction names its new simulator after the
    /// unlock, from the state then and the names listed when it was decided.
    public static func newName(set: String, state: State, listedNames: [String]) -> String {
        let used = Set(state.simulators.map(\.name)).union(listedNames)
        var number = 1
        while used.contains(name(set: set, number: number)) { number += 1 }
        return name(set: set, number: number)
    }

    public static func name(set: String, number: Int) -> String {
        "simflock \(set) \(number)"
    }

    /// `c-` and 8 hexadecimal digits, unique among `taken`. 32 random bits make
    /// a finished claim's ID practically never come back for a later one, so a stale
    /// `release --claim` does not name a newer claim. `random` gives the candidates; after 64
    /// collisions it counts up from the last one to the first free value, so it always ends.
    public static func claimID(taken: Set<String>, random: () -> UInt32) -> String {
        var value: UInt32 = 0
        for _ in 0..<64 {
            value = random()
            if !taken.contains(claimID(value)) { return claimID(value) }
        }
        while taken.contains(claimID(value)) { value &+= 1 }
        return claimID(value)
    }

    static func claimID(_ value: UInt32) -> String {
        "c-" + String(format: "%08x", value)
    }
}
