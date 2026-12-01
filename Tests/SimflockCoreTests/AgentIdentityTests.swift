import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 1: the identity table, on fake processes.
@Suite struct AgentIdentityTests {
    static let claudeSession = "0b1c9f6e-5b7a-4f43-9d1e-2f1f4b2f9a10"
    static let codexSession = "019a4c2e-codex-session"
    static let codexThread = "019a4c2e-codex-thread-2"

    /// launchd ← Claude.app (50) ← Claude Code CLI named after its version (100) ← zsh (200) ← simflock.
    static func claudeTree() -> FakeProcessTable {
        processTree([(50, 1, "Claude"), (100, 50, "2.1.317"), (200, 100, "zsh"), (1000, 200, "simflock")])
    }

    static func claudeEnvironment(_ extra: [String: String] = [:]) -> FakeEnvironment {
        FakeEnvironment(variables: ["CLAUDE_PID": "100", "CLAUDE_CODE_SESSION_ID": claudeSession].merging(extra) { $1 })
    }

    static let codexVariables = ["CODEX_SESSION_ID": codexSession, "CODEX_THREAD_ID": codexThread]

    static func ref(_ table: FakeProcessTable, _ pid: Int32) throws -> ProcessRef {
        guard case .alive(let entry) = table.lookup(pid: pid) else { throw CancellationError() }
        return ProcessRef(entry)
    }

    @Test func claudeCodeWithHookTakesSessionAndAgentFromTheArgument() throws {
        let table = Self.claudeTree()
        let argument = try AgentArgument(parsing: "\(Self.claudeSession)/a0000000000000001")
        let identity = AgentIdentity.resolve(environment: Self.claudeEnvironment(), processTable: table, argument: argument)
        #expect(identity == AgentIdentity(kind: .claudeCode, session: Self.claudeSession, agent: "a0000000000000001", owner: try Self.ref(table, 100)))
    }

    @Test func claudeCodeMainThreadWithHookIsMain() throws {
        let table = Self.claudeTree()
        let argument = try AgentArgument(parsing: "\(Self.claudeSession)/main")
        let identity = AgentIdentity.resolve(environment: Self.claudeEnvironment(), processTable: table, argument: argument)
        #expect(identity.agent == AgentArgument.mainAgent)
    }

    @Test func claudeCodeWithoutHookHasTheSessionAndNoAgent() throws {
        let table = Self.claudeTree()
        let identity = AgentIdentity.resolve(environment: Self.claudeEnvironment(), processTable: table)
        #expect(identity == AgentIdentity(kind: .claudeCode, session: Self.claudeSession, agent: nil, owner: try Self.ref(table, 100)))
    }

    @Test func codexTakesSessionAndThreadFromTheEnvironment() throws {
        let table = processTree([(300, 1, "codex"), (310, 300, "zsh"), (1000, 310, "simflock")])
        let identity = AgentIdentity.resolve(environment: FakeEnvironment(variables: Self.codexVariables), processTable: table)
        #expect(identity == AgentIdentity(kind: .codex, session: Self.codexSession, agent: Self.codexThread, owner: try Self.ref(table, 300)))
    }

    @Test func otherHasNoIdentityAndNoOwner() {
        let table = processTree([(200, 1, "zsh"), (1000, 200, "simflock")])
        let identity = AgentIdentity.resolve(environment: FakeEnvironment(), processTable: table)
        #expect(identity == AgentIdentity(kind: .other))
    }

    @Test func otherIgnoresStrayAgentVariables() {
        // Codex variables with no codex process, Claude's session with no CLAUDE_PID.
        let table = processTree([(200, 1, "zsh"), (1000, 200, "simflock")])
        let environment = FakeEnvironment(variables: Self.codexVariables.merging(["CLAUDE_CODE_SESSION_ID": Self.claudeSession]) { $1 })
        #expect(AgentIdentity.resolve(environment: environment, processTable: table) == AgentIdentity(kind: .other))
    }

