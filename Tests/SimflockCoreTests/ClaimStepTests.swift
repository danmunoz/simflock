import Foundation
import SimflockCore
import SimflockTestSupport
import Synchronization
import Testing

/// Tier 1: what each slow step of a claim records, and when: the step and `prepare` flag of the
/// mark, `slimmed` around a `simslim on`, booting simulators, failed boots, the `preparing`
/// message for an orphan.
@Suite struct ClaimStepTests {
    typealias B = ClaimBench

    final class Seen: Sendable {
        let calls = Mutex<[(String, SimulatorRecord?)]>([])
        var all: [(String, SimulatorRecord?)] { calls.withLock { $0 } }
        func append(_ entry: (String, SimulatorRecord?)) { calls.withLock { $0.append(entry) } }
    }

    /// The calls with the claim's own mark at the time each ran.
    func marks(_ bench: B) -> Seen {
        let seen = Seen()
        let store = bench.store
        bench.sims.before.withLock {
            $0 = { call, _ in
                guard !call.hasPrefix("simctl list") else { return }
                let record = (try? store.withLock { $0 })?.simulators.first { $0.busy?.owner == ProcessRef(Pool.me) }
                seen.append((call, record))
            }
        }
        return seen
    }

    @Test func aBootingSlimmedSimulatorIsBootedAndVerifiedNotHandedOutWarm() throws {
        let device = B.device(1, .booting)
        let bench = B([device])
        try bench.write(State(simulators: [B.record(device)]))
        let result = try bench.claim()
        #expect(result.udid == device.udid && !result.resumed)
        #expect(bench.sims.steps == ["simctl boot", "simctl bootstatus", "simslim verify"])
        #expect(bench.events().contains { $0["event"] as? String == "boot" && $0["result"] as? String == "already_booted" })
    }

    @Test func aResumedClaimOnABootingSimulatorIsVerified() throws {
        let device = B.device(1, .booting)
        let bench = B([device])
        let claim = ClaimRecord(id: "c-00000042", key: bench.key(), udid: device.udid, owner: nil, leaseEnd: Pool.now.addingTimeInterval(60))
        try bench.write(State(simulators: [B.record(device)], claims: [claim]))
        let result = try bench.claim()
        #expect(result.resumed)
        #expect(bench.sims.steps == ["simctl boot", "simctl bootstatus", "simslim verify"])
    }

