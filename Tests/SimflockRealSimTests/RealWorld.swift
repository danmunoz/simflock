import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// One tier 3 run: the built `simflock` on real `simctl` and SimSlim, in the scratch
/// repositories `Scripts/sample-repos.sh` makes, with a `SIMFLOCK_HOME` and config file of its own.
///
/// `simctl` and SimSlim are reached through two small wrappers that `exec` the real tools. They
/// change nothing about a call, except that a test can widen a step's window
/// (`SIMFLOCK_TEST_SLOW="create=4 verify=3"`: sleep before that subcommand) to kill a `claim`
/// inside it, or fail one (`SIMFLOCK_TEST_FAIL=on`). Each call's start is logged to `calls.log`.
///
/// Cleanup touches only simulators this run created: the UDIDs in its own state file, the ones
/// its commands printed or that it created itself, and any listed simulator named `simflock …`
/// that was not listed when the run began. Each is shut down and deleted, on every path.
final class RealWorld: @unchecked Sendable {
    static let deviceType = "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro"
    static let runtime = "com.apple.CoreSimulator.SimRuntime.iOS-27-2"

    let folder: URL
    /// `sample-a`, `sample-a-second` (a worktree of it, same manifest), `sample-b` (no manifest).
    let repos: [URL]
    let simctl: Simctl
    let realSimSlim: String
    private let before: Set<String>
    private let lock = NSLock()
    private var mine = Set<String>()
    private(set) var environment: [String: String]

    var home: URL { folder.appending(path: "home", directoryHint: .isDirectory) }
    var configFile: URL { folder.appending(path: "config.json") }
    var callsLog: URL { folder.appending(path: "calls.log") }

    init(config: String = #"{"memoryBudgetGB": 64}"#) throws {
        let process = ProcessInfo.processInfo.environment
        let simslim = try #require(process[SimSlim.overrideVariable], "set SIMFLOCK_SIMSLIM to the SimSlim to test")
        try #require(FileManager.default.isExecutableFile(atPath: simslim), "SIMFLOCK_SIMSLIM is not executable: \(simslim)")
        realSimSlim = simslim
        simctl = Simctl(runner: FoundationProcessRunner(), environment: SystemEnvironment())
        before = Set(try simctl.listDevices().simulators.map(\.udid))

        folder = FileManager.default.temporaryDirectory.appending(path: "simflock-real-\(UUID().uuidString)", directoryHint: .isDirectory)
        let bin = folder.appending(path: "bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data(config.utf8).write(to: folder.appending(path: "config.json"))
        let log = folder.appending(path: "calls.log").path(percentEncoded: false)
        try Self.wrapper(tool: "simctl", exec: "/usr/bin/xcrun simctl", log: log).write(to: bin.appending(path: "simctl"))
        try Self.wrapper(tool: "simslim", exec: "\"$SIMFLOCK_TEST_REAL_SIMSLIM\"", log: log).write(to: bin.appending(path: "simslim"))
        for tool in ["simctl", "simslim"] {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appending(path: tool).path(percentEncoded: false))
        }

        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Scripts/sample-repos.sh")
        let made = try FoundationProcessRunner().run(ProcessRequest(
            executable: URL(filePath: "/bin/bash"),
            arguments: [script.path(percentEncoded: false), folder.appending(path: "repos").path(percentEncoded: false)],
            environment: ["PATH": "/usr/bin:/bin", "HOME": folder.path(percentEncoded: false)], timeout: 60
        ))
        try #require(made.succeeded, "sample-repos.sh failed: \(made.stderrText)")
        repos = made.stdoutText.split(separator: "\n").map { URL(filePath: String($0), directoryHint: .isDirectory) }

        var variables = process.filter { key, _ in !key.hasPrefix("SIMFLOCK_") && !key.hasPrefix("CLAUDE") && !key.hasPrefix("CODEX_") }
        variables[Paths.homeVariable] = folder.appending(path: "home").path(percentEncoded: false)
        variables[Paths.configVariable] = folder.appending(path: "config.json").path(percentEncoded: false)
        variables[Simctl.overrideVariable] = bin.appending(path: "simctl").path(percentEncoded: false)
        variables[SimSlim.overrideVariable] = bin.appending(path: "simslim").path(percentEncoded: false)
        variables["SIMFLOCK_TEST_REAL_SIMSLIM"] = simslim
        environment = variables
    }

    deinit { cleanUp() }

