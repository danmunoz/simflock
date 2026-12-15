import Foundation

/// The claim's record was taken from it mid-prepare: reconcile dropped it (the simulator was
/// deleted by hand) or the mark is no longer this process's. The claim starts over.
struct PrepareLost: Error {}

/// A warm simulator the claim marked to shut down for room did not go down: there is no room.
/// The claim's own mark is gone; it decides again without counting on those simulators.
struct BudgetShutdownFailed: Error {
    let udids: Set<String>
}

/// The reset of a `dirty` simulator failed: the mark is cleared and it stays `dirty`. The claim
/// starts over without it.
struct ResetFailed: Error {
    let udid: String
    let name: String
    let error: SimflockError
}

/// The slow work of a claim, after the unlock, on the simulator it marked `busy`.
/// Each step is recorded under the lock before it runs, and each result after it, only while
/// the mark is still this process's: a stale claimant never overwrites a newer one, and a record
/// reconcile dropped meanwhile ends the prepare as `PrepareLost`.
///
/// Steps: `simctl create` (UDID recorded at once), `simslim on` or `verify`, boot, `verify`, then
/// the reset of a `dirty` simulator. A simulator is never booted stock: `simslim on` boots it
/// slim. Erase and reset calls restamp the mark first, for reconcile's orphan grace; a killed one
/// leaves `dirty` kept and the same `claim` starts it over. A failed step is `prepare_failed`.
struct PrepareWork {
    let store: StateStore
    let simctl: Simctl
    let simslim: SimSlim
    let clock: any Clock
    let me: ProcessRef
    let profile: URL
    let request: ClaimRequest
    let random: () -> UInt32
    /// The claim wait and poll, for a re-slim that waits for a prepare slot.
    let timing: Timing
    /// To tell a dead prepare's orphan from a live one in `pool_busy`.
    let processes: any ProcessTable
    /// The claim's wait as of the pass that decided the job (`PrepareJob.wait`).
    var claimWait: ClaimWait?

    var key: ClaimKey { request.key }

    /// Runs `job` and hands out its claim. Throws `PrepareLost`, or the step's `SimflockError`
    /// after clearing the mark. A create at `maxSimulators` evicts its victim first
    /// (`EvictionWork`), which names the new simulator.
    func run(_ job: PrepareJob) throws -> Delivery {
        var job = job
        if !job.shutdowns.isEmpty { try shutDownForRoom(job) }
        if let target = job.evict {
            let (listedNames, kind) = (job.listedNames, job.kind)
            job.name = try EvictionWork(store: store, simctl: simctl, clock: clock, me: me, key: key).run(
                target, newName: { Matching.newName(set: kind.set, state: $0, listedNames: listedNames) }, kind: kind
            )
        }
        var timer = StepTimer(clock: clock, preparesAtOnce: job.preparesAtOnce)
        var udid = job.udid
        do {
            if udid == nil { udid = try create(job, &timer) }
            var state = job.udid == nil ? SimulatorState.shutdown : job.state
            if job.erase {
                try erase(udid!, &timer)
                state = .shutdown
            }
            // A warm, slimmed simulator here is a dirty one: it needs only its reset (a warm
            // hand-out has no `verify`).
            if !(job.slimmed && state == .booted) { try bringUp(udid!, slimmed: job.slimmed, state: state, &timer) }
            var reset: ResetWork.Report?
            if job.reset {
                do {
                    reset = try self.reset(udid!, &timer)
                } catch let error as SimflockError {
                    let event = Event.reset(udid: udid!, name: job.name, reason: "claim", outcome: .failure(error), seconds: timer.last)
                    guard try abandon(udid: udid, name: job.name, event: event) else { throw PrepareLost() }
                    throw ResetFailed(udid: udid!, name: job.name, error: error)
                }
            }
            return try deliver(udid!, job: job, timer: timer, reset: reset)
        } catch let error as SimflockError where error.id == .sessionEnded {
            // `deliver` left the simulator free already: nothing to abandon, no restart.
            throw error
        } catch let error as SimflockError {
            // A simulator deleted mid-prepare: reconcile drops its record next, and the claim
            // starts over.
            let vanished = try udid.map { try simctl.listDevices().simulator(udid: $0) == nil } ?? false
            if try abandon(udid: udid, name: job.name), !vanished { throw error }
            throw PrepareLost()
        }
    }