    @Test func aNewSimulatorKeepsStepCreateUntilSimslimOnAndHoldsItsSlotThroughVerify() throws {
        let bench = B()
        let seen = marks(bench)
        _ = try bench.claim()
        let calls = seen.all
        // No listing between `create` and `on`: the planner's state is enough.
        #expect(bench.sims.log.withLock { $0 }.filter { !$0.hasPrefix("simctl list devicetypes") && !$0.hasPrefix("simctl list runtimes") }
            .map { $0.split(separator: " ").prefix(2).joined(separator: " ") }
            .drop { $0 != "simctl create" }.prefix(2) == ["simctl create", "simslim on"])
        let byCall = Dictionary(calls.map { ($0.0, $0.1) }, uniquingKeysWith: { first, _ in first })
        #expect(byCall["simctl create"]??.busy?.step == .create)
        #expect(byCall["simslim on"]??.busy?.step == .slim)
        #expect(byCall["simslim on"]??.udid != nil)
        #expect(byCall["simslim verify"]??.busy?.step == .verify)
        #expect(byCall["simslim verify"]??.busy?.prepare == true)
    }

    @Test func aBootIsNotAPrepare() throws {
        let device = B.device(1, .shutdown)
        let bench = B([device])
        try bench.write(State(simulators: [B.record(device)]))
        let seen = marks(bench)
        _ = try bench.claim()
        let calls = seen.all
        #expect(calls.allSatisfy { $0.1?.busy?.prepare == false })
        #expect(bench.events().last?["path"] as? String == "boot")
        #expect(bench.events().last?["preparesAtOnce"] == nil)
    }

    @Test func aReSlimOnDriftClearsSlimmedWhileSimslimOnRuns() throws {
        let device = B.device(1, .shutdown)
        let bench = B([device])
        try bench.write(State(simulators: [B.record(device)]))
        bench.sims.driftOnVerify.withLock { $0 = 1 }
        let seen = marks(bench)
        _ = try bench.claim()
        let during = seen.all.first { $0.0 == "simslim on" }?.1
        #expect(during?.slimmed == false && during?.busy?.step == .slim && during?.busy?.prepare == true)
        let verifies = seen.all.filter { $0.0 == "simslim verify" }.map { $0.1?.busy?.prepare }
        #expect(verifies == [false, true])
        #expect(try bench.state().simulators.first?.slimmed == true)
        #expect(bench.events().last?["path"] as? String == "slim")
    }

    @Test func aVerifyOnlyContinuationReadsAsVerify() throws {
        let device = B.device(1, .booted, services: .slim)
        let bench = B([device])
        try bench.write(State(simulators: [B.record(device, slimmed: false)]))
        _ = try bench.claim()
        #expect(bench.events().last?["path"] as? String == "verify")
    }

    @Test func aFailedBootIsPrepareFailed() throws {
        let device = B.device(1, .shutdown)
        let bench = B([device])
        try bench.write(State(simulators: [B.record(device)]))
        bench.sims.failing.withLock { $0 = ["simctl boot"] }
        #expect(throws: Thrown(.prepareFailed)) { try catchID { try bench.claim() } }
        #expect(try bench.state().simulators.first?.busy == nil)
        bench.sims.failing.withLock { $0 = ["simctl bootstatus"] }
        #expect(throws: Thrown(.prepareFailed)) { try catchID { try bench.claim() } }
    }

    @Test func preparingNamesAnOrphanWhenTheMarksOwnerIsGone() throws {
        let bench = B()
        var record = SimulatorRecord(name: "simflock base 1", set: "base", deviceType: Pool.deviceType, runtime: Pool.runtime)
        // A dead claim's create, 1 s ago: its orphan may still run for the create grace.
        record.busy = BusyMark(owner: ProcessRef(pid: 7777, startMicroseconds: 1), claimKey: bench.key(), step: .create, prepare: true, started: Pool.now)
        try bench.write(State(simulators: [record]))
        var timing = Timing()
        timing.claimWait = 3
        timing.createGrace = 60
        var dependencies = bench.dependencies
        dependencies.timing = timing
        do {
            _ = try ClaimCommand.run(dependencies, arguments: ClaimArguments(), commandLine: "simflock claim")
            Issue.record("expected preparing")
        } catch let error as SimflockError {
            #expect(error.id == .preparing)
            #expect(error.message.contains("a killed simflock's `simctl create` may still be running"))
        }
        #expect(bench.clock.slept.withLock { $0 }.count == 3)
    }

    /// `simslim on` stopped by a signal from outside (not by simflock) fails the claim
    /// with `preparing` and the same command as `next`; that command continues the prepare on
    /// the same simulator, with no second create.
    @Test func simslimOnEndedBySignalIsPreparingAndTheSameClaimContinues() throws {
        let bench = B()
        bench.sims.killed.withLock { $0 = ["simslim on"] }
        #expect {
            try bench.claim()
        } throws: { error in
            guard let error = error as? SimflockError else { return false }
            return error.id == .preparing && error.next == "simflock claim" && error.message.contains("stopped by signal")
        }
        let udid = try #require(try bench.state().simulators.first?.udid)
        #expect(try bench.state().simulators.first?.slimmed == false)
        #expect(try bench.state().simulators.first?.busy == nil)

        bench.sims.killed.withLock { $0 = [] }
        let result = try bench.claim()
        #expect(result.udid == udid && result.resumed == false)
        #expect(bench.sims.calls("simctl create").count == 1)
        #expect(bench.sims.calls("simslim on").count == 2)
        #expect(try bench.state().simulators.first?.slimmed == true)
    }
}
