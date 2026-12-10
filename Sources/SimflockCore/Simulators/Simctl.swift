import Foundation
import Synchronization

/// The `simctl` calls simflock makes. It decides nothing about when to make them.
///
/// Runs `/usr/bin/xcrun simctl …`, so it follows the selected Xcode and the caller's
/// `DEVELOPER_DIR`, which it never sets. `xcrun` execs Xcode's `simctl` script, which execs
/// CoreSimulator's `simctl`: one PID. A timeout kills that PID only, because the script can run
/// `xcodebuild -runFirstLaunch` in the foreground after an Xcode update, and killing the group
/// would cut that install short.
public struct Simctl: Sendable {
    /// Replaces the `simctl` command with an executable called with simctl's own arguments.
    /// Test-only: the tests point it at `simflock-fakesim`.
    public static let overrideVariable = "SIMFLOCK_SIMCTL"
    /// A listing past this many seconds is `simctl_timeout`. A hang guard: listings took up to
    /// 10.1 s on a Mac slowed by a security scanner (2026-12-02). `StateLock.defaultDeadline`
    /// stays at twice this, since a listing runs under the lock.
    public static let listingTimeout = 30.0
    static let xcrun = URL(filePath: "/usr/bin/xcrun")

    let tool: SimulatorTool
    let listingTimeout: Double
    let callTimeouts: CallTimeouts

    /// Time limits of every call but the listings, SimSlim's included. A call past its limit is
    /// ended like a listing (SIGTERM, SIGKILL 1 s later) and is a failed step, so a wedged
    /// simulator cannot hang a `release`, or hold a prepare slot.
    public struct CallTimeouts: Sendable, Equatable {
        public var reset: Double
        public var shutdown: Double
        public var erase: Double
        public var delete: Double
        public var create: Double
        public var boot: Double
        public var slim: Double
        public var verify: Double

        public init(_ timing: Timing = .standard) {
            reset = timing.resetCallTimeout
            shutdown = timing.shutdownTimeout
            erase = timing.eraseTimeout
            delete = timing.deleteTimeout
            create = timing.createTimeout
            boot = timing.bootTimeout
            slim = timing.slimTimeout
            verify = timing.verifyTimeout
        }
    }

    /// `childEnvironment` nil inherits simflock's environment, as the shipped tool does; tests pass
    /// one to reach a fake backend from inside the test process.
    public init(
        runner: any ProcessRunner, environment: some Environment, childEnvironment: [String: String]? = nil,
        listingTimeout: Double = Simctl.listingTimeout, callTimeouts: CallTimeouts = CallTimeouts()
    ) {
        self.callTimeouts = callTimeouts
        if let override = SimulatorTool.overridePath(Self.overrideVariable, environment: environment) {
            tool = SimulatorTool(
                name: "simctl", executable: override, prefix: [], runner: runner, childEnvironment: childEnvironment,
                killScope: .child
            )
        } else {
            tool = SimulatorTool(
                name: "simctl", executable: Self.xcrun, prefix: ["simctl"], runner: runner,
                childEnvironment: childEnvironment, killScope: .child
            )
        }
        self.listingTimeout = listingTimeout
    }

    /// The executable simflock runs for `simctl`.
    public var executable: URL { tool.executable }

    // MARK: Listings

    /// `simctl list -j devices`, or `simctl --set testing list -j devices`. A testing set that
    /// does not exist yet (no `~/Library/Developer/XCTestDevices`) is an empty listing: simctl
    /// exits 1 with `Provided set path does not exist: <path>` and creates nothing. Every other
    /// failure stays an error.
    public func listDevices(_ set: DeviceSet = .default) throws(SimflockError) -> DeviceListing {
        let arguments = Self.listDevicesArguments(set)
        let result = try runListing(arguments)
        if !result.succeeded {
            if set == .testing, result.stderrText.contains(Self.missingSetText) {
                return DeviceListing(set: .testing, simulators: [])
            }
            throw tool.failure(.internal, arguments, result)
        }
        return try DeviceListing.parse(result.stdout, set: set)
    }

