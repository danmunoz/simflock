import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 3: timings re-measured on real simulators: `simctl delete`, `simslim verify` on a
/// booting simulator, an eviction whose delete was killed, and (with `SIMFLOCK_LOAD_BUILD`)
/// claims and listings during a compile. Each test prints its numbers as `RealSim measure: …`.
///
///     SIMFLOCK_REAL_SIMS=1 SIMFLOCK_SIMSLIM=$(which simslim) swift test --filter RealMeasure
@Suite(.enabled(if: RealSim.enabled, "set SIMFLOCK_REAL_SIMS=1 to run the real-simulator tier"), .serialized)
struct RealMeasureTests {
    /// `simctl delete` of a never-booted stock simulator and of a slim one shut down after use,
    /// against `Timing.deleteTimeout` (20 s).
    @Test(.timeLimit(.minutes(10)))
    func deleteTimes() throws {
        let world = try RealWorld()
        var stock: [Double] = []
        for index in 1...3 {
            let udid = try world.createStock("simflock-tier3 delete \(index)", boot: false)
            var outcome: Simctl.DeleteOutcome?
            stock.append(try seconds { outcome = try world.simctl.delete(udid) })
            #expect(outcome == .deleted)
        }
        #expect(try world.run(["claim"]).status == 0)
        let udid = try #require(world.state()?.simulators.first?.udid)
        #expect(try world.run(["release", "--shutdown"]).status == 0)
        var outcome: Simctl.DeleteOutcome?
        let used = try seconds { outcome = try world.simctl.delete(udid) }
        #expect(outcome == .deleted)
        #expect((stock + [used]).allSatisfy { $0 < Timing.standard.deleteTimeout })
        print("RealSim measure: simctl delete, never booted: \(Self.list(stock)) s; slim, used, shut down: \(Self.list([used])) s")
    }

    /// `simslim verify` from `simctl boot` until `bootstatus` returns, on a slim simulator: it
    /// never reports a match while the listing says the simulator is not booted.
    @Test(.timeLimit(.minutes(10)))
    func verifyOnABootingSimulator() throws {
        let world = try RealWorld()
        #expect(try world.run(["claim"]).status == 0)
        let udid = try #require(world.state()?.simulators.first?.udid)
        #expect(try world.run(["release", "--shutdown"]).status == 0)
        let simslim = SimSlim(runner: FoundationProcessRunner(), environment: SystemEnvironment(), executableURL: nil, simctl: world.simctl)
        let profile = world.home.appending(path: "profiles/base.json")

        // `simctl boot` of a slim simulator returns once it is up (about 2 s), so the checks run
        // beside it, from the moment it starts.
        let boot = try BackgroundProcess(
            executable: URL(filePath: "/usr/bin/xcrun"), ["simctl", "boot", udid], environment: ProcessInfo.processInfo.environment
        )
        defer { _ = boot.waitForExit(timeout: 60) }
        var rows: [String] = []
        let start = Date()
        while Date().timeIntervalSince(start) < 90 {
            let listed = try world.simctl.listDevices().simulator(udid: udid)?.state
            var outcome: VerifyOutcome?
            let took = try seconds { outcome = try simslim.verify(udid: udid, profile: profile) }
            if outcome == .matches {
                #expect(listed == .booted, "verify matched while the listing said \(String(describing: listed))")
            }
            rows.append("\(String(format: "%.1f", Date().timeIntervalSince(start))) s \(String(describing: listed)): \(String(describing: outcome)) in \(String(format: "%.2f", took)) s")
            if outcome == .matches { break }
        }
        #expect(rows.last?.contains("matches") == true, "never matched: \(rows)")
        print("RealSim measure: verify while booting: \(rows.joined(separator: "; "))")
        #expect(try world.run(["release", "--shutdown"]).status == 0)
    }

