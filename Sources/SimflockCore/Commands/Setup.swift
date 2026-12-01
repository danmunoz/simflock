import Foundation

/// `simflock setup`: no lock, no simulator. The CLI decides between the checklist and headless;
/// both end in the same plan and writes.
public enum SetupCommand {
    public struct Request: Sendable, Equatable {
        public var recommended = false
        public var skill = false
        public var hooks = false
        public var sandbox = false
        public var harnesses: [Harness] = []
        public var defaultDevice: String?
        public var overwrite = false
        public var dryRun = false
        public var remove = false

        public init(
            recommended: Bool = false, skill: Bool = false, hooks: Bool = false, sandbox: Bool = false,
            harnesses: [Harness] = [], defaultDevice: String? = nil, overwrite: Bool = false, dryRun: Bool = false,
            remove: Bool = false
        ) {
            self.recommended = recommended
            self.skill = skill
            self.hooks = hooks
            self.sandbox = sandbox
            self.harnesses = harnesses
            self.defaultDevice = defaultDevice
            self.overwrite = overwrite
            self.dryRun = dryRun
            self.remove = remove
        }

        /// Any item flag makes `setup` headless, even in a terminal.
        public var hasItemFlag: Bool { recommended || skill || hooks || sandbox }
    }

    /// The agents `--harness` names, each one found; every agent found when none is named.
    public static func harnesses(_ request: Request, planner: SetupPlanner) throws(SimflockError) -> [Harness] {
        let found = planner.agents.map(\.harness)
        guard !request.harnesses.isEmpty else { return found }
        for harness in request.harnesses where !found.contains(harness) {
            let signs = harness == .claude
                ? "no ~/.claude folder and no claude on the PATH"
                : "no ~/.codex folder, no codex on the PATH and no Codex.app"
            throw SimflockError(
                .setup,
                message: "\(harness.displayName) is not installed on this Mac (\(signs)), so simflock setup has nothing to "
                    + "set up for it. Install it, or leave out --harness \(harness.rawValue)."
            )
        }
        return Array(Set(request.harnesses)).sorted()
    }

    /// The items the flags name: `--recommended` is the config file and every item of each agent;
    /// `--skill`, `--hooks`, `--sandbox` those items; no item flag the config file only.
    public static func items(_ request: Request, planner: SetupPlanner) throws(SimflockError) -> [SetupItemID] {
        let harnesses = try harnesses(request, planner: planner)
        guard request.hasItemFlag else { return [.config] }
        var kinds: [SetupItemID.Kind] = []
        if request.recommended || request.skill { kinds.append(.skill) }
        if request.recommended || request.hooks { kinds.append(.hooks) }
        if request.recommended || request.sandbox { kinds.append(.sandbox) }
        let agentItems = harnesses.flatMap { harness in kinds.map { SetupItemID($0, harness) } }
        return (request.recommended ? [.config] : []) + agentItems
    }

    /// The items `--remove` undoes: the skill, hooks and sandbox rule the flags name (all three
    /// with none, or with `--recommended`) of each agent `--harness` names (every agent with none,
    /// found or not: a file that is not there is unchanged). Never the config file.
    public static func removalItems(_ request: Request) throws(SimflockError) -> [SetupItemID] {
        if request.overwrite || request.defaultDevice != nil {
            throw SimflockError(
                .usage, message: "--remove does not take --overwrite or --default-device: it only removes.", next: "simflock setup --help"
            )
        }
        var kinds: [SetupItemID.Kind] = []
        if request.skill { kinds.append(.skill) }
        if request.hooks { kinds.append(.hooks) }
        if request.sandbox { kinds.append(.sandbox) }
        if request.recommended || kinds.isEmpty { kinds = [.skill, .hooks, .sandbox] }
        let harnesses = request.harnesses.isEmpty ? Harness.allCases : Array(Set(request.harnesses)).sorted()
        return harnesses.flatMap { harness in kinds.map { SetupItemID($0, harness) } }
    }

    /// `--remove`: plans the removal, and writes unless `--dry-run` or `confirm` says no.
    public static func remove(
        _ request: Request, remover: SetupRemover, confirm: (SetupRemoval) -> Bool = { _ in true }
    ) throws(SimflockError) -> SetupRemoval {
        let plan = try remover.plan(try removalItems(request))
        return request.dryRun || !confirm(plan) ? plan : try remover.apply(plan)
    }

    /// Headless: plans the items the flags name, and writes unless `--dry-run`. A different item
    /// is replaced only with `--overwrite`.
    public static func headless(_ request: Request, planner: SetupPlanner) throws(SimflockError) -> SetupPlan {
        let items = try items(request, planner: planner)
        let device = try planner.device(request.defaultDevice)
        let plan = try planner.plan(items, device: device, replace: request.overwrite ? Set(items) : [])
        return request.dryRun ? plan : try planner.apply(plan)
    }

    /// Every item's state, for the checklist and the summary.
    public static func states(planner: SetupPlanner, device: DeviceType) throws(SimflockError) -> [SetupItemID: SetupState] {
        var states: [SetupItemID: SetupState] = [:]
        for item in planner.allItems { states[item] = try planner.state(item, device: device) }
        return states
    }

    /// The summary after writing: each item's state and path, the command for one not set up,
    /// then what is left and what is by hand.
    public static func summary(planner: SetupPlanner, device: DeviceType, plan: SetupPlan) throws(SimflockError) -> String {
        let states = try states(planner: planner, device: device)
        var lines = ["Setup items:"]
        for item in planner.allItems {
            let who = item.harness.map { "\($0.displayName) " } ?? ""
            var line = "- \(who)\(item.title.lowercased()): \(states[item]?.label ?? "?") (\(planner.path(item).path(percentEncoded: false)))"
            if states[item] == .notSetUp { line += "; `\(item.command)` sets it up" }
            if case .different = states[item] { line += "; `\(item.command) --overwrite` replaces it" }
            lines.append(line)
        }
        for agent in planner.agents {
            let sandbox = agent.sandboxOn.map { $0 ? "on" : "off" } ?? "unknown"
            lines.append("- \(agent.harness.displayName) sandbox: \(sandbox)")
        }
        lines.append("")
        lines.append("Next:")
        lines += plan.next.map { "- \($0)" }
        return lines.joined(separator: "\n") + "\n\n" + SetupTexts.byHand + "\n"
    }

    /// The exact change of each item that writes, and what is there for each conflict.
    public static func changes(_ plan: SetupPlan) -> [String] {
        var lines: [String] = []
        for entry in plan.entries {
            let who = entry.item.harness.map { "\($0.displayName) " } ?? ""
            let path = entry.path.path(percentEncoded: false)
            switch entry.result {
            case .wouldWrite, .written:
                lines.append("\(who)\(entry.item.title.lowercased()), \(path):")
                lines += entry.lines.map { "  \($0)" }
            case .conflict:
                if case let .different(what) = entry.state {
                    lines.append("\(who)\(entry.item.title.lowercased()), \(path): left as it is (\(what))")
                }
            case .unchanged:
                lines.append("\(who)\(entry.item.title.lowercased()), \(path): already set up")
            }
        }
        return lines
    }
}
