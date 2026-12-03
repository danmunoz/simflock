import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// `SimSlim` against a fake runner and recorded output (tier 1).
@Suite struct SimSlimTests {
    static let udid = "A0000000-0000-4000-8000-000000000025"
    static let simslimPath = "/usr/bin/true"
    static let profile = URL(filePath: "/tmp/simflock-profiles/base.json")

    /// A listing with `udid` in `state`, as `simctl list -j devices` prints it.
    static func listing(state: String) -> Data {
        Data("""
        {"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-2":[{"udid":"\(udid)","name":"simflock base 1",
        "state":"\(state)","isAvailable":true,"deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro"}]}}
        """.utf8)
    }

    /// SimSlim and Simctl on one fake runner: simctl calls get the listing, simslim calls `verify`.
    func make(state: String = "Booted", verify: ProcessResult = ProcessResult()) -> (SimSlim, FakeProcessRunner) {
        let runner = FakeProcessRunner { request in
            if request.executable.path == "/usr/bin/xcrun" { return ProcessResult(stdout: Self.listing(state: state)) }
            if request.arguments == ["--version"] { return ProcessResult(stdout: Data("simslim 0.15.0\n".utf8)) }
            return verify
        }
        let environment = FakeEnvironment(variables: ["SIMFLOCK_SIMSLIM": Self.simslimPath])
        let simctl = Simctl(runner: runner, environment: environment)
        return (SimSlim(runner: runner, environment: environment, executableURL: nil, simctl: simctl), runner)
    }

    @Test func overrideVariableWins() throws {
        let environment = FakeEnvironment(variables: ["SIMFLOCK_SIMSLIM": Self.simslimPath])
        let url = try SimSlim.locate(environment: environment, executableURL: URL(filePath: "/nowhere/bin/simflock"))
        #expect(url.path == Self.simslimPath)
    }

    @Test func overrideThatIsNotAnExecutableIsSetup() {
        let environment = FakeEnvironment(variables: ["SIMFLOCK_SIMSLIM": "/nonexistent/simslim"])
        #expect(throws: Thrown(.setup)) { try catchID { try SimSlim.locate(environment: environment, executableURL: nil) } }
    }

