import Darwin
import Foundation

/// A fake `simctl` and a fake `simslim` for tier 2 tests. Not a product: never installed.
///
/// One binary, two tools, chosen by the name it runs under: a link named `simctl` acts as
/// simctl (point `SIMFLOCK_SIMCTL` at it), any other name as simslim (`SIMFLOCK_SIMSLIM`).
/// Its simulators live in `$SIMFLOCK_FAKESIM_HOME`:
///
///     state.json        the simulators (written under `fakesim.lock`, so many processes may call)
///     devicetypes.json  served for `list -j devicetypes` when present, else a small built-in list
///     runtimes.json     the same for `list -j runtimes`
///     control.json      switches, read on every call: {"delay": {"<step>": s}, "delayAfter": {…},
///                       "fail": {"<step>": "error" | "sandbox" | "sandbox-device-set"},
///                       "noTestingSet": true (every `--set testing` call fails as simctl does
///                       when `~/Library/Developer/XCTestDevices` does not exist),
///                       "notRunningTerminate": s (how long `terminate` of an app that is not
///                       running takes before it exits 3; 11 by default, as measured),
///                       "cut": ["<step>"] (a running in-process delay of that step ends now)}
///     calls.jsonl       one line per call, when it starts: {"tool","step","args","pid","time"} and
///                       "by":"test" when `SIMFLOCK_FAKESIM_CALLER` is `test` (a test's own setup)
///     ends.jsonl        one line per call that ended (exited, not killed): {"pid","time"}
///     notes.jsonl       {"note":"terminate-not-running","args",…}: a `terminate` of an app that was
///                       not running, which simflock's reset must never send; {"note":"created",
///                       "args":[name, udid, set]} for each simulator `create` made;
///                       {"note":"down","args":[udid, set],"time"} when a `shutdown` or `delete`
///                       took a simulator down (only those free memory in the checks)
///     delays.jsonl      one line per delay: {"step","pid"} and, for simslim, "sleeper": its delay
///                       runs `/bin/sleep` as a child in its process group, as SimSlim runs simctl;
///                       the fake simctl sleeps in-process, as the real one is a single process
///
/// A step is simctl's subcommand (`create`, `boot`, `bootstatus`, `shutdown`, `erase`, `delete`,
/// `listapps`, `spawn`, `terminate`, `status_bar`, `location`, `ui`, `install`, `launch`), a listing
/// (`list-devices`, `list-devicetypes`, `list-runtimes`), or SimSlim's (`on`, `verify`). A call
/// runs: delay, injected failure, the change under the lock, delayAfter, then its output. A
/// `boot` is the exception: it marks the simulator `Booting`, then delays, then `Booted`. So a
/// kill during `delayAfter` of `create` leaves a simulator whose UDID was never printed, and one
/// during `delayAfter` of `on` leaves it booted and slim, as a killed `simslim on` does.
@main
enum FakeSim {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let toolName = URL(filePath: CommandLine.arguments.first ?? "").lastPathComponent
        guard let home = ProcessInfo.processInfo.environment["SIMFLOCK_FAKESIM_HOME"], !home.isEmpty else {
            fail("simflock-fakesim: SIMFLOCK_FAKESIM_HOME is not set", code: 70)
        }
        let world = FakeWorld(home: URL(filePath: home, directoryHint: .isDirectory))
        // A call whose simflock was killed (an orphan) finishes as the real tool's would; its
        // output then goes nowhere, and it must still log its end rather than die of SIGPIPE.
        signal(SIGPIPE, SIG_IGN)
        // Every exit (not a kill) logs when the call ended, for the checks of what overlapped.
        atexit {
            guard let home = ProcessInfo.processInfo.environment["SIMFLOCK_FAKESIM_HOME"], !home.isEmpty else { return }
            FakeWorld(home: URL(filePath: home, directoryHint: .isDirectory))
                .append("ends.jsonl", ["pid": Int(getpid()), "time": Date().timeIntervalSince1970])
        }
        if toolName == "simctl" {
            FakeSimctl(world: world).run(arguments)
        } else {
            FakeSimSlimTool(world: world).run(arguments)
        }
    }

    static func out(_ text: String) {
        try? FileHandle.standardOutput.write(contentsOf: Data(text.utf8))
    }

    static func err(_ text: String) {
        try? FileHandle.standardError.write(contentsOf: Data(text.utf8))
    }

    static func fail(_ message: String, code: Int32) -> Never {
        err(message.hasSuffix("\n") ? message : message + "\n")
        exit(code)
    }
}

/// One simulator of the fake.
struct FakeDevice: Codable {
    var udid: String
    var name: String
    var deviceType: String
    var runtime: String
    /// `default` or `testing`.
    var set: String
    var state: String
    var lastUsedAt: String?
    /// Labels SimSlim disabled; nil for a stock simulator.
    var disabled: [String]?
    var userApps: [String] = []
    var running: [String] = []
    var settings: [String: String] = [:]
}

struct FakeState: Codable {
    var devices: [FakeDevice] = []
}

/// The fake's folder: state under a lock, switches, logs.
struct FakeWorld {
    let home: URL

    var stateFile: URL { home.appending(path: "state.json") }

    func path(_ name: String) -> String { home.appending(path: name).path(percentEncoded: false) }

