import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// `Simctl` against a fake runner and recorded output (tier 1).
@Suite struct SimctlTests {
    static let udid = "A0000000-0000-4000-8000-000000000025"

    func make(
        variables: [String: String] = [:], handler: @escaping FakeProcessRunner.Handler = { _ in ProcessResult() }
    ) -> (Simctl, FakeProcessRunner) {
        let runner = FakeProcessRunner(handler: handler)
        return (Simctl(runner: runner, environment: FakeEnvironment(variables: variables)), runner)
    }

    static func output(_ fixture: String, stderr: String = "") -> ProcessResult {
        ProcessResult(stdout: Fixture.data(fixture), stderr: Data(stderr.utf8))
    }

    static func failure(_ status: Int32, _ stderr: String) -> ProcessResult {
        ProcessResult(status: status, stderr: Data(stderr.utf8))
    }

    // MARK: Listings

    @Test func listsTheDefaultSetThroughXcrunWithTheListingTimeout() throws {
        let (simctl, runner) = make { _ in Self.output("simctl/devices-idle.json") }
        let listing = try simctl.listDevices()
        let request = try #require(runner.requests.first)
        #expect(request.executable.path == "/usr/bin/xcrun")
        #expect(request.arguments == ["simctl", "list", "-j", "devices"])
        #expect(request.timeout == Simctl.listingTimeout)
        // The timeout kills simctl only, never an `xcodebuild -runFirstLaunch` its script started.
        #expect(request.killScope == .child)
        // Inherits simflock's environment: the caller's DEVELOPER_DIR, never one simflock sets.
        #expect(request.environment == nil)
        #expect(listing.set == .default)
        #expect(listing.simulators.count == 13)
        #expect(listing.simulators.allSatisfy { $0.state == .shutdown && $0.isAvailable })
        let duo = try #require(listing.simulators.first { $0.name == "iPhone Duo" })
        #expect(duo.runtime == "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4")
        #expect(duo.deviceType == "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo")
    }

    @Test func parsesSeveralBootedShutDownAndAMissingRuntime() throws {
        let (simctl, _) = make { _ in Self.output("simctl/devices-pool.json") }
        let listing = try simctl.listDevices()
        let booted = listing.simulators.filter { $0.state == .booted }.map(\.name).sorted()
        #expect(booted == ["iPhone 18 Pro", "simflock base 1", "simflock base 2"])
        #expect(listing.simulators(named: "simflock intelligence 1").first?.state == .booting)
        #expect(listing.simulators(named: "simflock widgets 1").first?.state == .shuttingDown)
        #expect(listing.simulators(named: "simflock base 4").first?.state == .creating)
        let base3 = try #require(listing.simulators(named: "simflock base 3").first)
        #expect(base3.state == .shutdown)
        #expect(base3.lastUsedAt == Date(timeIntervalSince1970: 1_795_453_315))
        #expect(base3.deviceType == "com.apple.CoreSimulator.SimDeviceType.iPhone-17")

        let orphan = try #require(listing.simulators(named: "simflock base 6").first)
        #expect(orphan.runtime == "com.apple.CoreSimulator.SimRuntime.iOS-26-1")
        #expect(!orphan.isAvailable)
        #expect(orphan.availabilityError?.contains("runtime profile not found") == true)
        #expect(listing.simulator(udid: orphan.udid) == orphan)
        #expect(listing.simulators.filter(\.state.isRunning).count == 5)
    }

    @Test func listsTheTestingSetAndReadsCloneNames() throws {
        let stderr = Fixture.text("simctl/list-testing.stderr.txt")
        let (simctl, runner) = make { _ in Self.output("simctl/devices-testing-clones.json", stderr: stderr) }
        let listing = try simctl.listDevices(.testing)
        #expect(runner.requests.first?.arguments == ["simctl", "--set", "testing", "list", "-j", "devices"])
        #expect(runner.requests.first?.timeout == Simctl.listingTimeout)
        #expect(listing.set == .testing)
        let clones = listing.simulators.compactMap { $0.cloneOf.map { "\($0.number) \($0.destination)" } }
        #expect(clones == ["1 simflock base 1", "2 simflock base 1", "1 iPhone 17"])
        #expect(listing.simulators.filter(\.state.isRunning).count == 2)
    }

