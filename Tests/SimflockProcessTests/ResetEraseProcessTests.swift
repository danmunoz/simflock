import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 2: a reset or an erase SIGKILLed (with its process group, as an agent stops a call) at
/// each step leaves the simulator `dirty`, never clean-looking, and the next claim does the
/// whole reset (or erase) before it hands it out. And `claim --erase`, case by case.
@Suite struct ResetEraseProcessTests {
    typealias W = CommandWorld

    /// The orphan grace shortened, for the claim that follows a kill (its orphan has ended).
    static let shortGrace = [Timing.overrideVariable: #"{"resetGrace": 0.2}"#]
    static let resetCalls = ["listapps", "spawn", "terminate", "status_bar", "location", "ui"]
    static let defaults = ["appearance": "light", "content_size": "large", "increase_contrast": "disabled"]

    /// Waits until no fake `simctl` or `simslim` process the test started still runs.
    func waitForOrphans(_ world: W) {
        let pids = Set(world.backend.log("calls.jsonl").compactMap { $0["pid"] as? Int })
        _ = W.waitUntil(timeout: 30) { pids.allSatisfy { !processIsAlive(Int32($0)) } }
    }

    /// A claimed simulator with one running app and a changed setting.
    func claimedAndUsed(_ world: W) throws -> String {
        let result = try world.run(["claim", "--agent", "s1/main"])
        #expect(result.status == 0, "\(result.stderrText)")
        let udid = try #require(try W.object(result)["udid"] as? String)
        try world.install(udid, apps: ["com.example.App"], running: ["com.example.App"])
        try world.backend.runSimctl(["ui", udid, "appearance", "dark"])
        return udid
    }

    @Test(arguments: resetCalls)
    func aReleaseKilledDuringResetLeavesItDirtyAndTheNextClaimResetsIt(_ step: String) throws {
        let world = try W()
        let udid = try claimedAndUsed(world)
        try world.backend.control(delay: [step: 1.5])
        let releasing = try world.start(["release", "--agent", "s1/main"])
        #expect(world.waitForDelay(step), "the release never reached \(step): \(releasing.stderrText)")
        releasing.kill()
        try world.backend.control()
        let record = try #require(try world.readState().simulators.first)
        #expect(record.dirty, "a release killed at \(step) looks clean")
        #expect(try world.readState().claims.isEmpty)
        waitForOrphans(world)

        let listappsBefore = world.calls("listapps", udid: udid).count
        let again = try world.run(["claim", "--agent", "s2/main"], extra: Self.shortGrace)
        #expect(again.status == 0, "\(again.stderrText)")
        #expect(try W.object(again)["udid"] as? String == udid)
        #expect(world.calls("listapps", udid: udid).count == listappsBefore + 1)
        let device = try world.device(udid)
        #expect((device["running"] as? [String])?.isEmpty == true)
        #expect(device["settings"] as? [String: String] == Self.defaults)
        #expect(try world.readState().simulators.first?.dirty == false)
        try world.expectSoundPool()
    }

    /// The rule for a killed reset's orphan: its last `simctl` call may still run, so its mark
    /// stays for the grace after that call began. Here the orphaned `terminate` waits 8 s before
    /// it acts, and the grace is set to 60 s: a claim made while that call still runs never gets
    /// the simulator it will touch. Once the call is over (and the grace shortened), the next
    /// claim takes the simulator and resets it.
    @Test func anOrphanedResetCallNeverLandsOnTheNextClaimant() throws {
        let world = try W()
        let udid = try claimedAndUsed(world)
        try world.backend.control(delay: ["terminate": 8])
        let releasing = try world.start(["release", "--agent", "s1/main"])
        #expect(world.waitForDelay("terminate"))
        let orphan = try #require(world.backend.log("delays.jsonl").last { $0["step"] as? String == "terminate" }?["pid"] as? Int)
        releasing.kill()
        try world.backend.control()
        let long = [Timing.overrideVariable: #"{"resetGrace": 60}"#]
        #expect(processIsAlive(Int32(orphan)), "the orphaned terminate ended before the next claim")
        let meanwhile = try world.run(["claim", "--name", "next", "--agent", "s2/main"], extra: long)
        #expect(meanwhile.status == 0, "\(meanwhile.stderrText)")
        #expect(try W.object(meanwhile)["udid"] as? String != udid)
        #expect(processIsAlive(Int32(orphan)), "the claim was not made while the orphan ran")
        // Still within the grace and the orphan's call: busy, not handed out.
        let busy = try world.run(["claim", "--name", "again", "--agent", "s2/main"], extra: long)
        #expect(try W.object(busy)["udid"] as? String != udid)
        waitForOrphans(world)
        let later = try world.run(["claim", "--name", "later", "--agent", "s2/main"], extra: Self.shortGrace)
        #expect(try W.object(later)["udid"] as? String == udid)
        #expect((try world.device(udid)["running"] as? [String])?.isEmpty == true)
        try world.expectSoundPool()
    }

    /// A dirty simulator whose reset fails stays dirty; the same `claim` moves on to another.
    @Test func aClaimWhoseResetFailsMovesOnToAnotherSimulator() throws {
        let world = try W()
        let udid = try world.slimSimulator("simflock base 1", booted: true)
        var record = W.record(udid: udid, name: "simflock base 1")
        record.dirty = true
        record.lastCheckout = world.checkout.path
        try world.writeState(State(simulators: [record]))
        let start = world.callCount
        try world.backend.control(fail: ["location": "error"])
        let result = try world.run(["claim"])
        #expect(result.status == 0, "\(result.stderrText)")
        #expect(try W.object(result)["udid"] as? String != udid)
        let failed = try #require(try world.readState().simulators.first { $0.udid == udid })
        #expect(failed.dirty && failed.busy == nil)
        #expect(world.events().contains { $0["event"] as? String == "reset" && $0["result"] as? String == "failed" })
        try world.backend.control()
        try world.expectSoundPool(.init(firstCall: start))
    }

    @Test(arguments: ["listapps", "terminate", "status_bar", "ui"])
    func aClaimKilledWhileResettingADirtySimulatorIsResetAgain(_ step: String) throws {
        let world = try W()
        let udid = try world.slimSimulator("simflock base 1", booted: true)
        try world.install(udid, apps: ["com.example.App"], running: ["com.example.App"])
        var record = W.record(udid: udid, name: "simflock base 1")
        record.dirty = true
        try world.writeState(State(simulators: [record]))
        let start = world.callCount
        try world.backend.control(delay: [step: 1.5])
        let claiming = try world.start(["claim", "--agent", "s1/main"])
        #expect(world.waitForDelay(step), "the claim never reached \(step): \(claiming.stderrText)")
        claiming.kill()
        try world.backend.control()
        #expect(try world.readState().simulators.first?.dirty == true)
        #expect(try world.readState().claims.isEmpty)
        waitForOrphans(world)
        let again = try world.run(["claim", "--agent", "s1/main"], extra: Self.shortGrace)
        #expect(again.status == 0, "\(again.stderrText)")
        #expect(try W.object(again)["udid"] as? String == udid)
        #expect(world.calls("listapps", udid: udid).count == 2)
        #expect(try world.readState().simulators.first?.dirty == false)
        #expect(try world.device(udid)["settings"] as? [String: String] == Self.defaults)
        try world.expectSoundPool(.init(firstCall: start))
    }

    // MARK: --erase

    /// A warm simulator this checkout used, with an app installed: the agent's own, to erase.
    func usedSimulator(_ world: W) throws -> String {
        let udid = try world.slimSimulator("simflock base 1", booted: true)
        try world.install(udid, apps: ["com.example.App"])
        var record = W.record(udid: udid, name: "simflock base 1")
        record.lastCheckout = world.checkout.path
        try world.writeState(State(simulators: [record]))
        return udid
    }

    @Test func eraseHappensOnceWhenTheClaimIsMade() throws {
        let world = try W()
        let udid = try usedSimulator(world)
        let start = world.callCount
        let first = try world.run(["claim", "--erase"])
        #expect(first.status == 0, "\(first.stderrText)")
        let object = try W.object(first)
        #expect(object["udid"] as? String == udid && object["resumed"] as? Bool == false)
        let steps = world.backend.log("calls.jsonl").dropFirst(start).compactMap { $0["step"] as? String }
            .filter { !$0.hasPrefix("list") }
        #expect(steps == ["shutdown", "erase", "boot", "bootstatus", "verify"])
        #expect((try world.device(udid)["userApps"] as? [String])?.isEmpty == true)
        #expect(try world.readState().claims.first?.erase == true)
        #expect(world.events().contains { $0["event"] as? String == "erase" })

        let again = try world.run(["claim", "--erase"])
        #expect(again.status == 0, "\(again.stderrText)")
        #expect(try W.object(again)["resumed"] as? Bool == true)
        #expect(world.calls("erase").count == 1)
        try world.expectSoundPool(.init(firstCall: start))
    }

    @Test func eraseOnAClaimMadeWithoutItIsUsageWithTheReleaseAsNext() throws {
        let world = try W()
        let made = try world.run(["claim", "--name", "ui"])
        #expect(made.status == 0)
        let release = try #require(try W.object(made)["release"] as? String)
        let result = try world.run(["claim", "--name", "ui", "--erase"])
        #expect(result.status == 64)
        #expect(result.stdout.isEmpty)
        let error = try #require(try JSONSerialization.jsonObject(with: result.stderr) as? [String: Any])
        #expect(error["error"] as? String == "usage" && error["action"] as? String == "fix_command")
        #expect(error["next"] as? String == release)
        #expect(release.hasPrefix("simflock release --claim c-"))
        #expect((error["message"] as? String)?.contains("simflock claim base --name ui --erase") == true)
        #expect(world.calls("erase").isEmpty)
        // The two commands the message gives work.
        #expect(try world.run(release.split(separator: " ").dropFirst().map(String.init)).status == 0)
        let erased = try world.run(["claim", "--name", "ui", "--erase"])
        #expect(erased.status == 0, "\(erased.stderrText)")
        #expect(world.calls("erase").count == 1)
        try world.expectSoundPool()
    }

    @Test func eraseOnANewSimulatorErasesNothing() throws {
        let world = try W()
        let result = try world.run(["claim", "--erase"])
        #expect(result.status == 0, "\(result.stderrText)")
        #expect(world.calls("erase").isEmpty && world.calls("shutdown").isEmpty)
        #expect(try world.readState().claims.first?.erase == true)
        try world.expectSoundPool()
    }

    /// Killed at the shutdown, the erase or the boot after it: no claim was written, and the same
    /// `claim --erase` again erases the simulator in full before it hands it out (every boot
    /// still ends with `verify`; the pool checker reads the call log).
    @Test(arguments: ["shutdown", "erase", "boot"])
    func aClaimKilledDuringEraseIsErasedAgain(_ step: String) throws {
        let world = try W()
        let udid = try usedSimulator(world)
        let start = world.callCount
        try world.backend.control(delay: [step: 1.5])
        let claiming = try world.start(["claim", "--erase"])
        #expect(world.waitForDelay(step), "the claim never reached \(step): \(claiming.stderrText)")
        claiming.kill()
        try world.backend.control()
        #expect(try world.readState().claims.isEmpty)
        waitForOrphans(world)
        let erasesBefore = world.calls("erase").count
        let again = try world.run(["claim", "--erase"], extra: Self.shortGrace)
        #expect(again.status == 0, "\(again.stderrText)")
        let object = try W.object(again)
        #expect(object["udid"] as? String == udid && object["resumed"] as? Bool == false)
        #expect(world.calls("erase").count == erasesBefore + 1)
        #expect((try world.device(udid)["userApps"] as? [String])?.isEmpty == true)
        #expect(try world.simulatorState(udid) == "Booted")
        try world.expectSoundPool(.init(firstCall: start))
    }
}