    /// A bash wrapper that logs the call, sleeps or fails as the test asked, then execs the tool.
    static func wrapper(tool: String, exec: String, log: String) -> Data {
        Data("""
        #!/bin/bash
        step="$1"
        [[ "$1" == "--set" ]] && step="$3"
        printf '%s %s %s %s\\n' "$(/usr/bin/perl -MTime::HiRes=time -e 'printf "%.3f", time')" "\(tool)" "$step" "$2" >> '\(log)'
        for pair in $SIMFLOCK_TEST_SLOW; do
            [[ "${pair%%=*}" == "$step" ]] && /bin/sleep "${pair#*=}"
        done
        for name in $SIMFLOCK_TEST_FAIL; do
            if [[ "$name" == "$step" ]]; then echo "\(tool) $step: failed by the test" >&2; exit 1; fi
        done
        exec \(exec) "$@"

        """.utf8)
    }

    // MARK: Running simflock

    /// Runs `simflock` in `repos[repo]` to completion and remembers any UDID it printed.
    @discardableResult
    func run(_ arguments: [String], repo: Int = 0, extra: [String: String] = [:], timeout: Double = 240) throws -> ProcessResult {
        let result = try FoundationProcessRunner().run(ProcessRequest(
            executable: RealSim.realSimflockBinary, arguments: arguments, environment: environment.merging(extra) { $1 },
            timeout: timeout, currentDirectory: repos[repo]
        ))
        remember(result.stdout)
        return result
    }

    /// Starts `simflock` in `repos[repo]` in the background (killed with its group when dropped).
    func start(_ arguments: [String], repo: Int = 0, extra: [String: String] = [:]) throws -> BackgroundProcess {
        try BackgroundProcess(
            executable: RealSim.realSimflockBinary, arguments, environment: environment.merging(extra) { $1 },
            currentDirectory: repos[repo]
        )
    }

    func remember(_ stdout: Data) {
        guard let udid = Self.object(stdout)?["udid"] as? String else { return }
        lock.withLock { _ = mine.insert(udid) }
    }

    func remember(udid: String) { lock.withLock { _ = mine.insert(udid) } }

    static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func object(_ text: String) -> [String: Any]? { object(Data(text.utf8)) }

    /// The stderr JSON of a failure: exactly one line, one object, with `error` and `action`.
    static func failure(_ text: String) -> [String: Any]? {
        guard text.hasSuffix("\n"), !text.dropLast().contains("\n") else { return nil }
        let object = object(text)
        guard object?["error"] is String, object?["action"] is String, object?["message"] is String else { return nil }
        return object
    }

    // MARK: Reading the state

    func state() -> State? {
        let file = home.appending(path: StateStore.stateFileName)
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? StateCoding.decode(data, file: file)
    }

    /// Waits until a busy mark at `step` is in the state file (polled every 20 ms).
    func waitForStep(_ step: BusyStep, timeout: Double = 120) -> SimulatorRecord? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let record = state()?.simulators.first(where: { $0.busy?.step == step }) { return record }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return nil
    }

    /// The calls the wrappers logged: `(time, tool, step, first argument)`.
    func calls() -> [(time: Double, tool: String, step: String, argument: String)] {
        let text = (try? String(contentsOf: callsLog, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 3, let time = Double(parts[0]) else { return nil }
            return (time, parts[1], parts[2], parts.count > 3 ? parts[3] : "")
        }
    }

    /// Simulators this run made that are listed now, by UDID.
    func listedMine() throws -> [ListedSimulator] {
        try simctl.listDevices().simulators.filter { !before.contains($0.udid) }
    }

    /// A stock simulator made by the test itself (standing in for a user's own), cleaned up with the rest.
    func createStock(_ name: String, boot: Bool) throws -> String {
        let udid = try simctl.create(name: name, deviceType: Self.deviceType, runtime: Self.runtime)
        remember(udid: udid)
        if boot {
            _ = try simctl.boot(udid)
            try simctl.bootstatus(udid)
        }
        return udid
    }

    /// Running simulators, in both sets, that this run did not make: they count against the budget.
    func othersRunning() throws -> [ListedSimulator] {
        let (devices, testing) = try simctl.listBothSets()
        return (devices.simulators + testing.simulators).filter { $0.state.isRunning && before.contains($0.udid) }
    }

    private func cleanUp() {
        var udids = lock.withLock { mine }
        udids.formUnion(state()?.simulators.compactMap(\.udid) ?? [])
        if let listed = try? simctl.listDevices().simulators {
            udids.formUnion(listed.filter { $0.name.hasPrefix("simflock ") && !before.contains($0.udid) }.map(\.udid))
        }
        for udid in udids where !before.contains(udid) {
            _ = try? simctl.shutdown(udid)
            _ = try? simctl.delete(udid)
        }
        try? FileManager.default.removeItem(at: folder)
    }
}

/// Times one real step: how long `body` took, in seconds.
func seconds(_ body: () throws -> Void) rethrows -> Double {
    let start = Date()
    try body()
    return Date().timeIntervalSince(start)
}
