import Foundation

/// What the caller typed after `simflock release`.
public struct ReleaseArguments: Sendable, Equatable {
    public var set: String?
    public var name: String?
    public var device: String?
    public var runtime: String?
    public var udid: String?
    public var shutdown: Bool
    /// `--claim <id>`: that claim, in any checkout. An agent releases only what its selectors may
    /// (`ReleasePlanner.refusal`); a caller with no session, whoever holds it.
    public var claimID: String?
    public var agent: String?

    public init(
        set: String? = nil, name: String? = nil, device: String? = nil, runtime: String? = nil, udid: String? = nil,
        shutdown: Bool = false, claimID: String? = nil, agent: String? = nil
    ) {
        self.set = set
        self.name = name
        self.device = device
        self.runtime = runtime
        self.udid = udid
        self.shutdown = shutdown
        self.claimID = claimID
        self.agent = agent
    }

    var hasSelector: Bool { self.set != nil || name != nil || device != nil || runtime != nil }
}

/// `simflock release [<set>] [--name n] [--device d] [--runtime r] [--udid u] [--shutdown]`, and
/// `release --claim <id>`.
///
/// Inputs are read outside the lock (for `--device` or `--runtime`, also the config and installed
/// catalog, so the selector holds the same identifiers a claim key does). Under the lock,
/// `ReleasePlanner` drops the claims the rules allow and marks their simulators `dirty` and `busy`;
/// the skeleton runs the reset (or shutdown) after the unlock.
public enum ReleaseCommand {
    public static func run(_ dependencies: Dependencies, arguments: ReleaseArguments, commandLine: String) throws -> ReleaseResult {
        let skeleton = CommandSkeleton(dependencies: dependencies, commandLine: commandLine)
        do {
            let (selector, identity, checkout) = try inputs(dependencies, arguments: arguments)
            return try skeleton.run { state, events, actions, context in
                ReleasePlanner(
                    selector: selector, checkout: checkout, caller: identity, shutdown: arguments.shutdown, context: context
                ).release(&state, &events, &actions)
            }
        } catch {
            throw skeleton.withNext(error)
        }
    }

    /// Everything a release reads before it locks: the selector, the caller, the checkout root.
    static func inputs(_ dependencies: Dependencies, arguments: ReleaseArguments) throws -> (ReleaseSelector, AgentIdentity, String) {
        let agent = try arguments.agent.map { text throws(SimflockError) in try AgentArgument(parsing: text) }
        if let name = arguments.name, name.isEmpty {
            throw SimflockError(.usage, message: "--name is empty. Leave it out, or give a name.", next: "simflock release --help")
        }
        if let claimID = arguments.claimID {
            guard !arguments.hasSelector, arguments.udid == nil else {
                throw SimflockError(
                    .usage, message: "--claim names one claim; it takes no set, --name, --device, --runtime or --udid.",
                    next: "simflock release --claim \(CommandSkeleton.shellQuoted(claimID))" + (arguments.shutdown ? " --shutdown" : "")
                )
            }
        }
        if let udid = arguments.udid, !RequestResolver.looksLikeUDID(udid) {
            throw SimflockError(
                .usage, message: "--udid takes a simulator's UDID (8-4-4-4-12 hexadecimal digits), not \"\(udid)\".",
                next: "simflock release --help"
            )
        }
        if let device = arguments.device, RequestResolver.looksLikeUDID(device) {
            throw SimflockError(
                .usage,
                message: "--device takes a device type such as \"iPhone 18 Pro\", not a simulator's UDID. "
                    + "Give the UDID with --udid.",
                next: commandWithUDID(arguments, udid: device)
            )
        }
        let environment = dependencies.environment
        let identity = AgentIdentity.resolve(environment: environment, processTable: dependencies.processTable, argument: agent)
        let checkout = try Checkout.find(from: environment.currentDirectory)
        if let claimID = arguments.claimID { return (ReleaseSelector(mode: .claim(claimID)), identity, checkout.root) }
        let manifest = try Manifest.find(for: checkout)
        var selector = ReleaseSelector(mode: arguments.udid.map(ReleaseSelector.Mode.udid) ?? .selectors)
        // With --udid only what was typed narrows the match; otherwise the selector is a claim
        // key's: the set defaults as `claim`'s does, and an absent flag means "not given".
        let exact = arguments.udid == nil
        let set = try arguments.set.map { name throws(SimflockError) in try ServiceSet.named(name) }
            ?? manifest?.defaultSet ?? ServiceSet.default
        if exact || arguments.set != nil {
            // A dedicated set's claims have neither in their key, so `claim`'s refusal applies.
            var trailing: [String] = []
            if let udid = arguments.udid { trailing += ["--udid", udid] }
            if arguments.shutdown { trailing.append("--shutdown") }
            try Dedicated.refuseFlags(
                command: "release", set: set, typedSet: arguments.set, name: arguments.name, device: arguments.device,
                runtime: arguments.runtime, trailing: trailing
            )
        }
        if arguments.device != nil || arguments.runtime != nil {
            let config = try Config.load(paths: dependencies.paths)
            let catalog = try dependencies.simctl.catalog()
            let resolved = try RequestResolver(catalog: catalog, config: config).resolve(
                RequestArguments(command: "release", set: arguments.set, name: arguments.name, device: arguments.device, runtime: arguments.runtime),
                checkout: checkout, manifest: manifest
            )
            selector.set = (exact || arguments.set != nil) ? resolved.set.rawValue : nil
            selector.deviceType = resolved.deviceRequested ? .exactly(resolved.deviceType.identifier) : (exact ? .exactly(nil) : .any)
            selector.runtime = resolved.runtimeRequested ? .exactly(resolved.runtime.identifier) : (exact ? .exactly(nil) : .any)
        } else {
            selector.set = (exact || arguments.set != nil) ? set.rawValue : nil
            selector.deviceType = exact ? .exactly(nil) : .any
            selector.runtime = exact ? .exactly(nil) : .any
        }
        selector.name = (exact || arguments.name != nil) ? .exactly(arguments.name) : .any
        return (selector, identity, checkout.root)
    }