    // MARK: Steps

    private func create(_ job: PrepareJob, _ timer: inout StepTimer) throws -> String {
        timer.prepared = true
        let udid = try timer.time(.create) {
            try simctl.create(name: job.name, deviceType: job.kind.deviceType, runtime: job.kind.runtime)
        }
        enum Outcome { case kept, lost, duplicate }
        let outcome = try store.withLock { state, events -> Outcome in
            guard let index = state.simulators.firstIndex(where: { $0.udid == nil && $0.name == job.name && isMine($0) }) else {
                // The record is gone: keep the simulator this process created, unclaimed. A
                // dedicated one stays the project's, unless the project has one again by now:
                // then this one is a duplicate, deleted below.
                let project = request.dedicated?.project
                if let project, let other = Dedicated.index(in: state, project: project, set: job.kind.set) {
                    // A record that already holds this very simulator (adopted by its name) is
                    // the project's one, not a duplicate: it must never be deleted.
                    return state.simulators[other].udid == udid ? .lost : .duplicate
                }
                state.simulators.append(SimulatorRecord(
                    udid: udid, name: job.name, set: job.kind.set, deviceType: job.kind.deviceType,
                    runtime: job.kind.runtime, dedicatedProject: project, lastCheckout: key.checkout, slimmed: false,
                    needsSignIn: project != nil ? true : nil
                ))
                return .lost
            }
            // The step stays `create` until `simslim on` starts: a dead `create` mark with a UDID
            // has no orphan to wait for.
            state.simulators[index].udid = udid
            events.append(Event(.create, fields: [
                ("udid", .string(udid)), ("name", .string(job.name)), ("set", .string(job.kind.set)),
                ("deviceType", .string(job.kind.deviceType)), ("runtime", .string(job.kind.runtime)),
                ("seconds", .double(timer.last)),
            ]))
            return .kept
        }
        switch outcome {
        case .kept: return udid
        case .lost: throw PrepareLost()
        case .duplicate:
            try deleteDuplicate(udid, name: job.name)
            throw PrepareLost()
        }
    }

    /// A dedicated simulator this call just created whose project has another record by now:
    /// it is never booted and has no sign-in, so it is deleted rather than left unrecorded
    /// beside the project's one. A `delete` event (reason `duplicate`) records the result.
    private func deleteDuplicate(_ udid: String, name: String) throws {
        let started = clock.now()
        var result = "deleted"
        var message: String?
        do {
            if try simctl.delete(udid) == .notFound { result = "not_found" }
        } catch {
            result = "failed"
            message = error.message
        }
        let seconds = StepTimer.seconds(from: started, to: clock.now())
        try store.withLock { _, events in
            var fields: [(String, JSONValue)] = [
                ("udid", .string(udid)), ("name", .string(name)), ("reason", "duplicate"), ("result", .string(result)),
            ]
            if let message { fields.append(("message", .string(message))) }
            fields.append(("seconds", .double(seconds)))
            events.append(Event(.delete, fields: fields))
        }
    }

    private func bringUp(_ udid: String, slimmed wasSlimmed: Bool, state: SimulatorState, _ timer: inout StepTimer) throws {
        var slimmed = wasSlimmed
        var verified = false
        var slims = 0
        var boots = 0
        if !slimmed {
            if state.isUp {
                try step(udid, .verify, prepare: timer.prepared)
                try timer.time(.verify) { try failedStep { try simctl.bootstatus(udid) } }
                if case .matches = try timer.time(.verify, { try simslim.verify(udid: udid, profile: profile) }) {
                    try recordSlimmed(udid)
                    slimmed = true
                    verified = true
                }
            }
            if !slimmed {
                try slim(udid, &timer)
                slims += 1
            }
        } else if state != .booted {
            try boot(udid, &timer)
            boots += 1
        }
        while !verified {
            // A prepare holds its slot through its `verify`.
            try step(udid, .verify, prepare: timer.prepared)
            switch try timer.time(.verify, { try simslim.verify(udid: udid, profile: profile) }) {
            case .matches:
                verified = true
            case let .drifted(missing, extra):
                guard slims == 0 else {
                    throw SimflockError(
                        .prepareFailed,
                        message: "\(udid) still differs from the \(key.set) profile after simslim on "
                            + "(\(missing.count) services not disabled, \(extra.count) disabled beyond it)."
                    )
                }
                try slim(udid, &timer)
                slims += 1
            case let .notBooted(state):
                guard boots < 2 else {
                    throw SimflockError(.prepareFailed, message: "\(udid) does not stay booted (it is \(state)).")
                }
                try boot(udid, &timer)
                boots += 1
            case let .failed(message):
                if try simctl.listDevices().simulator(udid: udid) == nil { throw PrepareLost() }
                throw SimflockError(.prepareFailed, message: "simslim verify failed on \(udid): \(message)")
            }
        }
    }

