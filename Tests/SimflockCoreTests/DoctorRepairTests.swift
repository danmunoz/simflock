import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 1: what `doctor --fix` and `doctor --adopt` find and change in the pool: simulators on a
/// runtime that is gone, strays named like a dedicated simulator, and a skill link whose
/// destination is gone.
@Suite struct DoctorRepairTests {
    typealias B = ClaimBench

    static func thrown(_ body: () throws -> Void) -> SimflockError? {
        DedicatedTests.thrown(body)
    }

    // MARK: Dedicated names

    @Test func aDedicatedNameIsProjectAndSet() {
        let parsed = DoctorRepair.parseDedicatedName("simflock app account")
        #expect(parsed?.project == "app" && parsed?.set == .account)
        let spaced = DoctorRepair.parseDedicatedName("simflock my app account")
        #expect(spaced?.project == "my app" && spaced?.set == .account)
    }

    @Test(arguments: ["simflock base 3", "simflock account", "simflock app base", "other app account", "", "simflock  account"])
    func anythingElseIsNotADedicatedName(_ name: String) {
        #expect(DoctorRepair.parseDedicatedName(name) == nil)
    }

    // MARK: Strays

    @Test func aListedUnrecordedDedicatedNameIsAStrayAndAProblemWithTheAdoptCommand() throws {
        let bench = B([Doc.stray(1)])
        let report = try Doc.run(bench)
        #expect(report.strays.map(\.name) == [Doc.strayName])
        #expect(report.strays.first?.udid == Pool.udid(1) && report.strays.first?.project == "app")
        let problem = try #require(report.problems.first { $0.check == "stray" })
        #expect(problem.fix == "simflock doctor --adopt 'simflock app account'")
        #expect(problem.error == nil && !report.isOK)
        let pool = try #require(try Doc.object(report)["pool"] as? [String: Any])
        let strays = try #require(pool["strays"] as? [[String: Any]])
        #expect(strays.first?["adopt"] as? String == problem.fix && strays.first?["state"] as? String == "Shutdown")
    }

    @Test func noStrayWhenTheProjectAndSetHaveARecord() throws {
        let recorded = SimWorld.Device(udid: Pool.udid(1), name: Doc.strayName, state: .shutdown, services: .slim)
        let bench = B([recorded, Doc.stray(2)])
        try bench.write(State(simulators: [DedicatedTests.record(recorded, project: "app")]))
        let report = try Doc.run(bench)
        #expect(report.strays.isEmpty)
        #expect(report.problems.filter { $0.check == "stray" }.isEmpty)
    }

    @Test func noStrayWhenANameOnlyRecordHoldsTheName() throws {
        let bench = B([Doc.stray(1)])
        var reservation = Pool.record(7, set: "account", udid: .some(nil), busy: Pool.busy(.create, owner: Pool.agent))
        reservation.name = Doc.strayName
        try bench.write(State(simulators: [reservation]))
        let report = try Doc.run(bench)
        #expect(report.strays.isEmpty, "\(report.strays)")
    }

    // MARK: Adopt

    @Test func adoptRecordsTheStrayAsTheProjectsDedicatedSimulator() throws {
        let bench = B([Doc.stray(1)])
        let report = try Doc.run(bench, DoctorCommand.Request(adopt: Doc.strayName))
        let state = try bench.state()
        let record = try #require(state.simulators.first)
        #expect(state.simulators.count == 1)
        #expect(record.udid == Pool.udid(1) && record.name == Doc.strayName)
        #expect(record.dedicatedProject == "app" && record.set == "account")
        #expect(record.deviceType == Pool.deviceType && record.runtime == Pool.runtime)
        #expect(record.dirty && !record.slimmed && record.warmSince == nil)
        let event = try #require(bench.events().last { $0["event"] as? String == "create" })
        #expect(event["reason"] as? String == "adopt" && event["udid"] as? String == Pool.udid(1))
        #expect(event["project"] as? String == "app" && event["set"] as? String == "account")
        #expect(report.fixed?.count == 1)
        #expect(report.fixed?.first?.fix == "adopt" && report.fixed?.first?.result == "adopted")
        #expect(report.fixed?.first?.subject == "\(Doc.strayName) (\(Pool.udid(1)))")
        #expect(report.problems.filter { $0.check == "stray" }.isEmpty && report.strays.isEmpty)
        #expect(bench.sims.steps.filter { $0 != "simctl" }.isEmpty)
    }