    /// An eviction whose `simctl delete` was killed leaves an `evicting` record; the next eviction
    /// deletes that simulator (or finds it gone) and the pool stays at its cap. At a cap of 1, a
    /// warm `base` simulator is evicted by an `intelligence` claim (a free warm `base` would match
    /// a second `base` claim instead).
    @Test(.timeLimit(.minutes(10)))
    func killedEvictionIsFinishedByTheNext() throws {
        let world = try RealWorld(config: #"{"memoryBudgetGB": 64, "maxSimulators": 1}"#)
        #expect(try world.run(["claim", "--name", "e1"]).status == 0)
        let victim = try #require(world.state()?.simulators.first?.udid)
        #expect(try world.run(["release", "--name", "e1"]).status == 0)

        let run = try world.start(["claim", "intelligence", "--name", "e2"], extra: ["SIMFLOCK_TEST_SLOW": "delete=8"])
        #expect(world.waitForStep(.delete) != nil, "the eviction never reached delete: \(run.stderrText)")
        Thread.sleep(forTimeInterval: 1)
        run.kill()
        let evicting = world.state()?.simulators.first { $0.udid == victim }?.isEvicting
        let killedAt = Date()

        let next = try world.run(["claim", "intelligence", "--name", "e3"])
        #expect(next.status == 0, "\(next.stderrText)")
        let tookNext = Date().timeIntervalSince(killedAt)
        #expect(try world.simctl.listDevices().simulator(udid: victim) == nil)
        let state = try #require(world.state())
        #expect(state.simulators.count == 1 && !state.simulators.contains { $0.isEvicting })
        try RealRaceTests.expectSoundPool(world, cap: 1)
        print("RealSim measure: killed eviction, record evicting \(String(describing: evicting)); next claim (evict + create + prepare) \(String(format: "%.1f", tookNext)) s")
        #expect(try world.run(["release", "intelligence", "--name", "e3", "--shutdown"]).status == 0)
    }

    /// During a build (`SIMFLOCK_LOAD_BUILD`): the listing's time, and three parallel
    /// claims (the prepare limit plus one), each delivered or told `retry` inside 120 s.
    @Test(.enabled(if: RealSim.loadBuild != nil, "set SIMFLOCK_LOAD_BUILD to a build command to run the cases under load"),
          .timeLimit(.minutes(20)))
    func threeParallelClaimsDuringABuild() throws {
        let world = try RealWorld()
        let build = try BackgroundProcess(
            executable: URL(filePath: "/bin/zsh"), ["-c", try #require(RealSim.loadBuild)],
            environment: ProcessInfo.processInfo.environment
        )
        defer { build.kill() }
        Thread.sleep(forTimeInterval: 30)
        #expect(build.process.isRunning, "the build ended before the claims: \(build.stderrText.suffix(500))")

        var listings: [Double] = []
        for _ in 1...3 { listings.append(try seconds { _ = try world.simctl.listDevices() }) }

        let started = Date()
        let runs = try ["l1", "l2", "l3"].map { name in (name, try world.start(["claim", "--name", name])) }
        var rows: [String] = []
        for (name, run) in runs {
            #expect(run.waitForExit(timeout: 180))
            let elapsed = Date().timeIntervalSince(started)
            #expect(elapsed < 120, "claim --name \(name) took \(Int(elapsed)) s")
            if run.status == 0 {
                world.remember(Data(run.stdoutText.utf8))
                rows.append("\(name) delivered in \(Int(elapsed)) s")
            } else {
                let failure = try #require(RealWorld.failure(run.stderrText), "not one JSON line: \(run.stderrText)")
                #expect(failure["action"] as? String == "retry", "\(failure)")
                rows.append("\(name) \(failure["error"] ?? "?") in \(Int(elapsed)) s")
            }
        }
        #expect(build.process.isRunning, "the build ended during the claims; the load was not there throughout")
        for _ in 1...3 { listings.append(try seconds { _ = try world.simctl.listDevices() }) }
        try RealRaceTests.expectSoundPool(world, cap: 8)
        print("RealSim measure: under the build, listing \(Self.list(listings)) s; claims: \(rows.joined(separator: ", "))")
    }

    static func list(_ values: [Double]) -> String {
        values.map { String(format: "%.2f", $0) }.joined(separator: ", ")
    }
}

extension RealSim {
    /// A build command for the cases that need a compile running (`build-for-testing` into a
    /// scratch DerivedData); nil skips them.
    static var loadBuild: String? {
        ProcessInfo.processInfo.environment["SIMFLOCK_LOAD_BUILD"].flatMap { $0.isEmpty ? nil : $0 }
    }
}