    /// `simslim on` (a prepare): it boots the simulator slim; `slimmed` is recorded at once. The
    /// step is written `slim` with `slimmed` false just before it runs, so a claim killed while
    /// it runs (a re-slim on drift included) leaves a simulator every successor verifies first.
    private func slim(_ udid: String, _ timer: inout StepTimer) throws {
        let atOnce = try takeSlot(udid, wait: claimWait)
        if !timer.prepared { timer.preparesAtOnce = atOnce }
        timer.prepared = true
        timer.slimmed = true
        do {
            try timer.time(.slim) {
                try simslim.on(udid: udid, profile: profile)
                try failedStep { try simctl.bootstatus(udid) }
            }
        } catch {
            // Best effort: the record may be gone, and the original failure is what counts.
            let seconds = timer.last
            try? onRecord(udid) { record, events in
                events.append(slimEvent(udid, record.name, "failed", seconds))
            }
            throw error
        }
        let seconds = timer.last
        try onRecord(udid) { record, events in
            record.slimmed = true
            events.append(slimEvent(udid, record.name, "done", seconds))
        }
    }

    private func slimEvent(_ udid: String, _ name: String, _ result: String, _ seconds: Double) -> Event {
        Event(.slim, fields: [
            ("udid", .string(udid)), ("name", .string(name)), ("result", .string(result)), ("seconds", .double(seconds)),
        ])
    }

    /// Writes step `slim`, `prepare` true and `slimmed` false in one pass under the lock. A mark
    /// that holds a slot already (a create's) keeps it; any other (a re-slim on drift, a first
    /// `simslim on` on a simulator found up) takes a free one, or waits for one, polling as the
    /// claim wait does and holding only its own simulator's mark (which takes no slot) meanwhile.
    /// Past the claim wait, `slimmed` is cleared (so the next claimant verifies it before any
    /// hand-out), `run` clears the mark, and the claim fails with `pool_busy`.
    /// Returns the prepares running, this one included, once it holds its slot.
    private func takeSlot(_ udid: String, wait claimWait: ClaimWait?) throws -> Int {
        // One claim, one wait: what is left of it, from now.
        var wait = claimWait ?? ClaimWait(timing: timing, began: clock.now())
        wait.resume(at: clock.now())
        while true {
            let now = Milliseconds.canonical(clock.now())
            wait.observe(now)
            let over = wait.isOver
            let outcome = try store.withLock { state, events -> Result<Int, SimflockError>? in
                guard let index = state.simulators.firstIndex(where: { $0.udid == udid && isMine($0) }) else { throw PrepareLost() }
                let holds = state.simulators[index].busy?.prepare == true
                guard holds || PoolLimits.prepares(in: state) < PoolLimits.prepareLimit else {
                    guard over else { return nil }
                    // It needs `simslim on` (drift, or never slimmed): the next claimant verifies
                    // it first rather than take it warm.
                    state.simulators[index].slimmed = false
                    events.append(Event.refusal(key, reason: ErrorID.poolBusy.rawValue, [("udid", .string(udid)), ("step", "slim")]))
                    return .failure(LimitError.prepares(
                        state: state, request: request, now: now, waited: wait.seconds, processes: processes
                    ))
                }
                state.simulators[index].busy?.step = .slim
                state.simulators[index].busy?.prepare = true
                state.simulators[index].busy?.started = now
                state.simulators[index].slimmed = false
                return .success(PoolLimits.prepares(in: state))
            }
            switch outcome {
            case let .success(atOnce)?: return atOnce
            case let .failure(error)?: throw error
            case nil: clock.sleep(seconds: timing.claimPoll)
            }
        }
    }

