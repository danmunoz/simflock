import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 1: what `status` reports, and the memory it counts against the budget.
@Suite struct StatusTests {
    typealias P = Pool

    @Test func budgetCountsRunningSimulatorsAtTheirCosts() {
        let state = State(simulators: [P.record(1), P.record(2, set: "widgets"), P.record(3, set: "intelligence")])
        let listings = P.listings(
            [
                P.listed(1, .booted), P.listed(2, .booting, set: "widgets"),
                P.listed(3, .shutdown, set: "intelligence"),  // shut down: free
                ListedSimulator(udid: "OWN-1", name: "iPhone 18 Pro", state: .booted, deviceType: P.deviceType, runtime: P.runtime),
                ListedSimulator(udid: "OWN-2", name: "iPad", state: .shutdown, deviceType: P.deviceType, runtime: P.runtime),
            ],
            testing: [
                ListedSimulator(udid: "CL-1", name: "Clone 1 of simflock base 1", state: .booting, deviceType: "", runtime: ""),
                ListedSimulator(udid: "CL-2", name: "Clone 2 of simflock base 1", state: .shuttingDown, deviceType: "", runtime: ""),
                ListedSimulator(udid: "CL-3", name: "Clone 3 of simflock base 1", state: .shutdown, deviceType: "", runtime: ""),
            ]
        )
        let use = Budget.use(state: state, listings: listings, budgetGB: 16)
        #expect(use.poolGB == 3.8 + 8.5)
        #expect(use.otherGB == 10)
        #expect(use.testingClonesGB == 20)
        #expect(abs(use.usedGB - 42.3) < 0.0001)
        #expect(use.others.map(\.udid) == ["OWN-1", "CL-1", "CL-2"])
        #expect(use.others.map(\.set) == [.default, .testing, .testing])
    }

