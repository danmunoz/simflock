import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 3: many `claim`s at once on real simulators.
///
///     SIMFLOCK_REAL_SIMS=1 SIMFLOCK_SIMSLIM=$(which simslim) swift test --filter RealRace
@Suite(.enabled(if: RealSim.enabled, "set SIMFLOCK_REAL_SIMS=1 to run the real-simulator tier"), .serialized)
struct RealRaceTests {
    /// The real claim race: 8 workers (8 keys) race for a pool capped at 2.
    /// Each `claim` is delivered or told `retry` inside 120 s; no simulator is ever held by two
    /// claims; the pool never passes 2; every worker is served within a few rounds of releases.
    @Test(.timeLimit(.minutes(20)))
    func eightClaimsForTwoSimulators() throws {
        let world = try RealWorld(config: #"{"memoryBudgetGB": 64, "maxSimulators": 2}"#)
        let workers = (1...8).map { "w\($0)" }
        var served = Set<String>()
        var holders: [String: String] = [:]  // worker -> UDID it holds
        var rounds: [String] = []

        for round in 1...8 where served.count < workers.count {
            let waiting = workers.filter { !served.contains($0) }
            let started = Date()
            let runs = try waiting.map { name in (name, try world.start(["claim", "--name", name])) }
            var delivered = 0
            var retried = 0
            for (name, run) in runs {
                #expect(run.waitForExit(timeout: 180), "claim --name \(name) did not end")
                let elapsed = Date().timeIntervalSince(started)
                #expect(elapsed < 120, "claim --name \(name) took \(Int(elapsed)) s")
                if run.status == 0 {
                    world.remember(Data(run.stdoutText.utf8))
                    let udid = try #require(RealWorld.object(run.stdoutText)?["udid"] as? String)
                    #expect(!holders.values.contains(udid), "\(udid) handed to two workers")
                    holders[name] = udid
                    served.insert(name)
                    delivered += 1
                } else {
                    let failure = try #require(RealWorld.failure(run.stderrText), "not one JSON line: \(run.stderrText)")
                    #expect(failure["action"] as? String == "retry", "\(failure)")
                    #expect(run.status == ErrorAction.retry.exitCode)
                    retried += 1
                }
            }
            try Self.expectSoundPool(world, cap: 2)
            rounds.append("round \(round): \(delivered) delivered, \(retried) retry, \(Int(Date().timeIntervalSince(started))) s")

            // The holders give their simulators back, so the next round's workers get them.
            for (name, _) in holders {
                let released = try world.run(["release", "--name", name])
                #expect(released.status == 0, "\(released.stderrText)")
            }
            holders = [:]
            try Self.expectSoundPool(world, cap: 2)
        }
        #expect(served.count == workers.count, "served \(served.sorted()) only")
        print("RealSim race: \(rounds.joined(separator: "; "))")
    }

    /// No simulator in two claims, at most `cap` simulators of this run listed and recorded, and
    /// no listed `simflock …` simulator of this run without a record.
    static func expectSoundPool(_ world: RealWorld, cap: Int) throws {
        let state = try #require(world.state())
        let claimed = state.claims.map(\.udid)
        #expect(Set(claimed).count == claimed.count, "a simulator in two claims: \(claimed)")
        let listed = try world.listedMine().filter { $0.name.hasPrefix("simflock ") }
        #expect(listed.count <= cap, "\(listed.count) simulators listed: \(listed.map(\.name))")
        #expect(state.simulators.count <= cap)
        let recorded = Set(state.simulators.compactMap(\.udid))
        #expect(listed.allSatisfy { recorded.contains($0.udid) }, "a stray: \(listed.map(\.name))")
    }
}
