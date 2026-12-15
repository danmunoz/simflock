import Foundation

/// What the caller typed after `simflock claim`.
public struct ClaimArguments: Sendable, Equatable {
    public var set: String?
    public var name: String?
    public var device: String?
    public var runtime: String?
    public var erase: Bool
    /// `--app <bundle-id>`: prefer a free simulator that has this app installed. Not part of the
    /// key, so it changes no claim and no `release`.
    public var app: String?
    public var agent: String?

    public init(
        set: String? = nil, name: String? = nil, device: String? = nil, runtime: String? = nil, erase: Bool = false,
        app: String? = nil, agent: String? = nil
    ) {
        self.set = set
        self.name = name
        self.device = device
        self.runtime = runtime
        self.erase = erase
        self.app = app
        self.agent = agent
    }

    /// Checks `--app`: a bundle ID such as `com.example.app` (letters, digits, `-` and `_` in two or
    /// more parts joined by `.`). A path, a UDID or an empty value is `usage`.
    public static func checkApp(_ app: String?) throws(SimflockError) {
        guard let app else { return }
        let parts = app.split(separator: ".", omittingEmptySubsequences: false)
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        let valid = parts.count >= 2 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(allowed.contains) }
        guard valid else {
            throw SimflockError(
                .usage,
                message: "--app takes the app's bundle ID, such as com.example.app, not \"\(app)\" (a path, a UDID or a "
                    + "display name is not one). Leave it out when the task is not about one app.",
                next: "simflock claim --help"
            )
        }
    }
}

/// A claim resolved to identifiers: its key, the kind of simulator it takes, and who asks.
public struct ClaimRequest: Sendable {
    public var key: ClaimKey
    /// For a dedicated set, the kind a new simulator is created with (empty device type and runtime
    /// when they did not resolve; see `DedicatedRequest.creation`). An existing one matches on project
    /// and set only.
    public var kind: SimulatorKind
    public var identity: AgentIdentity
    /// The command line as typed: the `next` of `preparing`.
    public var commandLine: String
    /// `--erase`: erase the simulator when the claim is made. Not part of the key.
    public var erase: Bool
    /// Set for a dedicated set (`account`): the project's one simulator of it.
    public var dedicated: DedicatedRequest?
    /// The project (manifest `name`, else derived from the checkout): matching prefers a free
    /// simulator this project used last, after one this checkout used last.
    public var project: String?
    /// `--app`: matching prefers a free simulator whose last reset found this app installed.
    public var app: String?
    /// The claim event's `manifestDiffers`: the flags resolved to another device type or runtime
    /// than the checkout's manifest. Not part of the key.
    public var manifestDiffers: JSONValue?
    /// When the `claim` command began, before it read anything: a claim whose session ended
    /// later records nothing (`EndedSessions`). Nil in tests that build a request by hand.
    public var started: Date?

    var driftFields: [(String, JSONValue)] { manifestDiffers.map { [("manifestDiffers", $0)] } ?? [] }

    /// What a claim's event says besides the claim: `manifestDiffers`, and for a new claim made
    /// with `--app`, the app and whether the simulator handed out has it (`ClaimResult.appInstalled`).
    func eventFields(_ delivery: Delivery) -> [(String, JSONValue)] {
        guard let app, !delivery.resumed else { return driftFields }
        return [("app", .string(app)), ("appInstalled", .bool(delivery.record.has(app: app)))] + driftFields
    }

    /// Builds the key from the checkout, set, the device type and runtime the caller asked for (nil
    /// when it took the default), `--name` and identity. `catalog` is what the request was resolved
    /// against; a dedicated set checks its simulator's runtime against it, so it must not be empty.
    public init(
        resolved: ResolvedRequest, name: String?, identity: AgentIdentity, commandLine: String, erase: Bool = false,
        app: String? = nil, catalog: DeviceCatalog
    ) {
        let kind = SimulatorKind(set: resolved.set.rawValue, deviceType: resolved.deviceType.identifier, runtime: resolved.runtime.identifier)
        self.init(
            key: ClaimKey(
                checkout: resolved.checkout.root, set: resolved.set.rawValue,
                deviceType: resolved.deviceRequested ? resolved.deviceType.identifier : nil,
                runtime: resolved.runtimeRequested ? resolved.runtime.identifier : nil,
                name: name, identity: identity.claimIdentity
            ),
            kind: kind, identity: identity, commandLine: commandLine, erase: erase,
            dedicated: resolved.set.isDedicated
                ? DedicatedRequest(project: resolved.project, set: resolved.set, creation: .success(kind), catalog: catalog)
                : nil,
            project: resolved.project, app: app
        )
    }

    init(
        key: ClaimKey, kind: SimulatorKind, identity: AgentIdentity, commandLine: String, erase: Bool, dedicated: DedicatedRequest?,
        project: String? = nil, app: String? = nil
    ) {
        self.key = key
        self.kind = kind
        self.identity = identity
        self.commandLine = commandLine
        self.erase = erase
        self.dedicated = dedicated
        self.project = project ?? dedicated?.project
        self.app = app
    }

