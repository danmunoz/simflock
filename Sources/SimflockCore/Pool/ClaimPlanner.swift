import Foundation

/// Slow work a claim does outside the lock, on a simulator it has marked `busy`.
struct PrepareJob: Sendable, Equatable {
    /// Nil until `simctl create` returns: a new simulator's name is recorded first.
    var udid: String?
    var name: String
    var kind: SimulatorKind
    /// The record's `slimmed` flag when the job began.
    var slimmed: Bool
    /// The simulator's state as listed under the lock when the job began (shut down for a new
    /// one), so the slow work needs no listing of its own before its first step.
    var state: SimulatorState
    /// The claim with this key existed when the job began.
    var resumed: Bool
    /// Live prepare marks, this one included, when it was written (for the event log).
    var preparesAtOnce: Int
    /// `claim --erase` making a new claim on an existing simulator: shut down, `simctl erase`,
    /// then brought up as any shut-down one. A simulator just created is not erased.
    var erase = false
    /// The simulator is `dirty`: reset after it is up, before it is handed out. Never for a
    /// resumed claim (its own simulator) or after an erase (which clears everything).
    var reset = false
    /// A create at `maxSimulators`: this simulator is deleted first, and its record replaced by
    /// the new one's (`EvictionWork`). `name` is chosen then, from the state and these names.
    var evict: EvictionTarget?
    /// The names listed when the job was decided, for the new name after an eviction.
    var listedNames: [String] = []
    /// Warm simulators marked to be shut down for room, before anything else runs. If one does
    /// not shut down, the claim drops its mark and decides again without counting on it.
    var shutdowns: [EvictionTarget] = []
    /// Set when the admission went over the memory budget: the claim says so when it delivers.
    var overBudget: OverBudget?
    /// The claim's wait as of this pass: a re-slim's wait for a slot spends what is left of it.
    var wait: ClaimWait?
}

/// What one `claim` learned to stay away from, for the rest of it.
struct ClaimAvoid: Sendable, Equatable {
    /// Simulators whose reset failed: skipped by matching, evicted first when room is needed.
    var resets: Set<String> = []
    /// Victims whose eviction failed: not picked again.
    var evictions: Set<String> = []
    /// Warm simulators that did not shut down for room: not counted on again.
    var shutdowns: Set<String> = []
}

/// What a claim does next, decided under the lock on the reconciled state.
enum ClaimDecision: Sendable {
    /// Handed out under the lock: a warm slimmed simulator, or a claim resumed on one that is up.
    case deliver(Delivery)
    /// A simulator is marked `busy` for this process; the slow work follows after the unlock.
    case work(PrepareJob)
    /// The same key is in progress in another process, or a limit leaves no room: look again
    /// after a pause, holding nothing.
    case wait
    /// Refused; the refusal is logged with the state.
    case fail(SimflockError)
}

/// The claim's first pass under the lock. It changes `state` and `events` only for what it
/// decides; a decision to wait changes nothing but the claim's `Waiters` entry.
///
/// In order: wait for the same key in progress (`preparing` when the wait is over); resume this
/// key's claim (`usage` when its stored owner is another live agent process); take a free
/// simulator of exactly this kind in matching order; else create one, evicting a victim at
/// `maxSimulators`, or wait for a release that is resetting one. A dedicated set replaces the
/// last two with `decideDedicated`.
///
/// Anything that boots a simulator, takes a prepare slot or adds a record passes `LimitCheck`
/// first. When nothing fits the claim waits, holding nothing, then fails with `pool_busy`,
/// `budget_full` or `memory_pressure`. Over the soft budget it goes on with `overBudget`.
struct ClaimPlanner {
    let request: ClaimRequest
    let context: CommandSkeleton.Context
    /// The claim's wait so far, this pass included.
    let wait: ClaimWait
    let limits: PoolLimits
    /// macOS's memory pressure, read before this pass's lock.
    var pressure: MemoryPressure? = nil
    let random: () -> UInt32
    /// What this `claim` failed on so far.
    var avoid = ClaimAvoid()
    /// Warm simulators past their window that this pass shuts down after the unlock, unless it
    /// takes one (`ClaimWarmWindow`): the budget counts them as shut down.
    var stopping: Set<String> = []

