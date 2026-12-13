import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 1: `claim --app` matching ignores case, and a miss prints `projectApps`.
extension ClaimTests {
    func projectRecord(_ device: SimWorld.Device, apps: [String]?, project: String? = "checkout") -> SimulatorRecord {
        var record = appRecord(device, apps: apps)
        record.lastProject = project
        return record
    }

    @Test func claimAppMatchesTheBundleIDIgnoringCase() throws {
        let warm = B.device(1, .booted)
        var shut = B.device(2, .shutdown)
        shut.userApps = ["org.simflock.SampleApp"]
        let bench = B([warm, shut])
        try bench.write(State(simulators: [
            appRecord(warm, apps: nil, lastUsed: -1), appRecord(shut, apps: ["org.simflock.SampleApp"], lastUsed: -500),
        ]))
        let result = try bench.claim(ClaimArguments(app: "org.simflock.sampleapp"))
        #expect(result.udid == shut.udid && result.appInstalled == true)
        #expect(try object(result)["projectApps"] == nil)
    }

    @Test func appElsewhereMatchesTheBundleIDIgnoringCase() throws {
        let free = B.device(1, .booted)
        let other = B.device(2, .shutdown)
        let bench = B([free, other])
        try bench.write(State(
            simulators: [appRecord(free, apps: nil), appRecord(other, apps: ["org.simflock.SampleApp"])],
            claims: [Pool.claim(2, id: "c-0000beef")]  // held, so the claim cannot take it
        ))
        let result = try bench.claim(ClaimArguments(app: "ORG.SIMFLOCK.SAMPLEAPP"))
        #expect(result.appInstalled == false && result.appElsewhere.map(\.name) == ["simflock base 2"])
        #expect(result.projectApps == nil)
    }

    @Test func aWrongBundleIDPrintsTheProjectsAppsWithoutRunnersSortedAndCapped() throws {
        let free = B.device(1, .booted)
        let others = (2...3).map { B.device($0, .shutdown) }
        let bench = B([free] + others)
        try bench.write(State(simulators: [
            projectRecord(free, apps: nil),
            projectRecord(others[0], apps: ["org.simflock.SampleApp", "org.simflock.SampleAppUITests.xctrunner"]),
            projectRecord(others[1], apps: ["org.simflock.SampleApp", "com.x.b", "com.x.a"], project: "another"),
        ]))
        let result = try bench.claim(ClaimArguments(app: "org.example.SampleApp"))
        #expect(result.appInstalled == false && result.appElsewhere.isEmpty)
        #expect(result.projectApps == ["org.simflock.SampleApp"])
        let json = try object(result)
        #expect(json["projectApps"] as? [String] == ["org.simflock.SampleApp"])
        let keys = result.json.compact
        let elsewhere = try #require(keys.range(of: #""appElsewhere""#)).lowerBound
        let project = try #require(keys.range(of: #""projectApps""#)).lowerBound
        let budget = try #require(keys.range(of: #""overBudget""#)).lowerBound
        #expect(elsewhere < project && project < budget)
    }

    @Test func projectAppsLeavesOutAnotherProjectsAppsOnTheSimulatorHandedOut() throws {
        let free = B.device(1, .booted)
        let bench = B([free])
        try bench.write(State(simulators: [projectRecord(free, apps: ["com.other.app"], project: "another")]))
        let result = try bench.claim(ClaimArguments(app: "org.example.SampleApp"))
        #expect(result.appInstalled == false && result.appElsewhere.isEmpty)
        #expect(result.projectApps == [])
    }

    @Test func projectAppsKeepsThisProjectsAppsOnTheSimulatorHandedOut() throws {
        // Real use, 2026-12-08: the wrong ID got base 1, the only simulator with the project's app.
        let free = B.device(1, .booted)
        let bench = B([free])
        try bench.write(State(simulators: [projectRecord(free, apps: ["org.simflock.SampleApp"])]))
        let result = try bench.claim(ClaimArguments(app: "org.example.SampleApp"))
        #expect(result.appInstalled == false && result.appElsewhere.isEmpty)
        #expect(result.projectApps == ["org.simflock.SampleApp"])
    }

    @Test func projectAppsKeepsAtMostFiveEachOnce() throws {
        let free = B.device(1, .booted)
        let other = B.device(2, .shutdown)
        let bench = B([free, other])
        let many = (1...7).map { "com.x.app\($0)" }
        try bench.write(State(simulators: [projectRecord(free, apps: many), projectRecord(other, apps: many.reversed())]))
        let result = try bench.claim(ClaimArguments(app: Self.app))
        #expect(result.projectApps == Array(many.prefix(5)))
    }

    @Test func aProjectWithNoRecordedAppsPrintsAnEmptyProjectApps() throws {
        let free = B.device(1, .booted)
        let bench = B([free])
        try bench.write(State(simulators: [appRecord(free, apps: nil)]))
        let result = try bench.claim(ClaimArguments(app: Self.app))
        #expect(result.projectApps == [])
        #expect(try object(result)["projectApps"] as? [Any] != nil)
    }

    @Test func claimWithoutAppPrintsNeitherAppElsewhereNorProjectApps() throws {
        let free = B.device(1, .booted)
        let bench = B([free])
        try bench.write(State(simulators: [projectRecord(free, apps: ["com.x.a"])]))
        let result = try bench.claim()
        #expect(result.projectApps == nil)
        let json = try object(result)
        #expect(json["appElsewhere"] == nil && json["projectApps"] == nil)
    }
}
