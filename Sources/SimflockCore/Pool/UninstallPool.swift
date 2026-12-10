import Foundation

/// One simulator `uninstall` lists and deletes.
public struct UninstallSimulator: Sendable, Equatable {
    /// Dedicated ones first (they may hold a sign-in), then the pool, then the strays.
    public enum Group: String, Sendable, CaseIterable, Comparable {
        case dedicated
        case pool
        /// Named like simflock's, not recorded.
        case stray

        public static func < (lhs: Group, rhs: Group) -> Bool {
            allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
        }
    }

    public var group: Group
    /// Nil for a name simflock reserved before a `simctl create` that has not listed a simulator.
    public var udid: String?
    public var name: String
    public var set: String
    /// A dedicated simulator's project (a stray's, from its name); nil for a pool one.
    public var project: String?
    /// The listing's state (`Booted`, `Shutdown`, …), or `reserved` for a name only.
    public var state: String
    /// `would_delete`, `deleted`, `not_found`, `failed`, `skipped`; for a reserved name
    /// `would_drop`, `dropped`.
    public var result: String
    public var message: String?
    /// Listed up: shut down before it is deleted.
    var up: Bool

    var key: String { udid ?? "name:\(name)" }
}

/// A live claim `uninstall --force` releases first.
public struct UninstallClaim: Sendable, Equatable {
    public var claimID: String
    public var udid: String
    public var set: String
    public var checkout: String
    public var identity: String?
    public var leaseMinutes: Int
    /// `would_release` or `released`.
    public var result: String
}

/// What `uninstall` does to the pool under the lock: lists it, refuses while claims are live
/// (unless `--force`) or another simflock works on a simulator, then marks what it deletes.
enum UninstallPool {
    struct Plan: Sendable, Equatable {
        var claims: [UninstallClaim] = []
        var simulators: [UninstallSimulator] = []
    }

    static let deleteReason = "uninstall"
    static let strayReason = "stray"

    /// Every record, dedicated ones first, then every stray; every claim.
    static func plan(_ state: State, listings: Listings, now: Date) -> Plan {
        let listed = Reconcile.index(listings.devices)
        var rows: [UninstallSimulator] = state.simulators.map { record in
            let entry = record.udid.flatMap { listed[$0] }
            return UninstallSimulator(
                group: record.dedicatedProject == nil ? .pool : .dedicated, udid: record.udid, name: record.name, set: record.set,
                project: record.dedicatedProject, state: record.udid == nil ? "reserved" : entry?.state.description ?? "unknown",
                result: record.udid == nil ? "would_drop" : "would_delete", up: entry?.state.isRunning == true
            )
        }
        rows += SimflockNames.strays(in: state, listing: listings.devices).map { stray in
            UninstallSimulator(
                group: .stray, udid: stray.simulator.udid, name: stray.simulator.name, set: stray.kind.set.rawValue,
                project: stray.kind.project, state: stray.simulator.state.description, result: "would_delete",
                up: stray.simulator.state.isRunning
            )
        }
        let claims = state.claims.map { claim in
            UninstallClaim(
                claimID: claim.id, udid: claim.udid, set: claim.key.set, checkout: claim.key.checkout, identity: claim.key.identity,
                leaseMinutes: Int(max(0, Milliseconds.of(claim.leaseEnd) - Milliseconds.of(now)) / 60_000), result: "would_release"
            )
        }
        return Plan(claims: claims, simulators: ordered(rows))
    }

    /// By group; among strays, dedicated names first; then by name.
    static func ordered(_ rows: [UninstallSimulator]) -> [UninstallSimulator] {
        rows.sorted { left, right in
            (left.group, left.project == nil ? 1 : 0, left.name, left.key) < (right.group, right.project == nil ? 1 : 0, right.name, right.key)
        }
    }