    var key: ClaimKey { request.key }

    func decide(_ state: inout State, _ events: inout [Event]) -> ClaimDecision {
        let listed = Reconcile.index(context.listings.devices)

        if let index = state.simulators.firstIndex(where: { $0.busy?.claimKey == key }) {
            return waitOrGiveUp(state.simulators[index], &events)
        }

        if let claimIndex = state.claims.firstIndex(where: { $0.key == key }) {
            return resume(claimIndex, &state, &events, listed: listed)
        }

        // A dedicated set is matched on project and set only, never created twice (Dedicated.swift).
        if let dedicated = request.dedicated { return decideDedicated(dedicated, &state, &events, listed: listed) }

        var blocked: Blocker?
        // `--erase` removes the app, so with it `--app` picks nothing.
        let candidates = Matching.candidates(
            in: state, listed: listed, kind: request.kind, checkout: key.checkout, project: request.project,
            app: request.erase ? nil : request.app
        )
            .filter { state.simulators[$0].udid.map { !avoid.resets.contains($0) } ?? true }
        for index in candidates {
            let listedState = state.simulators[index].udid.flatMap { listed[$0] }?.state ?? .shutdown
            switch take(index, listed: listedState, &state, &events) {
            case let .decided(decision): return decision
            case let .blocked(blocker): blocked = blocked ?? blocker
            }
        }
        if let blocked { return waitOrFail(blocked, &state, &events) }
        return create(&state, &events, listed: listed)
    }

    enum Take {
        case decided(ClaimDecision)
        /// It does not fit now: the next candidate, or a wait.
        case blocked(Blocker)
    }

    /// Takes the free simulator at `index`, listed `listedState`: handed out at once when it is
    /// booted, slimmed and not `dirty` (and the claim has no `--erase`), else marked `busy` for
    /// the slow work once it passes the limits. The first claim on a dedicated simulator just
    /// created carries `needsSignIn`.
    func take(_ index: Int, listed listedState: SimulatorState, _ state: inout State, _ events: inout [Event]) -> Take {
        let record = state.simulators[index]
        if listedState == .booted, record.slimmed, !record.dirty, !request.erase {
            touch(&state.simulators[index])
            var claim = newClaim(on: record.udid!, state: state)
            if record.needsSignIn == true {
                claim.needsSignIn = true
                state.simulators[index].needsSignIn = nil
            }
            state.claims.append(claim)
            state.simulators[index].warmSince = nil
            let delivery = Delivery(
                claim: claim, record: state.simulators[index], resumed: false, overBudget: check(state).overBudgetNow()
            )
            events.append(Event.claimed(delivery, [("path", "warm")] + request.eventFields(delivery)))
            return .decided(.deliver(delivery))
        }
        let step = firstStep(record, listed: listedState, resumed: false)
        switch check(state).admit(prepare: step == .slim, addGB: addGB(listedState), keep: [index], keepUp: avoid.shutdowns) {
        case let .go(shutdowns, overBudget):
            let targets = LimitCheck.shutDown(shutdowns, &state, &events, context: context)
            touch(&state.simulators[index])
            return .decided(.work(job(
                mark(&state, index, resumed: false, listed: listedState), shutdowns: targets, overBudget: overBudget
            )))
        case let .blocked(blocker):
            return .blocked(blocker)
        }
    }

