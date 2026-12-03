import Foundation

/// A release under the lock, on the reconciled state.
///
/// Which claims it drops, by mode:
/// - Selectors: this checkout's matching claims, the caller's own first. When none is its own and
///   the caller is its session's parent, its session's claims. A subagent releases only its own,
///   and claims of another session are never released. A caller with no session matches on
///   checkout and selectors only (a person in a terminal, or a script).
/// - `--udid`, `--claim <id>`: that claim if the selector rule would allow it, in any checkout;
///   with no session, in this checkout (`--claim`: whoever holds it).
/// - The `SessionEnd` hook: every claim of the ended session, in any checkout.
///
/// Each dropped claim leaves its simulator `dirty` with `lastReleased` now. A booted one is marked
/// `busy` (step `reset`, or `shutdown` with `--shutdown`) for work after the unlock; one that is
/// not booted keeps `dirty`, and so does one released while a claim waits for room (work
/// `deferred`: its reset falls to whoever claims it next). One already `busy` is its own claimant resuming it: that claim finds
/// its claim gone when it delivers and starts over, resetting the simulator first.
struct ReleasePlanner {
    let selector: ReleaseSelector
    let checkout: String
    let caller: AgentIdentity
    let shutdown: Bool
    let context: CommandSkeleton.Context

    func release(_ state: inout State, _ events: inout [Event], _ actions: inout [PostUnlockAction]) -> ReleaseResult {
        let (chosen, match) = choose(state)
        var released: [ReleaseResult.Released] = []
        for claim in chosen {
            guard let entry = drop(claim, match: match, &state, &events, &actions) else { continue }
            released.append(entry)
        }
        guard released.isEmpty else { return ReleaseResult(released: released, held: [], next: nil) }
        let held = heldClaims(state)
        // Only a selector release offers `next`: after `--udid` or `--claim` the one held claim
        // may not be the one the caller meant.
        let releasable = held.filter { $0.reason == "selector" || $0.reason == Self.otherCheckout }
        let next = selector.mode == .selectors && releasable.count == 1 ? releasable[0].release : nil
        return ReleaseResult(released: [], held: held, next: next)
    }

    /// The reason of a held claim that is the caller's own, made from another checkout.
    static let otherCheckout = "other_checkout"

    /// What a release that dropped nothing lists: this checkout's claims; then the caller's own
    /// (its exact identity) from other checkouts, which its `--claim` release gives back from
    /// here; then, for `--claim`, the named claim when it was refused and is not listed yet.
    /// It lists only: nothing in another checkout is ever released without its ID.
    func heldClaims(_ state: State) -> [ReleaseResult.Held] {
        func held(_ claim: ClaimRecord, reason: String) -> ReleaseResult.Held {
            ReleaseResult.Held(
                claimID: claim.id, udid: claim.udid, set: claim.key.set,
                name: state.simulators.first { $0.udid == claim.udid }?.name ?? "",
                identity: claim.key.identity, checkout: claim.key.checkout, reason: reason,
                release: ClaimRequest.releaseCommand(claimID: claim.id)
            )
        }
        var entries = state.claims.filter { $0.key.checkout == checkout }.map { held($0, reason: refusal($0) ?? "selector") }
        if let identity = caller.claimIdentity {
            entries += state.claims
                .filter { $0.key.checkout != checkout && $0.key.identity == identity }
                .map { held($0, reason: Self.otherCheckout) }
        }
        if case let .claim(id) = selector.mode, !entries.contains(where: { $0.claimID == id }),
           let claim = state.claims.first(where: { $0.id == id }), let reason = refusal(claim) {
            entries.append(held(claim, reason: reason))
        }
        return entries
    }

    /// The claims this call drops, and how they matched (for the event log).
    func choose(_ state: State) -> ([ClaimRecord], String) {
        switch selector.mode {
        case .claim:
            return (state.claims.filter { selector.matches($0) && refusal($0) == nil }, "claim")
        case .session:
            return (state.claims.filter(selector.matches), "session_end")
        case .udid:
            let found = state.claims.filter { claim in
                guard selector.matches(claim) else { return false }
                return caller.session == nil ? claim.key.checkout == checkout : refusal(claim) == nil
            }
            return (found, "udid")
        case .selectors:
            let candidates = state.claims.filter { $0.key.checkout == checkout && selector.matches($0) }
            guard let session = caller.session else { return (candidates, "checkout") }
            let own = candidates.filter { $0.key.identity == caller.claimIdentity }
            if !own.isEmpty { return (own, "own") }
            guard caller.isSessionParent else { return ([], "own") }
            return (candidates.filter { $0.session == session }, "session")
        }
    }

