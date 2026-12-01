/// The agent a command runs for.
public enum AgentKind: String, Sendable, Hashable, Codable, CaseIterable {
    case claudeCode = "claude-code"
    case codex
    case other
}

/// Who is calling: the agent, its session, the agent within that session, and the owner
/// process a claim follows.
public struct AgentIdentity: Sendable, Hashable {
    public static let claudePIDVariable = "CLAUDE_PID"
    public static let claudeSessionVariable = "CLAUDE_CODE_SESSION_ID"
    public static let codexSessionVariable = "CODEX_SESSION_ID"
    public static let codexThreadVariable = "CODEX_THREAD_ID"

    public var kind: AgentKind
    public var session: String?
    /// Nil when not known (Claude Code without the hook).
    public var agent: String?
    /// The agent process with its start time. Nil when there is none or it could not be read.
    public var owner: ProcessRef?

    public init(kind: AgentKind, session: String? = nil, agent: String? = nil, owner: ProcessRef? = nil) {
        self.kind = kind
        self.session = session
        self.agent = agent
        self.owner = owner
    }

    /// The identity of the process `processTable.currentPID`.
    ///
    /// The agent is the nearest ancestor that is `CLAUDE_PID` or a process named `codex`; a
    /// nested agent inherits the outer one's variables, so the nearest wins. When the walk finds
    /// neither and `CLAUDE_PID` still runs (a process reparented to launchd), it is Claude Code.
    /// `--agent`, when given, is the session and agent whatever the kind: only the hook sets it.
    public static func resolve(
        environment: some Environment,
        processTable: some ProcessTable,
        argument: AgentArgument? = nil
    ) -> AgentIdentity {
        let (kind, owner) = agentProcess(environment: environment, processTable: processTable)
        var identity = AgentIdentity(kind: kind, owner: owner)
        switch kind {
        case .claudeCode:
            identity.session = value(Self.claudeSessionVariable, in: environment)
        case .codex:
            identity.session = value(Self.codexSessionVariable, in: environment)
            identity.agent = value(Self.codexThreadVariable, in: environment)
        case .other:
            break
        }
        if let argument {
            identity.session = argument.session
            identity.agent = argument.agent
        }
        return identity
    }

    /// The one rule for telling Codex by name. Claude Code is never matched by name: its CLI
    /// process is named after its version (`2.1.317`).
    public static func isCodexProcessName(_ name: String) -> Bool {
        name == "codex"
    }

    static func agentProcess(environment: some Environment, processTable: some ProcessTable) -> (AgentKind, ProcessRef?) {
        let claudePID = value(Self.claudePIDVariable, in: environment).flatMap { Int32($0) }.flatMap { $0 > 1 ? $0 : nil }
        let ancestry = Ancestry(from: processTable.currentPID, in: processTable)
        for entry in ancestry.chain.dropFirst() {
            if entry.pid == claudePID { return (.claudeCode, ProcessRef(entry)) }
            if isCodexProcessName(entry.name) { return (.codex, ProcessRef(entry)) }
        }
        guard let claudePID else { return (.other, nil) }
        switch processTable.lookup(pid: claudePID) {
        case .alive(let entry):
            // A PID that started after simflock is a reuse: Claude Code had already exited.
            if let current = ancestry.chain.first, entry.startMicroseconds > current.startMicroseconds {
                return (.other, nil)
            }
            return (.claudeCode, ProcessRef(entry))
        case .unknown:
            // Unknown is not gone: still Claude Code, but no start time can be stored.
            return (.claudeCode, nil)
        case .gone:
            return (.other, nil)
        }
    }

    /// A variable's value; empty reads as unset.
    private static func value(_ name: String, in environment: some Environment) -> String? {
        environment.value(name).flatMap { $0.isEmpty ? nil : $0 }
    }
}
