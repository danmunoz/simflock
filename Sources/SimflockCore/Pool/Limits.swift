import Foundation

/// The pool's limits: the prepare limit, `maxSimulators`, the memory budget (soft) and the
/// ceiling (hard). Every check is a pure function of the reconciled state, the listings, the
/// config and the pressure level read before the lock, made under the lock in the same pass that
/// writes the busy mark it allows, so racing claims never both take the last room.
public struct PoolLimits: Sendable, Equatable {
    /// Prepares at once: a constant on every Mac.
    public static let prepareLimit = 2
    /// The ceiling's share of the RAM, when it is above the budget.
    public static let ceilingShareOfRAM = 0.75

    public var maxSimulators: Int
    /// Soft: simflock shuts down warm simulators to stay under it, and hands out over it with
    /// `overBudget`.
    public var budgetGB: Double
    /// Hard: simflock's own running simulators and pending claims never pass it.
    public var ceilingGB: Double

    /// `ceilingGB` defaults to the budget.
    public init(maxSimulators: Int, budgetGB: Double, ceilingGB: Double? = nil) {
        self.maxSimulators = maxSimulators
        self.budgetGB = budgetGB
        self.ceilingGB = max(budgetGB, ceilingGB ?? budgetGB)
    }

    public init(config: Config, physicalMemoryBytes: UInt64) {
        let budget = config.memoryBudget.gigabytes(physicalMemoryBytes: physicalMemoryBytes)
        self.init(
            maxSimulators: config.maxSimulators, budgetGB: budget,
            ceilingGB: Self.ceiling(budgetGB: budget, physicalMemoryBytes: physicalMemoryBytes)
        )
    }

    /// `max(budget, 75 % of the RAM)`.
    public static func ceiling(budgetGB: Double, physicalMemoryBytes: UInt64) -> Double {
        max(budgetGB, Double(physicalMemoryBytes) / 1_073_741_824 * ceilingShareOfRAM)
    }

    /// Prepares in flight: the `busy` marks with `prepare` true that reconcile kept, that is a
    /// live process's, or a dead one's whose orphaned `simctl create` or `simslim on` may still
    /// run (its orphan grace). Reconcile clears a dead mark past its grace, which frees its slot.
    public static func prepares(in state: State) -> Int {
        state.simulators.filter { $0.busy?.prepare == true }.count
    }

    /// Records counted against `maxSimulators`: every record that is not dedicated, a name-only
    /// record (a `create` in progress), a reservation and one being evicted included.
    public static func counted(in state: State) -> Int {
        state.simulators.filter { $0.dedicatedProject == nil }.count
    }
}

/// Why a claim cannot go on now. It waits, holding nothing, and looks again.
enum Blocker: Sendable, Equatable {
    /// Two prepares run.
    case prepares
    /// `maxSimulators` records, and none can be evicted.
    case count
    /// The ceiling has no room for one more simulator of `neededGB`, even with every warm
    /// simulator shut down: simflock's own simulators fill it.
    case budget(neededGB: Double)
    /// macOS reports memory pressure: critical for any boot, warn for one over the budget.
    case pressure(MemoryPressure)
    /// A `release` is resetting the simulator of this key's claim: the claim takes it back when
    /// the reset ends rather than create or evict.
    case resetting(name: String)
    /// The project's dedicated simulator `name` is claimed under another key, busy, being
    /// created or reserved (`why` says which, for the message). It is never duplicated, so the
    /// claim waits for it, then fails with `pool_busy`.
    case dedicated(name: String, why: String)
}

/// The claim wait in whole milliseconds, from the times each pass reads under the lock.
/// A clock set back never stretches it: a pass that reads an earlier time than
/// the last counts one poll interval, the least the claim slept.
struct ClaimWait: Sendable, Equatable {
    let limit: Int64
    let poll: Int64
    private(set) var elapsed: Int64 = 0
    private var last: Int64

    init(timing: Timing, began: Date) {
        limit = Int64((timing.claimWait * 1000).rounded())
        poll = Int64((timing.claimPoll * 1000).rounded())
        last = Milliseconds.of(began)
    }

