import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 1: a claim and the warm simulators its own reconcile finds past their window. The claim
/// matches first: a simulator it takes keeps running, and only the rest are shut down.
@Suite struct ClaimWarmWindowTests {
    typealias B = ClaimBench

    /// Idle for 50 minutes: no command ran since its release, so its window ended long ago.
    static let idle = Pool.now.addingTimeInterval(-3000)

    static func warmRecord(_ device: SimWorld.Device, lastUsed: Date = idle) -> SimulatorRecord {
        var record = B.record(device, lastUsed: lastUsed)
        record.warmSince = idle
        return record
    }

    static func shutdownEvents(_ bench: B, _ udid: String) -> [[String: Any]] {
        bench.events().filter { $0["event"] as? String == "shutdown" && $0["udid"] as? String == udid }
    }

    @Test func aWarmSimulatorPastItsWindowIsHandedOutInsteadOfShutDown() throws {
        let warm = B.device(1, .booted)
        let cold = B.device(2, .shutdown)
        let bench = B([warm, cold])
        try bench.write(State(simulators: [
            Self.warmRecord(warm), B.record(cold, lastUsed: Pool.now.addingTimeInterval(-6000)),
        ]))
        let result = try bench.claim()
        #expect(result.udid == warm.udid && !result.resumed)
        // Neither a shutdown of the warm one nor a boot of the cold one.
        #expect(bench.sims.steps.isEmpty)
        #expect(bench.sims.device(warm.udid)?.state == .booted && bench.sims.device(cold.udid)?.state == .shutdown)
        let record = try #require(try bench.state().simulators.first { $0.udid == warm.udid })
        #expect(record.busy == nil && record.warmSince == nil)
        #expect(Self.shutdownEvents(bench, warm.udid).isEmpty)
    }

    @Test func theWarmSimulatorsTheClaimDoesNotTakeAreStillShutDown() throws {
        let taken = B.device(1, .booted)
        let other = B.device(2, .booted)
        let bench = B([taken, other])
        try bench.write(State(simulators: [
            Self.warmRecord(taken), Self.warmRecord(other, lastUsed: Pool.now.addingTimeInterval(-4000)),
        ]))
        let result = try bench.claim()
        #expect(result.udid == taken.udid)
        #expect(bench.sims.steps == ["simctl shutdown"])
        #expect(bench.sims.device(taken.udid)?.state == .booted && bench.sims.device(other.udid)?.state == .shutdown)
        #expect(Self.shutdownEvents(bench, taken.udid).isEmpty)
        let shutdowns = Self.shutdownEvents(bench, other.udid)
        #expect(shutdowns.first?["reason"] as? String == "warm_window" && shutdowns.first?["result"] as? String == "started")
        #expect(shutdowns.count == 2)
        let state = try bench.state()
        #expect(state.simulators.allSatisfy { $0.busy == nil })
        #expect(state.claims.map(\.udid) == [taken.udid])
    }

    @Test func aDedicatedSimulatorPastItsWindowIsHandedOutInsteadOfShutDown() throws {
        let device = SimWorld.Device(udid: Pool.udid(1), name: "simflock checkout account", state: .booted, services: .slim)
        let bench = B([device])
        try bench.write(State(simulators: [SimulatorRecord(
            udid: device.udid, name: device.name, set: "account", deviceType: device.deviceType, runtime: device.runtime,
            dedicatedProject: "checkout", lastUsed: Self.idle, slimmed: true, warmSince: Self.idle
        )]))
        let result = try bench.claim(ClaimArguments(set: "account"))
        #expect(result.udid == device.udid && !result.resumed)
        #expect(bench.sims.steps.isEmpty)
        #expect(bench.sims.device(device.udid)?.state == .booted)
        #expect(Self.shutdownEvents(bench, device.udid).isEmpty)
    }

    // MARK: The budget, with warm simulators this claim's own reconcile shuts down

    static func config(_ bench: B, budgetGB: Double) throws {
        try Data(#"{"memoryBudgetGB": \#(budgetGB)}"#.utf8).write(to: URL(filePath: bench.scratch.path("config.json")))
    }

    /// Field case (2026-12-02 17:18): a warm hand-out beside three simulators past their window
    /// reported 15.2 GB of a 12 GB budget, though those three were shut down right after.
    @Test func aWarmHandOutDoesNotCountTheSimulatorsItsReconcileShutsDown() throws {
        let devices = (1...4).map { B.device($0, .booted) }
        let bench = B(devices)
        try Self.config(bench, budgetGB: 12)
        try bench.write(State(simulators: devices.enumerated().map { offset, device in
            Self.warmRecord(device, lastUsed: Pool.now.addingTimeInterval(-3000 - Double(offset) * 60))
        }))
        let result = try bench.claim()
        #expect(result.udid == devices[0].udid)
        #expect(result.overBudget == nil)
        let claim = try #require(bench.events().last { $0["event"] as? String == "claim" })
        #expect(claim["overBudget"] as? Bool == false)
        #expect(devices.dropFirst().allSatisfy { bench.sims.device($0.udid)?.state == .shutdown })
    }

    /// A boot counts the simulators its reconcile shuts down as gone, so it shuts no warm one
    /// still inside its window for room, even one used less recently.
    @Test func aBootShutsDownNoFreshWarmSimulatorForRoomTheReconcileAlreadyFrees() throws {
        let cold = B.device(1, .shutdown)
        let stale = SimWorld.Device(udid: Pool.udid(2), name: "simflock intelligence 2", state: .booted, services: .slim)
        let fresh = SimWorld.Device(udid: Pool.udid(3), name: "simflock intelligence 3", state: .booted, services: .slim)
        let bench = B([cold, stale, fresh])
        try Self.config(bench, budgetGB: 9.5)
        func record(_ device: SimWorld.Device, lastUsed: Double, warmSince: Double) -> SimulatorRecord {
            SimulatorRecord(
                udid: device.udid, name: device.name, set: "intelligence", deviceType: device.deviceType,
                runtime: device.runtime, lastUsed: Pool.now.addingTimeInterval(lastUsed), slimmed: true,
                warmSince: Pool.now.addingTimeInterval(warmSince)
            )
        }
        try bench.write(State(simulators: [
            B.record(cold, lastUsed: Pool.now.addingTimeInterval(-6000)),
            record(stale, lastUsed: -3600, warmSince: -3000),
            record(fresh, lastUsed: -10800, warmSince: -300),
        ]))
        let result = try bench.claim()
        #expect(result.udid == cold.udid && result.overBudget == nil)
        #expect(bench.sims.device(stale.udid)?.state == .shutdown)
        #expect(bench.sims.device(fresh.udid)?.state == .booted)
        let budgetShutdowns = bench.events().filter { $0["event"] as? String == "shutdown" && $0["reason"] as? String == "budget" }
        #expect(budgetShutdowns.isEmpty)
    }
}
