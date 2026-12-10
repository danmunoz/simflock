import Foundation

/// The first part of `doctor`: what would stop a `claim` in this folder before it reaches the
/// pool. Takes no lock, reads no state and changes nothing; lists device types and runtimes once.
///
/// Not here: the pool's own checks (which need the state) and each `setup` item's state per
/// agent. A `retry` failure (a slow listing) is not a problem: the next command may pass.
public enum Preflight {
    /// What a check looked at.
    public enum Check: String, Sendable, CaseIterable {
        /// The bundled SimSlim (or `SIMFLOCK_SIMSLIM`).
        case simslim
        /// `~/.config/simflock/config.json`.
        case config
        /// The checkout of the working folder and its `.simflock.json`.
        case manifest
        /// Xcode's `simctl` reaching CoreSimulator, and its device types and runtimes.
        case simctl
        /// The device type and runtime a plain `claim` here resolves to.
        case defaultRequest = "default_request"
    }

    /// One check that failed, with the error a `claim` would print for it.
    public struct Problem: Sendable, Equatable {
        public var check: Check
        public var error: SimflockError

        public init(check: Check, error: SimflockError) {
            self.check = check
            self.error = error
        }
    }

    public struct Report: Sendable, Equatable {
        public var problems: [Problem]

        public init(problems: [Problem] = []) {
            self.problems = problems
        }

        public var isClean: Bool { problems.isEmpty }
        /// True when simflock runs inside an agent's sandbox here.
        public var isSandboxed: Bool { problems.contains { $0.error.id == .sandboxed } }
    }

    /// What the checks read on the way, for `doctor` to show: each is nil when its check failed
    /// (or, for `request`, when one before it did).
    public struct Findings: Sendable {
        public var simslim: URL?
        public var config: Config?
        public var checkout: Checkout?
        public var manifest: Manifest?
        public var catalog: DeviceCatalog?
        /// What a plain `claim` here resolves to.
        public var request: ResolvedRequest?
    }

    public static func run(_ dependencies: Dependencies) -> Report {
        inspect(dependencies).report
    }

    /// `run`, with what the checks read.
    public static func inspect(_ dependencies: Dependencies) -> (report: Report, findings: Findings) {
        var problems: [Problem] = []
        func check<T>(_ check: Check, _ body: () throws(SimflockError) -> T) -> T? {
            do {
                return try body()
            } catch {
                if error.action != .retry { problems.append(Problem(check: check, error: error)) }
                return nil
            }
        }
        let simslim = check(.simslim) { () throws(SimflockError) in
            try SimSlim.locate(environment: dependencies.environment, executableURL: dependencies.executableURL)
        }
        let config = check(.config) { () throws(SimflockError) in try Config.load(paths: dependencies.paths) }
        let inputs = check(.manifest) { () throws(SimflockError) -> (Checkout, Manifest?) in
            let checkout = try Checkout.find(from: dependencies.environment.currentDirectory)
            return (checkout, try Manifest.find(for: checkout))
        }
        let catalog = check(.simctl) { () throws(SimflockError) in try dependencies.simctl.catalog() }
        var request: ResolvedRequest?
        if let config, let inputs, let catalog {
            request = check(.defaultRequest) { () throws(SimflockError) in
                try RequestResolver(catalog: catalog, config: config)
                    .resolve(RequestArguments(command: "claim"), checkout: inputs.0, manifest: inputs.1)
            }
        }
        let findings = Findings(
            simslim: simslim, config: config, checkout: inputs?.0, manifest: inputs?.1, catalog: catalog, request: request
        )
        return (Report(problems: problems), findings)
    }
}
