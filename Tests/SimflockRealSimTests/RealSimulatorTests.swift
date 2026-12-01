import Foundation
import SimflockCore
import Testing

/// Tier 3: real `simctl` and SimSlim on this Mac. Runs only with `SIMFLOCK_REAL_SIMS=1`; SimSlim
/// comes from `SIMFLOCK_SIMSLIM`. It touches only the simulator it creates, `simflock test 1`,
/// by its UDID, and deletes it on every path. It fails if that name exists already.
///
///     SIMFLOCK_REAL_SIMS=1 SIMFLOCK_SIMSLIM=$(which simslim) swift test --filter RealSim
@Suite(.enabled(if: RealSim.enabled, "set SIMFLOCK_REAL_SIMS=1 to run the real-simulator tier"), .serialized)
struct RealSimulatorTests {
    static let name = "simflock test 1"
    static let deviceType = "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro"
    static let runtime = "com.apple.CoreSimulator.SimRuntime.iOS-27-2"

    /// The `base` set's profile, copied for this tier.
    static let baseProfile = #"""
    {"name":"base","description":"simflock base set (tier 3 copy)","except":["store","photos"],"keep":["com.apple.swcd","com.apple.MapKit.SnapshotService"]}
    """#

    @Test(.timeLimit(.minutes(5)))
    func createSlimVerifyShutDownDelete() throws {
        let environment = SystemEnvironment()
        try #require(environment.value(SimSlim.overrideVariable) != nil, "set SIMFLOCK_SIMSLIM to the SimSlim to test")
        let runner = FoundationProcessRunner()
        let simctl = Simctl(runner: runner, environment: environment)
        let simslim = SimSlim(runner: runner, environment: environment, executableURL: nil, simctl: simctl)
        let profile = FileManager.default.temporaryDirectory.appending(path: "simflock-real-\(UUID().uuidString).json")
        try Data(Self.baseProfile.utf8).write(to: profile)
        defer { try? FileManager.default.removeItem(at: profile) }

        // Never touch a simulator this run did not create, even one with the test's name.
        let existing = try simctl.listDevices().simulators(named: Self.name).map(\.udid)
        let names = existing.joined(separator: ", ")
        try #require(
            existing.isEmpty,
            "A simulator named \"\(Self.name)\" already exists (\(names)). Remove it (xcrun simctl delete <udid>) and run again."
        )

        let clock = Stopwatch()
        let udid = try simctl.create(name: Self.name, deviceType: Self.deviceType, runtime: Self.runtime)
        defer { Self.remove(udid, simctl) }
        clock.lap("create")

        #expect(try simslim.verify(udid: udid, profile: profile) == .notBooted(.shutdown))
        clock.lap("verify (never booted)")
        try simslim.on(udid: udid, profile: profile)
        clock.lap("simslim on")
        #expect(try simctl.listDevices().simulator(udid: udid)?.state == .booted)
        try simctl.bootstatus(udid)
        clock.lap("bootstatus")
        #expect(try simslim.verify(udid: udid, profile: profile) == .matches)
        clock.lap("verify (booted)")
        #expect(try simctl.shutdown(udid) == .shutDown)
        clock.lap("shutdown")
        #expect(try simslim.verify(udid: udid, profile: profile) == .notBooted(.shutdown))
        clock.lap("verify (shut down)")
        #expect(try simctl.delete(udid) == .deleted)
        clock.lap("delete")
        #expect(try simctl.listDevices().simulator(udid: udid) == nil)
        print("RealSim timings: \(clock.report)")
    }

    /// Shut down if needed, then delete, by UDID; never fails, so it can run on every path.
    static func remove(_ udid: String, _ simctl: Simctl) {
        _ = try? simctl.shutdown(udid)
        _ = try? simctl.delete(udid)
    }
}

enum RealSim {
    static var enabled: Bool { ProcessInfo.processInfo.environment["SIMFLOCK_REAL_SIMS"] == "1" }
}

final class Stopwatch: @unchecked Sendable {
    private let start = Date()
    private var last = Date()
    private var laps: [String] = []

    /// Records the time since the last lap under `step`, and returns it in seconds.
    @discardableResult
    func lap(_ step: String) -> Double {
        let now = Date()
        let seconds = now.timeIntervalSince(last)
        laps.append("\(step) \(String(format: "%.2f", seconds)) s")
        last = now
        return seconds
    }

    var report: String {
        laps.joined(separator: ", ") + "; total \(String(format: "%.1f", Date().timeIntervalSince(start))) s"
    }
}
