import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 2: a `claim` SIGKILLed (with its process group, as an agent stops a call) at each step
/// of a prepare is continued by the next `claim` with the same key, from what is really there:
/// one simulator, one claim, no second create. The killed claim's fake `simctl` or `simslim`
/// runs on in its own process group, as the real ones do.
@Suite struct ClaimKillProcessTests {
    typealias W = CommandWorld

    /// Starts `claim` with `control`'s delays, kills it once the fake is inside `step`'s delay,
    /// clears the delays (an orphan keeps the one it read), and runs the same `claim` again.
    func killAndContinue(
        _ world: W, delay: [String: Double] = [:], delayAfter: [String: Double] = [:], at step: String
    ) throws -> ProcessResult {
        try world.backend.control(delay: delay, delayAfter: delayAfter)
        let first = try world.start(["claim"])
        #expect(world.waitForDelay(step), "the claim never reached \(step): \(first.stderrText)")
        first.kill()
        try world.backend.control()
        let again = try world.run(["claim"])
        #expect(again.status == 0, "\(again.stderrText)")
        return again
    }

    @Test func killedAfterTheNameIsRecordedBeforeCreateReturns() throws {
        let world = try W()
        // Killed while `simctl create` waits to begin: the orphan creates the simulator later.
        // The continuation waits for it (the mark stays while the orphan may run) and adopts it.
        let result = try killAndContinue(world, delay: ["create": 1.5], at: "create")
        let object = try W.object(result)
        #expect(object["name"] as? String == "simflock base 1" && object["resumed"] as? Bool == false)
        #expect(world.calls("create").count == 1)
        #expect(world.calls("on").count == 1)
        try world.expectSoundPool()
    }

    @Test func killedBetweenCreateReturningAndTheUDIDRecorded() throws {
        let world = try W()
        let result = try killAndContinue(world, delayAfter: ["create": 2], at: "create")
        let udid = try #require(try W.object(result)["udid"] as? String)
        #expect(world.calls("create").count == 1)
        #expect(world.calls("on", udid: udid).count == 1)
        #expect(world.events().contains { $0["event"] as? String == "claim" })
        try world.expectSoundPool()
    }

    @Test func killedBeforeSimslimOnChangedAnything() throws {
        let world = try W()
        // The orphaned `simslim on` boots it slim later; the continuation waits, then verifies.
        let result = try killAndContinue(world, delay: ["on": 1.5], at: "on")
        let udid = try #require(try W.object(result)["udid"] as? String)
        #expect(world.calls("create").count == 1)
        #expect(world.calls("on", udid: udid).count == 1)
        #expect(try world.readState().simulators.first?.slimmed == true)
        try world.expectSoundPool()
    }

    @Test func killedAfterSimslimOnBootedItSlimButBeforeTheRecord() throws {
        let world = try W()
        let result = try killAndContinue(world, delayAfter: ["on": 2], at: "on")
        let udid = try #require(try W.object(result)["udid"] as? String)
        // Booted and slim, never recorded: `verify` finds it slim; no second `simslim on`.
        #expect(world.calls("create").count == 1)
        #expect(world.calls("on", udid: udid).count == 1)
        #expect(world.calls("verify", udid: udid).count == 1)
        try world.expectSoundPool()
    }

    @Test func killedDuringVerify() throws {
        let world = try W()
        let result = try killAndContinue(world, delay: ["verify": 2], at: "verify")
        let udid = try #require(try W.object(result)["udid"] as? String)
        #expect(world.calls("create").count == 1 && world.calls("on", udid: udid).count == 1)
        try world.expectSoundPool()
    }

    @Test func killedDuringBoot() throws {
        let world = try W()
        let udid = try world.slimSimulator("simflock base 1", booted: false)
        try world.writeState(State(simulators: [W.record(udid: udid, name: "simflock base 1")]))
        let start = world.callCount
        // The orphaned boot leaves it `Booting`: the continuation boots (already booting),
        // waits with `bootstatus` and verifies; it never hands it out unverified.
        let result = try killAndContinue(world, delay: ["boot": 3], at: "boot")
        #expect(try W.object(result)["udid"] as? String == udid)
        #expect(try world.simulatorState(udid) == "Booted")
        #expect(world.backend.log("calls.jsonl").dropFirst(start).allSatisfy { $0["step"] as? String != "create" })
        #expect(world.calls("boot", udid: udid).count == 2 && world.calls("verify", udid: udid).count == 1)
        try world.expectSoundPool(.init(firstCall: start))
    }

