import Foundation
import SimflockCore
import SimflockTestSupport

/// A hermetic world for running the built `simflock` binary: the fake simulator backend, a fresh
/// `SIMFLOCK_HOME`, and `SIMFLOCK_CONFIG` pointing at a file of the test's own, so the user's
/// real state folder and `~/.config/simflock/config.json` never reach a test.
final class CommandWorld: @unchecked Sendable {
    static let deviceType = "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro"
    static let runtime = "com.apple.CoreSimulator.SimRuntime.iOS-27-2"

    let backend: FakeBackend
    let home: TemporaryHome
    /// The checkout every command runs in: a folder outside git, at its physical path.
    let checkout = ScratchFolder(prefix: "simflock-checkout")

    var configFile: URL { backend.root.appending(path: "config.json") }
    var stateFile: URL { home.url.appending(path: StateStore.stateFileName) }

    /// The RAM simflock is told the Mac has (`SIMFLOCK_PHYSICAL_MEMORY_GB`); nil keeps the
    /// launcher's (`SimflockLauncher.testRAMGB`). A test of the ceiling passes a small one, so the
    /// ceiling (the budget or 75 % of the RAM, whichever is higher) is the budget.
    let ramGB: Double?

    /// `config` is written as the config file. The default fixes the budget at 64 GB, room for
    /// every test that is not about the budget; budget tests pass their own.
    init(config: String = #"{"memoryBudgetGB": 64}"#, ramGB: Double? = nil) throws {
        backend = try FakeBackend()
        home = try TemporaryHome()
        self.ramGB = ramGB
        try Data(config.utf8).write(to: configFile)
    }

    /// The fake's variables and the RAM override, under every run's own `extra`.
    var variables: [String: String] {
        var variables = backend.fakeVariables.merging(ramGB.map { [SystemMemory.overrideVariable: String($0)] } ?? [:]) { $1 }
        if FileManager.default.fileExists(atPath: pressureFile.path(percentEncoded: false)) {
            variables[SystemMemoryPressure.overrideVariable] = pressureFile.path(percentEncoded: false)
        }
        return variables
    }

    /// This world's memory-pressure file, once a test sets a level; until then every run reads
    /// the launcher's shared normal one.
    var pressureFile: URL { configFile.deletingLastPathComponent().appending(path: "memory-pressure") }

    /// Sets the memory pressure simflock reads from now on (1 normal, 2 warn, 4 critical).
    func setPressure(_ level: MemoryPressure) throws {
        try Data("\(level.rawValue)\n".utf8).write(to: pressureFile)
    }

    static var agentVariables: [String] { SimflockLauncher.agentVariables }

    /// Where `simflock` keeps its state and finds its config and simulator tools in this world.
    var hermetic: SimflockLauncher.Hermetic {
        SimflockLauncher.Hermetic(home: home.url, config: configFile, simctl: backend.simctlPath, simslim: backend.simslimPath)
    }

    /// What `simflock` runs with: the fake's own variables, then the hermetic four.
    var environment: [String: String] {
        SimflockLauncher.environment(hermetic, extra: variables)
    }

    /// Runs `simflock` to completion in this world's checkout, or in `directory`.
    func run(
        _ arguments: [String], timeout: Double = 60, extra: [String: String] = [:], in directory: URL? = nil, input: Data? = nil
    ) throws -> ProcessResult {
        try SimflockLauncher.run(
            arguments, hermetic, extra: variables.merging(extra) { $1 }, timeout: timeout,
            currentDirectory: directory ?? checkout.url, input: input
        )
    }

    /// Starts `simflock` in the background, in this world's checkout or in `directory`.
    func start(_ arguments: [String], extra: [String: String] = [:], in directory: URL? = nil) throws -> BackgroundProcess {
        try SimflockLauncher.start(
            arguments, hermetic, extra: variables.merging(extra) { $1 }, currentDirectory: directory ?? checkout.url
        )
    }

    /// Installs `apps` on a fake simulator and launches `running` of them, as an agent would.
    func install(_ udid: String, apps: [String], running: [String] = []) throws {
        for app in apps { try backend.runSimctl(["install", udid, app]) }
        for app in running { try backend.runSimctl(["launch", udid, app]) }
    }

    /// One fake simulator's entry (`running`, `userApps`, `settings`, `state`, …).
    func device(_ udid: String) throws -> [String: Any] {
        try backend.stateDevices().first { $0["udid"] as? String == udid } ?? [:]
    }

    /// A fake simulator in the default set; returns its UDID.
    @discardableResult
    func createSimulator(_ name: String, booted: Bool) throws -> String {
        let created = try backend.runSimctl(["create", name, Self.deviceType, Self.runtime])
        let udid = created.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        if booted { try backend.runSimctl(["boot", udid]) }
        return udid
    }

    /// The fake's state of one simulator (`Booted`, `Shutdown`, …).
    func simulatorState(_ udid: String) throws -> String? {
        try backend.stateDevices().first { $0["udid"] as? String == udid }?["state"] as? String
    }

    /// This world's state store, taken from the test process under the real lock, as another
    /// simflock would: for a change while simflock processes run.
    var store: StateStore {
        StateStore(
            paths: Paths(environment: FakeEnvironment(variables: [Paths.homeVariable: home.url.path(percentEncoded: false)])),
            processTable: SystemProcessTable(), clock: SystemClock()
        )
    }

    func writeState(_ state: State) throws {
        try StateCoding.encode(state).write(to: stateFile)
    }

    func readState() throws -> State {
        try StateCoding.decode(Data(contentsOf: stateFile), file: stateFile)
    }

    /// The lines of `events.jsonl`.
    func events() -> [[String: Any]] {
        let text = (try? String(contentsOf: home.url.appending(path: EventLog.fileName), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }

    /// The fake `simctl shutdown` calls, as their UDIDs.
    func shutdownCalls() -> [String] {
        backend.log("calls.jsonl").filter { $0["step"] as? String == "shutdown" }.compactMap { ($0["args"] as? [String])?.last }
    }

    /// A pool record for a fake simulator.
    static func record(udid: String, name: String, warmSince: Date? = nil) -> SimulatorRecord {
        SimulatorRecord(
            udid: udid, name: name, set: "base", deviceType: deviceType, runtime: runtime, slimmed: true, warmSince: warmSince
        )
    }

    /// Now, in whole milliseconds, moved by `seconds`.
    static func now(_ seconds: Double = 0) -> Date {
        Milliseconds.canonical(Date().addingTimeInterval(seconds))
    }

    /// The test process itself, as a claim owner that stays alive through the test.
    static var liveOwner: ProcessRef { SystemProcessTable().currentProcess() }

    /// A PID above macOS's limit (99 999): always gone.
    static let goneOwner = ProcessRef(pid: 999_999, startMicroseconds: 1)

    /// The one stdout line of a successful command, decoded.
    static func object(_ result: ProcessResult) throws -> [String: Any] {
        let text = result.stdoutText
        guard text.hasSuffix("\n"), !text.dropLast().contains("\n"),
              let object = try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any]
        else { throw CommandWorldError.notOneJSONObject(text) }
        return object
    }

    /// Polls `condition` every 20 ms for up to `timeout` seconds.
    static func waitUntil(timeout: Double, _ condition: () throws -> Bool) rethrows -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try condition() { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return try condition()
    }
}

enum CommandWorldError: Error {
    case notOneJSONObject(String)
}
