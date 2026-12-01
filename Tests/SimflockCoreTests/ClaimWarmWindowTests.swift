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
}
