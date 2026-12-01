import Foundation
import SimflockCore
import SimflockTestSupport

/// A fresh `simflock-fakesim` backend for one test: `bin/simctl` and `bin/simslim` linked to the
/// built fake, its state folder holding the recorded device types and runtimes. Removed when
/// the test ends.
final class FakeBackend: @unchecked Sendable {
    static let binary = BuiltProduct.url(named: "simflock-fakesim")

    let root: URL
    var home: URL { root.appending(path: "home", directoryHint: .isDirectory) }
    var simctlPath: URL { root.appending(path: "bin/simctl") }
    var simslimPath: URL { root.appending(path: "bin/simslim") }
    var profiles: URL { root.appending(path: "profiles", directoryHint: .isDirectory) }

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "simflock-fakesim-\(UUID().uuidString)")
        let manager = FileManager.default
        for folder in ["bin", "home", "profiles"] {
            try manager.createDirectory(at: root.appending(path: folder), withIntermediateDirectories: true)
        }
        try manager.createSymbolicLink(at: simctlPath, withDestinationURL: Self.binary)
        try manager.createSymbolicLink(at: simslimPath, withDestinationURL: Self.binary)
        try Fixture.data("simctl/devicetypes.json").write(to: home.appending(path: "devicetypes.json"))
        try Fixture.data("simctl/runtimes.json").write(to: home.appending(path: "runtimes.json"))
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// What a child needs besides the tool paths to reach this fake.
    var fakeVariables: [String: String] { ["SIMFLOCK_FAKESIM_HOME": home.path(percentEncoded: false)] }

    /// The environment of a child process that uses the fake directly (the test's own setup
    /// calls, the test helper). Its calls are logged `"by":"test"`; simflock's never are.
    var environment: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["SIMFLOCK_FAKESIM_HOME"] = home.path(percentEncoded: false)
        environment["SIMFLOCK_FAKESIM_CALLER"] = "test"
        environment[Simctl.overrideVariable] = simctlPath.path(percentEncoded: false)
        environment[SimSlim.overrideVariable] = simslimPath.path(percentEncoded: false)
        return environment
    }

    var coreEnvironment: FakeEnvironment {
        FakeEnvironment(variables: [
            Simctl.overrideVariable: simctlPath.path(percentEncoded: false),
            SimSlim.overrideVariable: simslimPath.path(percentEncoded: false),
        ])
    }

    func simctl(listingTimeout: Double = Simctl.listingTimeout) -> Simctl {
        Simctl(
            runner: FoundationProcessRunner(), environment: coreEnvironment, childEnvironment: environment,
            listingTimeout: listingTimeout
        )
    }

    func simslim(listingTimeout: Double = Simctl.listingTimeout) -> SimSlim {
        SimSlim(
            runner: FoundationProcessRunner(), environment: coreEnvironment, executableURL: nil,
            simctl: simctl(listingTimeout: listingTimeout), childEnvironment: environment
        )
    }

    /// Writes a profile in the catalog's `except`/`keep` form and returns its path.
    func profile(_ name: String, except: [String], keep: [String] = []) throws -> URL {
        let url = profiles.appending(path: "\(name).json")
        let object: [String: Any] = ["name": name, "except": except, "keep": keep]
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        return url
    }

    /// Replaces `control.json`: `delay`, `delayAfter` (seconds per step), `fail` (kind per step),
    /// `noTestingSet` (the testing set's folder does not exist) and `notRunningTerminate` (seconds a
    /// `terminate` of an app that is not running takes; the fake's default is the measured 11).
    /// `cut` ends a running in-process delay of those steps at once.
    func control(
        delay: [String: Double] = [:], delayAfter: [String: Double] = [:], fail: [String: String] = [:],
        noTestingSet: Bool = false, notRunningTerminate: Double? = nil, cut: [String] = []
    ) throws {
        var object: [String: Any] = [
            "delay": delay, "delayAfter": delayAfter, "fail": fail, "noTestingSet": noTestingSet, "cut": cut,
        ]
        if let notRunningTerminate { object["notRunningTerminate"] = notRunningTerminate }
        try JSONSerialization.data(withJSONObject: object).write(to: home.appending(path: "control.json"))
    }

    /// Runs the fake `simctl` directly, as a test sets up state simflock does not create.
    @discardableResult
    func runSimctl(_ arguments: [String]) throws -> ProcessResult {
        try FoundationProcessRunner().run(ProcessRequest(executable: simctlPath, arguments: arguments, environment: environment))
    }

    /// The lines of one of the fake's logs.
    func log(_ name: String) -> [[String: Any]] {
        guard let text = try? String(contentsOf: home.appending(path: name), encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
    }

    /// The fake's state file, decoded loosely.
    func stateDevices() throws -> [[String: Any]] {
        let data = try Data(contentsOf: home.appending(path: "state.json"))
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return object?["devices"] as? [[String: Any]] ?? []
    }
}
