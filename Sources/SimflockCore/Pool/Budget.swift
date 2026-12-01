import Foundation

/// Memory counted against the budget: every simulator that is not
/// shut down, in the default set and the testing set. A pool simulator costs its set's figure;
/// any other, and every testing-set clone, the stock cost. Costs are constants, not samples.
public struct MemoryUse: Sendable, Equatable {
    /// A running simulator simflock does not own, counted at the stock cost.
    public struct Other: Sendable, Equatable {
        public var udid: String
        public var name: String
        public var set: DeviceSet
        public var state: SimulatorState
    }

    public var budgetGB: Double
    /// Running pool simulators, at their sets' costs.
    public var poolGB: Double
    /// Running testing-set clones, at the stock cost each.
    public var testingClonesGB: Double
    /// Running default-set simulators simflock does not own, at the stock cost each.
    public var otherGB: Double
    /// Every simulator behind `testingClonesGB` and `otherGB`.
    public var others: [Other]

    public var usedGB: Double { poolGB + testingClonesGB + otherGB }
}

public enum Budget {
    /// A stock (not slimmed) simulator, the cost of anything simflock does not own.
    public static let stockCostGB = 10.0

    /// What `state`'s pool and everything else listed costs, against `budgetGB`.
    public static func use(state: State, listings: Listings, budgetGB: Double) -> MemoryUse {
        let sets = Dictionary(state.simulators.compactMap { record in record.udid.map { ($0, record.set) } },
                              uniquingKeysWith: { first, _ in first })
        var use = MemoryUse(budgetGB: budgetGB, poolGB: 0, testingClonesGB: 0, otherGB: 0, others: [])
        for simulator in listings.devices.simulators where simulator.state.isRunning {
            if let set = sets[simulator.udid] {
                use.poolGB += ServiceSet(rawValue: set)?.costGB ?? stockCostGB
            } else {
                use.otherGB += stockCostGB
                use.others.append(.init(udid: simulator.udid, name: simulator.name, set: .default, state: simulator.state))
            }
        }
        for simulator in listings.testing.simulators where simulator.state.isRunning {
            use.testingClonesGB += stockCostGB
            use.others.append(.init(udid: simulator.udid, name: simulator.name, set: .testing, state: simulator.state))
        }
        return use
    }
}

/// What a claim's budget check counts: `MemoryUse` as listed, plus
/// the work in progress that will bring a simulator up and that the listing cannot show yet. A
/// `busy` mark with a claim key is a claim on its way to a booted simulator: a record that is not
/// listed running (shut down, or a name-only record before `simctl create`) costs its claim's set
/// already. An eviction's mark (step `delete`) costs the set of the simulator it makes room for,
/// on top of the victim while that one is still up. So two claims deciding one after the other
/// under the lock never both spend the same room.
public struct Commitment: Sendable, Equatable {
    public var use: MemoryUse
    /// Claims in progress whose simulator is not listed running yet, at their sets' costs.
    public var pendingGB: Double

    /// Everything counted: running simulators of every kind, and the pending claims.
    public var totalGB: Double { use.usedGB + pendingGB }
    /// What simflock can neither shut down nor wait for: simulators it does not own, test clones
    /// included.
    public var unmanagedGB: Double { use.testingClonesGB + use.otherGB }
}

extension Budget {
    /// The cost of a simulator of the set named `set`; the stock cost for a name the catalog
    /// does not have.
    public static func cost(of set: String) -> Double {
        ServiceSet(rawValue: set)?.costGB ?? stockCostGB
    }

    public static func commitment(state: State, listings: Listings, budgetGB: Double) -> Commitment {
        let listed = Reconcile.index(listings.devices)
        var pending = 0.0
        for record in state.simulators {
            guard let busy = record.busy, let key = busy.claimKey else { continue }
            let running = record.udid.flatMap { listed[$0] }?.state.isRunning == true
            if busy.step == .evict || busy.step == .delete || !running { pending += cost(of: key.set) }
        }
        return Commitment(use: use(state: state, listings: listings, budgetGB: budgetGB), pendingGB: pending)
    }

    /// Hundredths of a GB, so sums of the catalog's tenths compare exactly.
    public static func centi(_ gigabytes: Double) -> Int64 { Int64((gigabytes * 100).rounded()) }
}
