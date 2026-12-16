import Foundation

/// `simflock uninstall [--force] [--dry-run] [--yes]`: undoes `setup` and deletes everything
/// simflock made on the Mac except Homebrew's files, in this order: the recorded simulators
/// (dedicated first), the strays named like simflock's, the skill links that are simflock's, the
/// entries `setup` writes in agent settings and Codex's `/hooks` trust of its hook, the config file (and its folder when that empties
/// it), and last the state folder, after collecting the checkouts it names. Then it lists the
/// manifests left in those checkouts and project agent settings that name simflock.
///
/// It locks and reconciles twice (plan decision P2): once to list and refuse, and after the
/// owner's answer once more to refuse again and mark what it deletes, so it deletes only what
/// was shown. Only a run with nothing failed or left over removes the state folder: after any
/// other, it stays with its records and event log, and a second run finishes the rest.
public enum UninstallCommand {
    public struct Request: Sendable, Equatable {
        public var dryRun: Bool
        public var force: Bool

        public init(dryRun: Bool = false, force: Bool = false) {
            self.dryRun = dryRun
            self.force = force
        }
    }

    /// The owner's answer to the listing: go ahead or not, and the agents whose settings it may edit.
    public struct Decision: Sendable, Equatable {
        public var proceed: Bool
        public var settings: Set<Harness>

        public init(proceed: Bool, settings: Set<Harness> = Set(Harness.allCases)) {
            self.proceed = proceed
            self.settings = settings
        }

        public static let yes = Decision(proceed: true)
        public static let no = Decision(proceed: false, settings: [])
    }

    /// Lets a test make a real run from inside an agent session: the suite itself may run under
    /// Codex, whose process is then an ancestor of every simflock it starts. Test-only, so a
    /// release build never reads it (`SystemEnvironment.testVariables`).
    public static let ownerOverrideVariable = "SIMFLOCK_CALLER_IS_OWNER"

    /// `uninstall` is the owner's own decision: it deletes simulators that may hold a sign-in,
    /// ends other agents' work with `--force`, and edits agent settings. A caller with Claude
    /// Code or Codex among its ancestors cannot make a real run, whatever the flags and with or
    /// without a terminal: `--yes` proves nothing about who typed it, and the sandbox rule
    /// `setup` writes lets every simflock command out. `--dry-run` is open to anyone.
    public static func refuseAgents(_ dependencies: Dependencies, request: Request) throws(SimflockError) {
        guard !request.dryRun, dependencies.environment.value(ownerOverrideVariable) != "1" else { return }
        let agent: String
        switch AgentIdentity.agentProcess(environment: dependencies.environment, processTable: dependencies.processTable).0 {
        case .claudeCode: agent = "Claude Code"
        case .codex: agent = "Codex"
        case .other: return
        }
        throw SimflockError(
            .ownerOnly,
            message: "simflock uninstall ran inside a \(agent) session, and only the owner runs it: it deletes every "
                + "simflock simulator (a dedicated one may hold a sign-in), can end other agents' work, and edits agent "
                + "settings. It deleted nothing. Tell the owner to run `simflock uninstall` in a terminal of their own, "
                + "outside any agent session. `simflock uninstall --dry-run` lists what it would delete."
        )
    }

    /// The listing, then (unless `--dry-run`) `decide` on it, then the deletes.
    public static func run(
        _ dependencies: Dependencies, request: Request, commandLine: String = "simflock uninstall",
        decide: (UninstallReport) -> Decision = { _ in .yes }
    ) throws -> UninstallReport {
        try refuseAgents(dependencies, request: request)
        let files = UninstallFiles(dependencies)
        let skeleton = CommandSkeleton(dependencies: dependencies, commandLine: commandLine)
        let (plan, recorded) = try pass(dependencies, skeleton, files) { state, _, _, context in
            let plan = UninstallPool.plan(state, listings: context.listings, now: context.now)
            try UninstallPool.refuse(state, plan: plan, context: context, force: request.force, known: nil, commandLine: commandLine)
            return (plan, UninstallProjects.checkouts(state: state, stateFolder: files.stateFolder))
        }
        var report = UninstallReport(result: .wouldDelete, claims: plan.claims, simulators: plan.simulators, files: listFiles(files))
        list(&report, checkouts: recorded, files)
        if request.dryRun { return report }
        let decision = decide(report)
        guard decision.proceed else {
            report.result = .cancelled
            return report
        }

        let known = Set(report.claims.map(\.claimID))
        let taken = try pass(dependencies, skeleton, files) { state, events, actions, context in
            let plan = UninstallPool.plan(state, listings: context.listings, now: context.now)
            try UninstallPool.refuse(state, plan: plan, context: context, force: request.force, known: known, commandLine: commandLine)
            return UninstallPool.take(&state, &events, &actions, context: context, approved: report.simulators)
        }
        report.claims = taken.claims
        report.simulators = taken.simulators
        deleteSimulators(dependencies, taken, files, &report.simulators)
        report.files = removeFiles(files, planned: report.files, decision: decision)
        var checkouts = recorded
        if report.isIncomplete {
            keepStateFolder(files, &report.files)
        } else {
            removeStateFolder(dependencies, files, &report.files, checkouts: &checkouts)
        }
        list(&report, checkouts: checkouts, files)
        report.result = report.isIncomplete ? .incomplete : .done
        return report
    }