    /// A new simulator, under the cap (evicting first) and the other limits.
    private func create(_ state: inout State, _ events: inout [Event], listed: [String: ListedSimulator]) -> ClaimDecision {
        let now = context.now
        // A release is resetting this key's claim's simulator, free in seconds: wait for it and take it
        // back rather than create or evict. Other keys go on: matching skips a busy simulator.
        let atCap = PoolLimits.counted(in: state) >= limits.maxSimulators
        // At the cap, any free simulator of exactly this kind that a release is resetting will do:
        // waiting seconds for it beats evicting and creating. Below the cap only this key's.
        if let resetting = state.simulators.first(where: { record in
            record.busy?.step == .reset && record.busy?.claimKey == nil && record.dedicatedProject == nil
                && (record.busy?.releasedKey == key || atCap && record.busy?.releasedKey != nil)
                && record.set == request.kind.set && record.deviceType == request.kind.deviceType
                && record.runtime == request.kind.runtime
        }) {
            return waitOrFail(.resetting(name: resetting.name), &state, &events)
        }
        var victim: Int?
        if atCap {
            victim = Eviction.victim(in: state, listed: listed, prefer: avoid.resets, avoid: avoid.evictions)
            guard victim != nil else { return waitOrFail(.count, &state, &events) }
        }
        let freed = victim.flatMap { index -> Double? in
            guard let udid = state.simulators[index].udid, listed[udid]?.state.isRunning == true else { return nil }
            return Budget.cost(of: state.simulators[index].set)
        } ?? 0
        let cost = Budget.cost(of: request.kind.set)
        let targets: [EvictionTarget]
        let overBudget: OverBudget?
        switch check(state).admit(prepare: true, addGB: cost, freedGB: freed, keep: victim.map { [$0] } ?? [], keepUp: avoid.shutdowns) {
        case let .blocked(blocker):
            return waitOrFail(blocker, &state, &events)
        case let .go(shutdowns, over):
            targets = LimitCheck.shutDown(shutdowns, &state, &events, context: context)
            overBudget = over
        }
        let listedNames = context.listings.devices.simulators.map(\.name)
        if let victim {
            let record = state.simulators[victim]
            state.simulators[victim].busy = BusyMark(owner: context.me, claimKey: key, step: .evict, prepare: true, started: now)
            // A new simulator has nothing to erase: `--erase` is recorded on its claim only.
            return .work(job(PrepareJob(
                udid: nil, name: "", kind: request.kind, slimmed: false, state: .shutdown, resumed: false,
                preparesAtOnce: PoolLimits.prepares(in: state),
                evict: EvictionTarget(udid: record.udid!, name: record.name, up: listed[record.udid!]?.state.isUp == true),
                listedNames: listedNames
            ), shutdowns: targets, overBudget: overBudget))
        }
        let name = Matching.newName(set: request.kind.set, state: state, listedNames: listedNames)
        var record = SimulatorRecord(
            name: name, set: request.kind.set, deviceType: request.kind.deviceType, runtime: request.kind.runtime,
            lastUsed: now, lastCheckout: key.checkout, lastProject: request.project, slimmed: false
        )
        record.busy = BusyMark(owner: context.me, claimKey: key, step: .create, prepare: true, started: now)
        state.simulators.append(record)
        return .work(job(PrepareJob(
            udid: nil, name: name, kind: request.kind, slimmed: false, state: .shutdown, resumed: false,
            preparesAtOnce: PoolLimits.prepares(in: state)
        ), shutdowns: targets, overBudget: overBudget))
    }

    /// `job` with the claim's wait, the budget shutdowns that come first, and whether it goes
    /// over the budget.
    func job(_ job: PrepareJob, shutdowns: [EvictionTarget], overBudget: OverBudget? = nil) -> PrepareJob {
        var job = job
        job.shutdowns = shutdowns
        job.overBudget = overBudget
        job.wait = wait
        return job
    }

    func check(_ state: State) -> LimitCheck {
        LimitCheck(state: state, listings: context.listings, limits: limits, pressure: pressure, stopping: stopping)
    }

    /// The memory a simulator in `listed` state adds when this claim brings it up.
    func addGB(_ listed: SimulatorState) -> Double {
        listed.isRunning ? 0 : Budget.cost(of: request.kind.set)
    }

    /// Waits while the claim's wait lasts, then fails as the blocker says. A limit that waits for
    /// room records this claim as a waiter first (`Waiters`), on every pass and on the refusal.
    func waitOrFail(_ blocker: Blocker, _ state: inout State, _ events: inout [Event]) -> ClaimDecision {
        Waiters.note(blocker, key: key, now: context.now, in: &state)
        guard wait.isOver else { return .wait }
        let roomComing = Waiters.name(blocker) != nil ? Waiters.roomComing(state, processes: context.processes) : nil
        return refuse(LimitError.afterWait(
            blocker, state: state, listings: context.listings, limits: limits, request: request, now: context.now,
            waited: wait.seconds, processes: context.processes, roomComing: roomComing
        ), &events)
    }

