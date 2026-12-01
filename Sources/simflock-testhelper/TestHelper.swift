import Darwin
import Foundation
import SimflockCore

/// Drives the state lock and store from separate processes for the tier 2 tests. Not a product:
/// the shipped `simflock` gains no test-only command or flag.
///
///     simflock-testhelper hold <seconds> [--spawn-child]
///         Holds the lock through `StateStore`, prints `HELD pid=<pid> child=<pid>`, sleeps.
///         `--spawn-child` first starts `sh -c 'sleep 600 &'` through FoundationProcessRunner.
///     simflock-testhelper hold-leaky <seconds>
///         Control: locks a descriptor opened without O_CLOEXEC and starts the same child with
///         plain posix_spawn, which hands the lock to the child.
///     simflock-testhelper cycles <n>
///         n read-change-write cycles: read the simulator count, append one record.
///     simflock-testhelper acquire <deadline>
///         Takes and releases the lock; prints `{"waitedMs":…}`, or the error JSON on stderr.
///     simflock-testhelper identity
///         Prints its ancestry and agent identity as Core reads them, as one JSON line.
///     simflock-testhelper sim-churn <n>
///         Through `Simctl`: creates n simulators named `simflock churn <pid> <i>`, lists the
///         default set, deletes every second one; prints the UDIDs it kept, one JSON line.
///         Refuses to run unless `SIMFLOCK_SIMCTL` is set.
///     simflock-testhelper measure-inputs <dir>
///         For Scripts/measure-*.sh: writes each set's SimSlim profile as `<dir>/<set>.json` and
///         prints tab-separated lines `device <id> <name>`, `runtime <id> <name>` (the automatic
///         default device and its newest runtime, from real `simctl`), `prepareLimit <n>` and
///         `set <name> <costGB> <profile path>`, so the scripts measure simflock's own catalog.
///
/// The state folder comes from `SIMFLOCK_HOME`; `simctl` from `SIMFLOCK_SIMCTL` (the fake backend).
@main
enum TestHelper {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard let command = arguments.first else { usage() }
        do {
            switch command {
            case "hold":
                try hold(seconds: double(arguments, 1), spawnChild: arguments.contains("--spawn-child"))
            case "hold-leaky":
                try holdLeaky(seconds: double(arguments, 1))
            case "cycles":
                try cycles(Int(double(arguments, 1)))
            case "acquire":
                try acquire(deadline: double(arguments, 1))
            case "identity":
                identity()
            case "sim-churn":
                try simChurn(Int(double(arguments, 1)))
            case "measure-inputs":
                guard arguments.count == 2 else { usage() }
                try measureInputs(folder: arguments[1])
            default:
                usage()
            }
        } catch {
            let failure = Output.simflockError(for: error)
            Output.writeStderr(Output.errorLine(failure))
            exit(failure.exitCode)
        }
        exit(0)
    }

    static func store(deadline: Double = StateLock.defaultDeadline) -> StateStore {
        StateStore(
            paths: Paths(environment: SystemEnvironment()),
            processTable: SystemProcessTable(),
            clock: SystemClock(),
            lockDeadline: deadline
        )
    }

    static func hold(seconds: Double, spawnChild: Bool) throws {
        try store().withLock { _ in
            var child = "0"
            if spawnChild {
                let result = try FoundationProcessRunner().run(ProcessRequest(
                    executable: URL(filePath: "/bin/sh"),
                    arguments: ["-c", "sleep 600 </dev/null >/dev/null 2>&1 & echo $!"]
                ))
                child = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            say("HELD pid=\(getpid()) child=\(child)")
            Thread.sleep(forTimeInterval: seconds)
        }
    }

    static func holdLeaky(seconds: Double) throws {
        let folder = Paths(environment: SystemEnvironment()).stateFolder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lockPath = folder.appending(path: StateStore.lockFileName).path(percentEncoded: false)
        let fd = open(lockPath, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0, flock(fd, LOCK_EX) == 0 else { fatalError("cannot lock \(lockPath)") }

        let pidFile = lockPath + ".child"
        let argv = ["sh", "-c", "sleep 600 </dev/null >/dev/null 2>&1 & echo $! > '\(pidFile)'"]
        var cArgv: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
        defer { cArgv.forEach { free($0) } }
        // Plain `posix_spawn` leaks the lock on purpose, and only the lock: every other
        // descriptor is closed (`POSIX_SPAWN_CLOEXEC_DEFAULT`), the lock and stdio inherited.
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for inherited in [0, 1, 2, fd] { posix_spawn_file_actions_addinherit_np(&actions, inherited) }
        var shell: pid_t = 0
        guard posix_spawn(&shell, "/bin/sh", &actions, &attributes, &cArgv, environ) == 0 else { fatalError("posix_spawn failed") }
        var exitStatus: Int32 = 0
        waitpid(shell, &exitStatus, 0)
        let child = (try? String(contentsOfFile: pidFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
        say("HELD pid=\(getpid()) child=\(child)")
        Thread.sleep(forTimeInterval: seconds)
    }

    static func cycles(_ count: Int) throws {
        let store = store()
        for _ in 0..<count {
            try store.withLock { state in
                let next = state.simulators.count + 1
                // Widen the window between read and write, where a lost update would happen.
                usleep(2_000)
                state.simulators.append(SimulatorRecord(
                    name: "simflock counter \(next)", set: "base", deviceType: "test.device", runtime: "test.runtime"
                ))
            }
        }
    }

    static func acquire(deadline: Double) throws {
        let started = ContinuousClock.now
        try store(deadline: deadline).withLock { _ in }
        let waited = started.duration(to: .now)
        let milliseconds = Int(waited.components.seconds * 1000 + waited.components.attoseconds / 1_000_000_000_000_000)
        say(JSONValue.object([("waitedMs", .int(milliseconds))]).compact)
    }

    static func identity() {
        let table = SystemProcessTable()
        let ancestry = Ancestry(from: table.currentPID, in: table)
        let identity = AgentIdentity.resolve(environment: SystemEnvironment(), processTable: table)
        func optional(_ value: String?) -> JSONValue { value.map(JSONValue.string) ?? .null }
        let chain = ancestry.chain.map { entry in
            JSONValue.object([
                ("pid", .int(Int(entry.pid))),
                ("ppid", .int(Int(entry.parentPID))),
                ("start", .int(Int(entry.startMicroseconds))),
                ("name", .string(entry.name)),
            ])
        }
        let owner = identity.owner.map { JSONValue.object([("pid", .int(Int($0.pid))), ("start", .int(Int($0.startMicroseconds)))]) }
        say(JSONValue.object([
            ("chain", .array(chain)),
            ("end", .string(String(describing: ancestry.end))),
            ("kind", .string(identity.kind.rawValue)),
            ("session", optional(identity.session)),
            ("agent", optional(identity.agent)),
            ("owner", owner ?? .null),
        ]).compact)
    }

    static func simChurn(_ count: Int) throws {
        // Run by hand without the fake, it would create real simulators.
        guard let fake = SystemEnvironment().value(Simctl.overrideVariable), !fake.isEmpty else {
            throw SimflockError(.usage, message: "sim-churn runs only against a fake: set \(Simctl.overrideVariable).")
        }
        let simctl = Simctl(runner: FoundationProcessRunner(), environment: SystemEnvironment())
        var created: [String] = []
        for index in 0..<count {
            created.append(try simctl.create(
                name: "simflock churn \(getpid()) \(index)",
                deviceType: "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro",
                runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-2"
            ))
        }
        let listed = Set(try simctl.listDevices().simulators.map(\.udid))
        guard created.allSatisfy(listed.contains) else {
            throw SimflockError(.internal, message: "a created simulator is missing from the listing")
        }
        var kept: [String] = []
        for (index, udid) in created.enumerated() {
            if index.isMultiple(of: 2) {
                guard try simctl.delete(udid) == .deleted else {
                    throw SimflockError(.internal, message: "\(udid) vanished before its delete")
                }
            } else {
                kept.append(udid)
            }
        }
        say(JSONValue.object([("kept", .array(kept.map(JSONValue.string)))]).compact)
    }

    static func measureInputs(folder: String) throws {
        let simctl = Simctl(runner: FoundationProcessRunner(), environment: SystemEnvironment())
        let catalog = try simctl.catalog()
        guard let device = catalog.automaticDefaultDevice(),
              let runtime = catalog.runtimes(supporting: device.identifier).first
        else { throw SimflockError(.setup, message: "No iPhone device type with a usable iOS runtime.") }
        let directory = URL(filePath: folder, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        say("device\t\(device.identifier)\t\(device.name)")
        say("runtime\t\(runtime.identifier)\t\(runtime.name)")
        say("prepareLimit\t\(PoolLimits.prepareLimit)")
        for set in ServiceSet.allCases {
            let file = directory.appending(path: "\(set.rawValue).json", directoryHint: .notDirectory)
            try Data(set.profile.fileContents).write(to: file, options: .atomic)
            say("set\t\(set.rawValue)\t\(set.costGB)\t\(file.path(percentEncoded: false))")
        }
    }

    static func say(_ line: String) {
        Output.writeStdout(line + "\n")
    }

    static func double(_ arguments: [String], _ index: Int) -> Double {
        guard index < arguments.count, let value = Double(arguments[index]) else { usage() }
        return value
    }

    static func usage() -> Never {
        Output.writeStderr("usage: simflock-testhelper hold|hold-leaky|cycles|acquire|sim-churn <number> [--spawn-child] | identity | measure-inputs <dir>\n")
        exit(64)
    }
}