    @Test func codexInsideClaudeCodeIsCodex() throws {
        let table = processTree([(100, 1, "2.1.317"), (150, 100, "zsh"), (300, 150, "codex"), (310, 300, "zsh"), (1000, 310, "simflock")])
        let environment = Self.claudeEnvironment(Self.codexVariables)
        let identity = AgentIdentity.resolve(environment: environment, processTable: table)
        #expect(identity == AgentIdentity(kind: .codex, session: Self.codexSession, agent: Self.codexThread, owner: try Self.ref(table, 300)))
    }

    @Test func claudeCodeInsideCodexIsClaudeCode() throws {
        let table = processTree([(300, 1, "codex"), (310, 300, "zsh"), (400, 310, "2.1.330"), (410, 400, "zsh"), (1000, 410, "simflock")])
        let environment = FakeEnvironment(variables: Self.codexVariables.merging(["CLAUDE_PID": "400", "CLAUDE_CODE_SESSION_ID": Self.claudeSession]) { $1 })
        let identity = AgentIdentity.resolve(environment: environment, processTable: table)
        #expect(identity == AgentIdentity(kind: .claudeCode, session: Self.claudeSession, agent: nil, owner: try Self.ref(table, 400)))
    }

    @Test func claudeCodeInsideClaudeCodeIsTheInnerOne() throws {
        // The inner Claude Code sets its own CLAUDE_PID over the outer one's.
        let table = processTree([(100, 1, "2.1.317"), (150, 100, "zsh"), (400, 150, "2.1.317"), (410, 400, "zsh"), (1000, 410, "simflock")])
        let identity = AgentIdentity.resolve(environment: Self.claudeEnvironment(["CLAUDE_PID": "400"]), processTable: table)
        #expect(identity.kind == .claudeCode)
        #expect(identity.owner == (try Self.ref(table, 400)))
    }

    @Test func codexInsideCodexIsTheInnerOne() throws {
        let table = processTree([(300, 1, "codex"), (310, 300, "zsh"), (500, 310, "codex"), (510, 500, "zsh"), (1000, 510, "simflock")])
        let identity = AgentIdentity.resolve(environment: FakeEnvironment(variables: Self.codexVariables), processTable: table)
        #expect(identity.owner == (try Self.ref(table, 500)))
    }

    @Test func reparentedWithLiveClaudePIDIsClaudeCode() throws {
        let table = processTree([(100, 1, "2.1.317"), (1000, 1, "simflock")])
        let identity = AgentIdentity.resolve(environment: Self.claudeEnvironment(), processTable: table)
        #expect(identity == AgentIdentity(kind: .claudeCode, session: Self.claudeSession, agent: nil, owner: try Self.ref(table, 100)))
    }

    @Test func reparentedWithDeadClaudePIDIsOther() {
        let table = processTree([(1000, 1, "simflock")])
        let identity = AgentIdentity.resolve(environment: Self.claudeEnvironment(), processTable: table)
        #expect(identity == AgentIdentity(kind: .other))
    }

    @Test func reparentedWithClaudePIDReusedAfterSimflockStartedIsOther() {
        // simflock starts first; PID 100 now names a process that started later.
        let table = processTree([(1000, 1, "simflock"), (100, 1, "Safari")])
        let identity = AgentIdentity.resolve(environment: Self.claudeEnvironment(), processTable: table)
        #expect(identity == AgentIdentity(kind: .other))
    }

    @Test func reparentedWithUnreadableClaudePIDIsClaudeCodeWithNoOwner() {
        let table = processTree([(1000, 1, "simflock")])
        table.markUnreadable(pid: 100)
        let identity = AgentIdentity.resolve(environment: Self.claudeEnvironment(), processTable: table)
        #expect(identity == AgentIdentity(kind: .claudeCode, session: Self.claudeSession, agent: nil, owner: nil))
    }

    @Test func walkCutShortByAMissingParentFallsBackToClaudePID() throws {
        let table = processTree([(100, 1, "2.1.317"), (1000, 777, "simflock")])
        let identity = AgentIdentity.resolve(environment: Self.claudeEnvironment(), processTable: table)
        #expect(identity.kind == .claudeCode)
        #expect(identity.owner == (try Self.ref(table, 100)))
    }