    /// A Mac that never ran parallel tests has no testing set: an empty listing, not a failure.
    @Test func missingTestingSetIsAnEmptyListing() throws {
        let missing = Fixture.text("simctl/list-testing-missing.stderr.txt")
        let (simctl, _) = make { _ in Self.failure(1, missing) }
        #expect(try simctl.listDevices(.testing) == DeviceListing(set: .testing, simulators: []))
        // The same text for the default set, and any other testing-set failure, stay errors.
        #expect(throws: Thrown(.internal)) { try catchID { try simctl.listDevices(.default) } }
        let (other, _) = make { _ in Self.failure(1, "An error was encountered processing the command (code=999):\nboom") }
        #expect(throws: Thrown(.internal)) { try catchID { try other.listDevices(.testing) } }
        let (sandboxed, _) = make { _ in Self.failure(1, Fixture.text("simctl/sandbox-claude.stderr.txt")) }
        #expect(throws: Thrown(.sandboxed)) { try catchID { try sandboxed.listDevices(.testing) } }
    }

    @Test func bothSetsAreListedAtTheSameTime() throws {
        let (simctl, runner) = make { request in
            Thread.sleep(forTimeInterval: 0.4)
            return request.arguments.contains("testing")
                ? Self.output("simctl/devices-testing-clones.json") : Self.output("simctl/devices-idle.json")
        }
        let started = Date()
        let both = try simctl.listBothSets()
        #expect(Date().timeIntervalSince(started) < 0.75)
        #expect(runner.requests.count == 2)
        #expect(both.devices.set == .default && both.testing.set == .testing)
        #expect(!both.testing.simulators.isEmpty)
    }

    /// When both listings fail, the default set's error is the one thrown.
    @Test func bothSetsFailingThrowsTheDefaultSetsError() {
        let (simctl, _) = make { request in
            request.arguments.contains("testing")
                ? Self.failure(1, Fixture.text("simctl/sandbox-claude.stderr.txt"))
                : ProcessResult(status: 15, signaled: true, timedOut: true)
        }
        #expect(throws: Thrown(.simctlTimeout)) { try catchID { try simctl.listBothSets() } }
        let (testingOnly, _) = make { request in
            request.arguments.contains("testing")
                ? Self.failure(1, Fixture.text("simctl/sandbox-claude.stderr.txt")) : Self.output("simctl/devices-idle.json")
        }
        #expect(throws: Thrown(.sandboxed)) { try catchID { try testingOnly.listBothSets() } }
    }

    @Test func emptyTestingSetParses() throws {
        let (simctl, _) = make { _ in Self.output("simctl/devices-testing-empty.json") }
        #expect(try simctl.listDevices(.testing).simulators.isEmpty)
    }

    @Test(arguments: ["Clone", "Clone x of y", "Clone 1 of ", "Cloned 1 of y", "simflock base 1"])
    func nonCloneNamesAreNotClones(name: String) {
        let simulator = ListedSimulator(udid: Self.udid, name: name, state: .booted, deviceType: "", runtime: "")
        #expect(simulator.cloneOf == nil)
    }

    @Test func listingPastTheTimeoutIsSimctlTimeout() {
        let (simctl, _) = make { _ in ProcessResult(status: SIGTERM, signaled: true, timedOut: true) }
        #expect(throws: Thrown(.simctlTimeout)) { try catchID { try simctl.listDevices() } }
        #expect(throws: Thrown(.simctlTimeout)) { try catchID { try simctl.listDevices(.testing) } }
        #expect(throws: Thrown(.simctlTimeout)) { try catchID { try simctl.catalog() } }
    }

