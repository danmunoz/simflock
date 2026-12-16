import Foundation

/// Step 1 of `setup` in a terminal: each agent found with its skill, hooks and sandbox rule as tick
/// boxes. Pure: keys in, content lines out; the CLI target reads the keys in raw mode and draws the
/// frame around the lines.
public struct SetupChecklist: Sendable, Equatable {
    public enum Row: Sendable, Equatable {
        case agent(AgentFound)
        case item(SetupItemID)
    }

    public typealias Key = TerminalKey
    public typealias Outcome = TerminalOutcome

    public static let title = "simflock setup"
    public static let stepLabel = "step 1 of 3 · Agents"
    public static let instruction = "Choose what simflock adds to each agent. Recommended items are ticked."
    public static let hints = "↑/↓ move · Space toggle · a all · n none · Return next · Esc cancel"
    public static let noAgents = "No coding agent found (looked for ~/.claude, claude, ~/.codex, codex and Codex.app)."

    public let agents: [AgentFound]
    public private(set) var rows: [Row]
    /// The row the cursor is on (always a tickable or set-up one that is not skipped), nil with none.
    public private(set) var cursor: Int?
    public private(set) var selected: Set<SetupItemID>
    /// Each item's state.
    public let states: [SetupItemID: SetupState]
    /// Where each item writes, as a full path; shown with `~` in the detail line.
    public let paths: [SetupItemID: String]

    public init(agents: [AgentFound], states: [SetupItemID: SetupState], paths: [SetupItemID: String]) {
        self.agents = agents
        var rows: [Row] = []
        for agent in agents {
            rows.append(.agent(agent))
            rows += Self.kinds.map { Row.item(SetupItemID($0, agent.harness)) }
        }
        self.rows = rows
        self.states = states
        self.paths = paths
        selected = Set(agents.flatMap { agent in
            Self.kinds.map { SetupItemID($0, agent.harness) }.filter { Self.isPreTicked($0, agent: agent, state: states[$0]) }
        })
        cursor = rows.indices.first { Self.item(rows[$0]).map { Self.isTickable(states[$0]) } ?? false }
    }

    static let kinds: [SetupItemID.Kind] = [.skill, .hooks, .sandbox]

    /// Skill and hooks that are not set up; the sandbox rule too unless the agent's sandbox is off.
    /// Never one that differs.
    static func isPreTicked(_ item: SetupItemID, agent: AgentFound, state: SetupState?) -> Bool {
        guard state == .notSetUp else { return false }
        return item.kind != .sandbox || agent.sandboxOn != false
    }

    /// Not set up or different: the states a tick means something for.
    static func isTickable(_ state: SetupState?) -> Bool {
        switch state {
        case .notSetUp?, .different?: true
        case .setUp?, .unavailable?, nil: false
        }
    }

    static func item(_ row: Row) -> SetupItemID? {
        if case let .item(item) = row { item } else { nil }
    }

    /// A row the cursor may stop on: an item that is not set up, differs or can be set up again;
    /// set-up and unavailable items are skipped.
    func isSelectable(_ index: Int) -> Bool {
        Self.item(rows[index]).map { Self.isTickable(states[$0]) } ?? false
    }

    /// The items ticked, in setup order.
    public var chosen: [SetupItemID] { selected.sorted() }

    /// Applies one key: ↑/↓ or k/j move (skipping headers and items that cannot be ticked), Space
    /// toggles, `a` ticks everything tickable, `n` clears, Return goes on, Esc goes back, `q` and
    /// Ctrl-C cancel.
    public mutating func handle(_ key: Key) -> Outcome {
        switch key {
        case .up, .character("k"): move(-1)
        case .down, .character("j"): move(1)
        case .character(" "):
            guard let cursor, let item = Self.item(rows[cursor]) else { break }
            if selected.contains(item) { selected.remove(item) } else { selected.insert(item) }
        case .character("a"):
            selected = Set(rows.compactMap(Self.item).filter { Self.isTickable(states[$0]) })
        case .character("n"):
            selected = []
        case .enter: return .confirmed
        case .escape: return .back
        case .interrupt, .character("q"): return .cancelled
        case .left, .right, .backspace, .character, .other: break
        }
        return .pending
    }

    private mutating func move(_ step: Int) {
        guard var index = cursor else { return }
        index += step
        while rows.indices.contains(index), !isSelectable(index) { index += step }
        if rows.indices.contains(index) { cursor = index }
    }

    /// The highlighted item.
    public var current: SetupItemID? { cursor.flatMap { Self.item(rows[$0]) } }
}
