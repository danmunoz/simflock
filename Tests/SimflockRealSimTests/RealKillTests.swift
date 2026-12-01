import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 3: a `claim` killed (SIGKILL to its process group, as an agent stops a call) at
/// each real prepare step is continued by the next `claim` with the same key, from what is
/// really there: one simulator per key, booted, slim and verified, and no stray.
///
///     SIMFLOCK_REAL_SIMS=1 SIMFLOCK_SIMSLIM=$(which simslim) swift test --filter RealKill
@Suite(.enabled(if: RealSim.enabled, "set SIMFLOCK_REAL_SIMS=1 to run the real-simulator tier"), .serialized)
struct RealKillTests {
    /// Starts `claim --name <name>`, waits for a busy mark at `step`, waits `after` seconds more,
    /// kills it, then runs the same `claim` again and checks the result.
    @discardableResult
    func killAndContinue(
        _ world: RealWorld, name: String, at step: BusyStep, after: Double, slow: String = ""
    ) throws -> String {
        let run = try world.start(["claim", "--name", name], extra: ["SIMFLOCK_TEST_SLOW": slow])
        let record = world.waitForStep(step)
        #expect(record != nil, "claim --name \(name) never reached \(step): \(run.stderrText)")
        Thread.sleep(forTimeInterval: after)
        #expect(run.process.isRunning, "claim --name \(name) ended before the kill at \(step)")
        run.kill()
        let started = Date()
        let again = try world.run(["claim", "--name", name])
        let elapsed = Date().timeIntervalSince(started)
        #expect(again.status == 0, "continuing after a kill at \(step): \(again.stderrText)")
        let udid = try #require(RealWorld.object(again.stdout)?["udid"] as? String)
        try expectReady(world, udid: udid)
        print("RealSim kill at \(step) +\(after) s: continued in \(String(format: "%.1f", elapsed)) s")
        return udid
    }

    /// Booted, recorded slim and clean, matching the base profile, and no stray of this run.
    func expectReady(_ world: RealWorld, udid: String) throws {
        #expect(try world.simctl.listDevices().simulator(udid: udid)?.state == .booted)
        let record = world.state()?.simulators.first { $0.udid == udid }
        #expect(record?.slimmed == true && record?.busy == nil && record?.dirty == false)
        let simslim = SimSlim(runner: FoundationProcessRunner(), environment: SystemEnvironment(), executableURL: nil, simctl: world.simctl)
        let profile = world.home.appending(path: "profiles/base.json")
        #expect(try simslim.verify(udid: udid, profile: profile) == .matches)
        try RealRaceTests.expectSoundPool(world, cap: 8)
    }

    @Test(.timeLimit(.minutes(20)))
    func killedAtEachPrepareStepAndContinued() throws {
        let world = try RealWorld()

        // create: killed while `simctl create` is about to run (widened by 5 s). Its orphan, in
        // a process group of its own, may still create the simulator; the continuation adopts it.
        let created = try killAndContinue(world, name: "k1", at: .create, after: 1, slow: "create=5")
        // slim, early and late in `simslim on` (one boot, about 25 to 40 s).
        try killAndContinue(world, name: "k2", at: .slim, after: 3)
        try killAndContinue(world, name: "k3", at: .slim, after: 20)
        #expect(Set(try world.listedMine().filter { $0.name.hasPrefix("simflock base") }.map(\.udid)).count == 3)

        // boot: a slim simulator shut down, killed during `simctl boot`/`bootstatus`.
        #expect(try world.run(["release", "--name", "k1", "--shutdown"]).status == 0)
        let booted = try killAndContinue(world, name: "k1", at: .boot, after: 1)
        #expect(booted == created)

        // verify: the same, killed inside `simslim verify` (widened by 4 s).
        #expect(try world.run(["release", "--name", "k1", "--shutdown"]).status == 0)
        let verified = try killAndContinue(world, name: "k1", at: .verify, after: 1, slow: "verify=4")
        #expect(verified == created)

        for name in ["k1", "k2", "k3"] {
            #expect(try world.run(["release", "--name", name, "--shutdown"]).status == 0)
        }
    }

    /// The one-boot flow with `simslim on` itself killed (not the claim): the claim fails with
    /// `preparing` (`retry`, the same command as `next`), and that command hands out the same
    /// simulator, slim and verified.
    @Test(.timeLimit(.minutes(10)))
    func killedSimslimOnLeavesASimulatorTheNextClaimFinishes() throws {
        let world = try RealWorld()
        let run = try world.start(["claim", "--name", "s1"])
        let record = try #require(world.waitForStep(.slim), "the claim never reached slim: \(run.stderrText)")
        let udid = try #require(record.udid)
        Thread.sleep(forTimeInterval: 8)
        let killed = try FoundationProcessRunner().run(ProcessRequest(
            executable: URL(filePath: "/usr/bin/pkill"), arguments: ["-KILL", "-f", "simslim on \(udid)"], timeout: 10
        ))
        #expect(killed.status == 0, "no simslim on \(udid) to kill")
        #expect(run.waitForExit(timeout: 180))
        let first = run.status == 0 ? "delivered" : (RealWorld.failure(run.stderrText)?["error"] as? String ?? run.stderrText)
        let failure = RealWorld.failure(run.stderrText)
        #expect(run.status == ErrorAction.retry.exitCode, "\(run.stderrText)")
        #expect(failure?["error"] as? String == "preparing" && failure?["next"] as? String == "simflock claim --name s1", "\(run.stderrText)")
        let again = try world.run(["claim", "--name", "s1"])
        #expect(again.status == 0, "\(again.stderrText)")
        #expect(RealWorld.object(again.stdout)?["udid"] as? String == udid)
        try expectReady(world, udid: udid)
        print("RealSim killed simslim on: the claim itself ended with \(first); the next claim finished it")
    }
}