    @Test func aRunningStrayIsRecordedWarm() throws {
        let bench = B([Doc.stray(1, state: .booted)])
        _ = try Doc.run(bench, DoctorCommand.Request(adopt: Doc.strayName))
        let record = try #require(bench.state().simulators.first)
        #expect(record.warmSince == Pool.now)
    }

    @Test func adoptTwiceIsRefusedAsAlreadyRecorded() throws {
        let bench = B([Doc.stray(1)])
        _ = try Doc.run(bench, DoctorCommand.Request(adopt: Doc.strayName))
        let again = Self.thrown { _ = try Doc.run(bench, DoctorCommand.Request(adopt: Doc.strayName)) }
        #expect(again?.id == .usage && again?.message.contains("already has a record") == true)
    }

    @Test func eachRefusalIsUsageAndChangesNothing() throws {
        // Not a dedicated name.
        let pool = B([ClaimBench.device(1, .shutdown)])
        let notDedicated = Self.thrown { _ = try Doc.run(pool, DoctorCommand.Request(adopt: "simflock base 1")) }
        #expect(notDedicated?.id == .usage && notDedicated?.message.contains("not a dedicated simulator's name") == true)

        // No such simulator.
        let none = B()
        let missing = Self.thrown { _ = try Doc.run(none, DoctorCommand.Request(adopt: Doc.strayName)) }
        #expect(missing?.id == .usage && missing?.message.contains("no simulator with exactly this name") == true)

        // Two with the name.
        let two = B([Doc.stray(1), Doc.stray(2)])
        let both = Self.thrown { _ = try Doc.run(two, DoctorCommand.Request(adopt: Doc.strayName)) }
        #expect(both?.id == .usage && both?.message.contains("2 simulators have this name") == true)

        // The project and set already have a record.
        let recorded = SimWorld.Device(udid: Pool.udid(1), name: Doc.strayName, state: .shutdown, services: .slim)
        let known = B([recorded, Doc.stray(2)])
        try known.write(State(simulators: [DedicatedTests.record(recorded, project: "app")]))
        let twice = Self.thrown { _ = try Doc.run(known, DoctorCommand.Request(adopt: Doc.strayName)) }
        #expect(twice?.id == .usage && twice?.next == "simflock doctor")

        for bench in [pool, none, two, known] {
            #expect(!bench.events().contains { $0["event"] as? String == "create" })
        }
        #expect(try two.state().simulators.isEmpty && known.state().simulators.count == 1)
    }

    // MARK: Runtime missing

    @Test func aPoolSimulatorOnAMissingRuntimeIsAProblemWithTheFixCommand() throws {
        let (device, record) = Doc.poolSimulator(1)
        let bench = B([device])
        try bench.write(State(simulators: [record]))
        let report = try Doc.run(bench)
        let row = try #require(report.runtimeMissing.first)
        #expect(report.runtimeMissing.count == 1 && row.udid == Pool.udid(1) && row.held == nil)
        #expect(row.runtimeMissing && !row.deviceTypeMissing && row.runtime == "iOS-26-0")
        let problem = try #require(report.problems.first { $0.check == "runtime_missing" })
        #expect(problem.fix == "simflock doctor --fix" && !report.isOK)
        let pool = try #require(try Doc.object(report)["pool"] as? [String: Any])
        #expect((pool["runtimeMissing"] as? [[String: Any]])?.count == 1)
    }

    @Test func aClaimedOneIsHeldAndHasNoFix() throws {
        let (device, record) = Doc.poolSimulator(1)
        let bench = B([device])
        try bench.write(State(simulators: [record], claims: [Pool.claim(1)]))
        let report = try Doc.run(bench, DoctorCommand.Request(fix: true))
        let row = try #require(report.runtimeMissing.first)
        #expect(row.held?.hasPrefix("claimed by ") == true)
        let problem = try #require(report.problems.first { $0.check == "runtime_missing" })
        #expect(problem.fix == nil)
        #expect(report.fixed == [])
        #expect(bench.sims.calls("simctl delete").isEmpty)
        #expect(try bench.state().simulators.count == 1)
    }