    @Test func catalogListsDeviceTypesThenRuntimes() throws {
        let (simctl, runner) = make { request in
            Self.output(request.arguments.last == "devicetypes" ? "simctl/devicetypes.json" : "simctl/runtimes.json")
        }
        let catalog = try simctl.catalog()
        #expect(runner.requests.map(\.arguments) == [
            ["simctl", "list", "-j", "devicetypes"], ["simctl", "list", "-j", "runtimes"],
        ])
        #expect(runner.requests.allSatisfy { $0.timeout == Simctl.listingTimeout })
        #expect(catalog.deviceTypes.count == 133)
        #expect(catalog.runtimes.count == 2)
    }

    @Test func unreadableListingIsInternal() {
        let (simctl, _) = make { _ in ProcessResult(stdout: Data("not json".utf8)) }
        #expect(throws: Thrown(.internal)) { try catchID { try simctl.listDevices() } }
    }

    // MARK: Failures simflock chooses

    @Test(arguments: ["simctl/sandbox-claude.stderr.txt", "simctl/sandbox-device-set.stderr.txt"])
    func eachSandboxTextIsSandboxed(fixture: String) {
        let (simctl, _) = make { _ in Self.failure(1, Fixture.text(fixture)) }
        #expect(throws: Thrown(.sandboxed)) { try catchID { try simctl.listDevices() } }
        #expect(throws: Thrown(.sandboxed)) { try catchID { try simctl.boot(Self.udid) } }
        #expect(throws: Thrown(.sandboxed)) {
            try catchID { try simctl.create(name: "simflock base 1", deviceType: "t", runtime: "r") }
        }
    }

    @Test func sandboxedMessageSaysWhatToAllow() throws {
        let (simctl, _) = make { _ in Self.failure(1, Fixture.text("simctl/sandbox-claude.stderr.txt")) }
        let error = try #require(throws: SimflockError.self) { try simctl.listDevices() }
        #expect(error.action == .tellOwner)
        #expect(error.message.contains("sandbox.excludedCommands"))
        #expect(error.message.contains("prefix_rule"))
    }

    @Test func xcrunErrorIsSetup() {
        let (simctl, _) = make { _ in
            Self.failure(72, "xcrun: error: unable to find utility \"simctl\", not a developer tool or in PATH\n")
        }
        #expect(throws: Thrown(.setup)) { try catchID { try simctl.listDevices() } }
    }

    @Test func toolThatCannotStartIsSetup() {
        let (simctl, _) = make { _ in throw CocoaError(.fileNoSuchFile) }
        #expect(throws: Thrown(.setup)) { try catchID { try simctl.listDevices() } }
    }

    @Test func overrideVariableReplacesXcrunSimctl() throws {
        let (simctl, runner) = make(variables: ["SIMFLOCK_SIMCTL": "/opt/fake/bin/simctl"]) { _ in
            Self.output("simctl/devices-idle.json")
        }
        _ = try simctl.listDevices()
        #expect(simctl.executable.path == "/opt/fake/bin/simctl")
        #expect(runner.requests.first?.arguments == ["list", "-j", "devices"])
    }

    @Test func emptyOverrideIsIgnored() {
        let (simctl, _) = make(variables: ["SIMFLOCK_SIMCTL": ""])
        #expect(simctl.executable.path == "/usr/bin/xcrun")
    }

    // MARK: Lifecycle

    @Test func createArgumentsAndUDID() throws {
        let (simctl, runner) = make { _ in ProcessResult(stdout: Data("\(Self.udid)\n".utf8)) }
        let udid = try simctl.create(
            name: "simflock base 2", deviceType: "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro",
            runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-2"
        )
        #expect(udid == Self.udid)
        #expect(runner.requests.first?.arguments == [
            "simctl", "create", "simflock base 2", "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro",
            "com.apple.CoreSimulator.SimRuntime.iOS-27-2",
        ])
        #expect(runner.requests.first?.timeout == 120)
    }

    /// A hung create, boot or bootstatus must not hold its prepare slot forever: past its limit it
    /// is `internal`, which a prepare reports as `prepare_failed`.
    @Test func createAndBootPastTheirLimitsFail() {
        let (simctl, runner) = make { _ in ProcessResult(status: SIGTERM, signaled: true, timedOut: true) }
        #expect(throws: Thrown(.internal)) { try catchID { try simctl.create(name: "n", deviceType: "t", runtime: "r") } }
        #expect(throws: Thrown(.internal)) { try catchID { try simctl.boot(Self.udid) } }
        #expect(throws: Thrown(.internal)) { try catchID { try simctl.bootstatus(Self.udid) } }
        #expect(runner.requests.map(\.timeout) == [120, 600, 600])
    }

    @Test func createWithAnUnknownRuntimeIsSetupAndOtherFailuresArePrepareFailed() {
        let invalid = make { _ in Self.failure(145, Fixture.text("simctl/create-invalid-runtime.stderr.txt")) }.0
        #expect(throws: Thrown(.setup)) { try catchID { try invalid.create(name: "n", deviceType: "t", runtime: "r") } }
        let broken = make { _ in Self.failure(1, "something else\n") }.0
        #expect(throws: Thrown(.prepareFailed)) { try catchID { try broken.create(name: "n", deviceType: "t", runtime: "r") } }
        let garbled = make { _ in ProcessResult(stdout: Data("hello\n".utf8)) }.0
        #expect(throws: Thrown(.internal)) { try catchID { try garbled.create(name: "n", deviceType: "t", runtime: "r") } }
    }

    @Test func bootAndItsAlreadyBootedOutcome() throws {
        let (simctl, runner) = make()
        #expect(try simctl.boot(Self.udid) == .booted)
        #expect(runner.requests.last?.arguments == ["simctl", "boot", Self.udid])
        let booted = make { _ in Self.failure(149, Fixture.text("simctl/boot-booted.stderr.txt")) }.0
        #expect(try booted.boot(Self.udid) == .alreadyBooted)
        let gone = make { _ in Self.failure(148, "Invalid device or device pair: \(Self.udid)\n") }.0
        #expect(throws: Thrown(.internal)) { try catchID { try gone.boot(Self.udid) } }
    }

    @Test func bootstatusBootsIfNeeded() throws {
        let (simctl, runner) = make()
        try simctl.bootstatus(Self.udid)
        #expect(runner.requests.last?.arguments == ["simctl", "bootstatus", Self.udid, "-b"])
    }

    @Test func shutdownOutcomes() throws {
        let (simctl, runner) = make()
        #expect(try simctl.shutdown(Self.udid) == .shutDown)
        #expect(runner.requests.last?.arguments == ["simctl", "shutdown", Self.udid])
        let off = make { _ in Self.failure(149, Fixture.text("simctl/shutdown-shutdown.stderr.txt")) }.0
        #expect(try off.shutdown(Self.udid) == .alreadyShutDown)
        let gone = make { _ in Self.failure(148, Fixture.text("simctl/invalid-device.stderr.txt")) }.0
        #expect(try gone.shutdown(Self.udid) == .notFound)
    }

    @Test func eraseAndDelete() throws {
        let (simctl, runner) = make()
        try simctl.erase(Self.udid)
        #expect(try simctl.delete(Self.udid) == .deleted)
        #expect(runner.requests.map(\.arguments) == [["simctl", "erase", Self.udid], ["simctl", "delete", Self.udid]])
        let gone = make { _ in Self.failure(148, Fixture.text("simctl/invalid-device.stderr.txt")) }.0
        #expect(try gone.delete(Self.udid) == .notFound)
        let failed = make { _ in Self.failure(1, "boom\n") }.0
        #expect(throws: Thrown(.internal)) { try catchID { try failed.erase(Self.udid) } }
    }

    // MARK: Reset on release

    @Test func resetCallsMatchDesign() {
        let steps = Simctl.resetSteps(
            userApps: ["com.example.Idle", "com.example.SampleApp", "com.example.Widgets"],
            running: ["com.apple.family", "com.example.SampleApp", "com.example.Widgets"]
        )
        // Only user apps that run are terminated: not an idle user app, not a system app.
        #expect(steps.map { $0.arguments(udid: Self.udid) } == [
            ["terminate", Self.udid, "com.example.SampleApp"],
            ["terminate", Self.udid, "com.example.Widgets"],
            ["status_bar", Self.udid, "clear"],
            ["location", Self.udid, "clear"],
            ["ui", Self.udid, "appearance", "light"],
            ["ui", Self.udid, "content_size", "large"],
            ["ui", Self.udid, "increase_contrast", "disabled"],
        ])
    }

    /// Recorded on iOS 27.2: `PID\tStatus\tLabel`; `-` is a job that is not running.
    @Test func runningAppsComeFromLaunchctlList() throws {
        let (simctl, runner) = make { _ in Self.output("simctl/launchctl-list.txt") }
        #expect(try simctl.runningApps(Self.udid) == [
            "com.apple.chrono.WidgetRenderer-Default", "com.apple.family", "com.example.SampleApp",
        ])
        #expect(runner.requests.last?.arguments == ["simctl", "spawn", Self.udid, "launchctl", "list"])
        let shutDown = make { _ in Self.failure(149, "Unable to lookup in current state: Shutdown\n") }.0
        #expect(throws: Thrown(.internal)) { try catchID { try shutDown.runningApps(Self.udid) } }
    }

    @Test func userAppsComeFromListapps() throws {
        let (simctl, runner) = make { _ in Self.output("simctl/listapps.txt") }
        #expect(try simctl.userApps(Self.udid) == ["com.example.SampleApp", "com.example.Widgets"])
        #expect(runner.requests.last?.arguments == ["simctl", "listapps", Self.udid])
    }

    @Test func resetStepRunsAndTerminateOfAStoppedAppIsNotRunning() throws {
        let (simctl, runner) = make()
        #expect(try simctl.reset(.statusBarClear, udid: Self.udid) == .done)
        #expect(runner.requests.last?.arguments == ["simctl", "status_bar", Self.udid, "clear"])
        let stopped = make { _ in Self.failure(3, Fixture.text("simctl/terminate-not-running.stderr.txt")) }.0
        #expect(try stopped.reset(.terminate(bundleID: "com.apple.Preferences"), udid: Self.udid) == .notRunning)
        // The exit code decides: exit 3 with other text is still "not running", the text with
        // another exit is a failure.
        let three = make { _ in Self.failure(3, "worded differently\n") }.0
        #expect(try three.reset(.terminate(bundleID: "com.example.App"), udid: Self.udid) == .notRunning)
        let other = make { _ in Self.failure(1, "found nothing to terminate\n") }.0
        #expect(throws: Thrown(.internal)) {
            try catchID { try other.reset(.terminate(bundleID: "com.example.App"), udid: Self.udid) }
        }
        let failed = make { _ in Self.failure(1, "boom\n") }.0
        #expect(throws: Thrown(.internal)) { try catchID { try failed.reset(.locationClear, udid: Self.udid) } }
    }
}
