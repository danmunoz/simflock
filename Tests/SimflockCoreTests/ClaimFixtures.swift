import Foundation
import SimflockCore
import SimflockTestSupport
import Synchronization

/// An in-memory `simctl` and `simslim` behind a `FakeProcessRunner`, for tier 1 claim tests.
/// SimSlim's profile decides nothing here: `on` makes a simulator slim, `verify` reports the
/// simulator's `services` (`slim`, `stock`, `drifted`).
final class SimWorld: Sendable {
    struct Device: Sendable, Equatable {
        var udid: String
        var name: String
        var state: SimulatorState
        var services: Services = .stock
        var deviceType = Pool.deviceType
        var runtime = Pool.runtime
        /// Installed user apps, and the ones running.
        var userApps: [String] = []
        var running: [String] = []
        /// The reset's settings as last set (`status_bar`, `location`, `appearance`, …).
        var settings: [String: String] = [:]
    }

    enum Services: Sendable, Equatable { case stock, slim, drifted }

    /// `simslim` is this path (any executable file; nothing runs it).
    static let simslimPath = "/usr/bin/true"

    let devices: Mutex<[Device]>
    /// Every call as `tool step udid?`, for example `simslim on 00000000-…`.
    let log = Mutex<[String]>([])
    /// Every call's arguments after the tool (no `simctl` prefix), listings left out.
    let arguments = Mutex<[[String]]>([])
    /// Runs before a call is answered, with its `tool step` and arguments: a test changes the
    /// world or the state there (a deletion by hand, a racer).
    let before: Mutex<(@Sendable (String, [String]) -> Void)?> = Mutex(nil)
    /// Calls that fail, by `tool step` or `tool step udid`.
    let failing = Mutex<Set<String>>([])
    /// Calls that hang past their time limit, by `tool step`: answered as a timed-out child.
    let hanging = Mutex<Set<String>>([])
    /// Calls ended by a signal from outside (SIGKILL), by `tool step`: nothing changes.
    let killed = Mutex<Set<String>>([])
    /// The time limit each call was given, by `tool step`, the last one kept.
    let timeouts = Mutex<[String: Double]>([:])
    /// How many `verify` calls report drift before the simulator reads slim again.
    let driftOnVerify = Mutex(0)
    let counter = Mutex(0)

    init(_ devices: [Device] = []) {
        self.devices = Mutex(devices)
    }

    func device(_ udid: String) -> Device? { devices.withLock { $0.first { $0.udid == udid } } }

    func calls(_ prefix: String) -> [String] { log.withLock { $0.filter { $0.hasPrefix(prefix) } } }

    var steps: [String] {
        log.withLock { $0.filter { !$0.hasPrefix("simctl list ") }.map { $0.split(separator: " ").prefix(2).joined(separator: " ") } }
    }