    /// Runs `change` on the state under an exclusive `flock`, then writes it atomically.
    func withState<T>(_ change: (inout FakeState) -> T) -> T {
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let fd = open(path("fakesim.lock"), O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { FakeSim.fail("simflock-fakesim: cannot open its lock", code: 70) }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0, errno == EINTR {}
        defer { flock(fd, LOCK_UN) }
        var state = FakeState()
        if let data = try? Data(contentsOf: stateFile) {
            do {
                state = try JSONDecoder().decode(FakeState.self, from: data)
            } catch {
                // Never replace a state the fake cannot read: a test must see the damage.
                FakeSim.fail("simflock-fakesim: state.json is unreadable: \(error)", code: 70)
            }
        }
        let result = change(&state)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let temporary = home.appending(path: "state.json.tmp-\(getpid())")
        do {
            try encoder.encode(state).write(to: temporary)
            guard rename(temporary.path(percentEncoded: false), stateFile.path(percentEncoded: false)) == 0 else {
                FakeSim.fail("simflock-fakesim: cannot replace state.json", code: 70)
            }
        } catch {
            FakeSim.fail("simflock-fakesim: cannot write state: \(error)", code: 70)
        }
        return result
    }

    func readState() -> FakeState { withState { $0 } }

    func control() -> [String: Any] {
        guard let data = try? Data(contentsOf: home.appending(path: "control.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return object
    }

    private func seconds(_ table: String, _ step: String) -> Double? {
        (control()[table] as? [String: Any])?[step].flatMap { ($0 as? NSNumber)?.doubleValue }
    }

    /// A top-level number in `control.json`, such as `"notRunningTerminate": 0`.
    func seconds(_ name: String) -> Double? {
        (control()[name] as? NSNumber)?.doubleValue
    }

    /// A true switch in `control.json`, such as `"noTestingSet": true`.
    func flag(_ name: String) -> Bool {
        (control()[name] as? Bool) ?? false
    }

    func failure(for step: String) -> String? {
        (control()["fail"] as? [String: Any])?[step] as? String
    }

    /// Waits as the switch says. `child` false sleeps in-process, as `simctl` is one process
    /// (xcrun and Xcode's script exec it); true runs `/bin/sleep` as a child in the fake's
    /// process group, as SimSlim runs `simctl` children.
    func delay(_ step: String, after: Bool = false, child: Bool) {
        let table = after ? "delayAfter" : "delay"
        guard let seconds = seconds(table, step), seconds > 0 else { return }
        guard child else {
            append("delays.jsonl", ["step": step, "pid": Int(getpid())])
            // Reads `"cut"` as it sleeps, so a test ends a long delay of a step it lists there
            // (the call then goes on at once) after it checked what the delay shows.
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if (control()["cut"] as? [String])?.contains(step) == true { break }
                Thread.sleep(forTimeInterval: min(end.timeIntervalSinceNow, 0.05))
            }
            return
        }
        var pid: pid_t = 0
        let argv = ["sleep", String(format: "%.3f", seconds)]
        var cArgv: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
        defer { cArgv.forEach { free($0) } }
        // Only stdio reaches the sleeper (`POSIX_SPAWN_CLOEXEC_DEFAULT`), never a pipe of ours.
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for fd in Int32(0)...2 { posix_spawn_file_actions_addinherit_np(&actions, fd) }
        guard posix_spawn(&pid, "/bin/sleep", &actions, &attributes, &cArgv, environ) == 0 else {
            Thread.sleep(forTimeInterval: seconds)
            return
        }
        append("delays.jsonl", ["step": step, "pid": Int(getpid()), "sleeper": Int(pid)])
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
    }

    /// A line in `notes.jsonl`: something a test checks never happens (`terminate-not-running`).
    func note(_ what: String, arguments: [String]) {
        append("notes.jsonl", ["note": what, "args": arguments, "pid": Int(getpid()), "time": Date().timeIntervalSince1970])
    }

    func logCall(tool: String, step: String, arguments: [String]) {
        var line: [String: Any] = [
            "tool": tool, "step": step, "args": arguments, "pid": Int(getpid()), "time": Date().timeIntervalSince1970,
        ]
        if ProcessInfo.processInfo.environment["SIMFLOCK_FAKESIM_CALLER"] == "test" { line["by"] = "test" }
        append("calls.jsonl", line)
    }

    func append(_ name: String, _ object: [String: Any]) {
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        let fd = open(path(name), O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        _ = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        close(fd)
    }

    /// An injected failure, printed as the real tool would print it.
    func injectedFailure(_ kind: String, step: String, simslim: Bool) -> Never {
        switch kind {
        case "sandbox":
            FakeSim.fail(
                "CoreSimulatorService connection became invalid.  Simulator services will no longer be available.\n",
                code: 1
            )
        case "sandbox-device-set":
            FakeSim.fail(
                "Unable to locate device set: Error Domain=NSPOSIXErrorDomain Code=61 \"Connection refused\" "
                    + "UserInfo={NSLocalizedFailureReason=Failed to subscribe to notifications from "
                    + "CoreSimulatorService., NSLocalizedDescription=Failed to initialize simulator device set.}\n",
                code: 1
            )
        default:
            if simslim { FakeSim.fail("simslim: fakesim: injected failure at \(step)", code: 1) }
            FakeSim.fail(
                "An error was encountered processing the command (domain=com.apple.CoreSimulator.SimError, code=999):\n"
                    + "fakesim: injected failure at \(step)\n",
                code: 1
            )
        }
    }

    /// Delay, then the injected failure if one is set for this step.
    func before(_ step: String, simslim: Bool = false) {
        delay(step, child: simslim)
        if let kind = failure(for: step) { injectedFailure(kind, step: step, simslim: simslim) }
    }

    static func now() -> String {
        Date().formatted(.iso8601)
    }
}