    // MARK: The pool

    /// One locked, reconciled pass, as every locking command takes. With no file of simflock's in
    /// the state folder (or no folder) there is no record to read and none to keep: the
    /// simulators are listed without the lock, which would create the folder and a lock file.
    private static func pass<T>(
        _ dependencies: Dependencies, _ skeleton: CommandSkeleton, _ files: UninstallFiles,
        _ body: (inout State, inout [Event], inout [PostUnlockAction], CommandSkeleton.Context) throws -> T
    ) throws -> T {
        if files.hasStateFiles { return try skeleton.run(body) }
        do {
            let listed = try dependencies.simctl.listBothSets()
            var state = State()
            var events: [Event] = []
            var actions: [PostUnlockAction] = []
            let context = CommandSkeleton.Context(
                now: Milliseconds.canonical(dependencies.clock.now()), listings: Listings(devices: listed.devices, testing: listed.testing),
                me: dependencies.processTable.currentProcess(), processes: dependencies.processTable
            )
            return try body(&state, &events, &actions, context)
        } catch {
            throw skeleton.withNext(error)
        }
    }

    /// The recorded simulators through `MarkedDeleteWork`, then the strays, in the listing's order.
    private static func deleteSimulators(
        _ dependencies: Dependencies, _ taken: UninstallPool.Taken, _ files: UninstallFiles, _ rows: inout [UninstallSimulator]
    ) {
        let me = dependencies.processTable.currentProcess()
        let work = MarkedDeleteWork(
            store: dependencies.stateStore, simctl: dependencies.simctl, clock: dependencies.clock, me: me,
            reason: UninstallPool.deleteReason
        )
        for target in taken.recorded { record(work.run(target), udid: target.udid, &rows) }
        for target in taken.strays { record(deleteStray(dependencies, target, files), udid: target.udid, &rows) }
    }

    private static func record(_ result: MarkedDeleteWork.Result, udid: String, _ rows: inout [UninstallSimulator]) {
        guard let index = rows.firstIndex(where: { $0.udid == udid }) else { return }
        switch result {
        case .deleted: rows[index].result = "deleted"
        case .notFound: rows[index].result = "not_found"
        case let .failed(message):
            rows[index].result = "failed"
            rows[index].message = message
        case let .skipped(message):
            rows[index].result = "skipped"
            rows[index].message = message
        }
    }

    /// A stray has no record to mark: it is shut down when up, then deleted. The `delete` event
    /// (`reason` `stray`) is logged only when the state folder holds simflock's files, so a run
    /// with none creates none.
    private static func deleteStray(_ dependencies: Dependencies, _ target: MarkedDelete.Target, _ files: UninstallFiles) -> MarkedDeleteWork.Result {
        let simctl = dependencies.simctl
        let clock = dependencies.clock
        let started = clock.now()
        let result: MarkedDeleteWork.Result
        do {
            if target.up { _ = try simctl.shutdown(target.udid) }
            result = try simctl.delete(target.udid) == .deleted ? .deleted : .notFound
        } catch {
            result = .failed(Output.simflockError(for: error).message)
        }
        guard files.hasStateFiles else { return result }
        var fields: [(String, JSONValue)] = [
            ("udid", .string(target.udid)), ("name", .string(target.name)), ("reason", .string(UninstallPool.strayReason)),
        ]
        switch result {
        case .deleted: fields.append(("result", "deleted"))
        case .notFound, .skipped: fields.append(("result", "not_found"))
        case let .failed(message): fields += [("result", "failed"), ("message", .string(message))]
        }
        fields.append(("seconds", .double(StepTimer.seconds(from: started, to: clock.now()))))
        try? dependencies.stateStore.withLock { _, events in events.append(Event(.delete, fields: fields)) }
        return result
    }

    // MARK: Files