    /// The release of one claim, by its ID: it works from any folder, for a caller that may release it.
    public static func releaseCommand(claimID: String) -> String {
        "simflock release --claim \(CommandSkeleton.shellQuoted(claimID))"
    }

    /// `simflock <command> <set>` with `key`'s flags and `name`.
    static func command(_ command: String, key: ClaimKey, name: String?) -> String {
        var words = ["simflock", command, key.set]
        if let name { words += ["--name", CommandSkeleton.shellQuoted(name)] }
        if let device = key.deviceType { words += ["--device", CommandSkeleton.shellQuoted(device)] }
        if let runtime = key.runtime { words += ["--runtime", CommandSkeleton.shellQuoted(runtime)] }
        return words.joined(separator: " ")
    }
}

extension AgentIdentity {
    /// The identity in a claim key: `<session>/<agent>`, the session alone when the agent within
    /// it is unknown (Claude Code without the hook), nil with no session.
    public var claimIdentity: String? {
        guard let session else { return nil }
        return agent.map { "\(session)/\($0)" } ?? session
    }

    /// True for the main agent of a session: no agent part, the hook's `main`, or Codex's root
    /// thread (`CODEX_THREAD_ID` equals `CODEX_SESSION_ID`). Only it may release its subagents' claims.
    public var isSessionParent: Bool {
        guard let session else { return false }
        guard let agent else { return true }
        return agent == "main" || agent == session
    }
}

/// What `claim` prints. `device` and `runtime` are display values; the state keeps identifiers.
public struct ClaimResult: Sendable, Equatable {
    public var claimID: String
    public var udid: String
    public var name: String
    public var set: String
    /// The project a dedicated simulator belongs to; nil (and not printed) for a pool set.
    public var project: String?
    public var device: String
    public var runtime: String
    public var resumed: Bool
    public var needsSignIn: Bool
    public var agent: String?
    public var release: String
    /// This caller's claims (its exact identity) made from other checkouts, so an agent that moved
    /// between a repository and its worktrees sees what it still holds.
    public var otherClaims: [OtherClaim] = []
    /// For a new claim made with `--app`: the simulator's last reset found that app installed.
    /// False on a simulator just created or erased. Nil, and not printed, without `--app` and
    /// for a resumed claim, whose simulator the caller has changed since its last reset.
    public var appInstalled: Bool?
    /// With `appInstalled` false: the other simulators whose last reset found the app, in any
    /// set, so the caller can claim where the app is instead of installing it again.
    public var appElsewhere: [AppLocation] = []
    /// With `--app` when no simulator in any set has the app: the apps this project's simulators
    /// did have (`projectApps`), so a wrong bundle ID can be corrected. Empty when none are
    /// known. Nil, and not printed, otherwise.
    public var projectApps: [String]?
    /// Set when the simulator was handed out over the memory budget.
    public var overBudget: OverBudget?

    public var json: JSONValue {
        var pairs: [(String, JSONValue)] = [("udid", .string(udid)), ("name", .string(name)), ("set", .string(set))]
        if let project { pairs.append(("project", .string(project))) }
        pairs += [
            ("device", .string(device)),
            ("runtime", .string(runtime)),
            ("destination", .string("id=\(udid)")),
            ("leaseMinutes", .int(ClaimTiming.leaseMinutes)),
            ("resumed", .bool(resumed)),
            ("needsSignIn", .bool(needsSignIn)),
            ("agent", agent.map(JSONValue.string) ?? .null),
            ("release", .string(release)),
            ("otherClaims", .array(otherClaims.map(\.json))),
        ]
        if let appInstalled {
            pairs.append(("appInstalled", .bool(appInstalled)))
            if !appInstalled {
                pairs.append(("appElsewhere", .array(appElsewhere.map(\.json))))
                if let projectApps { pairs.append(("projectApps", .array(projectApps.map { .string($0) }))) }
            }
        }
        pairs.append(("overBudget", .bool(overBudget != nil)))
        pairs += overBudget?.fields ?? []
        return .object(pairs)
    }

    init(claim: ClaimRecord, record: SimulatorRecord, resumed: Bool, overBudget: OverBudget? = nil, catalog: DeviceCatalog) {
        claimID = claim.id
        udid = claim.udid
        name = record.name
        set = claim.key.set
        project = record.dedicatedProject
        device = catalog.deviceType(identifier: record.deviceType)?.name ?? StatusReport.shortName(record.deviceType)
        runtime = catalog.runtime(identifier: record.runtime)?.version ?? StatusReport.shortName(record.runtime)
        self.resumed = resumed
        needsSignIn = claim.needsSignIn == true
        agent = claim.key.identity
        release = ClaimRequest.releaseCommand(claimID: claim.id)
        self.overBudget = overBudget
    }

    /// One of the caller's claims from another checkout, in `otherClaims`.
    public struct OtherClaim: Sendable, Equatable {
        public var claimID: String
        public var checkout: String
        public var set: String
        public var name: String?
        public var release: String

