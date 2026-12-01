import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 3: two agents (two checkouts) and an open simulator simflock does not own, under a 16 GB
/// budget. That stock simulator costs 10 GB, a `base` claim 3.8: the first agent fits the budget;
/// the second goes on over it, says so and names that simulator, and simflock's own simulators
/// stay under the ceiling (the budget or 75 % of the RAM). A `widgets` claim beside it is not
/// refused.
///
///     SIMFLOCK_REAL_SIMS=1 SIMFLOCK_SIMSLIM=$(which simslim) swift test --filter RealBudget
@Suite(.enabled(if: RealSim.enabled, "set SIMFLOCK_REAL_SIMS=1 to run the real-simulator tier"), .serialized)
struct RealBudgetTests {
    @Test(.timeLimit(.minutes(15)))
    func twoAgentsAndTheOwnersSimulatorUnderSixteenGigabytes() throws {
        let world = try RealWorld(config: #"{"memoryBudgetGB": 16}"#)
        let others = try world.othersRunning()
        try #require(others.isEmpty, "running simulators would count against the budget; shut them down first: \(others.map(\.name))")
        _ = try world.createStock("Owner iPhone (simflock tier 3)", boot: true)

        // Agent A, in sample-a: 10 + 3.8 = 13.8 GB, within the budget.
        let a = try world.run(["claim"], repo: 0)
        #expect(a.status == 0, "\(a.stderrText)")
        #expect(RealWorld.object(a.stdout)?["overBudget"] as? Bool == false)
        try expectWithinCeiling(world)

        // Agent B, in sample-b, while A holds its claim: 17.6 GB passes 16, so B goes on at once
        // over the budget, naming the owner's simulator; no stock simulator is needed.
        let quick = Date()
        let b = try world.run(["claim"], repo: 2)
        #expect(b.status == 0, "\(b.stderrText)")
        let object = try #require(RealWorld.object(b.stdout))
        #expect(object["overBudget"] as? Bool == true && object["usedGB"] as? Double == 17.6, "\(object)")
        #expect((object["others"] as? [[String: Any]])?.contains { $0["name"] as? String == "Owner iPhone (simflock tier 3)" } == true)
        #expect(Date().timeIntervalSince(quick) < 120)
        try expectWithinCeiling(world)
        #expect(try world.run(["release"], repo: 0).status == 0)
        #expect(try world.run(["release"], repo: 2).status == 0)

        // A `widgets` claim (8.5 GB) beside the 10 GB simulator goes on over the budget; the warm
        // `base` simulators are shut down for it first.
        let widgets = try world.run(["claim", "widgets"], repo: 2)
        #expect(widgets.status == 0, "\(widgets.stderrText)")
        #expect(RealWorld.object(widgets.stdout)?["overBudget"] as? Bool == true)
        try expectWithinCeiling(world)
        #expect(try world.run(["release", "--shutdown"], repo: 2).status == 0)
    }

    /// `status`: simflock's own simulators (running and pending) stay under the ceiling.
    func expectWithinCeiling(_ world: RealWorld) throws {
        let status = try world.run(["status"])
        let memory = try #require(RealWorld.object(status.stdout)?["memory"] as? [String: Any], "\(status.stderrText)")
        let pool = try #require(memory["poolGB"] as? Double)
        let pending = try #require(memory["pendingGB"] as? Double)
        let ceiling = try #require(memory["ceilingGB"] as? Double)
        #expect(pool + pending <= ceiling, "simflock's \(pool + pending) GB over the \(ceiling) GB ceiling")
        print("RealSim memory: used \(memory["usedGB"] ?? "?") GB, pool \(pool) of the \(ceiling) GB ceiling, budget 16")
    }
}
