import Foundation

/// The `SessionEnd` hook of Claude Code or Codex: releases every claim of the ended session, in
/// any checkout, and no other.
///
/// It first peeks at `state.json` without the lock and returns at once when no claim belongs to
/// the ended session, so sessions that never used simflock pay no lock and no listing. Otherwise
/// it is a release by session through the command skeleton, with the shorter lock deadline
/// `Timing.hookLockDeadline`. A hook killed mid-reset leaves the simulator `dirty`, and the next
/// claimant resets it.
///
/// It never throws and prints nothing: a failure is a `hook` event, and the claims end anyway by
/// owner exit or lease.
public enum SessionEndHook {
    public static func run(_ dependencies: Dependencies, session: String, agent: AgentKind) {
        var dependencies = dependencies
        dependencies.lockDeadline = dependencies.timing.hookLockDeadline
        guard let state = dependencies.stateStore.peekWithoutLock(),
              state.claims.contains(where: { $0.session == session })
        else { return }
        let skeleton = CommandSkeleton(dependencies: dependencies, commandLine: "simflock hook")
        let caller = AgentIdentity(kind: agent, session: session)
        do {
            try skeleton.run { state, events, actions, context in
                _ = ReleasePlanner(
                    selector: ReleaseSelector(mode: .session(session)), checkout: "", caller: caller, shutdown: false,
                    context: context
                ).release(&state, &events, &actions)
            }
        } catch {
            let failure = Output.simflockError(for: error)
            let event = Event(.hook, fields: [
                ("hookEvent", "SessionEnd"), ("agent", .string(agent.rawValue)), ("session", .string(session)),
                ("result", "failed"), ("error", .string(failure.id.rawValue)), ("message", .string(failure.message)),
            ])
            try? dependencies.stateStore.events.appendWithoutLock(event)
        }
    }
}