    /// The budget shutdowns this claim's pass decided, all at once. If any simulator is not down
    /// after them there is no room: the claim's own mark is dropped (a name-only record with it,
    /// a victim back to the pool, nothing having run on either) and it decides again.
    private func shutDownForRoom(_ job: PrepareJob) throws {
        let work = PostUnlockWork(simctl: simctl, store: store, clock: clock, me: me)
        let down = work.shutDownAll(job.shutdowns.map { ($0.udid, $0.name) })
        let failed = Set(job.shutdowns.map(\.udid)).subtracting(down)
        guard !failed.isEmpty else { return }
        if let target = job.evict {
            try store.withLock { state in
                if let index = state.simulators.firstIndex(where: { $0.udid == target.udid && isMine($0) }) {
                    state.simulators[index].busy = nil
                }
            }
        } else {
            _ = try abandon(udid: job.udid, name: job.name)
        }
        throw BudgetShutdownFailed(udids: failed)
    }

    private func boot(_ udid: String, _ timer: inout StepTimer) throws {
        try step(udid, .boot, prepare: timer.prepared)
        timer.booted = true
        let outcome = try timer.time(.boot) { () throws -> Simctl.BootOutcome in
            try failedStep {
                let outcome = try simctl.boot(udid)
                try simctl.bootstatus(udid)
                return outcome
            }
        }
        let seconds = timer.last
        try onRecord(udid) { record, events in
            events.append(Event(.boot, fields: [
                ("udid", .string(udid)), ("name", .string(record.name)),
                ("result", .string(outcome == .booted ? "booted" : "already_booted")), ("seconds", .double(seconds)),
            ]))
        }
    }

    /// `simctl shutdown` (a simulator already down is fine), then `simctl erase`, which needs it
    /// down. Not a prepare. An erase clears `dirty`: nothing of the last claimant is left.
    private func erase(_ udid: String, _ timer: inout StepTimer) throws {
        try timer.time(.erase) {
            try failedStep {
                try step(udid, .erase, prepare: false)
                if try simctl.shutdown(udid) == .notFound { throw PrepareLost() }
                try step(udid, .erase, prepare: false)
                try simctl.erase(udid)
            }
        }
        let seconds = timer.last
        try onRecord(udid) { record, events in
            record.dirty = false
            record.apps = nil
            events.append(Event(.erase, fields: [("udid", .string(udid)), ("name", .string(record.name)), ("seconds", .double(seconds))]))
        }
    }

    /// The reset of a `dirty` simulator, now up (`ResetWork`). Not a prepare.
    private func reset(_ udid: String, _ timer: inout StepTimer) throws -> ResetWork.Report {
        try timer.time(.reset) {
            try failedStep {
                try step(udid, .reset, prepare: false)
                return try ResetWork(simctl: simctl).run(udid) { try step(udid, .reset, prepare: false) }
            }
        }
    }