    /// Why this caller's selectors may never release `claim`, or nil when they may: its own, its
    /// session's for the session's parent, any claim for a caller with no session.
    func refusal(_ claim: ClaimRecord) -> String? {
        guard let session = caller.session else { return nil }
        if claim.key.identity == caller.claimIdentity { return nil }
        guard claim.session == session else { return "other_session" }
        return caller.isSessionParent ? nil : "other_agent"
    }

    private func drop(
        _ claim: ClaimRecord, match: String, _ state: inout State, _ events: inout [Event], _ actions: inout [PostUnlockAction]
    ) -> ReleaseResult.Released? {
        guard let claimIndex = state.claims.firstIndex(where: { $0.id == claim.id }) else { return nil }
        state.claims.remove(at: claimIndex)
        let now = context.now
        // Reconcile dropped every claim whose simulator's record is gone, so the record exists.
        guard let index = state.simulators.firstIndex(where: { $0.udid == claim.udid }) else { return nil }
        let name = state.simulators[index].name
        let eventIndex = events.count
        state.simulators[index].dirty = true
        state.simulators[index].lastReleased = now
        let work = plan(index, claim: claim, name: name, &state, &events, &actions)
        events.insert(Event(.release, fields: [
            ("claimId", .string(claim.id)), ("udid", .string(claim.udid)), ("name", .string(name)),
            ("set", .string(claim.key.set)), ("checkout", .string(claim.key.checkout)),
            ("identity", claim.key.identity.map(JSONValue.string) ?? .null),
            ("by", caller.claimIdentity.map(JSONValue.string) ?? .null), ("match", .string(match)),
            ("work", .string(work)),
        ]), at: eventIndex)
        return ReleaseResult.Released(udid: claim.udid, set: claim.key.set, name: name, claimID: claim.id, work: work)
    }

    /// Marks the released simulator for its reset or shutdown, if any; returns which (`reset`,
    /// `shutdown`, `deferred` for a reset left to the next claimant, `none`).
    private func plan(
        _ index: Int, claim: ClaimRecord, name: String, _ state: inout State, _ events: inout [Event],
        _ actions: inout [PostUnlockAction]
    ) -> String {
        let now = context.now
        guard state.simulators[index].busy == nil else { return "none" }
        guard let listed = context.listings.devices.simulator(udid: claim.udid)?.state, listed.isUp else {
            state.simulators[index].warmSince = nil
            return "none"
        }
        if shutdown {
            // The window is recorded as over: a shutdown cut short is decided again by the next
            // command's reconcile, as for a warm simulator past its window.
            let over = Milliseconds.date(Milliseconds.of(now) - Int64(Reconcile.warmWindow * 1000))
            state.simulators[index].warmSince = over
            state.simulators[index].busy = BusyMark(owner: context.me, step: .shutdown, prepare: false, started: now)
            actions.append(.shutdown(udid: claim.udid, name: name))
            events.append(Event(.shutdown, fields: [
                ("udid", .string(claim.udid)), ("name", .string(name)), ("reason", "release"), ("result", "started"),
            ]))
            return "shutdown"
        }
        state.simulators[index].warmSince = now
        // Still booting: no reset can run yet; it stays `dirty` for the next claimant.
        guard listed == .booted else { return "none" }
        // A claim is waiting for room: leave the simulator warm and `dirty` for it, so its next
        // pass can shut it down at once (or take it, resetting it first) rather than wait out
        // the reset (`Waiters`).
        if state.waiters?.isEmpty == false { return "deferred" }
        state.simulators[index].busy = BusyMark(
            owner: context.me, step: .reset, prepare: false, started: now, releasedKey: claim.key
        )
        actions.append(.reset(udid: claim.udid, name: name))
        return "reset"
    }
}
