import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// `Simctl` and `SimSlim` run as real processes against `simflock-fakesim` (tier 2).
@Suite struct SimulatorBackendProcessTests {
    static let deviceType = "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro"
    static let runtime = "com.apple.CoreSimulator.SimRuntime.iOS-27-2"

    @Test func createSlimVerifyShutDownEraseDeleteEndToEnd() throws {
        let backend = try FakeBackend()
        let simctl = backend.simctl()
        let simslim = backend.simslim()
        let base = try backend.profile("base", except: ["store", "photos"], keep: ["com.apple.swcd"])

        let udid = try simctl.create(name: "simflock base 1", deviceType: Self.deviceType, runtime: Self.runtime)
        var listed = try #require(try simctl.listDevices().simulator(udid: udid))
        #expect(listed.name == "simflock base 1" && listed.state == .shutdown && listed.runtime == Self.runtime)
        #expect(try simslim.verify(udid: udid, profile: base) == .notBooted(.shutdown))

        // One boot: `on` leaves it booted and slim; bootstatus returns at once.
        try simslim.on(udid: udid, profile: base)
        listed = try #require(try simctl.listDevices().simulator(udid: udid))
        #expect(listed.state == .booted)
        try simctl.bootstatus(udid)
        #expect(try simslim.verify(udid: udid, profile: base) == .matches)
        #expect(try simctl.boot(udid) == .alreadyBooted)

        // Drift: a profile that keeps siri finds it disabled.
        let withSiri = try backend.profile("with-siri", except: ["store", "photos", "siri"], keep: ["com.apple.swcd"])
        #expect(try simslim.verify(udid: udid, profile: withSiri)
            == .drifted(missing: [], extra: ["com.apple.fake.siri.agent", "com.apple.fake.siri.daemon"]))

        try backend.runSimctl(["install", udid, "com.example.SampleApp"])
        try backend.runSimctl(["launch", udid, "com.example.SampleApp"])
        try backend.runSimctl(["install", udid, "com.example.Idle"])
        let apps = try simctl.userApps(udid)
        #expect(apps == ["com.example.Idle", "com.example.SampleApp"])
        let running = try simctl.runningApps(udid)
        #expect(running == ["com.apple.family", "com.example.SampleApp"])
        let outcomes = try Simctl.resetSteps(userApps: apps, running: running).map { try simctl.reset($0, udid: udid) }
        #expect(outcomes == [.done, .done, .done, .done, .done, .done])
        // A `terminate` of an app that is not running exits 3 (after 11 s on the fake unless told).
        try backend.control(notRunningTerminate: 0.1)
        #expect(try simctl.reset(.terminate(bundleID: "com.example.Idle"), udid: udid) == .notRunning)

        #expect(try simctl.shutdown(udid) == .shutDown)
        #expect(try simctl.shutdown(udid) == .alreadyShutDown)
        #expect(try simslim.verify(udid: udid, profile: base) == .notBooted(.shutdown))
        try simctl.erase(udid)
        #expect(try simctl.userApps(udid).isEmpty)
        // Erase keeps the slimming.
        #expect(try simctl.boot(udid) == .booted)
        #expect(try simslim.verify(udid: udid, profile: base) == .matches)