    /// Continues the wait from `now` without counting the time since the last pass (the claim
    /// worked meanwhile): a re-slim's wait for a slot spends what is left of the claim's.
    mutating func resume(at now: Date) {
        last = Milliseconds.of(now)
    }

    mutating func observe(_ now: Date) {
        let time = Milliseconds.of(now)
        let step = time - last
        elapsed += step >= 0 ? step : poll
        last = time
    }

    var isOver: Bool { elapsed >= limit }
    var seconds: Int { Int(elapsed / 1000) }
}

/// What a claim reports when it hands out a simulator over the memory budget: the
/// budget, what is counted once this claim's simulator runs (pending claims included), and the
/// running simulators simflock does not own.
public struct OverBudget: Sendable, Equatable {
    public var budgetGB: Double
    public var usedGB: Double
    public var others: [MemoryUse.Other]

    /// `budgetGB`, `usedGB` and `others` (when there are any), as the claim and its event print them.
    var fields: [(String, JSONValue)] {
        var fields: [(String, JSONValue)] = [
            ("budgetGB", .double(LimitError.tenths(budgetGB))), ("usedGB", .double(LimitError.tenths(usedGB))),
        ]
        if !others.isEmpty { fields.append(("others", LimitError.othersJSON(others))) }
        return fields
    }
}

/// One admission check under the lock.
struct LimitCheck {
    let state: State
    let listings: Listings
    let limits: PoolLimits
    /// Read before the lock, once per pass; nil lets every claim through the pressure gate.
    var pressure: MemoryPressure? = nil
    /// Warm simulators past their window that this process shuts down after the unlock, before
    /// its own slow work (`ClaimWarmWindow`): counted as shut down unless claimed or `busy`.
    var stopping: Set<String> = []

    enum Admission: Equatable {
        /// It fits once these warm simulators (indices into `state.simulators`) are shut down;
        /// `overBudget` is set when it goes over the budget anyway.
        case go(shutdowns: [Int], overBudget: OverBudget?)
        case blocked(Blocker)
    }

    /// Work that will take a prepare slot (`prepare`), bring up a simulator of `addGB` that is
    /// not running now (0 for one already up), and free `freedGB` of its own (a victim it shuts
    /// down). `keep` are indices that must not be shut down for room (the claim's own
    /// simulator, a victim); `keepUp` are UDIDs whose shutdown failed in this claim.
    /// Checks, in order, for a claim that brings a simulator up (`addGB` above 0): the ceiling
    /// (over it: `.budget`; the first simulator always fits), the soft budget (warm simulators
    /// are shut down, least recently used first, else the claim goes on with `overBudget`), the
    /// pressure gate, then the prepare slot. The slot comes last so a claim a memory limit refuses
    /// anyway is told so, not `pool_busy` because prepares happened to outlast its wait.
    func admit(prepare: Bool, addGB: Double, freedGB: Double = 0, keep: Set<Int> = [], keepUp: Set<String> = []) -> Admission {
        let commitment = Budget.commitment(state: state, listings: listings, budgetGB: limits.budgetGB)
        let add = Budget.centi(addGB)
        let freed = Budget.centi(freedGB) + stoppingCenti(keep: keep)
        var shutdowns: [Int] = []
        var overBudget: OverBudget?
        if add > 0 {
            let warm = warm(keep: keep, keepUp: keepUp)
            let warmTotal = warm.reduce(Int64(0)) { $0 + Budget.centi(Budget.cost(of: state.simulators[$1].set)) }
            let ownLeast = Budget.centi(commitment.use.poolGB + commitment.pendingGB) - freed - warmTotal
            guard ownLeast <= 0 || ownLeast + add <= Budget.centi(limits.ceilingGB) else {
                return .blocked(.budget(neededGB: addGB))
            }
            let budget = Budget.centi(limits.budgetGB)
            var total = Budget.centi(commitment.totalGB) - freed
            for index in warm where total + add > budget {
                shutdowns.append(index)
                total -= Budget.centi(Budget.cost(of: state.simulators[index].set))
            }
            if total + add > budget {
                overBudget = OverBudget(
                    budgetGB: limits.budgetGB, usedGB: Double(total + add) / 100, others: commitment.use.others
                )
            }
            if let pressure, pressure == .critical || pressure == .warn && overBudget != nil {
                return .blocked(.pressure(pressure))
            }
        }
        if prepare, PoolLimits.prepares(in: state) >= PoolLimits.prepareLimit { return .blocked(.prepares) }
        return .go(shutdowns: shutdowns, overBudget: overBudget)
    }