        init(_ claim: ClaimRecord) {
            claimID = claim.id
            checkout = claim.key.checkout
            set = claim.key.set
            name = claim.key.name
            release = ClaimRequest.releaseCommand(claimID: claim.id)
        }

        var json: JSONValue {
            .object([
                ("claimId", .string(claimID)), ("checkout", .string(checkout)), ("set", .string(set)),
                ("name", name.map(JSONValue.string) ?? .null), ("release", .string(release)),
            ])
        }
    }

    /// A simulator that has the app a claim asked for, in `appElsewhere`. `device` and `runtime`
    /// are display values, as in the claim itself.
    public struct AppLocation: Sendable, Equatable {
        public var name: String
        public var set: String
        public var device: String
        public var runtime: String
        /// Another claim holds it now.
        public var claimed: Bool

        var json: JSONValue {
            .object([
                ("name", .string(name)), ("set", .string(set)), ("device", .string(device)),
                ("runtime", .string(runtime)), ("claimed", .bool(claimed)),
            ])
        }
    }

    /// The simulators in `state`, other than `udid`, whose last reset found `app` installed, in
    /// the state's order. A dedicated simulator counts only for its own `project`: no other
    /// project can claim it. One being deleted (`evicting`) does not count.
    static func appElsewhere(
        _ app: String, besides udid: String, project: String?, in state: State, catalog: DeviceCatalog
    ) -> [AppLocation] {
        let claimed = Set(state.claims.map(\.udid))
        return state.simulators.compactMap { record in
            guard let recordUDID = record.udid, recordUDID != udid, record.has(app: app), !record.isEvicting,
                  record.dedicatedProject == nil || record.dedicatedProject == project
            else { return nil }
            return AppLocation(
                name: record.name, set: record.set,
                device: catalog.deviceType(identifier: record.deviceType)?.name ?? StatusReport.shortName(record.deviceType),
                runtime: catalog.runtime(identifier: record.runtime)?.version ?? StatusReport.shortName(record.runtime),
                claimed: claimed.contains(recordUDID)
            )
        }
    }

    /// The most `projectApps` lists.
    static let projectAppsLimit = 5

    /// The bundle IDs recorded in `apps` on the simulators in `state` that `project` used last
    /// (`lastProject`), without the UI-test runners (`.xctrunner`), each once, sorted, at most
    /// `projectAppsLimit`. One being deleted (`evicting`) does not count. The claim has already
    /// made `handedOut` this project's, so it counts only when `project` used it before the claim
    /// (`handedOutWasProjects`): its apps may be another project's.
    static func appsOfProject(
        _ project: String?, in state: State, handedOut: String, handedOutWasProjects: Bool
    ) -> [String] {
        guard let project else { return [] }
        let found = state.simulators
            .filter { $0.lastProject == project && !$0.isEvicting }
            .filter { $0.udid != handedOut || handedOutWasProjects }
            .flatMap { $0.apps ?? [] }
            .filter { !$0.lowercased().hasSuffix(".xctrunner") }
        return Array(Array(Set(found)).sorted().prefix(projectAppsLimit))
    }

    /// The claims in `state` with `claim`'s identity, made from another checkout; none when the
    /// claim has no identity.
    static func otherClaims(of claim: ClaimRecord, in state: State) -> [OtherClaim] {
        guard let identity = claim.key.identity else { return [] }
        return state.claims
            .filter { $0.id != claim.id && $0.key.identity == identity && $0.key.checkout != claim.key.checkout }
            .map(OtherClaim.init)
    }
}

/// A claim handed out: the record it is on, and whether it existed before this call.
struct Delivery: Sendable {
    var claim: ClaimRecord
    var record: SimulatorRecord
    var resumed: Bool
    var overBudget: OverBudget? = nil
}

extension Event {
    /// `claim` (a new claim) or `resume` (an existing one, renewed), with `fields` after the
    /// claim's own.
    static func claimed(_ delivery: Delivery, _ fields: [(String, JSONValue)] = []) -> Event {
        let claim = delivery.claim
        return Event(delivery.resumed ? .resume : .claim, fields: [
            ("claimId", .string(claim.id)), ("udid", .string(claim.udid)), ("name", .string(delivery.record.name)),
            ("set", .string(claim.key.set)), ("checkout", .string(claim.key.checkout)),
            ("identity", claim.key.identity.map(JSONValue.string) ?? .null),
        ] + (claim.needsSignIn == true && !delivery.resumed ? [("needsSignIn", true)] : [])
            + [("overBudget", .bool(delivery.overBudget != nil))] + (delivery.overBudget?.fields ?? []) + fields)
    }

    /// `refusal`: a `claim` simflock turned down, and why.
    static func refusal(_ key: ClaimKey, reason: String, _ fields: [(String, JSONValue)] = []) -> Event {
        Event(.refusal, fields: [
            ("command", "claim"), ("reason", .string(reason)), ("set", .string(key.set)),
            ("checkout", .string(key.checkout)), ("identity", key.identity.map(JSONValue.string) ?? .null),
        ] + fields)
    }
}
