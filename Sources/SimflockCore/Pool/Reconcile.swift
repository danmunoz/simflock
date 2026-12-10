import Foundation

/// Both device sets as `simctl` listed them, under the lock.
public struct Listings: Sendable, Equatable {
    /// The default set: the pool's simulators and the user's own.
    public var devices: DeviceListing
    /// The testing set: xcodebuild's parallel-testing clones. Only the budget reads it.
    public var testing: DeviceListing

    public init(devices: DeviceListing, testing: DeviceListing = DeviceListing(set: .testing, simulators: [])) {
        self.devices = devices
        self.testing = testing
    }
}

/// Slow work reconcile decided, run by the command after it unlocks. Its simulator is already
/// recorded `busy` under this process when the state is written.
public enum PostUnlockAction: Sendable, Equatable {
    /// A warm simulator past its window, or one `release --shutdown` gave back.
    case shutdown(udid: String, name: String)
    /// A released simulator's reset.
    case reset(udid: String, name: String)
}

/// Why reconcile dropped a record or a claim; the `reason` of a `drop` event.
public enum DropReason: String, Sendable, CaseIterable {
    /// The claim's owner process is gone.
    case ownerGone = "owner_gone"
    /// The claim's lease ended by wall-clock time.
    case lease
    /// The simulator is no longer listed (deleted by hand, or by Xcode).
    case simulatorGone = "simulator_gone"
    /// A name-only record whose creator died, and no simulator has exactly that name.
    case neverCreated = "never_created"
    /// A name-only record whose creator died, and more than one simulator has that name.
    case nameAmbiguous = "name_ambiguous"
    /// `uninstall` forgot a reserved name no simulator has taken yet.
    case uninstall
}

/// What reconcile returns: the state to write, the events to log after the write, and the slow
/// work to run after the unlock.
public struct ReconcileOutcome: Sendable {
    public var state: State
    public var events: [Event]
    public var actions: [PostUnlockAction]
}

/// Brings the state in line with the Mac, on every locking command. A pure function of the
/// listings, the process table and the time it is handed; it only changes records.
///
/// Rules, run in the order 1, 4, 2, 3:
/// 1. Drop records of simulators that are no longer listed, with their claims.
/// 4. Clear `busy` marks whose process is gone, unless an orphaned call may still run
///    (`orphanGrace`); give a name-only record its simulator's UDID, or drop it.
/// 2. Drop claims whose owner is gone or whose lease ended, and mark their simulators `dirty`.
/// 3. Track warm windows; a simulator past its window is marked `busy` for a shutdown.
///
/// Rule 4 runs before 2 and 3 so a dead mark is not mistaken for work in progress. `unknown`
/// liveness (`EPERM`) never drops a claim or clears a mark; a lease still ends by time.
public enum Reconcile {
    /// The warm window: 10 minutes after the last release.
    public static let warmWindow: Double = 600

    /// - Parameters:
    ///   - now: the command's one reading of the clock, taken under the lock.
    ///   - me: this process, the owner of the busy marks for the shutdowns it decides.
    ///   - timing: the orphan graces and the reservation.
    public static func run(
        _ state: State, listings: Listings, processes: some ProcessTable, now: Date, me: ProcessRef,
        timing: Timing = .standard
    ) -> ReconcileOutcome {
        var pass = Pass(
            state: state, listed: Self.index(listings.devices), processes: processes,
            now: Milliseconds.canonical(now), me: me, timing: timing
        )
        pass.dropVanished()
        pass.clearDeadBusyMarks()
        pass.dropEndedClaims()
        pass.trackWarm()
        Waiters.expire(&pass.state, now: now)
        return ReconcileOutcome(state: pass.state, events: pass.events, actions: pass.actions)
    }