    @Test func aDedicatedOneIsNotRuntimeMissingAndIsNeverDeleted() throws {
        let device = DedicatedTests.device(1, .shutdown, runtime: Doc.gone)
        let bench = B([device])
        try bench.write(State(simulators: [DedicatedTests.record(device)]))
        let report = try Doc.run(bench, DoctorCommand.Request(fix: true))
        #expect(report.runtimeMissing.isEmpty)
        let problem = try #require(report.problems.first { $0.check == "dedicated_runtime" })
        #expect(problem.error?.id == .dedicatedRuntimeMissing && problem.fix == nil)
        #expect(report.problems.filter { $0.check == "runtime_missing" }.isEmpty)
        #expect(report.fixed == [])
        #expect(bench.sims.calls("simctl delete").isEmpty && bench.sims.calls("simctl shutdown").isEmpty)
        #expect(try bench.state().simulators.map(\.udid) == [device.udid])
        #expect(!bench.events().contains { $0["event"] as? String == "delete" })
    }

    @Test func fixDeletesTheUnheldOneAndASecondFixHasNothingToRepair() throws {
        let (gone, goneRecord) = Doc.poolSimulator(1)
        let (held, heldRecord) = Doc.poolSimulator(2)
        let bench = B([gone, held])
        try bench.write(State(simulators: [goneRecord, heldRecord], claims: [Pool.claim(2)]))
        let first = try Doc.run(bench, DoctorCommand.Request(fix: true))
        #expect(first.fixed?.count == 1)
        #expect(first.fixed?.first?.fix == "delete" && first.fixed?.first?.result == "deleted")
        #expect(first.fixed?.first?.subject == "\(goneRecord.name) (\(Pool.udid(1)))")
        #expect(bench.sims.device(Pool.udid(1)) == nil && bench.sims.device(Pool.udid(2)) != nil)
        #expect(try bench.state().simulators.map(\.udid) == [Pool.udid(2)])
        let event = try #require(bench.events().last { $0["event"] as? String == "delete" })
        #expect(event["reason"] as? String == "runtime_missing" && event["result"] as? String == "deleted")
        #expect(event["udid"] as? String == Pool.udid(1))
        #expect(first.runtimeMissing.map(\.udid) == [Pool.udid(2)])

        let deletes = bench.sims.calls("simctl delete").count
        let eventCount = bench.events().count
        let second = try Doc.run(bench, DoctorCommand.Request(fix: true))
        #expect(second.fixed == [])
        #expect(bench.sims.calls("simctl delete").count == deletes && deletes == 1)
        #expect(bench.events().count == eventCount)
    }

    @Test func aRunningOneIsShutDownBeforeItIsDeleted() throws {
        let (device, record) = Doc.poolSimulator(1, state: .booted)
        let bench = B([device])
        try bench.write(State(simulators: [record]))
        let report = try Doc.run(bench, DoctorCommand.Request(fix: true))
        #expect(report.fixed?.first?.result == "deleted")
        // A bare `simctl` is the `xcode-select -p` call, which the fake backend answers as an unknown call.
        #expect(bench.sims.steps.filter { $0 != "simctl" } == ["simctl shutdown", "simctl delete"])
        #expect(try bench.state().simulators.isEmpty)
    }

    @Test func aFailedDeleteLeavesTheRecordEvictingAndSaysFailed() throws {
        let (device, record) = Doc.poolSimulator(1)
        let bench = B([device])
        try bench.write(State(simulators: [record]))
        bench.sims.failing.withLock { _ = $0.insert("simctl delete") }
        let report = try Doc.run(bench, DoctorCommand.Request(fix: true))
        #expect(report.fixed?.first?.result == "failed" && report.fixed?.first?.message?.isEmpty == false)
        let kept = try #require(bench.state().simulators.first)
        #expect(kept.udid == Pool.udid(1) && kept.evicting == true && kept.busy == nil)
        let event = try #require(bench.events().last { $0["event"] as? String == "delete" })
        #expect(event["result"] as? String == "failed" && event["reason"] as? String == "runtime_missing")
        #expect(bench.sims.device(Pool.udid(1)) != nil)
    }
}