    /// `pool_busy` while another simflock works on a simulator (its marks end within minutes);
    /// `claims_live` while a claim is live, unless `force`, and for a claim made after `known`
    /// (the claims the owner was shown) even with it.
    static func refuse(
        _ state: State, plan: Plan, context: CommandSkeleton.Context, force: Bool, known: Set<String>?, commandLine: String
    ) throws(SimflockError) {
        let working = state.simulators.filter { $0.busy != nil && $0.busy?.owner != context.me }
        if !working.isEmpty {
            let rows: [JSONValue] = working.map { record in
                .object([
                    ("udid", record.udid.map(JSONValue.string) ?? .null), ("name", .string(record.name)),
                    ("step", .string(record.busy!.step.rawValue)), ("pid", .int(Int(record.busy!.owner.pid))),
                ])
            }
            let names = working.map { "\($0.name) (\($0.busy!.step.rawValue))" }.joined(separator: ", ")
            throw SimflockError(
                .poolBusy,
                message: "Another simflock is working on \(names). simflock uninstall deleted nothing; run the same command "
                    + "again when that work ends, in a minute or two.",
                next: commandLine, extras: [("busy", .array(rows))]
            )
        }
        let unknown = known.map { known in plan.claims.filter { !known.contains($0.claimID) } } ?? []
        guard !plan.claims.isEmpty, !force || !unknown.isEmpty else { return }
        let shown = force ? unknown : plan.claims
        let rows: [JSONValue] = shown.map { claim in
            .object([
                ("claimId", .string(claim.claimID)), ("udid", .string(claim.udid)), ("set", .string(claim.set)),
                ("checkout", .string(claim.checkout)), ("identity", claim.identity.map(JSONValue.string) ?? .null),
                ("leaseMinutes", .int(claim.leaseMinutes)),
            ])
        }
        let count = shown.count == 1 ? "1 claim is" : "\(shown.count) claims are"
        let message = force
            ? "\(count) new since simflock uninstall listed what it would delete, so it deleted nothing. Run it again to see "
                + "them."
            : "\(count) live: agents are using these simulators, so simflock uninstall deleted nothing. Release them "
                + "(simflock release --claim <id>) or let their sessions end, then run it again. `simflock uninstall --force` "
                + "releases them first, which ends those agents' work."
        throw SimflockError(.claimsLive, message: message, extras: [("claims", .array(rows))])
    }

    /// What the delete after the unlock works on.
    struct Taken: Sendable, Equatable {
        var claims: [UninstallClaim] = []
        var simulators: [UninstallSimulator] = []
        var recorded: [MarkedDelete.Target] = []
        var strays: [MarkedDelete.Target] = []
    }

    /// Under the lock, after `refuse`: releases every claim (only `force` gets here with one),
    /// marks each recorded simulator in `approved` for `MarkedDeleteWork`, drops each reserved
    /// name in it, and takes each stray in it that is still unrecorded; their rows stay
    /// `would_delete` until the work's outcome. One that is not in `approved` (it appeared after
    /// the owner was asked) is `skipped`; one that went is `not_found`. Reconcile's shutdowns of
    /// what it deletes are dropped.
    static func take(
        _ state: inout State, _ events: inout [Event], _ actions: inout [PostUnlockAction], context: CommandSkeleton.Context,
        approved: [UninstallSimulator]
    ) -> Taken {
        var taken = Taken()
        let now = plan(state, listings: context.listings, now: context.now)
        for claim in state.claims {
            let name = state.simulators.first { $0.udid == claim.udid }?.name ?? ""
            events.append(Event(.release, fields: [
                ("claimId", .string(claim.id)), ("udid", .string(claim.udid)), ("name", .string(name)),
                ("set", .string(claim.key.set)), ("checkout", .string(claim.key.checkout)),
                ("identity", claim.key.identity.map(JSONValue.string) ?? .null), ("by", .null), ("match", .string(deleteReason)),
                ("work", "none"),
            ]))
        }
        taken.claims = now.claims.map { claim in
            var claim = claim
            claim.result = "released"
            return claim
        }
        state.claims = []
        let allowed = Set(approved.map(\.key))
        let listed = Reconcile.index(context.listings.devices)
        var deleting: Set<String> = []
        for var row in now.simulators {
            defer { taken.simulators.append(row) }
            guard allowed.contains(row.key) else {
                row.result = "skipped"
                row.message = "It appeared after simflock uninstall listed what it would delete; run it again to delete it."
                continue
            }
            if row.group == .stray {
                taken.strays.append(.init(udid: row.udid!, name: row.name, up: row.up))
                continue
            }
            guard let index = state.simulators.firstIndex(where: { $0.udid == row.udid && $0.name == row.name }) else { continue }
            if row.udid == nil {
                state.simulators.remove(at: index)
                events.append(Event(.drop, fields: [
                    ("udid", .null), ("name", .string(row.name)), ("reason", .string(DropReason.uninstall.rawValue)),
                ]))
                row.result = "dropped"
            } else if let target = MarkedDelete.mark(&state, at: index, listed: listed[row.udid!], context: context) {
                taken.recorded.append(target)
                deleting.insert(target.udid)
            }
        }
        let shown = Set(taken.simulators.map(\.key))
        for var row in approved where !shown.contains(row.key) {
            row.result = "not_found"
            row.message = "It was gone before simflock uninstall reached it."
            taken.simulators.append(row)
        }
        taken.simulators = ordered(taken.simulators)
        actions.removeAll { action in
            switch action {
            case let .shutdown(udid, _), let .reset(udid, _): deleting.contains(udid)
            }
        }
        return taken
    }
}