    func handle(_ request: ProcessRequest) throws -> ProcessResult {
        let isSimSlim = request.executable.path(percentEncoded: false) == Self.simslimPath
        let arguments = isSimSlim ? request.arguments : Array(request.arguments.dropFirst())
        if arguments.first == "--set" {
            return ProcessResult(stdout: Pool.listingJSON([]))
        }
        if isSimSlim, arguments == ["--version"] { return ProcessResult(stdout: Data("simslim 0.15.0\n".utf8)) }
        let tool = isSimSlim ? "simslim" : "simctl"
        let step = arguments.first == "list" ? "list \(arguments.last ?? "")" : (arguments.first ?? "")
        let call = "\(tool) \(step)"
        log.withLock { $0.append(([call] + (arguments.count > 1 && arguments.first != "list" ? [arguments[1]] : [])).joined(separator: " ")) }
        if arguments.first != "list" { self.arguments.withLock { $0.append(arguments) } }
        before.withLock { $0 }?(call, arguments)
        if let timeout = request.timeout { timeouts.withLock { $0[call] = timeout } }
        if hanging.withLock({ $0.contains(call) }) {
            return ProcessResult(status: SIGKILL, signaled: true, timedOut: true)
        }
        if killed.withLock({ $0.contains(call) }) {
            return ProcessResult(status: SIGKILL, signaled: true)
        }
        let target = arguments.count > 1 ? "\(call) \(arguments[1])" : call
        if failing.withLock({ $0.contains(call) || $0.contains(target) }) {
            return ProcessResult(status: 1, stderr: Data("injected failure of \(call)\n".utf8))
        }
        switch (tool, arguments.first ?? "") {
        case ("simctl", "list"):
            switch arguments.last {
            case "devicetypes": return ProcessResult(stdout: Fixture.data("simctl/devicetypes.json"))
            case "runtimes": return ProcessResult(stdout: Fixture.data("simctl/runtimes.json"))
            default:
                let listed = devices.withLock { $0 }.map {
                    ListedSimulator(udid: $0.udid, name: $0.name, state: $0.state, deviceType: $0.deviceType, runtime: $0.runtime)
                }
                return ProcessResult(stdout: Pool.listingJSON(listed))
            }
        case ("simctl", "create"):
            let udid = counter.withLock { count in
                count += 1
                return String(format: "00000000-0000-4000-8000-%012d", 900 + count)
            }
            devices.withLock {
                $0.append(Device(udid: udid, name: arguments[1], state: .shutdown, deviceType: arguments[2], runtime: arguments[3]))
            }
            return ProcessResult(stdout: Data("\(udid)\n".utf8))
        case ("simctl", "boot"):
            return change(arguments[1]) { device in
                guard device.state == .shutdown else { return "Unable to boot device in current state: \(device.state)" }
                device.state = .booted
                return nil
            }
        case ("simctl", "bootstatus"):
            return change(arguments[1]) { device in
                device.state = .booted
                return nil
            }
        case ("simctl", "shutdown"):
            return change(arguments[1]) { device in
                guard device.state != .shutdown else { return "Unable to shutdown device in current state: Shutdown" }
                device.state = .shutdown
                device.running = []
                return nil
            }
        case ("simctl", "delete"):
            let found = devices.withLock { list in
                guard let index = list.firstIndex(where: { $0.udid == arguments[1] }) else { return false }
                list.remove(at: index)
                return true
            }
            return found ? ProcessResult() : ProcessResult(status: 148, stderr: Data("Invalid device: \(arguments[1])\n".utf8))
        case ("simctl", "erase"):
            return change(arguments[1]) { device in
                guard device.state == .shutdown else { return "Unable to erase contents and settings in current state: \(device.state)" }
                device.userApps = []
                device.settings = [:]
                return nil
            }
        case ("simctl", "listapps"):
            guard let device = device(arguments[1]) else { return ProcessResult(status: 148, stderr: Data("Invalid device\n".utf8)) }
            var text = "{\n    \"com.apple.Preferences\" = { ApplicationType = System; CFBundleIdentifier = \"com.apple.Preferences\"; };\n"
            for app in device.userApps {
                text += "    \"\(app)\" = { ApplicationType = User; CFBundleIdentifier = \"\(app)\"; };\n"
            }
            return ProcessResult(stdout: Data((text + "}\n").utf8))
        case ("simctl", "spawn"):
            guard let device = device(arguments[1]), device.state == .booted else {
                return ProcessResult(status: 149, stderr: Data("Unable to lookup in current state\n".utf8))
            }
            let lines = device.userApps.map { app in "\(device.running.contains(app) ? "700" : "-")\t0\tUIKitApplication:\(app)[0a1b][rb-legacy]" }
            return ProcessResult(stdout: Data((["PID\tStatus\tLabel"] + lines).joined(separator: "\n").utf8))
        case ("simctl", "terminate"):
            let bundle = arguments[2]
            var stopped = false
            let result = change(arguments[1]) { device in
                guard let index = device.running.firstIndex(of: bundle) else { return nil }
                device.running.remove(at: index)
                stopped = true
                return nil
            }
            return stopped || !result.succeeded ? result : ProcessResult(status: 3, stderr: Data("found nothing to terminate\n".utf8))
        case ("simctl", "status_bar"), ("simctl", "location"), ("simctl", "ui"):
            let key = arguments[0] == "ui" ? arguments[2] : arguments[0]
            let value = arguments[0] == "ui" ? arguments[3] : arguments[2]
            return change(arguments[1]) { device in
                guard device.state == .booted else { return "Unable to \(key) in current state: \(device.state)" }
                device.settings[key] = value == "clear" ? nil : value
                return nil
            }
        case ("simslim", "on"):
            return change(arguments[1]) { device in
                device.services = .slim
                device.state = .booted
                return nil
            }
        case ("simslim", "verify"):
            guard let device = device(arguments[1]) else { return ProcessResult(status: 1, stderr: Data("simslim: no simulator\n".utf8)) }
            guard device.state == .booted else {
                return ProcessResult(status: 1, stderr: Data("simslim: simulator must be booted to read its state (it is \(device.state))\n".utf8))
            }
            let drift = driftOnVerify.withLock { count in
                defer { count = max(0, count - 1) }
                return count > 0
            }
            if device.services == .slim, !drift { return ProcessResult(stdout: Data(#"{"udid":"x","ok":true}"#.utf8)) }
            return ProcessResult(status: 1, stdout: Data(#"{"udid":"x","ok":false,"missing":["com.apple.a"]}"#.utf8))
        default:
            return ProcessResult(status: 64, stderr: Data("unexpected \(tool) \(arguments)\n".utf8))
        }
    }

    private func change(_ udid: String, _ body: (inout Device) -> String?) -> ProcessResult {
        let problem: String?? = devices.withLock { list in
            guard let index = list.firstIndex(where: { $0.udid == udid }) else { return .none }
            return .some(body(&list[index]))
        }
        guard let problem else { return ProcessResult(status: 148, stderr: Data("Invalid device: \(udid)\n".utf8)) }
        if let problem { return ProcessResult(status: 149, stderr: Data("\(problem)\n".utf8)) }
        return ProcessResult()
    }
}

/// A clock that moves only when told to, and runs `onSleep` at each sleep (a racer finishing).
final class SteppingClock: Clock {
    private let current: Mutex<Date>
    let onSleep: Mutex<(@Sendable () -> Void)?> = Mutex(nil)
    let slept = Mutex<[Double]>([])

    init(now: Date = Pool.now) { current = Mutex(now) }

    func now() -> Date { current.withLock { $0 } }

    func sleep(seconds: Double) {
        slept.withLock { $0.append(seconds) }
        advance(seconds)
        onSleep.withLock { $0 }?()
    }

    func advance(_ seconds: Double) { current.withLock { $0 = $0.addingTimeInterval(seconds) } }
}

/// One claim test's world: a scratch state folder, a checkout, the fake backend, a clock and a
/// process table holding simflock (`Pool.me`) and an agent (`Pool.agent`).
struct ClaimBench {
    let scratch = ScratchFolder()
    let sims: SimWorld
    let clock = SteppingClock()
    let table = Pool.table(Pool.agent)
    var variables: [String: String] = [:]
    var timing = Timing.standard
    /// The RAM the ceiling is 75 % of (when that is above the budget).
    var physicalMemoryBytes: UInt64 = 32 << 30
    /// The pressure level every pass reads; nil lets every claim through.
    var pressure: MemoryPressure?
    /// The folder commands run in, when not `checkout` (another checkout sharing this state).
    var directory: String?

    init(_ devices: [SimWorld.Device] = []) {
        sims = SimWorld(devices)
        scratch.folder("checkout")
    }

    var checkout: String { scratch.path("checkout") }

    var dependencies: Dependencies {
        var all = [Paths.homeVariable: scratch.path("home"), Paths.configVariable: scratch.path("config.json"),
                   SimSlim.overrideVariable: SimWorld.simslimPath]
        all.merge(variables) { $1 }
        let environment = FakeEnvironment(
            variables: all, homeDirectory: URL(filePath: scratch.path), currentDirectory: URL(filePath: directory ?? checkout)
        )
        let sims = sims
        return Dependencies(
            environment: environment, processTable: table, runner: FakeProcessRunner { try sims.handle($0) }, clock: clock,
            physicalMemoryBytes: physicalMemoryBytes, freeDiskBytes: { nil }, memoryPressure: { [pressure] in pressure },
            timing: timing
        )
    }

    var store: StateStore { dependencies.stateStore }

    func state() throws -> State { try store.withLock { $0 } }

    func write(_ state: State) throws { try store.withLock { $0 = state } }

    func events() -> [[String: Any]] {
        let text = (try? String(contentsOfFile: scratch.path("home/events.jsonl"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }

    func release(_ arguments: ReleaseArguments = ReleaseArguments()) throws -> ReleaseResult {
        try ReleaseCommand.run(dependencies, arguments: arguments, commandLine: "simflock release")
    }

    /// Runs `claim` with these arguments; IDs come from `ids` in turn, then `0x0001` upward.
    func claim(_ arguments: ClaimArguments = ClaimArguments(), ids: [UInt32] = []) throws -> ClaimResult {
        let queue = Mutex(ids)
        let next = Mutex<UInt32>(1)
        return try ClaimCommand.run(dependencies, arguments: arguments, commandLine: "simflock claim") {
            queue.withLock { $0.isEmpty ? nil : $0.removeFirst() } ?? next.withLock { value in
                defer { value &+= 1 }
                return value
            }
        }
    }

    /// The key `claim` gives in this checkout.
    func key(name: String? = nil, identity: String? = nil) -> ClaimKey {
        ClaimKey(checkout: checkout, set: "base", name: name, identity: identity)
    }

    static func record(_ device: SimWorld.Device, slimmed: Bool = true, lastCheckout: String? = nil, lastUsed: Date? = nil) -> SimulatorRecord {
        SimulatorRecord(
            udid: device.udid, name: device.name, set: "base", deviceType: device.deviceType, runtime: device.runtime,
            lastUsed: lastUsed, lastCheckout: lastCheckout, slimmed: slimmed
        )
    }

    static func device(_ number: Int, _ state: SimulatorState, services: SimWorld.Services = .slim) -> SimWorld.Device {
        SimWorld.Device(udid: Pool.udid(number), name: "simflock base \(number)", state: state, services: services)
    }
}