    /// The command as typed, with `--device <udid>` given as `--udid <udid>`.
    static func commandWithUDID(_ arguments: ReleaseArguments, udid: String) -> String {
        var words = ["simflock", "release"]
        if let set = arguments.set { words.append(CommandSkeleton.shellQuoted(set)) }
        if let name = arguments.name { words += ["--name", CommandSkeleton.shellQuoted(name)] }
        if let runtime = arguments.runtime { words += ["--runtime", CommandSkeleton.shellQuoted(runtime)] }
        words += ["--udid", udid]
        if arguments.shutdown { words.append("--shutdown") }
        return words.joined(separator: " ")
    }
}

/// Which claims a `release` looks at: a claim key's parts, `--udid`, or `--claim`.
struct ReleaseSelector: Sendable, Equatable {
    enum Mode: Sendable, Equatable {
        /// Set, `--name`, `--device`, `--runtime` as a claim key holds them.
        case selectors
        /// `--udid`: the claim on that simulator; typed selectors narrow it.
        case udid(String)
        /// `--claim <id>`: that claim, in any checkout, if the caller may release it.
        case claim(String)
        /// The `SessionEnd` hook: every claim of that session, in any checkout.
        case session(String)
    }

    /// A key part: any value, or exactly this one (nil: the caller gave none).
    enum Part: Sendable, Equatable {
        case any
        case exactly(String?)

        func matches(_ value: String?) -> Bool {
            if case let .exactly(wanted) = self { return wanted == value }
            return true
        }
    }

    var mode: Mode
    /// Nil matches any set.
    var set: String?
    var name: Part = .any
    var deviceType: Part = .any
    var runtime: Part = .any

    init(mode: Mode) {
        self.mode = mode
    }

    func matches(_ claim: ClaimRecord) -> Bool {
        switch mode {
        case let .claim(id):
            return claim.id == id
        case let .session(session):
            return claim.session == session
        case let .udid(udid):
            guard claim.udid == udid else { return false }
        case .selectors:
            break
        }
        return (set.map { $0 == claim.key.set } ?? true) && name.matches(claim.key.name)
            && deviceType.matches(claim.key.deviceType) && runtime.matches(claim.key.runtime)
    }
}

/// What `release` prints: `{"released":[{"udid","set","name","claimId","work"}],"held":[…],"next":…}`.
/// `held` is filled only when nothing was released: this checkout's claims, then the caller's own
/// from other checkouts (and, for `--claim`, the one it named when refused), each with its `release`
/// command and why it was kept. `next` is present only for a selector release that kept exactly one
/// claim this caller may release (reason `selector` or `other_checkout`).
public struct ReleaseResult: Sendable, Equatable {
    public struct Released: Sendable, Equatable {
        public var udid: String
        public var set: String
        public var name: String
        public var claimID: String
        /// What followed under this call's mark: `reset` (it stays booted), `shutdown`, or `none`
        /// (not booted, or busy with its own claimant resuming it, who resets it).
        public var work: String
    }

    public struct Held: Sendable, Equatable {
        public var claimID: String
        public var udid: String
        public var set: String
        public var name: String
        public var identity: String?
        public var checkout: String
        /// `selector`: the claim's set, `--name`, `--device`, `--runtime` or UDID differ from
        /// this call's; its `release` command gives it back. `other_agent`: another agent's of the
        /// caller's session, and the caller is a subagent, which releases only its own.
        /// `other_session`: another session's (or a claim made with no session, and the caller
        /// has one), which this caller never releases. `other_checkout`: the caller's own, made
        /// from another checkout; its `release` command gives it back from anywhere.
        public var reason: String
        public var release: String
    }

    public var released: [Released]
    public var held: [Held]
    public var next: String?

    public var json: JSONValue {
        var fields: [(String, JSONValue)] = [
            ("released", .array(released.map { entry in
                .object([
                    ("udid", .string(entry.udid)), ("set", .string(entry.set)), ("name", .string(entry.name)),
                    ("claimId", .string(entry.claimID)), ("work", .string(entry.work)),
                ])
            })),
            ("held", .array(held.map { entry in
                .object([
                    ("claimId", .string(entry.claimID)), ("udid", .string(entry.udid)), ("set", .string(entry.set)),
                    ("name", .string(entry.name)), ("identity", entry.identity.map(JSONValue.string) ?? .null),
                    ("checkout", .string(entry.checkout)), ("reason", .string(entry.reason)),
                    ("release", .string(entry.release)),
                ])
            })),
        ]
        if let next { fields.append(("next", .string(next))) }
        return .object(fields)
    }
}
