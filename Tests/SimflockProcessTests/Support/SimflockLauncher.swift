import Foundation
import SimflockCore
import SimflockTestSupport

/// The one way a tier 1–2 test starts the built `simflock`. It starts from the test runner's
/// environment with every agent variable and every `SIMFLOCK_*` variable removed, applies the
/// test's `extra` variables, then sets the four that keep simflock off this Mac's real state
/// and simulators: `SIMFLOCK_HOME`, `SIMFLOCK_CONFIG`, `SIMFLOCK_SIMCTL`, `SIMFLOCK_SIMSLIM`.
/// `extra` cannot override them. `HOME` is the state folder unless `extra` names another.
enum SimflockLauncher {
    /// Where a run's state, config and simulator tools are.
    struct Hermetic {
        var home: URL
        var config: URL
        var simctl: URL
        var simslim: URL
    }

    /// The built binary; `BuiltProduct` refuses this name to anything else.
    private static let binary = BuiltProduct.locate("simflock")

    static let agentVariables = [
        AgentIdentity.claudePIDVariable, AgentIdentity.claudeSessionVariable, AgentIdentity.codexSessionVariable,
        AgentIdentity.codexThreadVariable,
    ]

    /// The RAM every tier 2 run is told the Mac has (`SIMFLOCK_PHYSICAL_MEMORY_GB`), so the `auto`
    /// budget and the ceiling (75 % of it) do not depend on the Mac the tests run on. The real
    /// tier keeps the Mac's.
    static let testRAMGB = 32.0

    static var pinsRAM: Bool { ProcessInfo.processInfo.environment["SIMFLOCK_REAL_SIMS"] != "1" }

    /// One shared file holding `1` (normal), outside every test's folders, so no run reads this
    /// Mac's real memory pressure and no folder a test snapshots changes.
    static let normalPressureFile: URL = {
        let file = FileManager.default.temporaryDirectory.appending(path: "simflock-tests-memory-pressure-normal")
        try? Data("1\n".utf8).write(to: file, options: .atomic)
        return file
    }()

    /// The four variables that make a run hermetic.
    static let guarded = [Paths.homeVariable, Paths.configVariable, Simctl.overrideVariable, SimSlim.overrideVariable]

    static func environment(_ hermetic: Hermetic, extra: [String: String] = [:]) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment.filter { key, _ in
            !agentVariables.contains(key) && !key.hasPrefix("SIMFLOCK_")
        }
        environment.merge(extra) { $1 }
        // Never this Mac's real memory pressure: a file holding `1` (normal) unless the test
        // passes its own.
        if environment[SystemMemoryPressure.overrideVariable] == nil {
            environment[SystemMemoryPressure.overrideVariable] = normalPressureFile.path(percentEncoded: false)
        }
        if pinsRAM, environment[SystemMemory.overrideVariable] == nil {
            environment[SystemMemory.overrideVariable] = String(testRAMGB)
        }
        // The suite may run under Codex, an ancestor of every simflock it starts: `uninstall`
        // would refuse them all (`owner_only`) unless told the owner calls. A test of that
        // refusal passes its own value.
        if environment[UninstallCommand.ownerOverrideVariable] == nil {
            environment[UninstallCommand.ownerOverrideVariable] = "1"
        }
        // `setup` writes agent settings under HOME: never the real one (a test passes its own in `extra`).
        environment["HOME"] = extra["HOME"] ?? hermetic.home.path(percentEncoded: false)
        environment[Paths.homeVariable] = hermetic.home.path(percentEncoded: false)
        environment[Paths.configVariable] = hermetic.config.path(percentEncoded: false)
        environment[Simctl.overrideVariable] = hermetic.simctl.path(percentEncoded: false)
        environment[SimSlim.overrideVariable] = hermetic.simslim.path(percentEncoded: false)
        if ProcessInfo.processInfo.environment["SIMFLOCK_REAL_SIMS"] != "1" {
            for name in guarded {
                precondition(environment[name].map { !$0.isEmpty } == true, "simflock would run without \(name)")
            }
        }
        return environment
    }

    /// Runs `simflock` to completion. `input` is written to its stdin (`hook` reads a payload
    /// there); nil gives it `/dev/null`.
    static func run(
        _ arguments: [String], _ hermetic: Hermetic, extra: [String: String] = [:], timeout: Double = 60,
        currentDirectory: URL? = nil, input: Data? = nil
    ) throws -> ProcessResult {
        try FoundationProcessRunner().run(ProcessRequest(
            executable: binary, arguments: arguments, environment: environment(hermetic, extra: extra), input: input,
            timeout: timeout, currentDirectory: currentDirectory
        ))
    }

    /// Runs `script` with `/bin/bash`, `$1` the built `simflock` and `arguments` after it, in the
    /// same hermetic environment: for a test that needs a shell around simflock (a closed pipe).
    static func runInShell(
        _ script: String, _ hermetic: Hermetic, arguments: [String] = [], timeout: Double = 60
    ) throws -> ProcessResult {
        try FoundationProcessRunner().run(ProcessRequest(
            executable: URL(filePath: "/bin/bash"),
            arguments: ["--noprofile", "--norc", "-c", script, "bash", binary.path(percentEncoded: false)] + arguments,
            environment: environment(hermetic), timeout: timeout
        ))
    }

    /// Starts `simflock` in the background.
    static func start(
        _ arguments: [String], _ hermetic: Hermetic, extra: [String: String] = [:], currentDirectory: URL? = nil
    ) throws -> BackgroundProcess {
        try BackgroundProcess(
            executable: binary, arguments, environment: environment(hermetic, extra: extra), currentDirectory: currentDirectory
        )
    }
}