    public static func index(_ listing: DeviceListing) -> [String: ListedSimulator] {
        Dictionary(listing.simulators.map { ($0.udid, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// How long a dead process's step may still be running in its orphaned child
    /// (`Timing.createGrace`, `slimGrace`, `resetGrace`, `eraseGrace`, `evictGrace`). Nil for a step whose orphan nothing
    /// waits for: a `boot` that finishes on its own is harmless (the next claim boots and
    /// verifies a simulator it finds booting), `verify` changes nothing, and a `shutdown` is
    /// done again by whoever finds the simulator up.
    public static func orphanGrace(_ step: BusyStep, timing: Timing = .standard) -> Double? {
        switch step {
        case .create: timing.createGrace
        case .slim: timing.slimGrace
        case .reset: timing.resetGrace
        case .erase: timing.eraseGrace
        case .evict: timing.evictGrace
        default: nil
        }
    }

    /// The end of a warm window that began at `since`, compared in whole milliseconds.
    public static func warmWindowIsOver(since: Date, now: Date) -> Bool {
        Milliseconds.of(now) >= Milliseconds.of(since) + Int64(warmWindow * 1000)
    }
}

/// One run of the rules over a copy of the state.
private struct Pass<Table: ProcessTable> {
    var state: State
    let listed: [String: ListedSimulator]
    let processes: Table
    let now: Date
    let me: ProcessRef
    let timing: Timing
    var events: [Event] = []
    var actions: [PostUnlockAction] = []

    init(state: State, listed: [String: ListedSimulator], processes: Table, now: Date, me: ProcessRef, timing: Timing) {
        self.state = state
        self.listed = listed
        self.processes = processes
        self.now = now
        self.me = me
        self.timing = timing
    }

    /// Rule 1. A name-only record is left to rule 4. So is a live eviction's victim: its evictor
    /// replaces the record itself once `simctl delete` returns, so the count under
    /// `maxSimulators` never drops while the slot is still its own. A dead evictor's victim that
    /// is gone, or an `evicting` record that is gone, is dropped here: the delete landed.
    mutating func dropVanished() {
        var kept: [SimulatorRecord] = []
        for record in state.simulators {
            if let busy = record.busy, busy.step == .evict || busy.step == .delete,
               processes.liveness(of: busy.owner) != .gone {
                kept.append(record)
            } else if let udid = record.udid, listed[udid] == nil {
                events.append(Event.dropSimulator(record, reason: .simulatorGone))
            } else {
                kept.append(record)
            }
        }
        state.simulators = kept
        let recorded = Set(kept.compactMap(\.udid))
        var claims: [ClaimRecord] = []
        for claim in state.claims {
            if recorded.contains(claim.udid) {
                claims.append(claim)
            } else {
                events.append(Event.dropClaim(claim, reason: .simulatorGone))
            }
        }
        state.claims = claims
    }

    /// Rule 4.
    mutating func clearDeadBusyMarks() {
        var dropped: Set<Int> = []
        for index in state.simulators.indices {
            if var busy = state.simulators[index].busy {
                guard processes.liveness(of: busy.owner) == .gone else { continue }
                // A start later than now (the clock was set back) would stretch the orphan
                // grace: the step starts now instead, as a warm window does.
                if Milliseconds.of(busy.started) > Milliseconds.of(now) {
                    busy.started = now
                    state.simulators[index].busy = busy
                }
                if busy.step == .delete {
                    // Its `simctl delete` began and may still land at any time: it never returns
                    // to the pool. (Gone from the listing, rule 1 dropped it already.)
                    state.simulators[index].busy = nil
                    state.simulators[index].evicting = true
                    continue
                }
                if orphanMayStillRun(busy, state.simulators[index]) { continue }
                state.simulators[index].busy = nil
                if state.simulators[index].udid == nil, busy.step == .create {
                    // Past its grace the key is free, but the name stays reserved (see `adopt`).
                    state.simulators[index].reservedUntil = Milliseconds.date(
                        Milliseconds.of(busy.started) + Int64(timing.reservation * 1000)
                    )
                }
                if busy.step != .shutdown, let udid = state.simulators[index].udid, listed[udid]?.state.isUp == true {
                    state.simulators[index].warmSince = now
                }
            }
            guard state.simulators[index].udid == nil else { continue }
            if let reason = adopt(index) {
                events.append(Event.dropSimulator(state.simulators[index], reason: reason))
                dropped.insert(index)
            }
        }
        state.simulators = state.simulators.enumerated().filter { !dropped.contains($0.offset) }.map(\.element)
    }

    /// A dead `claim`'s `simctl create` or `simslim on`, or a dead reset's or erase's last call,
    /// runs on in a process group of its own. Its mark stays, and nobody takes the simulator,
    /// while that call may still be working: a `create` whose name is not listed yet, an `on`
    /// whose simulator is not up yet, a reset or erase call whatever is listed, each for at most
    /// `Reconcile.orphanGrace` after the step (or the call) began. So the next `claim` never
    /// starts a second create for the same name, or a second `on` beside the first.
    private func orphanMayStillRun(_ busy: BusyMark, _ record: SimulatorRecord) -> Bool {
        guard let grace = Reconcile.orphanGrace(busy.step, timing: timing),
              Milliseconds.of(now) < Milliseconds.of(busy.started) + Int64(grace * 1000)
        else { return false }
        switch busy.step {
        case .create:
            return record.udid == nil && !listed.values.contains { $0.name == record.name }
        case .slim:
            // Most of `simslim on` is its boot: the slot is held until the simulator is booted.
            guard let udid = record.udid, let entry = listed[udid] else { return false }
            return entry.state != .booted
        case .reset, .erase, .evict:
            // Nothing on the Mac shows whether the orphaned call still runs, so the mark stays for
            // the grace after that call began (each reset, erase or eviction call restamps
            // `started`). A victim still listed past it returns to the pool.
            return true
        default:
            return false
        }
    }

    /// Gives the name-only record at `index` the UDID of the one listed simulator with exactly
    /// its name that no other record holds; returns why it must be dropped otherwise. A
    /// reservation (a dead `create` past its grace) with no such simulator yet is kept until
    /// `reservedUntil`, so its name is not chosen again while an orphaned `simctl create` may
    /// still finish: no two simulators get one name, and none goes untracked.
    private mutating func adopt(_ index: Int) -> DropReason? {
        let record = state.simulators[index]
        let held = Set(state.simulators.compactMap(\.udid))
        let candidates = listed.values.filter { $0.name == record.name && !held.contains($0.udid) }
        guard candidates.count == 1, let found = candidates.first else {
            guard candidates.isEmpty else { return .nameAmbiguous }
            if let until = record.reservedUntil, Milliseconds.of(now) < Milliseconds.of(until) { return nil }
            return .neverCreated
        }
        state.simulators[index].udid = found.udid
        state.simulators[index].reservedUntil = nil
        if found.state.isUp { state.simulators[index].warmSince = now }
        return nil
    }

    /// Rule 2.
    mutating func dropEndedClaims() {
        var dropped: [ClaimRecord] = []
        var kept: [ClaimRecord] = []
        for claim in state.claims {
            let reason: DropReason
            if let owner = claim.owner, processes.liveness(of: owner) == .gone {
                reason = .ownerGone
            } else if Milliseconds.of(claim.leaseEnd) <= Milliseconds.of(now) {
                reason = .lease
            } else {
                kept.append(claim)
                continue
            }
            events.append(Event.dropClaim(claim, reason: reason))
            dropped.append(claim)
        }
        state.claims = kept
        let stillClaimed = Set(state.claims.map(\.udid))
        for claim in dropped where !stillClaimed.contains(claim.udid) {
            guard let index = state.simulators.firstIndex(where: { $0.udid == claim.udid }) else { continue }
            state.simulators[index].dirty = true
            state.simulators[index].lastReleased = now
            if state.simulators[index].busy == nil, listed[claim.udid]?.state.isUp == true {
                state.simulators[index].warmSince = now
            }
        }
    }

    /// Rule 3.
    mutating func trackWarm() {
        let claimed = Set(state.claims.map(\.udid))
        for index in state.simulators.indices {
            let record = state.simulators[index]
            guard let udid = record.udid, record.busy == nil else { continue }
            guard let entry = listed[udid], entry.state.isUp, !claimed.contains(udid) else {
                state.simulators[index].warmSince = nil
                continue
            }
            // A start in the future (the clock was set back) would stretch the window: the
            // window starts now instead.
            guard let since = record.warmSince, Milliseconds.of(since) <= Milliseconds.of(now) else {
                state.simulators[index].warmSince = now
                continue
            }
            guard Reconcile.warmWindowIsOver(since: since, now: now) else { continue }
            state.simulators[index].busy = BusyMark(owner: me, step: .shutdown, prepare: false, started: now)
            actions.append(.shutdown(udid: udid, name: record.name))
            events.append(Event(.shutdown, fields: [
                ("udid", .string(udid)), ("name", .string(record.name)), ("reason", "warm_window"),
                ("warmSince", .string(Milliseconds.format(since))), ("result", "started"),
            ]))
        }
    }
}

extension Event {
    /// `{"event":"drop","udid":…,"name":…,"reason":…}` for a simulator record.
    static func dropSimulator(_ record: SimulatorRecord, reason: DropReason) -> Event {
        Event(.drop, fields: [
            ("udid", record.udid.map(JSONValue.string) ?? .null), ("name", .string(record.name)),
            ("reason", .string(reason.rawValue)),
        ])
    }

    /// `{"event":"drop","udid":…,"claimId":…,"reason":…}` for a claim.
    static func dropClaim(_ claim: ClaimRecord, reason: DropReason) -> Event {
        Event(.drop, fields: [
            ("udid", .string(claim.udid)), ("claimId", .string(claim.id)), ("set", .string(claim.key.set)),
            ("checkout", .string(claim.key.checkout)), ("reason", .string(reason.rawValue)),
        ])
    }
}