        #expect(try simctl.delete(udid) == .deleted)
        #expect(try simctl.delete(udid) == .notFound)
        #expect(try simctl.shutdown(udid) == .notFound)
        #expect(try simctl.listDevices().simulator(udid: udid) == nil)
        #expect(try simslim.verify(udid: udid, profile: base) == .failed("No simulator with UDID \(udid)."))
    }

    @Test func listsBothSetsAndTheCatalog() throws {
        let backend = try FakeBackend()
        let simctl = backend.simctl()
        try backend.runSimctl(["create", "simflock base 1", Self.deviceType, Self.runtime])
        let clone = try backend.runSimctl(["--set", "testing", "create", "Clone 1 of simflock base 1", Self.deviceType, Self.runtime])
        try backend.runSimctl(["--set", "testing", "boot", clone.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)])

        let pool = try simctl.listDevices()
        #expect(pool.simulators.map(\.name) == ["simflock base 1"])
        let testing = try simctl.listDevices(.testing)
        #expect(testing.set == .testing)
        let listedClone = try #require(testing.simulators.first)
        #expect(listedClone.cloneOf?.destination == "simflock base 1")
        #expect(listedClone.state == .booted)

        let catalog = try simctl.catalog()
        #expect(catalog.automaticDefaultDevice()?.identifier == Self.deviceType)
        #expect(catalog.runtimes(version: "27.2").count == 2)

        #expect(throws: Thrown(.setup)) {
            try catchID { try simctl.create(name: "simflock base 2", deviceType: Self.deviceType, runtime: "com.apple.nope") }
        }
    }

    @Test func eightProcessesCreatingAndDeletingAtOnceLeaveConsistentState() throws {
        let backend = try FakeBackend()
        let home = try TemporaryHome()
        var environment = backend.environment
        environment["SIMFLOCK_HOME"] = home.url.path(percentEncoded: false)
        let processes = try (0..<8).map { _ in
            try BackgroundProcess(executable: BuiltProduct.url(named: "simflock-testhelper"), ["sim-churn", "10"], environment: environment)
        }
        var kept: [String] = []
        for process in processes {
            #expect(process.waitForExit(timeout: 60))
            #expect(process.process.terminationStatus == 0, "\(process.stderrText)")
            let line = try #require(process.stdoutText.split(separator: "\n").first)
            let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            kept += object?["kept"] as? [String] ?? []
        }
        #expect(kept.count == 40)
        let devices = try backend.stateDevices()
        #expect(devices.count == 40)
        #expect(Set(devices.compactMap { $0["udid"] as? String }) == Set(kept))
        let listed = try backend.simctl().listDevices()
        #expect(Set(listed.simulators.map(\.udid)) == Set(kept))
        #expect(backend.log("calls.jsonl").filter { $0["step"] as? String == "create" }.count == 80)
    }

    @Test func failureSwitchesWorkPerStep() throws {
        let backend = try FakeBackend()
        let simctl = backend.simctl()
        let simslim = backend.simslim()
        let base = try backend.profile("base", except: ["store", "photos"])
        let udid = try simctl.create(name: "simflock base 1", deviceType: Self.deviceType, runtime: Self.runtime)

        try backend.control(fail: ["create": "error"])
        #expect(throws: Thrown(.prepareFailed)) {
            try catchID { try simctl.create(name: "simflock base 2", deviceType: Self.deviceType, runtime: Self.runtime) }
        }
        try backend.control(fail: ["on": "error"])
        #expect(throws: Thrown(.prepareFailed)) { try catchID { try simslim.on(udid: udid, profile: base) } }
        try backend.control(fail: ["boot": "error"])
        #expect(throws: Thrown(.internal)) { try catchID { try simctl.boot(udid) } }
        try backend.control()
        try simslim.on(udid: udid, profile: base)
        try backend.control(fail: ["verify": "error"])
        #expect(try simslim.verify(udid: udid, profile: base) == .failed("simslim: fakesim: injected failure at verify"))
        for step in ["bootstatus", "erase", "listapps"] {
            try backend.control(fail: [step: "error"])
            #expect(throws: Thrown(.internal)) {
                try catchID { () throws -> Void in
                    switch step {
                    case "bootstatus": try simctl.bootstatus(udid)
                    case "erase": try simctl.erase(udid)
                    default: _ = try simctl.userApps(udid)
                    }
                }
            }
        }
        for kind in ["sandbox", "sandbox-device-set"] {
            try backend.control(fail: ["list-devices": kind, "shutdown": kind, "delete": kind, "on": kind])
            #expect(throws: Thrown(.sandboxed)) { try catchID { try simctl.listDevices() } }
            #expect(throws: Thrown(.sandboxed)) { try catchID { try simctl.shutdown(udid) } }
            #expect(throws: Thrown(.sandboxed)) { try catchID { try simctl.delete(udid) } }
            #expect(throws: Thrown(.sandboxed)) { try catchID { try simslim.on(udid: udid, profile: base) } }
        }
        try backend.control()
        #expect(try simctl.listDevices().simulators.map(\.udid) == [udid])
        #expect(try simctl.delete(udid) == .deleted)
    }

    @Test func delaySwitchesWorkPerStep() throws {
        let backend = try FakeBackend()
        let simctl = backend.simctl()
        let udid = try simctl.create(name: "simflock base 1", deviceType: Self.deviceType, runtime: Self.runtime)
        try backend.control(delay: ["boot": 0.6], delayAfter: ["shutdown": 0.6])
        #expect(try simctl.listDevices().simulators.count == 1)
        var started = Date()
        #expect(try simctl.boot(udid) == .booted)
        #expect(Date().timeIntervalSince(started) >= 0.6)
        started = Date()
        #expect(try simctl.shutdown(udid) == .shutDown)
        #expect(Date().timeIntervalSince(started) >= 0.6)
        #expect(backend.log("delays.jsonl").compactMap { $0["step"] as? String } == ["boot", "shutdown"])
    }

    /// A `claim` killed between `simctl create` and recording the UDID: the fake has created the
    /// simulator but never printed its UDID.
    @Test func killDuringDelayAfterCreateLeavesTheSimulatorUnreported() throws {
        let backend = try FakeBackend()
        try backend.control(delayAfter: ["create": 30])
        let create = try BackgroundProcess(
            executable: backend.simctlPath, ["create", "simflock base 1", Self.deviceType, Self.runtime],
            environment: backend.environment
        )
        let deadline = Date().addingTimeInterval(10)
        while backend.log("delays.jsonl").isEmpty, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        create.kill()
        #expect(create.stdoutText.isEmpty)
        try backend.control()
        #expect(try backend.simctl().listDevices().simulators(named: "simflock base 1").count == 1)
        Self.expectGone(backend)
    }

    /// After `simctl_timeout` the fake `simctl` is gone. It is one process, as the real
    /// one is (xcrun and Xcode's script exec it), so killing the child is enough.
    @Test func listingTimeoutLeavesNoSimctlRunning() throws {
        let backend = try FakeBackend()
        try backend.control(delay: ["list-devices": 120])
        let started = Date()
        #expect(throws: Thrown(.simctlTimeout)) { try catchID { try backend.simctl(listingTimeout: 3).listDevices() } }
        #expect(Date().timeIntervalSince(started) < 30)
        #expect(backend.log("calls.jsonl").contains { $0["step"] as? String == "list-devices" })
        Self.expectGone(backend)
    }

    /// A SimSlim call run with `.processGroup` takes the `simctl`-like child it started with it.
    @Test func groupTimeoutOnSimSlimLeavesNothingRunning() throws {
        let backend = try FakeBackend()
        let simctl = backend.simctl()
        let udid = try simctl.create(name: "simflock base 1", deviceType: Self.deviceType, runtime: Self.runtime)
        let base = try backend.profile("base", except: ["store", "photos"])
        try backend.simslim().on(udid: udid, profile: base)
        try backend.control(delayAfter: ["verify": 120])
        let result = try FoundationProcessRunner().run(ProcessRequest(
            executable: backend.simslimPath,
            arguments: ["verify", udid, "--json", "--profile", base.path(percentEncoded: false)],
            environment: backend.environment, timeout: 3, killScope: .processGroup
        ))
        #expect(result.timedOut)
        #expect(backend.log("delays.jsonl").contains { $0["sleeper"] != nil })
        Self.expectGone(backend)
    }

    /// Every fake process that was called and every `sleep` a delay started have exited. Kills
    /// any that still run, so a failure leaves nothing behind.
    static func expectGone(_ backend: FakeBackend, sourceLocation: SourceLocation = #_sourceLocation) {
        let calls = backend.log("calls.jsonl").compactMap { ($0["pid"] as? NSNumber)?.int32Value }
        let delays = backend.log("delays.jsonl").flatMap { [$0["pid"], $0["sleeper"]] }
            .compactMap { ($0 as? NSNumber)?.int32Value }
        let pids = Set(calls + delays).filter { $0 > 1 }
        #expect(!pids.isEmpty, sourceLocation: sourceLocation)
        let deadline = Date().addingTimeInterval(10)
        while pids.contains(where: processIsAlive), Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        for pid in pids where processIsAlive(pid) {
            Issue.record("process \(pid) still runs", sourceLocation: sourceLocation)
            kill(pid, SIGKILL)
        }
    }
}
