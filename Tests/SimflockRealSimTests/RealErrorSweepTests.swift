import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 3: every failure simflock chooses, reached on this Mac's real tools where it can
/// be, prints one JSON line on stderr with `error`, `action` and `message`, and exits with the
/// action's code. `pool_busy` and `budget_full` are reached by `RealRaceTests` and
/// `RealBudgetTests`; `dedicated_runtime_missing` needs a runtime removed, so
/// it is covered by `DedicatedProcessTests` only; `internal` is never chosen.
///
///     SIMFLOCK_REAL_SIMS=1 SIMFLOCK_SIMSLIM=$(which simslim) swift test --filter RealErrorSweep
@Suite(.enabled(if: RealSim.enabled, "set SIMFLOCK_REAL_SIMS=1 to run the real-simulator tier"), .serialized)
struct RealErrorSweepTests {
    static let sandbox = #"(version 1)(allow default)(deny mach-lookup (global-name "com.apple.CoreSimulator.CoreSimulatorService"))"#

    func expect(_ result: ProcessResult, _ id: ErrorID, _ what: String) {
        let failure = RealWorld.failure(result.stderrText)
        #expect(failure != nil, "\(what): not one JSON line: \(result.stderrText)")
        #expect(failure?["error"] as? String == id.rawValue, "\(what): \(result.stderrText)")
        #expect(failure?["action"] as? String == id.action.rawValue, "\(what)")
        #expect(result.status == id.exitCode, "\(what): exit \(result.status)")
        #expect(result.stdout.isEmpty, "\(what): stdout \(result.stdoutText)")
        print("RealSim sweep: \(id.rawValue) from \(what)")
    }

    @Test(.timeLimit(.minutes(15)))
    func everyChosenFailurePrintsItsJSON() throws {
        let world = try RealWorld()

        expect(try world.run(["claim", "nope"]), .usage, "an unknown set")
        expect(try world.run(["release", "--device", "00000000-0000-4000-8000-000000000001"]), .usage, "a UDID as --device")
        expect(try world.run(["claim"], extra: [SimSlim.overrideVariable: "/nonexistent/simslim"]), .setup, "a missing SimSlim")
        expect(try world.run(["claim", "--device", "iPhone 1"]), .usage, "an unknown device type as --device")
        let badConfig = world.folder.appending(path: "bad-config.json")
        try Data(#"{"defaultDevice": "iPhone 1"}"#.utf8).write(to: badConfig)
        expect(
            try world.run(["claim"], extra: [Paths.configVariable: badConfig.path(percentEncoded: false)]), .setup,
            "an unknown defaultDevice in the config file"
        )

        // An agent's sandbox, as Claude Code's and Codex's deny CoreSimulator's mach service.
        var sandboxed = world.environment
        sandboxed["SIMFLOCK_TEST_REAL_SIMSLIM"] = world.realSimSlim
        let inSandbox = try FoundationProcessRunner().run(ProcessRequest(
            executable: URL(filePath: "/usr/bin/sandbox-exec"),
            arguments: ["-p", Self.sandbox, RealSim.realSimflockBinary.path(percentEncoded: false), "claim"],
            environment: sandboxed, timeout: 60, currentDirectory: world.repos[0]
        ))
        expect(inSandbox, .sandboxed, "sandbox-exec denying CoreSimulator")

        try Data(#"{"default": "nope"}"#.utf8).write(to: world.repos[2].appending(path: Manifest.fileName))
        expect(try world.run(["claim"], repo: 2), .manifestInvalid, "a manifest with an unknown set")
        try FileManager.default.removeItem(at: world.repos[2].appending(path: Manifest.fileName))

        expect(try world.run(["claim", "account", "--erase"]), .eraseDedicated, "claim account --erase")
        expect(try world.run(["claim"], extra: ["SIMFLOCK_TEST_SLOW": "list=20"]), .simctlTimeout, "a listing past 15 s")
        expect(try world.run(["claim", "--name", "f1"], extra: ["SIMFLOCK_TEST_FAIL": "on"]), .prepareFailed, "simslim on failing")

        // The same key in progress past the claim wait: `preparing`.
        let first = try world.start(["claim", "--name", "p1"], extra: ["SIMFLOCK_TEST_SLOW": "on=45"])
        #expect(world.waitForStep(.slim) != nil)
        expect(try world.run(["claim", "--name", "p1"]), .preparing, "the same claim while it prepares")
        #expect(first.waitForExit(timeout: 180) && first.status == 0, "\(first.stderrText)")
        world.remember(Data(first.stdoutText.utf8))

        // The state lock held by another process past the 30 s deadline: `lock_timeout`.
        let holder = try BackgroundProcess(
            executable: URL(filePath: "/usr/bin/python3"),
            ["-c", "import fcntl,sys,time; f=open(sys.argv[1],'a'); fcntl.flock(f, fcntl.LOCK_EX); print('held', flush=True); time.sleep(60)",
             world.home.appending(path: StateStore.lockFileName).path(percentEncoded: false)],
            environment: ["PATH": "/usr/bin:/bin"]
        )
        defer { holder.kill() }
        let deadline = Date().addingTimeInterval(10)
        while !holder.stdoutText.contains("held"), Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        expect(try world.run(["status"]), .lockTimeout, "the state lock held by another process")
        holder.kill()

        #expect(try world.run(["release", "--name", "p1", "--shutdown"]).status == 0)
        #expect(try world.run(["release", "--name", "f1", "--shutdown"]).status == 0)
    }
}
