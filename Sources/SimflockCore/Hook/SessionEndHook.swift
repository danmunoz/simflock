import Foundation

/// The `SessionEnd` hook of Claude Code or Codex: releases every claim of the ended session, in
/// any checkout, and no other.
///
/// It first peeks at `state.json` without the lock. When a claim belongs to the ended session it
/// is a release by session through the command skeleton, with the shorter lock deadline
/// `Timing.hookLockDeadline`. When none does but the peek shows something overdue
/// (`Reconcile.hasOverdue`: another session's lapsed lease, a warm simulator past its window) it
/// runs the ordinary reconcile alone, with a try-lock (`Timing.hookReconcileLockDeadline`, 0):
/// a burst of session ends must not queue for the lock against the one that holds claims. So
/// any session's end enforces a lapsed lease. When nothing is overdue it returns at once, so
/// sessions that never used simflock pay no lock and no listing. A hook killed mid-reset leaves the
/// simulator `dirty`, and the next claimant resets it.
///
/// It never throws and prints nothing: a failed release is a `hook` event, and the claims end
/// anyway by owner exit or lease. A failed opportunistic reconcile (the lock not had in time, a
/// listing that failed) is a quiet skip, with no event: the work was someone else's, and the next
/// command or session end does it.
public enum SessionEndHook {
    /// What a run did, for the trace's `hook` line (`HookTrace`).
    public enum Outcome: Sendable, Equatable {
        /// No readable state, or no claim of its own and nothing overdue: nothing was locked.
        case noClaims
        /// How many claims it released.
        case released(Int)
        /// The session had no claim, but the peek saw something overdue, and a reconcile ran.
        case reconciled
        /// As `reconciled`, but the lock or the listing failed: nothing changed, nothing logged.
        /// The trace line says `skipped`.
        case skipped(String)
        /// The error's `error` value; the `hook` event has its message.
        case failed(String)
    }

    @discardableResult
    public static func run(_ dependencies: Dependencies, session: String, agent: AgentKind) -> Outcome {
        var dependencies = dependencies
        dependencies.lockDeadline = dependencies.timing.hookLockDeadline
        guard let state = dependencies.stateStore.peekWithoutLock() else { return .noClaims }
        guard state.claims.contains(where: { $0.session == session }) else {
            guard Reconcile.hasOverdue(in: state, now: Milliseconds.canonical(dependencies.clock.now())) else {
                return .noClaims
            }
            return reconcileOnly(dependencies)
        }
        let skeleton = CommandSkeleton(dependencies: dependencies, commandLine: "simflock hook")
        let caller = AgentIdentity(kind: agent, session: session)
        do {
            let result = try skeleton.run { state, events, actions, context in
                ReleasePlanner(
                    selector: ReleaseSelector(mode: .session(session)), checkout: "", caller: caller, shutdown: false,
                    context: context
                ).release(&state, &events, &actions)
            }
            return .released(result.released.count)
        } catch {
            let failure = Output.simflockError(for: error)
            let event = Event(.hook, fields: [
                ("hookEvent", "SessionEnd"), ("agent", .string(agent.rawValue)), ("session", .string(session)),
                ("result", "failed"), ("error", .string(failure.id.rawValue)), ("message", .string(failure.message)),
            ])
            try? dependencies.stateStore.events.appendWithoutLock(event)
            return .failed(failure.id.rawValue)
        }
    }

    /// A reconcile and its slow work, nothing else: the planner has no change to make.
    private static func reconcileOnly(_ dependencies: Dependencies) -> Outcome {
        var dependencies = dependencies
        let afterwards = dependencies.timing.hookLockDeadline
        dependencies.lockDeadline = dependencies.timing.hookReconcileLockDeadline
        let skeleton = CommandSkeleton(dependencies: dependencies, commandLine: "simflock hook", postUnlockLockDeadline: afterwards)
        do {
            try skeleton.run { _, _, _ in }
            return .reconciled
        } catch {
            return .skipped(Output.simflockError(for: error).id.rawValue)
        }
    }
}