    /// For a claim handed out on a simulator that is already running (nothing is gated): over
    /// the budget as things stand, or nil.
    func overBudgetNow() -> OverBudget? {
        let commitment = Budget.commitment(state: state, listings: listings, budgetGB: limits.budgetGB)
        let total = Budget.centi(commitment.totalGB) - stoppingCenti(keep: [])
        guard total > Budget.centi(limits.budgetGB) else { return nil }
        return OverBudget(budgetGB: limits.budgetGB, usedGB: Double(total) / 100, others: commitment.use.others)
    }

    /// What the `stopping` simulators cost, in hundredths of a GB: listed running, not claimed,
    /// not `busy`, not in `keep`.
    func stoppingCenti(keep: Set<Int>) -> Int64 {
        guard !stopping.isEmpty else { return 0 }
        let listed = Reconcile.index(listings.devices)
        let claimed = Set(state.claims.map(\.udid))
        return state.simulators.indices.reduce(Int64(0)) { total, index in
            let record = state.simulators[index]
            guard !keep.contains(index), let udid = record.udid, stopping.contains(udid), record.busy == nil,
                  !claimed.contains(udid), listed[udid]?.state.isRunning == true
            else { return total }
            return total + Budget.centi(Budget.cost(of: record.set))
        }
    }

    /// Warm simulators, least recently used first: listed up, no claim, not `busy`.
    func warm(keep: Set<Int>, keepUp: Set<String> = []) -> [Int] {
        let listed = Reconcile.index(listings.devices)
        let claimed = Set(state.claims.map(\.udid))
        return state.simulators.indices.filter { index in
            let record = state.simulators[index]
            guard !keep.contains(index), let udid = record.udid, record.busy == nil, !claimed.contains(udid),
                  !keepUp.contains(udid), !stopping.contains(udid)
            else { return false }
            return listed[udid]?.state.isUp == true
        }.sorted { left, right in
            let leftUsed = state.simulators[left].lastUsed.map(Milliseconds.of) ?? .min
            let rightUsed = state.simulators[right].lastUsed.map(Milliseconds.of) ?? .min
            return leftUsed != rightUsed ? leftUsed < rightUsed : left < right
        }
    }

    /// Marks the warm simulators at `indices` `busy` for a shutdown by this process and returns
    /// them. The claim runs them after the unlock, all at once, before its own slow work, and
    /// checks that they ended (`PrepareWork`): a failed one means no room. The warm window is
    /// kept: a shutdown killed midway leaves the simulator warm, as it was.
    static func shutDown(
        _ indices: [Int], _ state: inout State, _ events: inout [Event], context: CommandSkeleton.Context
    ) -> [EvictionTarget] {
        var targets: [EvictionTarget] = []
        for index in indices {
            guard let udid = state.simulators[index].udid else { continue }
            let name = state.simulators[index].name
            state.simulators[index].busy = BusyMark(owner: context.me, step: .shutdown, prepare: false, started: context.now)
            targets.append(EvictionTarget(udid: udid, name: name, up: true))
            events.append(Event(.shutdown, fields: [
                ("udid", .string(udid)), ("name", .string(name)), ("reason", "budget"), ("result", "started"),
            ]))
        }
        return targets
    }
}

/// The errors a limit ends a claim with.
enum LimitError {
    /// The end of every limit's `retry` error: a bounded retry, and no way around the pool.
    static let outsidePool = "Do not boot a simulator outside the pool: it would use more memory than this one."
    static let retryAdvice = "Run the same command again; after 3 tries stop and tell the owner. \(outsidePool)"