    @Test func killedResumeDuringBootIsResumedAgain() throws {
        let world = try W()
        let udid = try #require(try W.object(try world.run(["claim"]))["udid"] as? String)
        try world.backend.runSimctl(["shutdown", udid])
        let result = try killAndContinue(world, delay: ["boot": 3], at: "boot")
        let object = try W.object(result)
        #expect(object["udid"] as? String == udid && object["resumed"] as? Bool == true)
        #expect(try world.readState().claims.count == 1)
        #expect(world.calls("verify", udid: udid).count == 2)
        try world.expectSoundPool()
    }

    @Test func killedDuringAReSlimOnDrift() throws {
        let world = try W()
        // Slimmed, but with the `widgets` profile: `base` verify finds drift.
        let udid = try world.slimSimulator("simflock base 1", set: .widgets, booted: false)
        try world.writeState(State(simulators: [W.record(udid: udid, name: "simflock base 1")]))
        let start = world.callCount
        try world.backend.control(delay: ["on": 2])
        let first = try world.start(["claim"])
        #expect(world.waitForDelay("on"), "the claim never reached on: \(first.stderrText)")
        first.kill()
        try world.backend.control()
        #expect(try world.readState().simulators.first?.slimmed == false)
        let verifiesBefore = world.calls("verify", udid: udid).count
        let other = try world.run(["claim", "--name", "other"])
        #expect(other.status == 0, "\(other.stderrText)")
        #expect(try W.object(other)["udid"] as? String == udid)
        #expect(world.calls("verify", udid: udid).count > verifiesBefore)
        #expect(try world.readState().simulators.first?.slimmed == true)
        try world.expectSoundPool(.init(firstCall: start))
    }

    /// An orphaned `simctl create` that outlives the create grace (shortened here) does not
    /// give two simulators one name: the name stays reserved, the next claim takes another,
    /// and the orphan's simulator is adopted when it appears.
    @Test func anOrphanedCreatePastItsGraceKeepsItsNameReserved() throws {
        let world = try W()
        let timing = [Timing.overrideVariable: #"{"createGrace": 0.5}"#]
        try world.backend.control(delay: ["create": 4])
        let first = try world.start(["claim"], extra: timing)
        #expect(world.waitForDelay("create"))
        first.kill()
        try world.backend.control()
        let again = try world.run(["claim"], extra: timing)
        #expect(again.status == 0, "\(again.stderrText)")
        #expect(try W.object(again)["name"] as? String == "simflock base 2")
        let status = try W.object(try world.run(["status"]))
        let rows = try #require(status["simulators"] as? [[String: Any]])
        #expect(rows.first { $0["name"] as? String == "simflock base 1" }?["state"] as? String == "reserved")
        try world.expectSoundPool()
        let records = try world.readState().simulators
        #expect(records.map(\.name).sorted() == ["simflock base 1", "simflock base 2"])
        #expect(records.allSatisfy { $0.udid != nil && $0.reservedUntil == nil })
        #expect(world.calls("create").count == 2)
    }

    /// A record whose simulator vanished mid-prepare is dropped by any command's
    /// reconcile, even while busy. The claimant finds its record gone and starts over.
    @Test func aSimulatorDeletedMidPrepareIsReplaced() throws {
        let world = try W()
        try world.backend.control(delay: ["on": 1.5])
        let claim = try world.start(["claim"])
        #expect(world.waitForDelay("on"))
        let doomed = try #require(try world.readState().simulators.first?.udid)
        try world.backend.runSimctl(["delete", doomed])
        let status = try world.run(["status"])
        #expect(status.status == 0)
        #expect(try world.readState().simulators.isEmpty)
        try world.backend.control()
        #expect(claim.waitForExit(timeout: 60))
        #expect(claim.process.terminationStatus == 0, "\(claim.stderrText)")
        let object = try #require(try JSONSerialization.jsonObject(with: Data(claim.stdoutText.utf8)) as? [String: Any])
        #expect(object["udid"] as? String != doomed)
        #expect(world.calls("create").count == 2)
        #expect(try world.readState().claims.count == 1)
        try world.expectSoundPool()
    }
}