    /// A `simctl boot` or `bootstatus` failure is a failed prepare step (`prepare_failed`), not
    /// a bug; a timeout, `sandboxed` and `setup` keep their own identifiers.
    private func failedStep<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as SimflockError where error.id == .internal {
            throw SimflockError(.prepareFailed, message: error.message, next: error.next, extras: error.extras)
        }
    }

    // MARK: Records

    /// Records the step this process is about to run.
    private func step(_ udid: String, _ step: BusyStep, prepare: Bool) throws {
        let now = Milliseconds.canonical(clock.now())
        try onRecord(udid) { record, _ in
            record.busy?.step = step
            record.busy?.prepare = prepare
            record.busy?.started = now
        }
    }

    private func recordSlimmed(_ udid: String) throws {
        try onRecord(udid) { record, _ in record.slimmed = true }
    }

    /// Changes this process's record of `udid` under the lock; `PrepareLost` when it is gone
    /// or its mark is not this process's.
    private func onRecord(_ udid: String, _ change: (inout SimulatorRecord, inout [Event]) -> Void) throws {
        try store.withLock { state, events in
            guard let index = state.simulators.firstIndex(where: { $0.udid == udid && isMine($0) }) else { throw PrepareLost() }
            change(&state.simulators[index], &events)
        }
    }

    private func isMine(_ record: SimulatorRecord) -> Bool {
        record.busy?.owner == me && record.busy?.claimKey == key
    }

    /// After a failed step: the mark is cleared if it is still this process's, and a name-only
    /// record (its `simctl create` failed) is dropped. Returns false when the record is gone.
    private func abandon(udid: String?, name: String, event: Event? = nil) throws -> Bool {
        let now = Milliseconds.canonical(clock.now())
        return try store.withLock { state, events in
            guard let index = state.simulators.firstIndex(where: { ($0.udid == udid && udid != nil || $0.udid == nil && $0.name == name) && isMine($0) })
            else { return false }
            if state.simulators[index].udid == nil {
                events.append(Event.dropSimulator(state.simulators[index], reason: .neverCreated))
                state.simulators.remove(at: index)
            } else {
                state.simulators[index].busy = nil
                // As reconcile does for a cleared mark; it clears this when the simulator is down.
                state.simulators[index].warmSince = now
            }
            if let event { events.append(event) }
            return true
        }
    }

    /// Writes the claim, or renews the one with this key, and clears the mark; a reset or erase
    /// that ran clears `dirty`. A resumed claim that a `release` dropped meanwhile is not written
    /// again: the mark is cleared and the claim starts over (`PrepareLost`), so the simulator,
    /// now `dirty`, is reset before it is handed out. A claim whose session ended while it ran
    /// writes nothing and fails with `session_ended` (`EndedSessions`): the simulator stays free
    /// and warm, clean when its reset ran.
    private func deliver(_ udid: String, job: PrepareJob, timer: StepTimer, reset: ResetWork.Report?) throws -> Delivery {
        let delivered = try store.withLock { state, events -> Result<Delivery, SimflockError>? in
            let now = Milliseconds.canonical(clock.now())
            guard let index = state.simulators.firstIndex(where: { $0.udid == udid && isMine($0) }) else { throw PrepareLost() }
            state.simulators[index].busy = nil
            if job.resumed, !state.claims.contains(where: { $0.key == key }) {
                state.simulators[index].warmSince = now
                return nil
            }
            if let reset {
                state.simulators[index].dirty = false
                state.simulators[index].record(apps: reset.installed)
                events.append(Event.reset(udid: udid, name: state.simulators[index].name, reason: "claim", outcome: .success(reset), seconds: timer.last))
            }
            if let ended = EndedSessions.end(of: key, startedAt: request.started, in: state) {
                state.simulators[index].warmSince = now
                events.append(EndedSessions.refusal(key, ended: ended, udid: udid))
                return .failure(EndedSessions.error(request, ended: ended))
            }
            state.simulators[index].lastUsed = now
            state.simulators[index].lastCheckout = key.checkout
            state.simulators[index].lastProject = request.project ?? state.simulators[index].lastProject
            state.simulators[index].warmSince = nil
            let delivery: Delivery
            if let claimIndex = state.claims.firstIndex(where: { $0.key == key }) {
                state.claims[claimIndex].leaseEnd = ClaimTiming.leaseEnd(from: now)
                state.claims[claimIndex].owner = request.identity.owner ?? state.claims[claimIndex].owner
                let claim = state.claims[claimIndex]
                // Another process delivered this key first: its claim stands, and this simulator
                // stays free and warm.
                if claim.udid != udid { state.simulators[index].warmSince = now }
                let record = state.simulators.first { $0.udid == claim.udid } ?? state.simulators[index]
                delivery = Delivery(claim: claim, record: record, resumed: true, overBudget: job.overBudget)
            } else {
                // The first claim on a dedicated simulator just created reports `needsSignIn`.
                let signIn = state.simulators[index].needsSignIn == true
                state.simulators[index].needsSignIn = nil
                let claim = ClaimRecord(
                    id: Matching.claimID(taken: Set(state.claims.map(\.id)), random: random), key: key, udid: udid,
                    owner: request.identity.owner, leaseEnd: ClaimTiming.leaseEnd(from: now), erase: request.erase ? true : nil,
                    needsSignIn: signIn ? true : nil
                )
                state.claims.append(claim)
                delivery = Delivery(claim: claim, record: state.simulators[index], resumed: false, overBudget: job.overBudget)
            }
            events.append(Event.claimed(delivery, [("path", .string(timer.path))] + timer.fields + request.eventFields(delivery)))
            return .success(delivery)
        }
        guard let delivered else { throw PrepareLost() }
        return try delivered.get()
    }
}