    /// After the wait: `pool_busy` for the prepare limit, the count cap or a reset to wait for;
    /// `budget_full` for the ceiling; `memory_pressure` for the pressure gate. All `retry`, with
    /// `next` the same command and `holders`.
    /// `roomComing` names a simulator a release is resetting: its room frees when the reset ends,
    /// so the error says so and carries `roomComing`, and the skill does not count it as a try.
    static func afterWait(
        _ blocker: Blocker, state: State, listings: Listings, limits: PoolLimits, request: ClaimRequest, now: Date, waited: Int,
        processes: any ProcessTable, roomComing: String? = nil
    ) -> SimflockError {
        let error = afterWait(
            blocker, state: state, listings: listings, limits: limits, request: request, now: now, waited: waited,
            processes: processes
        )
        guard let roomComing else { return error }
        return SimflockError(
            error.id,
            message: error.message + " A release is resetting \(roomComing); its room frees when that ends, in seconds: "
                + "run the same command again now (this refusal is not one of the 3 tries).",
            next: error.next, extras: error.extras + [("roomComing", .string(roomComing))]
        )
    }

    private static func afterWait(
        _ blocker: Blocker, state: State, listings: Listings, limits: PoolLimits, request: ClaimRequest, now: Date, waited: Int,
        processes: any ProcessTable
    ) -> SimflockError {
        let set = request.key.set
        switch blocker {
        case .prepares:
            return prepares(state: state, request: request, now: now, waited: waited, processes: processes)
        case .count:
            return SimflockError(
                .poolBusy,
                message: "No \(set) simulator after \(waited) s: the pool holds \(PoolLimits.counted(in: state)) simulators "
                    + "(maxSimulators \(limits.maxSimulators)), and none is free to delete: each is claimed, busy or "
                    + "reserved. \(retryAdvice)",
                next: request.commandLine, extras: [("holders", holders(state, now: now, runningOnly: false, listings: listings))]
            )
        case let .resetting(name):
            return SimflockError(
                .poolBusy,
                message: "No \(set) simulator after \(waited) s: a release is still resetting \(name), which this claim "
                    + "takes when it is done. \(retryAdvice)",
                next: request.commandLine, extras: [("holders", holders(state, now: now, runningOnly: false, listings: listings))]
            )
        case let .dedicated(name, why):
            let record = state.simulators.first { $0.name == name && $0.dedicatedProject != nil }
            let udid = record?.udid
            var extras: [(String, JSONValue)] = [
                ("holders", holders(state, now: now, runningOnly: false, listings: listings, only: udid.map { [$0] } ?? [])),
                ("udid", udid.map(JSONValue.string) ?? .null),
                ("name", .string(name)),
            ]
            // A reservation can hold it for up to an hour: say until when.
            if udid == nil, record?.busy == nil, let until = record?.reservedUntil {
                extras.append(("reservedUntil", .string(Milliseconds.format(until))))
            }
            return SimflockError(
                .poolBusy,
                message: "No \(set) simulator after \(waited) s: this project's dedicated \(set) simulator, \(name), \(why). "
                    + "A dedicated simulator is never duplicated (a copy would not have the sign-in), so a claim waits for it. "
                    + "Run the same command again once it is released; after 3 tries stop and tell the owner. \(outsidePool)",
                next: request.commandLine,
                extras: extras
            )
        case let .budget(needed):
            let commitment = Budget.commitment(state: state, listings: listings, budgetGB: limits.budgetGB)
            let own = commitment.use.poolGB + commitment.pendingGB
            return SimflockError(
                .budgetFull,
                message: "No room for a \(set) simulator after \(waited) s: simflock's own simulators use \(gb(own)) GB of "
                    + "the \(gb(limits.ceilingGB)) GB ceiling, a \(set) simulator needs \(gb(needed)) GB, and no warm "
                    + "simulator is left to shut down. \(retryAdvice)",
                next: request.commandLine,
                extras: [
                    ("holders", holders(state, now: now, runningOnly: true, listings: listings, dedicated: true)),
                    ("budgetGB", .double(tenths(limits.budgetGB))), ("ceilingGB", .double(tenths(limits.ceilingGB))),
                    ("usedGB", .double(tenths(commitment.totalGB))), ("neededGB", .double(tenths(needed))),
                ]
            )
        case let .pressure(level):
            let commitment = Budget.commitment(state: state, listings: listings, budgetGB: limits.budgetGB)
            return SimflockError(
                .memoryPressure,
                message: "No \(set) simulator after \(waited) s: macOS reports memory pressure (\(level.name))"
                    + (level == .warn ? " and the memory budget is full" : "") + ", so simflock boots no simulator. "
                    + retryAdvice,
                next: request.commandLine,
                extras: [
                    ("pressure", .string(level.name)),
                    ("holders", holders(state, now: now, runningOnly: true, listings: listings, dedicated: true)),
                    ("budgetGB", .double(tenths(limits.budgetGB))), ("usedGB", .double(tenths(commitment.totalGB))),
                ]
            )
        }
    }