    @Test func bundledCopyIsFoundThroughTheLinkedBinary() throws {
        // Homebrew's layout: bin/simflock links to Cellar/simflock/<v>/bin/simflock, SimSlim is in
        // Cellar/simflock/<v>/libexec.
        let root = FileManager.default.temporaryDirectory.appending(path: "simflock-locate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cellar = root.appending(path: "Cellar/simflock/0.1.0")
        try FileManager.default.createDirectory(at: cellar.appending(path: "bin"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cellar.appending(path: "libexec"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: "bin"), withIntermediateDirectories: true)
        let real = cellar.appending(path: "bin/simflock")
        let simslim = cellar.appending(path: "libexec/simslim")
        for file in [real, simslim] {
            try Data("#!/bin/sh\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        let linked = root.appending(path: "bin/simflock")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: real)

        let url = try SimSlim.locate(environment: FakeEnvironment(), executableURL: linked)
        #expect(url.resolvingSymlinksInPath().path == simslim.resolvingSymlinksInPath().path)
    }

    @Test func missingSimSlimIsSetup() {
        let binary = URL(filePath: "/nonexistent/bin/simflock")
        #expect(throws: Thrown(.setup)) {
            try catchID { try SimSlim.locate(environment: FakeEnvironment(), executableURL: binary) }
        }
        #expect(throws: Thrown(.setup)) { try catchID { try SimSlim.locate(environment: FakeEnvironment(), executableURL: nil) } }
        // The failure waits for the first call, so commands that never slim do not fail.
        let simctl = Simctl(runner: FakeProcessRunner(), environment: FakeEnvironment())
        let simslim = SimSlim(
            runner: FakeProcessRunner(), environment: FakeEnvironment(), executableURL: binary, simctl: simctl
        )
        #expect(throws: Thrown(.setup)) { try catchID { try simslim.on(udid: Self.udid, profile: Self.profile) } }
    }

    @Test func onArgumentsHaveNoPreserveBootState() throws {
        let (simslim, runner) = make()
        try simslim.on(udid: Self.udid, profile: Self.profile)
        let request = try #require(runner.requests.last)
        #expect(request.executable.path == Self.simslimPath)
        #expect(request.arguments == [
            "on", Self.udid, "--profile", "/tmp/simflock-profiles/base.json", "--boot-timeout", "600s", "--spawn-timeout", "120s",
        ])
        // A backstop over SimSlim's own boot limit, which it passes explicitly.
        #expect(request.timeout == 660)
        // SimSlim runs simctl children: a timeout ends its whole group.
        #expect(request.killScope == .processGroup)
    }

    @Test func onFailureIsPrepareFailedAndSandboxTextIsSandboxed() {
        let (failing, _) = make(verify: ProcessResult(status: 1, stderr: Data("simslim: boom\n".utf8)))
        #expect(throws: Thrown(.prepareFailed)) { try catchID { try failing.on(udid: Self.udid, profile: Self.profile) } }
        let sandbox = ProcessResult(status: 1, stderr: Fixture.data("simctl/sandbox-claude.stderr.txt"))
        let (sandboxed, _) = make(verify: sandbox)
        #expect(throws: Thrown(.sandboxed)) { try catchID { try sandboxed.on(udid: Self.udid, profile: Self.profile) } }
    }

    @Test(arguments: [
        ("simslim 0.15.0\n", true), ("simslim 0.15.3 (build)\n", true), ("simslim 0.16.0\n", false),
        ("simslim 0.1\n", false), ("simslim 0.150.0\n", false), ("garbled\n", false),
    ])
    func onRunsOnlyTheTestedMinorVersion(output: String, runs: Bool) throws {
        let runner = FakeProcessRunner { request in
            request.arguments == ["--version"] ? ProcessResult(stdout: Data(output.utf8)) : ProcessResult()
        }
        let environment = FakeEnvironment(variables: ["SIMFLOCK_SIMSLIM": Self.simslimPath])
        let simctl = Simctl(runner: runner, environment: environment)
        let simslim = SimSlim(runner: runner, environment: environment, executableURL: nil, simctl: simctl)
        if runs {
            try simslim.on(udid: Self.udid, profile: Self.profile)
            #expect(runner.requests.last?.arguments.first == "on")
        } else {
            #expect(throws: Thrown(.setup)) { try catchID { try simslim.on(udid: Self.udid, profile: Self.profile) } }
            #expect(runner.requests.map(\.arguments) == [["--version"]])
        }
    }

    /// A hung `simslim on` or `verify` must not hold its prepare slot forever.
    @Test func onOrVerifyPastItsLimitIsPrepareFailed() throws {
        let (slow, runner) = make(verify: ProcessResult(status: SIGTERM, signaled: true, timedOut: true))
        #expect(throws: Thrown(.prepareFailed)) { try catchID { try slow.on(udid: Self.udid, profile: Self.profile) } }
        #expect(throws: Thrown(.prepareFailed)) { try catchID { try slow.verify(udid: Self.udid, profile: Self.profile) } }
        #expect(runner.requests.filter { $0.arguments != ["--version"] }.map(\.timeout) == [660, 60])
    }

    /// `simslim on` stopped by a signal from outside leaves the simulator untouched or
    /// slim, so the same claim continues it: `preparing` (`retry`), not `prepare_failed`.
    @Test func onEndedBySignalIsPreparing() {
        let (killed, _) = make(verify: ProcessResult(status: SIGKILL, signaled: true))
        #expect(throws: Thrown(.preparing)) { try catchID { try killed.on(udid: Self.udid, profile: Self.profile) } }
    }

    /// A match needs no listing (only a booted, slim simulator matches), so the common
    /// path spends no listing's time.
    @Test func aMatchNeedsNoListing() throws {
        let (simslim, runner) = make(verify: ProcessResult(stdout: Fixture.data("simslim/verify-match.json")))
        #expect(try simslim.verify(udid: Self.udid, profile: Self.profile) == .matches)
        #expect(runner.requests.map(\.arguments) == [
            ["verify", Self.udid, "--json", "--profile", "/tmp/simflock-profiles/base.json"],
        ])
    }

    @Test func verifyOnAShutDownSimulatorIsNotBootedNotDrift() throws {
        // Drift JSON from a simulator the listing shows shut down does not count as drift.
        let drift = ProcessResult(status: 1, stdout: Fixture.data("simslim/verify-drift-extra.json"))
        let (simslim, runner) = make(state: "Shutdown", verify: drift)
        #expect(try simslim.verify(udid: Self.udid, profile: Self.profile) == .notBooted(.shutdown))
        #expect(runner.requests.map { $0.arguments.first } == ["verify", "simctl"])
        let (booting, _) = make(state: "Booting")
        #expect(try booting.verify(udid: Self.udid, profile: Self.profile) == .notBooted(.booting))
    }

    @Test func shutDownBetweenListingAndVerifyIsStillNotBooted() throws {
        // verify exits 1 and prints plain text on stderr, even with --json.
        let result = ProcessResult(status: 1, stderr: Fixture.data("simslim/verify-shutdown.stderr.txt"))
        let (simslim, _) = make(verify: result)
        #expect(try simslim.verify(udid: Self.udid, profile: Self.profile) == .notBooted(.shutdown))
    }

    @Test func driftListsExtraAndMissing() throws {
        let extra = ProcessResult(status: 1, stdout: Fixture.data("simslim/verify-drift-extra.json"))
        let (simslim, _) = make(verify: extra)
        guard case let .drifted(missing, labels) = try simslim.verify(udid: Self.udid, profile: Self.profile) else {
            Issue.record("expected drift")
            return
        }
        #expect(missing.isEmpty)
        #expect(labels.count == 28)  // the siri category
        #expect(labels.contains("com.apple.assistant_service"))

        // Recorded: slimmed keeping siri, verified against `base`.
        let missingResult = ProcessResult(status: 1, stdout: Fixture.data("simslim/verify-drift-missing.json"))
        let (missingSimSlim, _) = make(verify: missingResult)
        guard case let .drifted(missingLabels, extraLabels) = try missingSimSlim.verify(udid: Self.udid, profile: Self.profile)
        else {
            Issue.record("expected drift")
            return
        }
        #expect(extraLabels.isEmpty)
        #expect(missingLabels.count == 28)
        #expect(missingLabels == labels)
    }

    @Test func otherVerifyFailuresAreFailed() throws {
        let unknown = ProcessResult(status: 1, stderr: Fixture.data("simslim/verify-unknown.stderr.txt"))
        let (simslim, _) = make(verify: unknown)
        #expect(try simslim.verify(udid: Self.udid, profile: Self.profile)
            == .failed("simslim: no simulator with udid A0000000-0000-4000-8000-000000000025"))
        let (missing, runner) = make(verify: unknown)
        #expect(try missing.verify(udid: "A0000000-0000-4000-8000-000000000099", profile: Self.profile)
            == .failed("No simulator with UDID A0000000-0000-4000-8000-000000000099."))
        #expect(runner.requests.count == 2)
    }

    @Test func verifyInASandboxIsSandboxed() {
        let sandbox = ProcessResult(status: 1, stderr: Fixture.data("simctl/sandbox-device-set.stderr.txt"))
        let (simslim, _) = make(verify: sandbox)
        #expect(throws: Thrown(.sandboxed)) { try catchID { try simslim.verify(udid: Self.udid, profile: Self.profile) } }
    }
}