    /// A refusal a limit chose, logged as a `refusal` event.
    func refuse(_ error: SimflockError, _ events: inout [Event]) -> ClaimDecision {
        events.append(Event.refusal(key, reason: LimitError.reason(error)))
        return .fail(error)
    }

    private func waitOrGiveUp(_ record: SimulatorRecord, _ events: inout [Event]) -> ClaimDecision {
        guard wait.isOver else { return .wait }
        let step = record.busy?.step.rawValue ?? "unknown"
        events.append(Event.refusal(key, reason: "preparing", [("udid", record.udid.map(JSONValue.string) ?? .null), ("step", .string(step))]))
        let orphaned = record.busy.map { context.processes.liveness(of: $0.owner) == .gone } ?? false
        let who = orphaned
            ? "a killed simflock's \(Self.orphanedCall(record.busy?.step)) may still be running on it"
            : "another simflock is \(["reset", "erase", "shutdown", "evict", "delete"].contains(step) ? "working on" : "preparing") it (step \(step))"
        return .fail(SimflockError(
            .preparing,
            message: "The same claim is not ready after \(wait.seconds) s: \(record.name) is busy, and \(who). "
                + "Run the same command again.",
            next: request.commandLine
        ))
    }

    /// The call a dead mark's orphan may still be running, as the refusal names it.
    static func orphanedCall(_ step: BusyStep?) -> String {
        switch step {
        case .create: "`simctl create`"
        case .slim: "`simslim on`"
        case .reset: "reset call (`simctl terminate` or a setting)"
        case .erase: "`simctl shutdown` or `simctl erase`"
        case .evict: "`simctl shutdown` (an eviction)"
        case .delete: "`simctl delete` (an eviction)"
        case let step?: "`\(step.rawValue)`"
        case nil: "call"
        }
    }

    private func resume(
        _ claimIndex: Int, _ state: inout State, _ events: inout [Event], listed: [String: ListedSimulator]
    ) -> ClaimDecision {
        let now = context.now
        var claim = state.claims[claimIndex]
        if let stored = claim.owner, let caller = request.identity.owner, stored != caller,
           context.processes.liveness(of: stored) == .alive {
            let suggestion = Self.freeName(in: state, key: key)
            events.append(Event.refusal(key, reason: "other_owner", [("claimId", .string(claim.id)), ("owner", .int(Int(stored.pid)))]))
            return .fail(SimflockError(
                .usage,
                message: "This checkout's \(key.set) claim \(claim.id) with the same identity belongs to another agent "
                    + "process (pid \(stored.pid)), so it is not handed to this one. Each worker passes its own --name.",
                next: ClaimRequest.command("claim", key: key, name: suggestion)
            ))
        }
        if request.erase, claim.erase != true {
            events.append(Event.refusal(key, reason: "erase_on_existing", [("claimId", .string(claim.id))]))
            return .fail(SimflockError(
                .usage,
                message: "This caller's \(key.set) claim \(claim.id) was made without --erase, and --erase acts only when a "
                    + "claim is made. Release it with `next`, then run `\(ClaimRequest.command("claim", key: key, name: key.name)) --erase`.",
                next: ClaimRequest.releaseCommand(claimID: claim.id)
            ))
        }
        // Reconcile dropped every claim whose simulator is gone, so the record exists.
        guard let index = state.simulators.firstIndex(where: { $0.udid == claim.udid }) else {
            return .fail(SimflockError(.internal, message: "Claim \(claim.id) is on \(claim.udid), which state.json does not record."))
        }
        // Busy under another key: a slow step reconcile or a release runs on it. Wait for it.
        if state.simulators[index].busy != nil { return waitOrGiveUp(state.simulators[index], &events) }
        let listedState = listed[claim.udid]?.state ?? .shutdown
        let handBack = listedState == .booted && state.simulators[index].slimmed
        var targets: [EvictionTarget] = []
        var overBudget: OverBudget?
        if !handBack, let dedicated = request.dedicated,
           let missing = Dedicated.missing(state.simulators[index], listed: listed[claim.udid], catalog: dedicated.catalog) {
            // Its runtime is gone: it cannot boot, and it is never replaced (the sign-in).
            return refuse(Dedicated.runtimeMissing(state.simulators[index], missing, project: dedicated.project), &events)
        }
        if !handBack {
            // Booting its own simulator again takes room in the budget like any boot.
            let step = firstStep(state.simulators[index], listed: listedState, resumed: true)
            switch check(state).admit(prepare: step == .slim, addGB: addGB(listedState), keep: [index], keepUp: avoid.shutdowns) {
            case let .go(shutdowns, over):
                targets = LimitCheck.shutDown(shutdowns, &state, &events, context: context)
                overBudget = over
            case let .blocked(blocker):
                return waitOrFail(blocker, &state, &events)
            }
        }
        claim.leaseEnd = ClaimTiming.leaseEnd(from: now)
        claim.owner = request.identity.owner ?? claim.owner
        state.claims[claimIndex] = claim
        touch(&state.simulators[index])
        if handBack {
            let delivery = Delivery(
                claim: claim, record: state.simulators[index], resumed: true, overBudget: check(state).overBudgetNow()
            )
            events.append(Event.claimed(delivery, [("path", "warm")] + request.eventFields(delivery)))
            return .deliver(delivery)
        }
        return .work(job(mark(&state, index, resumed: true, listed: listedState), shutdowns: targets, overBudget: overBudget))
    }