    /// What simctl prints for a `--set` folder that does not exist.
    static let missingSetText = "Provided set path does not exist"

    /// Both device sets, listed concurrently, so a command holds the lock for one listing's time
    /// at most. When both fail, the default set's error is thrown.
    public func listBothSets() throws(SimflockError) -> (devices: DeviceListing, testing: DeviceListing) {
        let testing = ListingSlot()
        Thread.detachNewThread { [self] in
            testing.finish(Result { () throws(SimflockError) in try listDevices(.testing) })
        }
        let devices = Result { () throws(SimflockError) in try listDevices(.default) }
        let testingResult = testing.wait()
        return (try devices.get(), try testingResult.get())
    }

    static func listDevicesArguments(_ set: DeviceSet) -> [String] {
        switch set {
        case .default: ["list", "-j", "devices"]
        case .testing: ["--set", "testing", "list", "-j", "devices"]
        }
    }

    /// Device types and runtimes, from two listings under the same timeout.
    public func catalog() throws(SimflockError) -> DeviceCatalog {
        let types = try listing(["list", "-j", "devicetypes"])
        let runtimes = try listing(["list", "-j", "runtimes"])
        return try DeviceCatalog.parse(deviceTypes: types.stdout, runtimes: runtimes.stdout)
    }

    private func listing(_ arguments: [String]) throws(SimflockError) -> ProcessResult {
        let result = try runListing(arguments)
        guard result.succeeded else { throw tool.failure(.internal, arguments, result) }
        return result
    }

    /// A listing call: throws for a timeout and what `SimulatorTool.run` throws; any other exit
    /// is returned for the caller to read.
    private func runListing(_ arguments: [String]) throws(SimflockError) -> ProcessResult {
        let seconds = String(format: "%g", listingTimeout)
        let result = try tool.run(arguments, timeout: listingTimeout) {
            SimflockError(
                .simctlTimeout,
                message: "simctl took more than \(seconds) s to list simulators. The Mac is busy (a build, "
                    + "test clones or simulators preparing), or, after an Xcode update, the first simctl call is "
                    + "Xcode finishing its first-launch install; try again."
            )
        }
        return result
    }

    // MARK: Lifecycle

    /// `simctl create <name> <device type> <runtime>`; returns the new UDID. A device type or
    /// runtime simctl does not know is `setup`; any other failure is `prepare_failed`.
    public func create(name: String, deviceType: String, runtime: String) throws(SimflockError) -> String {
        let arguments = ["create", name, deviceType, runtime]
        let result = try timed(arguments, callTimeouts.create)
        guard result.succeeded else {
            let stderr = result.stderrText
            if stderr.contains("Invalid runtime") || stderr.contains("Invalid device type") {
                throw tool.failure(.setup, arguments, result, what: "Creating \(name)")
            }
            throw tool.failure(.prepareFailed, arguments, result, what: "Creating \(name)")
        }
        let udid = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard UUID(uuidString: udid) != nil else {
            throw SimflockError(.internal, message: "simctl create printed \"\(udid)\" instead of a UDID.")
        }
        return udid
    }

    public enum BootOutcome: Sendable, Equatable { case booted, alreadyBooted }

    /// `simctl boot <udid>`. Already booted, or booting (another process's boot, such as a killed
    /// `claim`'s orphaned one, got there first), is an outcome, not a failure: `bootstatus` waits
    /// for it.
    public func boot(_ udid: String) throws(SimflockError) -> BootOutcome {
        let arguments = ["boot", udid]
        let result = try timed(arguments, callTimeouts.boot)
        if result.succeeded { return .booted }
        let stderr = result.stderrText
        if stderr.contains("current state: Booted") || stderr.contains("current state: Booting") { return .alreadyBooted }
        throw tool.failure(.internal, arguments, result)
    }

