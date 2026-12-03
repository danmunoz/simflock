import Foundation

/// What `simflock hook` does with one payload.
public enum HookDecision: Sendable, Equatable {
    case nothing
    /// Print this one line (the PreToolUse answer with `updatedInput`).
    case print(String)
    case sessionEnd(session: String, agent: AgentKind)
}

/// Reads a hook payload and decides, from the payload's fields alone (never the environment):
/// which agent sent it, which event it is, and what to do. Pure: no lock, no file, no process.
public enum HookPayload {
    /// A payload larger than this is not read.
    public static let maxBytes = 1 << 20

    public static func decide(_ payload: Data) -> HookDecision {
        guard payload.count <= maxBytes,
              let value = try? JSONDecoder().decode(JSONValue.self, from: payload),
              case let .object(pairs) = value
        else { return .nothing }
        let fields = Fields(pairs)
        switch fields.string("hook_event_name") {
        case "PreToolUse": return preToolUse(fields)
        case "SessionEnd": return sessionEnd(fields)
        default: return .nothing
        }
    }

    /// The tool-call timeout a `simflock claim` call gets, in milliseconds: Claude Code's
    /// maximum by default. A claim can take minutes on a slow Mac; past its timeout the call
    /// moves to the background (spike B2), and the agent waits for it there instead.
    public static let claimTimeoutMilliseconds = 600_000

    /// Claude Code's PreToolUse of a Bash call whose command runs simflock: the command with
    /// `--agent <session_id>/<agent_id or main>`, and for a `simflock claim` a `timeout` of
    /// `claimTimeoutMilliseconds` when it had none or a shorter one (Claude Code caps it at its
    /// `BASH_MAX_TIMEOUT_MS`; spike S4, 2026-12-02). Codex's PreToolUse (it has `turn_id`) gets
    /// nothing: Codex does not apply `updatedInput`, logs the hook as failed, and takes its
    /// identity from the environment.
    static func preToolUse(_ fields: Fields) -> HookDecision {
        guard agent(fields) == .claudeCode, fields.string("tool_name") == "Bash",
              let session = fields.string("session_id"),
              case let .object(input)? = fields["tool_input"],
              let command = Fields(input).string("command")
        else { return .nothing }
        let agentID: String
        switch fields["agent_id"] {
        case nil, .null?: agentID = AgentArgument.mainAgent
        case let .string(value)?: agentID = value
        default: return .nothing
        }
        guard let argument = try? AgentArgument(session: session, agent: agentID) else { return .nothing }
        let rewritten = AgentRewrite.rewrite(command, agent: argument)
        let timeout = claimTimeout(input, command: command)
        guard rewritten != nil || timeout != nil else { return .nothing }
        // The updated input replaces the whole tool input, so keep its other fields.
        var pairs = input.map { key, value in (key, key == "command" ? rewritten.map(JSONValue.string) ?? value : value) }
        if let timeout {
            pairs.removeAll { $0.0 == "timeout" }
            pairs.append(("timeout", .int(timeout)))
        }
        let updated = JSONValue.object(pairs)
        let output = JSONValue.object([
            ("hookSpecificOutput", .object([("hookEventName", "PreToolUse"), ("updatedInput", updated)])),
        ])
        return .print(output.compact + "\n")
    }

    /// The timeout to set on a Bash call that runs `simflock claim`, or nil to leave the call's
    /// own: one at or over `claimTimeoutMilliseconds`, or a call already in the background.
    static func claimTimeout(_ input: [(String, JSONValue)], command: String) -> Int? {
        let fields = Fields(input)
        if case .bool(true)? = fields["run_in_background"] { return nil }
        guard AgentRewrite.runsClaim(command) else { return nil }
        switch fields["timeout"] {
        case let .int(value)? where value >= claimTimeoutMilliseconds: return nil
        case let .double(value)? where value >= Double(claimTimeoutMilliseconds): return nil
        default: return claimTimeoutMilliseconds
        }
    }

    /// SessionEnd of Claude Code or Codex: release the session's claims. Codex's background
    /// memory job is a session of its own (`transcript_path` null, `cwd` its `memories` folder);
    /// it holds no claims and gets nothing, so it never takes the lock.
    static func sessionEnd(_ fields: Fields) -> HookDecision {
        guard let session = fields.string("session_id"), (try? AgentArgument(session: session, agent: "main")) != nil,
              let agent = agent(fields), agent != .other
        else { return .nothing }
        return .sessionEnd(session: session, agent: agent)
    }

    /// Which agent sent the payload, from its fields; nil when it matches neither, or is
    /// Codex's memory job (`.other`).
    ///
    /// - Codex: a `turn_id` (every Codex event but SessionStart and SessionEnd has one), or a
    ///   transcript named `rollout-….jsonl`. The memory job: `transcript_path` null and a `cwd`
    ///   ending in `/memories`.
    /// - Claude Code: no `turn_id`, a `transcript_path` string, and for a PreToolUse a
    ///   `tool_use_id`; for a SessionEnd a `prompt_id` or a transcript named
    ///   `<session_id>.jsonl`.
    static func agent(_ fields: Fields) -> AgentKind? {
        guard fields.string("session_id") != nil else { return nil }
        if case .null? = fields["transcript_path"] {
            return fields.string("cwd")?.hasSuffix("/memories") == true && fields["turn_id"] == nil ? .other : nil
        }
        guard let transcript = fields.string("transcript_path") else { return nil }
        let file = transcript.split(separator: "/").last.map(String.init) ?? ""
        if fields["turn_id"] != nil { return fields.string("turn_id") != nil ? .codex : nil }
        if file.hasPrefix("rollout-"), file.hasSuffix(".jsonl") { return .codex }
        switch fields.string("hook_event_name") {
        case "PreToolUse":
            return fields.string("tool_use_id") != nil ? .claudeCode : nil
        case "SessionEnd":
            return fields.string("prompt_id") != nil || file == "\(fields.string("session_id") ?? "").jsonl" ? .claudeCode : nil
        default:
            return nil
        }
    }

    struct Fields {
        let pairs: [(String, JSONValue)]

        init(_ pairs: [(String, JSONValue)]) { self.pairs = pairs }

        subscript(_ name: String) -> JSONValue? { pairs.first { $0.0 == name }?.1 }

        func string(_ name: String) -> String? {
            if case let .string(value)? = self[name] { return value }
            return nil
        }
    }
}