    /// `auto` is half of the injected RAM; a number in the config wins.
    @Test func budgetComesFromConfigAndPhysicalMemory() throws {
        let scratch = ScratchFolder()
        let simctl = CommandSkeletonTests.FakeSimctl([])
        let deps = dependencies(scratch, simctl, memory: 24)
        #expect(try StatusCommand.run(deps, commandLine: "simflock status").memory.budgetGB == 12)
        scratch.write("config.json", #"{"memoryBudgetGB": 7, "maxSimulators": 3}"#)
        let report = try StatusCommand.run(deps, commandLine: "simflock status")
        #expect(report.memory.budgetGB == 7)
        #expect(report.maxSimulators == 3)
    }

    func dependencies(
        _ scratch: ScratchFolder, _ simctl: CommandSkeletonTests.FakeSimctl, memory: UInt64 = 32, table: FakeProcessTable = Pool.table(Pool.agent),
        pressure: MemoryPressure? = nil
    ) -> Dependencies {
        let environment = FakeEnvironment(variables: [
            "SIMFLOCK_HOME": scratch.path("home"), "SIMFLOCK_CONFIG": scratch.path("config.json"),
        ])
        return Dependencies(
            environment: environment, processTable: table, runner: FakeProcessRunner { try simctl.handle($0) },
            clock: FakeClock(now: Pool.now), physicalMemoryBytes: memory * 1_073_741_824,
            freeDiskBytes: { 123 * 1_073_741_824 }, memoryPressure: { pressure }
        )
    }

    @Test func overTheBudgetTheMemoryLineSaysByHowMuchWithTheCeilingAndPressure() throws {
        let scratch = ScratchFolder()
        let simctl = CommandSkeletonTests.FakeSimctl((1...3).map { P.listed($0, .booted) })
        let deps = dependencies(scratch, simctl, memory: 16, pressure: .warn)
        try deps.stateStore.withLock { $0 = State(simulators: (1...3).map { P.record($0) }) }
        let report = try StatusCommand.run(deps, commandLine: "simflock status")
        #expect(report.overBudget && report.ceilingGB == 12)
        #expect(report.json.compact.contains(#""budgetGB":8.0,"ceilingGB":12.0,"overBudget":true,"pressure":"warn","usedGB":11.4"#))
        let text = report.table(home: "/Users/tester", width: 78)
        #expect(text.contains(" Memory   11.4 of 8.0 GB budget · ! over budget by 3.4 · ceiling 12.0\n          pressure warn\n          pool 11.4 · "))
    }

    @Test func reportsSimulatorsClaimsMemoryDiskPoolAndOlderRuntimes() throws {
        let scratch = ScratchFolder()
        let simctl = CommandSkeletonTests.FakeSimctl(
            [
                P.listed(1, .booted), P.listed(2, .booted), P.listed(3, .shutdown), P.listed(4, .booted, set: "account"),
                ListedSimulator(udid: "OWN-1", name: "iPhone 18 Pro", state: .booted, deviceType: P.deviceType, runtime: P.runtime),
            ]
        )
        let deps = dependencies(scratch, simctl)
        var dedicated = P.record(4, set: "account", dedicated: "app")
        dedicated.runtime = "com.apple.CoreSimulator.SimRuntime.iOS-26-0"  // no longer installed
        let state = State(
            simulators: [P.record(1, lastReleased: P.now), P.record(2, warmSince: P.now.addingTimeInterval(-150)), P.record(3), dedicated],
            claims: [P.claim(1, leaseEnd: P.now.addingTimeInterval(112 * 60 + 30))]
        )
        try deps.stateStore.withLock { $0 = state }

        let report = try StatusCommand.run(deps, commandLine: "simflock status")
        #expect(report.simulators.map(\.state) == ["claimed", "warm", "shutdown", "warm"])
        #expect(report.simulators.map(\.warmMinutesLeft) == [nil, 7, nil, 10])
        #expect(report.simulators[0].device == "iPhone 18 Pro")
        #expect(report.simulators[0].runtime == "27.2")
        #expect(report.claims.map(\.leaseMinutes) == [112])
        #expect(report.claims[0].ownerState == "alive")
        #expect(report.memory.poolGB == 3.8 * 2 + 4.0)
        #expect(report.memory.otherGB == 10)
        #expect(report.memory.budgetGB == 16)
        #expect(report.poolSize == 3 && report.dedicatedCount == 1 && report.maxSimulators == 8)
        #expect(report.freeDiskGB == 123)
        #expect(abs(report.poolDiskGB - 4 * 500_000_000 / 1_073_741_824) < 0.0001)
        #expect(report.olderRuntime.map(\.name) == ["simflock account 4"])
        #expect(report.olderRuntime.first?.runtimeMissing == true)

        let line = report.json.compact
        #expect(!line.contains("\n"))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        #expect(Set(object.keys) == ["simulators", "claims", "memory", "disk", "pool", "olderRuntime"])
        #expect(line.hasPrefix(#"{"simulators":[{"udid":"00000000-0000-4000-8000-000000000001","name":"simflock base 1","set":"base","state":"claimed","simctlState":"Booted","device":"iPhone 18 Pro","runtime":"27.2""#))
        #expect(line.contains(#""claims":[{"id":"c-00000001","udid":"00000000-0000-4000-8000-000000000001","simulator":"simflock base 1","set":"base","checkout":"/Users/tester/Repos/app","identity":"s1/main","name":null,"device":null,"runtime":null,"owner":{"pid":4242,"state":"alive"},"leaseMinutes":112}]"#))
        #expect(line.contains(#""memory":{"budgetGB":16.0,"ceilingGB":24.0,"overBudget":true,"pressure":null,"usedGB":21.6,"poolGB":11.6,"testingClonesGB":0.0,"otherGB":10.0,"pendingGB":0.0,"others":[{"udid":"OWN-1","name":"iPhone 18 Pro","set":"default","state":"Booted","costGB":10.0}]}"#))
        #expect(line.contains(#""pool":{"size":3,"maxSimulators":8,"dedicated":1,"preparing":0,"prepareLimit":2}"#))

        let table = report.table(home: "/Users/tester", width: 78)
        #expect(table.contains("SIMULATOR"))
        #expect(table.split(separator: "\n").contains { $0.hasPrefix("simflock base 2 ") && $0.contains(" warm ") })
        #expect(table.contains("its runtime iOS-26-0 is not installed"))
        #expect(table.contains("shuts down in 7 min"))
        #expect(table.contains("c-00000001"))
        #expect(table.contains(" Memory   21.6 of 16.0 GB budget"))
        #expect(table.contains(" Pool     3 of 8 simulators · 1 dedicated · 0 of 2 prepares running"))
        #expect(table.contains("Dedicated on an older runtime\n   simflock account 4 (app): its runtime iOS-26-0 is not installed"))
        #expect(!table.split(separator: "\n").contains { $0.hasSuffix(" ") })
    }

    @Test func aSimulatorRowListsTheAppsItsLastResetFound() throws {
        let scratch = ScratchFolder()
        let deps = dependencies(scratch, CommandSkeletonTests.FakeSimctl([P.listed(1, .booted), P.listed(2, .booted)]))
        var withApps = P.record(1)
        withApps.apps = ["com.example.a", "com.example.b"]
        try deps.stateStore.withLock { $0 = State(simulators: [withApps, P.record(2)]) }
        let report = try StatusCommand.run(deps, commandLine: "simflock status")
        #expect(report.simulators.map(\.apps) == [["com.example.a", "com.example.b"], []])
        let object = try #require(try JSONSerialization.jsonObject(with: Data(report.json.compact.utf8)) as? [String: Any])
        let rows = try #require(object["simulators"] as? [[String: Any]])
        #expect(rows.map { $0["apps"] as? [String] } == [["com.example.a", "com.example.b"], []])
        #expect(report.json.compact.contains(#""lastCheckout":null,"apps":["com.example.a","com.example.b"],"claim":null"#))
    }

    /// A claim's device and runtime print as display values, like the simulator rows.
    @Test func claimDeviceAndRuntimePrintAsDisplayValues() throws {
        let scratch = ScratchFolder()
        let deps = dependencies(scratch, CommandSkeletonTests.FakeSimctl([P.listed(1, .booted)]))
        var claim = P.claim(1)
        claim.key.deviceType = P.deviceType
        claim.key.runtime = P.runtime
        try deps.stateStore.withLock { $0 = State(simulators: [P.record(1)], claims: [claim]) }
        let report = try StatusCommand.run(deps, commandLine: "simflock status")
        #expect(report.claims.first?.device == "iPhone 18 Pro")
        #expect(report.claims.first?.runtime == "27.2")
        #expect(report.json.compact.contains(#""name":null,"device":"iPhone 18 Pro","runtime":"27.2","owner""#))
    }

    /// Prepares in flight against the limit, and the memory claims in progress will take.
    @Test func reportsPreparesInFlightAndPendingMemory() throws {
        let scratch = ScratchFolder()
        let deps = dependencies(scratch, CommandSkeletonTests.FakeSimctl([P.listed(1, .booted), P.listed(2, .shutdown)]))
        let key = ClaimKey(checkout: "/Users/tester/Repos/app", set: "base")
        let creating = P.record(3, udid: .some(nil), busy: BusyMark(owner: ProcessRef(P.agent), claimKey: key, step: .create, prepare: true, started: P.now))
        let booting = P.record(2, busy: BusyMark(owner: ProcessRef(P.agent), claimKey: key, step: .boot, prepare: false, started: P.now))
        try deps.stateStore.withLock { $0 = State(simulators: [P.record(1), booting, creating], claims: [P.claim(1)]) }
        let report = try StatusCommand.run(deps, commandLine: "simflock status")
        #expect(report.preparing == 1 && report.pendingGB == 7.6)
        #expect(report.json.compact.contains(#""pool":{"size":3,"maxSimulators":8,"dedicated":0,"preparing":1,"prepareLimit":2}"#))
        #expect(report.json.compact.contains(#""pendingGB":7.6"#))
        let text = report.table(home: "/Users/tester", width: 78)
        #expect(text.contains(" Memory   3.8 of 16.0 GB budget · ceiling 24.0 · pressure unknown\n          pool 3.8 · test clones 0.0 · other simulators 0.0\n          7.6 GB more for claims in progress\n"))
        #expect(text.contains(" Pool     3 of 8 simulators · 0 dedicated · 1 of 2 prepares running"))
    }

    @Test func ownerStatePrintsAllThreeCases() {
        #expect(StatusReport.ownerState(.alive) == "alive")
        #expect(StatusReport.ownerState(.gone) == "gone")
        #expect(StatusReport.ownerState(.unknown) == "unknown")
        #expect(StatusReport.ownerState(nil) == "unknown")
    }

    @Test func unreadableOwnerPrintsUnknown() throws {
        let scratch = ScratchFolder()
        let deps = dependencies(scratch, CommandSkeletonTests.FakeSimctl([P.listed(1, .booted)]))
        let root = ProcessEntry(pid: 1, parentPID: 0, startMicroseconds: 5, name: "launchd")
        try deps.stateStore.withLock { $0 = State(simulators: [P.record(1)], claims: [P.claim(1, owner: root)]) }
        let report = try StatusCommand.run(deps, commandLine: "simflock status")
        #expect(report.claims.map(\.ownerState) == ["unknown"])
    }

    @Test func emptyStateReportsAnEmptyPool() throws {
        let scratch = ScratchFolder()
        let report = try StatusCommand.run(dependencies(scratch, CommandSkeletonTests.FakeSimctl([])), commandLine: "simflock status")
        #expect(report.json.compact
            == #"{"simulators":[],"claims":[],"memory":{"budgetGB":16.0,"ceilingGB":24.0,"overBudget":false,"pressure":null,"usedGB":0.0,"poolGB":0.0,"testingClonesGB":0.0,"otherGB":0.0,"pendingGB":0.0,"others":[]},"disk":{"freeGB":123.0,"poolGB":0.0},"pool":{"size":0,"maxSimulators":8,"dedicated":0,"preparing":0,"prepareLimit":2},"olderRuntime":[]}"#)
        #expect(report.table(home: "/Users/tester", width: 78).hasPrefix("No simulators in the pool yet. An agent's first `simflock claim` creates one.\n\nNo claims.\n"))
    }

    @Test func invalidConfigIsSetup() {
        let scratch = ScratchFolder()
        scratch.write("config.json", #"{"memoryBudgetGB": "lots"}"#)
        #expect(throws: Thrown(.setup)) {
            try catchID { try StatusCommand.run(dependencies(scratch, CommandSkeletonTests.FakeSimctl([])), commandLine: "simflock status") }
        }
    }
}
