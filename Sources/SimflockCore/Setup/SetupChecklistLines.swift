import Foundation

extension SetupChecklist {
    /// The words after a row's title.
    func note(for item: SetupItemID, agent: AgentFound?) -> (text: String, attention: Bool) {
        switch states[item] {
        case .setUp?: return ("set up", false)
        case let .different(what)?: return ("differs: \(what)", true)
        case let .unavailable(why)?: return ("unavailable: \(why)", false)
        case .notSetUp?, nil: break
        }
        switch item.kind {
        case .skill: return ("teaches the agent to claim, use and release simulators", false)
        case .hooks: return ("releases a session's simulators when it ends", false)
        case .sandbox, .config:
            let name = item.harness?.displayName ?? "the agent"
            switch agent?.sandboxOn {
            case true?: return ("needed: \(name)'s sandbox is on", false)
            case false?: return ("not needed: \(name)'s sandbox is off", false)
            case nil: return ("recommended: cannot tell whether \(name)'s sandbox is on", false)
            }
        }
    }

    /// The dim line under the list for the highlighted row, paths with `~`.
    func detail(for item: SetupItemID, home: String) -> String {
        let path = TerminalText.abbreviate(paths[item] ?? "", home: home)
        switch item.kind {
        case .skill: return "Links \(path) to simflock's skill folder"
        case .hooks: return "Adds the simflock hook to \(path)"
        case .sandbox, .config: return "Lets simflock out of the sandbox, in \(path)"
        }
    }

    private func line(for item: SetupItemID, agent: AgentFound, isCurrent: Bool, style: TerminalStyle) -> String {
        let box: String
        switch states[item] {
        case .setUp?: box = "[" + style.green("✓") + "]"
        case .unavailable?: box = "[–]"
        default: box = selected.contains(item) ? "[x]" : "[ ]"
        }
        let note = note(for: item, agent: agent)
        let words = note.attention ? style.yellow("!") + " " + style.dim(note.text) : style.dim(note.text)
        let title = TerminalText.pad(item.title, to: 12)
        return (isCurrent ? " > " : "   ") + box + " " + title + "   " + words
    }

    /// The content for step 1: per agent its name and three rows, a blank line between agents and
    /// the highlighted row's detail line. On a short terminal (`rows` content lines) the detail line
    /// goes first, then the blank lines, then what scrolls out of view.
    public func lines(home: String, width: Int, rows maxRows: Int, style: TerminalStyle = .plain) -> [String] {
        guard !agents.isEmpty else {
            return TerminalText.wrap(Self.noAgents, width: max(20, width), indent: 3).map(style.dim)
        }
        var blocks: [[String]] = []
        var cursorLine = 0
        var offset = 0
        for agent in agents {
            var block = ["   " + style.bold(agent.harness.displayName)]
            for kind in Self.kinds {
                let item = SetupItemID(kind, agent.harness)
                if current == item { cursorLine = offset + block.count }
                block.append(line(for: item, agent: agent, isCurrent: current == item, style: style))
            }
            blocks.append(block)
            offset += block.count + 1
        }
        let detail = current.map { "   " + style.dim(detail(for: $0, home: home)) }
        func assemble(blank: Bool, withDetail: Bool) -> [String] {
            var lines: [String] = []
            for (index, block) in blocks.enumerated() {
                if index > 0, blank { lines.append("") }
                lines += block
            }
            if withDetail, let detail { lines += blank ? ["", detail] : [detail] }
            return lines
        }
        var lines = assemble(blank: true, withDetail: true)
        if lines.count > maxRows { lines = assemble(blank: true, withDetail: false) }
        if lines.count > maxRows { lines = assemble(blank: false, withDetail: false) }
        if lines.count > maxRows {
            // Still too tall: a window of the rows that keeps the highlighted one in view.
            let target = lines.firstIndex { $0.hasPrefix(" > ") } ?? cursorLine
            let start = max(0, min(lines.count - maxRows, target - maxRows / 2))
            lines = Array(lines[start..<start + maxRows])
        }
        return lines.map { TerminalText.truncate($0, to: width) }
    }

    /// `✓ Agents   Claude Code: skill, hooks · Codex: skill, hooks, sandbox rule`; `nothing` for an
    /// agent with no item ticked (`already set up` when all it needs is), `– Agents   none found` with no agent.
    public func recap(style: TerminalStyle = .plain) -> String {
        guard !agents.isEmpty else { return "– Agents   none found" }
        let parts = agents.map { agent -> String in
            let names = Self.kinds.filter { selected.contains(SetupItemID($0, agent.harness)) }.map { SetupItemID($0, agent.harness).title.lowercased() }
            // A sandbox rule that is not there counts as settled where the sandbox is off: it is not needed.
            let settled = Self.kinds.allSatisfy { kind in
                let state = states[SetupItemID(kind, agent.harness)]
                return state == .setUp || (kind == .sandbox && state == .notSetUp && agent.sandboxOn == false)
            }
            return "\(agent.harness.displayName): " + (names.isEmpty ? (settled ? "already set up" : "nothing") : names.joined(separator: ", "))
        }
        return style.green("✓") + " Agents   " + parts.joined(separator: " · ")
    }
}
