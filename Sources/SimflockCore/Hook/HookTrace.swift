import Foundation

/// The `hook` line of the development trace (`TraceLog`): which hook ran and what it did. A hook
/// prints nothing and always exits 0, so without this line a hook that works and one that never
/// fires look the same.
///
/// A `SessionEnd` always gets a line, also one the hook ignored. A `PreToolUse` gets one only
/// when the hook rewrote the command: it runs on every Bash call of every agent, and the trace
/// rotates at 5 MB. The line holds no command text; the rewritten command's own `start` line does.
public enum HookTrace {
    /// The line's fields for `payload`, or nil for a payload that gets no line. `sessionEnd` is
    /// what `SessionEndHook.run` returned for a `.sessionEnd` decision. `result` is `rewrote`
    /// (PreToolUse), or for a SessionEnd `released` (with `claims`), `reconciled` (no claim of its
    /// own, but the peek saw something overdue and a reconcile ran), `skipped` (that reconcile did
    /// not run, with `error`; no `hook` event says so), `no_claims`, `failed` (with `error`) or
    /// `ignored` (a payload of no known agent, or Codex's memory job). A SessionEnd
    /// line also carries the payload's `reason` (`clear`, `logout`, `other`, …) when it has one.
    public static func fields(
        payload: Data, decision: HookDecision, sessionEnd: SessionEndHook.Outcome? = nil, seconds: Double
    ) -> [(String, JSONValue)]? {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: payload), case let .object(pairs) = value
        else { return nil }
        let payloadFields = HookPayload.Fields(pairs)
        let session: JSONValue = payloadFields.string("session_id").map(JSONValue.string) ?? .null
        var fields: [(String, JSONValue)]
        switch decision {
        case .print:
            let agentID: String = payloadFields.string("agent_id") ?? AgentArgument.mainAgent
            fields = [
                ("hookEvent", "PreToolUse"), ("agent", .string(AgentKind.claudeCode.rawValue)), ("session", session),
                ("agentId", .string(agentID)), ("result", "rewrote"),
            ]
        case let .sessionEnd(_, agent):
            fields = [("hookEvent", "SessionEnd"), ("agent", .string(agent.rawValue)), ("session", session)]
            switch sessionEnd {
            case let .released(count)?: fields += [("result", "released"), ("claims", .int(count))]
            case .reconciled?: fields.append(("result", "reconciled"))
            case let .skipped(error)?: fields += [("result", "skipped"), ("error", .string(error))]
            case let .failed(error)?: fields += [("result", "failed"), ("error", .string(error))]
            case .noClaims?, nil: fields.append(("result", "no_claims"))
            }
        case .nothing:
            guard payloadFields.string("hook_event_name") == "SessionEnd" else { return nil }
            fields = [
                ("hookEvent", "SessionEnd"),
                ("agent", HookPayload.agent(payloadFields).map { .string($0.rawValue) } ?? .null),
                ("session", session), ("result", "ignored"),
            ]
        }
        if payloadFields.string("hook_event_name") == "SessionEnd", let reason = payloadFields.string("reason") {
            fields.append(("reason", .string(reason)))
        }
        return fields + [("seconds", .double(seconds))]
    }
}