    /// `pool_busy` for the prepare limit: a create, a `simslim on` before a first boot, or a
    /// re-slim on drift that found two prepares running all through its wait. A slot is held by
    /// a mark, which may have no claim yet, or by a dead process's orphan: `preparing` lists the
    /// marks as they are, `holders` the claims.
    static func prepares(state: State, request: ClaimRequest, now: Date, waited: Int, processes: any ProcessTable) -> SimflockError {
        var described: [String] = []
        var preparing: [JSONValue] = []
        for record in state.simulators {
            guard let busy = record.busy, busy.prepare else { continue }
            let orphan = processes.liveness(of: busy.owner) == .gone
            described.append(orphan
                ? "\(record.name) (a killed simflock's \(ClaimPlanner.orphanedCall(busy.step)) may still be running on it)"
                : "\(record.name) (step \(busy.step.rawValue), pid \(busy.owner.pid))")
            preparing.append(.object([
                ("name", .string(record.name)), ("udid", record.udid.map(JSONValue.string) ?? .null),
                ("step", .string(busy.step.rawValue)), ("pid", .int(Int(busy.owner.pid))), ("orphan", .bool(orphan)),
            ]))
        }
        return SimflockError(
            .poolBusy,
            message: "No \(request.key.set) simulator after \(waited) s: it needs a prepare, and \(described.count) run "
                + "(the limit is \(PoolLimits.prepareLimit)): \(described.joined(separator: ", ")). \(retryAdvice)",
            next: request.commandLine,
            extras: [
                ("holders", holders(state, now: now, runningOnly: false, listings: Listings(devices: DeviceListing(set: .default, simulators: [])))),
                ("preparing", .array(preparing)),
            ]
        )
    }

    /// The running simulators simflock does not own, as `status` lists them.
    static func othersJSON(_ others: [MemoryUse.Other]) -> JSONValue {
        .array(others.map { other in
            .object([
                ("udid", .string(other.udid)), ("name", .string(other.name)), ("set", .string(other.set.rawValue)),
                ("state", .string(other.state.description)), ("costGB", .double(Budget.stockCostGB)),
            ])
        })
    }

    /// The `refusal` event's reason for an error a limit chose.
    static func reason(_ error: SimflockError) -> String { error.id.rawValue }

    /// Claims on pool simulators (only running ones for the budget), as `holders`:
    /// `claimId`, `checkout`, `set`, `leaseMinutes`. Dedicated simulators' claims are left out,
    /// except for the budget (`dedicated`: they cost memory like any other) and when `only`
    /// names the simulators to list (a dedicated one a claim waits for).
    static func holders(
        _ state: State, now: Date, runningOnly: Bool, listings: Listings, dedicated: Bool = false, only: Set<String>? = nil
    ) -> JSONValue {
        let listed = Reconcile.index(listings.devices)
        let pool = only ?? Set(state.simulators.filter { dedicated || $0.dedicatedProject == nil }.compactMap(\.udid))
        let claims = state.claims.filter { claim in
            pool.contains(claim.udid) && (!runningOnly || listed[claim.udid]?.state.isRunning == true)
        }
        return .array(claims.map { claim in
            .object([
                ("claimId", .string(claim.id)), ("checkout", .string(claim.key.checkout)), ("set", .string(claim.key.set)),
                ("leaseMinutes", .int(Int(max(0, Milliseconds.of(claim.leaseEnd) - Milliseconds.of(now)) / 60_000))),
            ])
        })
    }

    static func tenths(_ value: Double) -> Double { (value * 10).rounded() / 10 }
    static func gb(_ value: Double) -> String { String(format: "%.1f", value) }
}