    /// Skill links, then each agent's settings (Codex's with its hook's trust), the config file and
    /// its folder, the state folder.
    static func listFiles(_ files: UninstallFiles) -> [UninstallItem] {
        var items = Harness.allCases.map(files.skill)
        for group in files.settingsGroups { items += files.settings(group.items) }
        items.append(files.hookTrust())
        items.sort { left, right in
            let rank = ["skill": 0, "hooks": 1, "hook_trust": 2, "sandbox": 3]
            return (left.harness.map { Harness.allCases.firstIndex(of: $0)! } ?? 0, rank[left.item] ?? 4)
                < (right.harness.map { Harness.allCases.firstIndex(of: $0)! } ?? 0, rank[right.item] ?? 4)
        }
        return items + files.config() + [files.stateFolderItem()]
    }

    /// Removes what the listing said it would; an agent the owner kept is `declined`. Settings
    /// files are read again, so an edit made since is kept. Codex's hook trust goes before its
    /// hooks, while `hooks.json` still shows which record is the hook's.
    private static func removeFiles(_ files: UninstallFiles, planned: [UninstallItem], decision: Decision) -> [UninstallItem] {
        var items = planned
        for index in items.indices where items[index].item == "skill" && items[index].result == "would_remove" {
            files.removeSkill(&items[index])
        }
        for index in items.indices where items[index].item == "hook_trust" && items[index].result == "would_remove" {
            if let harness = items[index].harness, decision.settings.contains(harness) {
                files.removeHookTrust(&items[index])
            } else {
                items[index].result = "declined"
            }
        }
        for group in files.settingsGroups {
            let kinds = Set(group.items.map(\.kind.rawValue))
            let indices = items.indices.filter { items[$0].harness == group.harness && kinds.contains(items[$0].item) }
            guard indices.contains(where: { items[$0].result == "would_remove" }) else { continue }
            guard decision.settings.contains(group.harness) else {
                for index in indices where items[index].result == "would_remove" { items[index].result = "declined" }
                continue
            }
            for (index, done) in zip(indices, files.removeSettings(group.items)) { items[index] = done }
        }
        for index in items.indices where items[index].item == "config" || items[index].item == "config_folder" {
            files.removeConfig(&items[index])
        }
        return items
    }

    /// After a step that failed or was left over: the state folder stays, with the event log
    /// that says what failed, for the run that finishes.
    private static func keepStateFolder(_ files: UninstallFiles, _ items: inout [UninstallItem]) {
        guard let index = items.firstIndex(where: { $0.item == "state_folder" }) else { return }
        var item = files.stateFolderItem()
        if item.result == "would_remove" {
            item.result = "left"
            item.lines = []
            item.message = "Not everything above went, so simflock's state and event log stay for the run that finishes."
        }
        items[index] = item
    }

    /// Last, under the lock: the state folder goes only when no record and no claim is left in
    /// it (a claim made meanwhile), so nothing simflock tracks is lost.
    private static func removeStateFolder(
        _ dependencies: Dependencies, _ files: UninstallFiles, _ items: inout [UninstallItem], checkouts: inout Set<String>
    ) {
        guard let index = items.firstIndex(where: { $0.item == "state_folder" }) else { return }
        var item = files.stateFolderItem()
        // Nothing of simflock's in it: taking the lock would only create a lock file there.
        guard item.result == "would_remove" else {
            items[index] = item
            return
        }
        do {
            try dependencies.stateStore.withLock { state, _ in
                checkouts.formUnion(UninstallProjects.checkouts(state: state, stateFolder: files.stateFolder))
                let left = state.simulators.count + state.claims.count
                guard left == 0 else {
                    item.result = "left"
                    item.lines = []
                    item.message = "It still holds \(state.simulators.count) simulator record(s) and \(state.claims.count) "
                        + "claim(s), made while simflock uninstall ran, so it stays with them."
                    return
                }
                files.removeStateFolder(&item)
            }
        } catch {
            item.result = "failed"
            item.message = Output.simflockError(for: error).message
        }
        items[index] = item
    }

    /// The manifests and project settings in the recorded checkouts and their main worktrees. The
    /// agents' own settings files are never a project's.
    private static func list(_ report: inout UninstallReport, checkouts: Set<String>, _ files: UninstallFiles) {
        let roots = UninstallProjects.roots(checkouts)
        let own = Set([files.files.claudeSettings, files.files.codexHooks, files.files.codexRules].map { $0.path(percentEncoded: false) })
        report.manifests = UninstallProjects.manifests(in: roots)
        report.projectSettings = UninstallProjects.settings(in: roots, sandboxPatterns: files.remover.sandboxPatterns)
            .filter { !own.contains($0.path) }
    }
}