    /// `simctl bootstatus <udid> -b`: boots it if needed and waits until it is ready. Without
    /// `-b`, bootstatus on a shut-down simulator waits for someone else to boot it.
    public func bootstatus(_ udid: String) throws(SimflockError) {
        let arguments = ["bootstatus", udid, "-b"]
        let result = try timed(arguments, callTimeouts.boot)
        guard result.succeeded else { throw tool.failure(.internal, arguments, result) }
    }

    public enum ShutdownOutcome: Sendable, Equatable { case shutDown, alreadyShutDown, notFound }

    /// `simctl shutdown <udid>`, within `callTimeouts.shutdown`.
    public func shutdown(_ udid: String) throws(SimflockError) -> ShutdownOutcome {
        let arguments = ["shutdown", udid]
        let result = try timed(arguments, callTimeouts.shutdown)
        if result.succeeded { return .shutDown }
        if result.stderrText.contains("current state: Shutdown") { return .alreadyShutDown }
        if Self.isInvalidDevice(result) { return .notFound }
        throw tool.failure(.internal, arguments, result)
    }

    /// `simctl erase <udid>`, within `callTimeouts.erase`; the simulator must be shut down.
    public func erase(_ udid: String) throws(SimflockError) {
        let arguments = ["erase", udid]
        let result = try timed(arguments, callTimeouts.erase)
        guard result.succeeded else { throw tool.failure(.internal, arguments, result) }
    }

    public enum DeleteOutcome: Sendable, Equatable { case deleted, notFound }

    /// `simctl delete <udid>` within `callTimeouts.delete`, never `delete all` or `delete
    /// unavailable`. simflock deletes only a simulator it recorded (an eviction, `doctor --fix`,
    /// `uninstall`), and `uninstall` the strays named like its own after listing them apart.
    public func delete(_ udid: String) throws(SimflockError) -> DeleteOutcome {
        let arguments = ["delete", udid]
        let result = try timed(arguments, callTimeouts.delete)
        if result.succeeded { return .deleted }
        if Self.isInvalidDevice(result) { return .notFound }
        throw tool.failure(.internal, arguments, result)
    }

    /// One call within `seconds`; past it, `internal` naming the call (a failed step to every
    /// caller: `prepare_failed` in a claim, a logged failure in a release).
    private func timed(_ arguments: [String], _ seconds: Double) throws(SimflockError) -> ProcessResult {
        try tool.timed(arguments, seconds, .internal)
    }

    /// simctl's "Invalid device: <udid>" (exit 148).
    static func isInvalidDevice(_ result: ProcessResult) -> Bool {
        result.stderrText.contains("Invalid device")
    }

    // MARK: Reset on release

    /// One step of the reset on release.
    public enum ResetStep: Sendable, Equatable {
        case terminate(bundleID: String)
        case statusBarClear
        case locationClear
        case appearanceLight
        case contentSizeLarge
        case increaseContrastOff

        public func arguments(udid: String) -> [String] {
            switch self {
            case let .terminate(bundleID): ["terminate", udid, bundleID]
            case .statusBarClear: ["status_bar", udid, "clear"]
            case .locationClear: ["location", udid, "clear"]
            case .appearanceLight: ["ui", udid, "appearance", "light"]
            case .contentSizeLarge: ["ui", udid, "content_size", "large"]
            case .increaseContrastOff: ["ui", udid, "increase_contrast", "disabled"]
            }
        }
    }

    /// The reset, in order: terminate each user app that runs, then the five settings. A user
    /// app that is not running is never terminated: simctl takes up to 11 s to say so.
    public static func resetSteps(userApps: [String], running: [String]) -> [ResetStep] {
        let running = Set(running)
        return userApps.filter(running.contains).map { ResetStep.terminate(bundleID: $0) }
            + [.statusBarClear, .locationClear, .appearanceLight, .contentSizeLarge, .increaseContrastOff]
    }

