import Foundation

/// The block `setup` prints when it is done (or would be, with `--dry-run`): what was written, what
/// is set up now per agent, and what is left to do. Plain output, wrapped at the frame width.
public struct SetupResult: Sendable {
    public var plan: SetupPlan
    public var dryRun: Bool
    public var agents: [AgentFound]
    /// Each item's state, read again after writing (before it, with `--dry-run`).
    public var states: [SetupItemID: SetupState]
    public var saved: SavedDevice
    /// The saved device text names an installed device type.
    public var savedIsKnown: Bool
    /// The device chosen in step 2; nil for `Don't save one`.
    public var device: DeviceType?

    public init(
        plan: SetupPlan, dryRun: Bool, agents: [AgentFound], states: [SetupItemID: SetupState], saved: SavedDevice,
        savedIsKnown: Bool, device: DeviceType?
    ) {
        self.plan = plan
        self.dryRun = dryRun
        self.agents = agents
        self.states = states
        self.saved = saved
        self.savedIsKnown = savedIsKnown
        self.device = device
    }

    static let deviceHubStep = "If you use Device Hub, turn off Settings › \"Stop simulators on quit\"."

    /// What is set up once the plan is written: a dry run's would-be writes count as done.
    var effectiveStates: [SetupItemID: SetupState] {
        var states = states
        guard dryRun else { return states }
        for entry in plan.entries where entry.result == .wouldWrite { states[entry.item] = .setUp }
        return states
    }

    private var effectiveSaved: (SavedDevice, Bool) {
        if dryRun, let device, plan.entries.contains(where: { $0.item == .config && $0.result == .wouldWrite }) {
            return (.text(device.name), true)
        }
        return (saved, savedIsKnown)
    }

    /// What is left for the user, numbered by the caller. The first two under the conditions of
    /// `SetupPlan.next`, the Device Hub line always.
    public var nextSteps: [String] {
        let changed = plan.entries.filter { $0.result == .written || $0.result == .wouldWrite }.map(\.item)
        var steps: [String] = []
        if changed.contains(where: { $0.kind != .config }) {
            steps.append("Start a new agent session; the skill, hooks and sandbox rule load at session start.")
        }
        if changed.contains(SetupItemID(.hooks, .codex)), !plan.codexHookTrusted {
            steps.append("In Codex, run /hooks and trust the simflock hook.")
        }
        steps.append(Self.deviceHubStep)
        return steps
    }

    private func deviceLine(style: TerminalStyle) -> String {
        let (saved, known) = effectiveSaved
        let label = TerminalText.pad("Default device", to: Self.labelWidth) + "   "
        switch saved {
        case .none: return "   – " + label + "not saved (the newest iPhone is used)"
        case let .text(text) where known: return "   " + style.green("✓") + " " + label + text
        case let .text(text): return "   " + style.yellow("!") + " " + label + "\"\(text)\" is not an installed device type"
        case let .other(value): return "   " + style.yellow("!") + " " + label + "\(value) is not a device name"
        }
    }

    static let labelWidth = 14

    /// One agent's lines: the mark, its name, what is set up, and under it what is not (with the
    /// command that sets it up). A sandbox rule that is not needed is noted, not a problem.
    private func agentLines(_ agent: AgentFound, summaryWidth: Int, states: [SetupItemID: SetupState], style: TerminalStyle) -> [String] {
        var done: [String] = []
        var problems: [String] = []
        var unavailable = false
        var notNeeded = false
        for kind in SetupChecklist.kinds {
            let item = SetupItemID(kind, agent.harness)
            let name = item.title.lowercased()
            switch states[item] {
            case .setUp?: done.append(name)
            case let .different(what)?:
                problems.append("\(name) differs (\(what)): \(item.command) --overwrite")
            case let .unavailable(why)?:
                unavailable = true
                problems.append("\(name) unavailable: \(why)")
            case .notSetUp?, nil:
                if kind == .sandbox, agent.sandboxOn == false { notNeeded = true } else {
                    problems.append("\(name) not set up: \(item.command)")
                }
            }
        }
        let mark = problems.isEmpty ? style.green("✓") : unavailable && problems.count == 1 ? "–" : style.yellow("!")
        var summary = done.isEmpty ? "nothing set up" : done.joined(separator: ", ")
        if notNeeded { summary = TerminalText.pad(summary, to: summaryWidth) + "  (sandbox rule not needed)" }
        var lines = ["   " + mark + " " + TerminalText.pad(agent.harness.displayName, to: Self.labelWidth) + "   " + summary]
        lines += problems.map { "       " + style.dim($0) }
        return lines
    }

    /// The block, starting with a blank line. `width` is the frame width the next steps wrap to.
    public func lines(home: String, width: Int, style: TerminalStyle = .plain) -> [String] {
        let changes = SetupReview.changeCount(plan, home: home)
        var lines = [""]
        if dryRun {
            lines += [" Dry run: nothing written.", ""]
        } else if changes > 0 {
            lines += [" Done: \(changes) change\(changes == 1 ? "" : "s") written.", ""]
        }
        lines.append(deviceLine(style: style))
        let states = effectiveStates
        let summaryWidth = agents.map { agent in
            let done = SetupChecklist.kinds.filter { states[SetupItemID($0, agent.harness)] == .setUp }
                .map { SetupItemID($0, agent.harness).title.lowercased() }
            return TerminalText.visibleWidth(done.isEmpty ? "nothing set up" : done.joined(separator: ", "))
        }.max() ?? 0
        for agent in agents { lines += agentLines(agent, summaryWidth: summaryWidth, states: states, style: style) }
        lines += ["", " " + style.bold("Next")]
        for (index, step) in nextSteps.enumerated() {
            lines += TerminalText.wrap("\(index + 1). \(step)", width: width, indent: 3, hanging: 6)
        }
        lines += ["", " Check any time: simflock doctor --human", " Per project (optional): simflock init", ""]
        return lines
    }
}

/// The block `setup --remove` prints after the question.
public enum SetupRemovalResult {
    /// `Removed: N entries in M files.`, the restart note, and what `--remove` keeps. `dryRun`: what
    /// would be removed was shown by the review, and nothing was.
    public static func lines(_ removal: SetupRemoval, dryRun: Bool, home: String, width: Int, style: TerminalStyle = .plain) -> [String] {
        var lines: [String] = []
        let entries = SetupReview.entryCount(removal, home: home)
        // With nothing to remove, the review has said so already.
        if dryRun {
            lines += ["", " Dry run: nothing removed."]
        } else if entries > 0 {
            let files = SetupReview.fileCount(removal, home: home)
            lines += ["", " Removed: \(entries) \(entries == 1 ? "entry" : "entries") in \(files) \(files == 1 ? "file" : "files")."]
        }
        if entries > 0, !dryRun {
            lines += ["", " " + style.bold("Next")]
            lines += removal.next.flatMap { TerminalText.wrap("1. \($0)", width: width, indent: 3, hanging: 6) }
        }
        lines += ["", " " + style.bold("Kept") + style.dim(" (simflock never removes these; delete them by hand if you want)")]
        lines += removal.kept.map { "   " + TerminalText.abbreviate($0, home: home) }
        return lines + [""]
    }
}