    @Test func claudeCodeIsFoundByPIDNotByName() {
        // A process named `claude` with no CLAUDE_PID is not an agent.
        let table = processTree([(100, 1, "claude"), (200, 100, "zsh"), (1000, 200, "simflock")])
        #expect(AgentIdentity.resolve(environment: FakeEnvironment(), processTable: table).kind == .other)
    }

    @Test(arguments: [
        ("codex", true), ("Codex", false), ("codex-exec", false), ("node", false), ("2.1.317", false), ("claude", false), ("", false),
    ])
    func codexIsMatchedByExactName(_ name: String, _ matches: Bool) {
        #expect(AgentIdentity.isCodexProcessName(name) == matches)
    }

    @Test(arguments: ["", "abc", "1", "0", "-5", "100x"])
    func unusableClaudePIDIsIgnored(_ value: String) {
        let table = processTree([(100, 1, "2.1.317"), (200, 100, "zsh"), (1000, 200, "simflock")])
        let identity = AgentIdentity.resolve(environment: Self.claudeEnvironment(["CLAUDE_PID": value]), processTable: table)
        #expect(identity == AgentIdentity(kind: .other))
    }

    @Test func simflockItselfIsNotItsOwnAgent() {
        let table = processTree([(200, 1, "zsh"), (1000, 200, "codex")])
        #expect(AgentIdentity.resolve(environment: FakeEnvironment(), processTable: table).kind == .other)
    }

    @Test func agentArgumentWinsOverCodexVariables() throws {
        let table = processTree([(300, 1, "codex"), (1000, 300, "simflock")])
        let argument = try AgentArgument(parsing: "s1/a1")
        let identity = AgentIdentity.resolve(environment: FakeEnvironment(variables: Self.codexVariables), processTable: table, argument: argument)
        #expect(identity == AgentIdentity(kind: .codex, session: "s1", agent: "a1", owner: try Self.ref(table, 300)))
    }

    @Test func emptyVariablesReadAsUnset() throws {
        let table = Self.claudeTree()
        let identity = AgentIdentity.resolve(environment: Self.claudeEnvironment(["CLAUDE_CODE_SESSION_ID": ""]), processTable: table)
        #expect(identity.kind == .claudeCode)
        #expect(identity.session == nil)
    }
}

@Suite struct AgentArgumentTests {
    @Test(arguments: [
        ("0b1c9f6e-5b7a-4f43-9d1e-2f1f4b2f9a10/main", "0b1c9f6e-5b7a-4f43-9d1e-2f1f4b2f9a10", "main"),
        ("0b1c9f6e-5b7a-4f43-9d1e-2f1f4b2f9a10/a0000000000000001", "0b1c9f6e-5b7a-4f43-9d1e-2f1f4b2f9a10", "a0000000000000001"),
        ("S.1_x/A-2", "S.1_x", "A-2"),
    ])
    func validArgumentParses(_ text: String, _ session: String, _ agent: String) throws {
        let argument = try AgentArgument(parsing: text)
        #expect(argument.session == session)
        #expect(argument.agent == agent)
        #expect(argument.description == text)
    }

    @Test func partsOfTheLongestLengthParse() throws {
        let part = String(repeating: "a", count: AgentArgument.maxPartLength)
        #expect(try AgentArgument(parsing: "\(part)/\(part)").session == part)
    }

    @Test(arguments: [
        ("", "one '/'"),
        ("session", "one '/'"),
        ("a/b/c", "one '/'"),
        ("/main", "session part is empty"),
        ("session/", "agent part is empty"),
        ("/", "session part is empty"),
        ("se ssion/main", "session part may hold only"),
        ("session/ma;in", "agent part may hold only"),
        ("séssion/main", "session part may hold only"),
        ("session/main\n", "agent part may hold only"),
        ("\(String(repeating: "a", count: 129))/main", "longer than 128"),
    ])
    func invalidArgumentIsUsage(_ text: String, _ reason: String) {
        #expect {
            try AgentArgument(parsing: text)
        } throws: { error in
            guard let error = error as? SimflockError else { return false }
            return error.id == .usage && error.message.contains("--agent '\(text)'") && error.message.contains(reason)
        }
    }

    @Test func memberwiseInitValidatesToo() {
        #expect(throws: SimflockError.self) { try AgentArgument(session: "ok", agent: "") }
    }
}