    /// Bundle IDs of the user apps installed (`simctl listapps`, `ApplicationType = User`), sorted.
    public func userApps(_ udid: String) throws(SimflockError) -> [String] {
        let arguments = ["listapps", udid]
        let result = try timed(arguments, callTimeouts.reset)
        guard result.succeeded else { throw tool.failure(.internal, arguments, result) }
        return try Self.parseUserApps(result.stdout)
    }

    /// `listapps` prints an old-style (OpenStep) property list, not JSON.
    static func parseUserApps(_ data: Data) throws(SimflockError) -> [String] {
        let plist: Any
        do {
            plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        } catch {
            throw SimflockError(.internal, message: "Cannot read the output of simctl listapps: \(error).")
        }
        guard let apps = plist as? [String: Any] else {
            throw SimflockError(.internal, message: "simctl listapps printed something other than a dictionary.")
        }
        return apps.compactMap { key, value in
            guard let info = value as? [String: Any], info["ApplicationType"] as? String == "User" else { return nil }
            return info["CFBundleIdentifier"] as? String ?? key
        }.sorted()
    }

    /// Bundle IDs of the apps running now, from `simctl spawn <udid> launchctl list`: a line
    /// `<pid>\t<status>\tUIKitApplication:<bundle ID>[<tag>]…` with a numeric PID is a running
    /// app; `-` for the PID is one that is not running. Sorted. The simulator must be booted.
    public func runningApps(_ udid: String) throws(SimflockError) -> [String] {
        let arguments = ["spawn", udid, "launchctl", "list"]
        let result = try timed(arguments, callTimeouts.reset)
        guard result.succeeded else { throw tool.failure(.internal, arguments, result) }
        return Self.parseRunningApps(result.stdoutText)
    }

    static let applicationLabelPrefix = "UIKitApplication:"

    static func parseRunningApps(_ text: String) -> [String] {
        var running: Set<String> = []
        for line in text.split(whereSeparator: \.isNewline) {
            let columns = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard columns.count >= 3, Int(columns[0].trimmingCharacters(in: .whitespaces)) != nil else { continue }
            let label = columns[2...].joined(separator: "\t")
            guard label.hasPrefix(applicationLabelPrefix) else { continue }
            let rest = label.dropFirst(applicationLabelPrefix.count)
            let bundle = rest.prefix { $0 != "[" }
            if !bundle.isEmpty { running.insert(String(bundle)) }
        }
        return running.sorted()
    }

    public enum ResetOutcome: Sendable, Equatable {
        case done
        /// `terminate` of an app that was not running: simctl exits 3 (ESRCH, "found nothing to
        /// terminate"). The exit code decides, not the text, which could change wording.
        case notRunning
    }

    /// Runs one reset step, within `callTimeouts.reset`.
    public func reset(_ step: ResetStep, udid: String) throws(SimflockError) -> ResetOutcome {
        let arguments = step.arguments(udid: udid)
        let result = try timed(arguments, callTimeouts.reset)
        if result.succeeded { return .done }
        if case .terminate = step, result.status == 3, !result.signaled { return .notRunning }
        throw tool.failure(.internal, arguments, result)
    }
}

/// Hands one listing's result from the thread that ran it to the one that waits for it.
private final class ListingSlot: Sendable {
    private let result = Mutex<Result<DeviceListing, SimflockError>?>(nil)
    private let done = DispatchSemaphore(value: 0)

    func finish(_ value: Result<DeviceListing, SimflockError>) {
        result.withLock { $0 = value }
        done.signal()
    }

    /// Blocks until `finish`; the listing has its own timeout, so this ends.
    func wait() -> Result<DeviceListing, SimflockError> {
        done.wait()
        return result.withLock { $0! }
    }
}