    /// The first step of the slow work on `record`. A simulator never slimmed is never booted
    /// stock: `simslim on` boots it slim (a prepare, which takes a slot). One that is up already
    /// (a killed `simslim on` booted it) is verified first. `PrepareWork` writes `slim` again just
    /// before `simslim on` runs, restarting the step's time.
    private func firstStep(_ record: SimulatorRecord, listed: SimulatorState, resumed: Bool) -> BusyStep {
        let erase = request.erase && !resumed
        let reset = record.dirty && !resumed && !erase
        return if erase {
            .erase
        } else if !record.slimmed {
            listed.isUp ? .verify : .slim
        } else if listed == .booted, reset {
            .reset
        } else {
            .boot
        }
    }

    /// Marks the record at `index` busy for this claim; its first step follows from its state.
    /// The caller has passed the limits for it: a `slim` takes a prepare slot here.
    private func mark(_ state: inout State, _ index: Int, resumed: Bool, listed: SimulatorState) -> PrepareJob {
        let record = state.simulators[index]
        let erase = request.erase && !resumed
        let reset = record.dirty && !resumed && !erase
        let step = firstStep(record, listed: listed, resumed: resumed)
        state.simulators[index].busy = BusyMark(
            owner: context.me, claimKey: key, step: step, prepare: step == .slim, started: context.now
        )
        return PrepareJob(
            udid: record.udid, name: record.name, kind: SimulatorKind(set: record.set, deviceType: record.deviceType, runtime: record.runtime),
            slimmed: record.slimmed, state: listed, resumed: resumed, preparesAtOnce: PoolLimits.prepares(in: state), erase: erase,
            reset: reset
        )
    }

    /// A `dirty` simulator is never handed out here: `mark` gives it a reset first.
    func touch(_ record: inout SimulatorRecord) {
        record.lastUsed = context.now
        record.lastCheckout = key.checkout
        record.lastProject = request.project ?? record.lastProject
    }

    func newClaim(on udid: String, state: State) -> ClaimRecord {
        ClaimRecord(
            id: Matching.claimID(taken: Set(state.claims.map(\.id)), random: random), key: key, udid: udid,
            owner: request.identity.owner, leaseEnd: ClaimTiming.leaseEnd(from: context.now)
        )
    }

    /// The first `--name` of the form `worker-<n>` (n from 2) that no claim of this checkout and
    /// set uses: the `next` of a refusal.
    static func freeName(in state: State, key: ClaimKey) -> String {
        let used = Set(state.claims.filter { $0.key.checkout == key.checkout && $0.key.set == key.set }.compactMap(\.key.name))
        var number = 2
        while used.contains("worker-\(number)") { number += 1 }
        return "worker-\(number)"
    }
}
