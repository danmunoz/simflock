import Foundation

/// `simflock doctor [--fix] [--adopt <name>]`: diagnoses, and repairs only what broke.
///
/// It runs preflight (no lock), then, when `simctl` and the config file read, takes the state
/// lock and reconciles like any command to look at the pool. It never fails for what it finds:
/// each finding is a problem or a warning in the report, and the exit code is 0. It writes no
/// `setup` item and never edits an agent's settings.
///
/// - `--fix` deletes the pool simulators whose runtime is no longer installed (never a dedicated
///   one, never one a claim holds) and points a skill link whose destination is gone at the
///   skill folder again.
/// - `--adopt <name>` records a listed simulator named like a dedicated one as that project's
///   dedicated simulator; a name it cannot adopt is `usage`.
public enum DoctorCommand {
    /// What only the running binary knows.
    public struct Host: Sendable, Equatable {
        /// As `--version` prints it.
        public var version: String
        /// `arm64` or `x86_64`.
        public var architecture: String
        /// `27.2`
        public var macOS: String

        public init(version: String, architecture: String, macOS: String) {
            self.version = version
            self.architecture = architecture
            self.macOS = macOS
        }
    }

    public struct Request: Sendable, Equatable {
        public var fix: Bool
        public var adopt: String?

        public init(fix: Bool = false, adopt: String? = nil) {
            self.fix = fix
            self.adopt = adopt
        }

        var changes: Bool { fix || adopt != nil }
    }

    public static func run(
        _ dependencies: Dependencies, host: Host, request: Request = Request(), commandLine: String = "simflock doctor"
    ) throws -> DoctorReport {
        let (preflight, found) = Preflight.inspect(dependencies)
        var report = DoctorReport(host: host, physicalGB: Double(dependencies.physicalMemoryBytes) / 1_073_741_824)
        report.problems = preflight.problems.map { DoctorReport.Problem(check: $0.check.rawValue, error: $0.error) }
        if request.changes { report.fixed = [] }
        if host.architecture != "arm64" {
            report.problems.append(.init(
                check: "architecture",
                message: "This simflock runs as \(host.architecture). simflock and SimSlim support Apple silicon (arm64) only."
            ))
        }

        tools(dependencies, found, &report)
        inputs(dependencies, found, &report)
        try pool(dependencies, found, request, commandLine: commandLine, &report)
        setup(dependencies, found, fix: request.fix, &report)
        if let manifest = found.manifest {
            report.drift = ManifestDrift.read(paths: dependencies.paths, manifest: manifest)
            report.warnings += report.drift.map { driftWarning($0, manifest: manifest, catalog: found.catalog) }
        }
        return report
    }

    // MARK: Tools and inputs

    private static func tools(_ dependencies: Dependencies, _ found: Preflight.Findings, _ report: inout DoctorReport) {
        report.xcode = XcodeInfo.read(dependencies)
        report.simslimPath = found.simslim?.path(percentEncoded: false)
        if found.simslim != nil {
            do {
                report.simslimVersion = try dependencies.simslim.version()
            } catch {
                // What a claim that slims would print: `setup` for an untested version, and for a
                // `--version` that did not answer in time (`on` runs the same check).
                report.problems.append(.init(check: Preflight.Check.simslim.rawValue, error: error))
            }
        }
        report.catalog = found.catalog
        report.runtimes = found.catalog.map { catalog in
            catalog.runtimes.filter { $0.platform == "iOS" }.map { runtime in
                DoctorReport.RuntimeRow(
                    identifier: runtime.identifier, version: runtime.version, usable: DeviceCatalog.isUsable(runtime),
                    available: runtime.isAvailable
                )
            }
        }
    }

    private static func inputs(_ dependencies: Dependencies, _ found: Preflight.Findings, _ report: inout DoctorReport) {
        if let checkout = found.checkout {
            report.project = DoctorReport.Project(
                checkout: checkout.root, project: found.request?.project ?? found.manifest?.name ?? checkout.project,
                mainWorktree: checkout.mainWorktree, manifest: found.manifest?.file.path(percentEncoded: false),
                set: found.request?.set.rawValue, device: found.request?.deviceType.name, runtime: found.request?.runtime.version
            )
        }
        report.config = found.config
        report.configPath = dependencies.paths.configFile.path(percentEncoded: false)
        report.pressure = dependencies.memoryPressure()
        report.freeDiskGB = dependencies.freeDiskBytes().map { Double($0) / 1_073_741_824 }
        guard let config = found.config else { return }
        let budget = config.memoryBudget.gigabytes(physicalMemoryBytes: dependencies.physicalMemoryBytes)
        report.budgetGB = budget
        report.ceilingGB = PoolLimits(config: config, physicalMemoryBytes: dependencies.physicalMemoryBytes).ceilingGB
        let needed = Budget.stockCostGB + ServiceSet.base.costGB
        if Budget.centi(budget) < Budget.centi(needed) {
            report.warnings.append(.init(
                check: "budget",
                message: "The memory budget is \(DoctorReport.gb(budget)) GB, less than one stock simulator "
                    + "(\(DoctorReport.gb(Budget.stockCostGB)) GB) plus one base simulator (\(DoctorReport.gb(ServiceSet.base.costGB)) GB). "
                    + "While a stock simulator of your own runs, every claim is over budget. Use a slim one for your own "
                    + "work (`simflock claim` in a terminal), or set \"memoryBudgetGB\" in \(report.configPath) if this Mac "
                    + "has the room."
            ))
        }
    }

    // MARK: Pool

    /// Skipped when `simctl` or the config file does not read: preflight said why. A failure to
    /// lock or read the state is a finding, except for `--adopt`, which then did not happen.
    private static func pool(
        _ dependencies: Dependencies, _ found: Preflight.Findings, _ request: Request, commandLine: String,
        _ report: inout DoctorReport
    ) throws {
        guard let catalog = found.catalog, let config = found.config else {
            if request.adopt != nil, let problem = report.problems.first(where: { $0.error != nil }), let error = problem.error {
                throw error
            }
            return
        }
        let skeleton = CommandSkeleton(dependencies: dependencies, commandLine: commandLine)
        if request.changes {
            do {
                let (targets, adopted) = try skeleton.run { state, events, context -> ([DoctorRepair.Target], StrayRow?) in
                    let adopted = try request.adopt.map { name throws(SimflockError) in
                        try DoctorRepair.adopt(name, &state, &events, context: context)
                    }
                    let targets = request.fix ? DoctorRepair.markRuntimeMissing(&state, context: context, catalog: catalog) : []
                    return (targets, adopted)
                }
                if let adopted {
                    report.fixed?.append(.init(fix: "adopt", subject: "\(adopted.name) (\(adopted.udid))", result: "adopted", message: nil))
                }
                let work = MarkedDeleteWork(
                    store: dependencies.stateStore, simctl: dependencies.simctl, clock: dependencies.clock,
                    me: dependencies.processTable.currentProcess(), reason: DoctorRepair.deleteReason
                )
                report.fixed? += targets.map { target in
                    let subject = "\(target.name) (\(target.udid))"
                    switch work.run(target) {
                    case .deleted, .notFound: return .init(fix: "delete", subject: subject, result: "deleted", message: nil)
                    case let .failed(message): return .init(fix: "delete", subject: subject, result: "failed", message: message)
                    case let .skipped(message): return .init(fix: "delete", subject: subject, result: "skipped", message: message)
                    }
                }
            } catch {
                if request.adopt != nil { throw error }
                poolFailed(Output.simflockError(for: error), &report)
                return
            }
        }
        do {
            let snapshot = try skeleton.run { state, _, context in
                StatusCommand.Snapshot(state: state, now: context.now, listings: context.listings, owners: [:])
            }
            report.status = StatusReport(
                snapshot: snapshot, catalog: catalog, config: config, physicalMemoryBytes: dependencies.physicalMemoryBytes,
                freeDiskBytes: dependencies.freeDiskBytes(), pressure: report.pressure,
                slow: SlowReport.read(paths: dependencies.paths, now: snapshot.now, timing: dependencies.timing)
            )
            if let slow = report.status?.slow {
                let median = slow.medianSlimSeconds.map { "the median slim took \(DoctorReport.gb($0)) s over \(slow.slimRuns) runs" }
                let near = slow.nearLimit.isEmpty ? nil : "\(slow.nearLimit.count) step\(slow.nearLimit.count == 1 ? "" : "s") came near a time limit"
                report.warnings.append(.init(
                    check: "slow",
                    message: SlowReport.hint + " In the last 7 days \([median, near].compactMap { $0 }.joined(separator: ", and "))."
                ))
            }
            findings(in: snapshot, catalog: catalog, &report)
        } catch {
            poolFailed(Output.simflockError(for: error), &report)
        }
    }

    /// A lock or listing that was only slow is a warning; anything else is a problem.
    private static func poolFailed(_ error: SimflockError, _ report: inout DoctorReport) {
        if error.action == .retry {
            report.warnings.append(.init(
                check: "state", message: "The pool was not read this time (\(error.id.rawValue): \(error.message)) Run simflock doctor again."
            ))
        } else {
            report.problems.append(.init(check: "state", error: error))
        }
    }

    private static func findings(in snapshot: StatusCommand.Snapshot, catalog: DeviceCatalog, _ report: inout DoctorReport) {
        let listed = Reconcile.index(snapshot.listings.devices)
        report.runtimeMissing = DoctorRepair.runtimeMissing(in: snapshot.state, listed: listed, catalog: catalog)
        for row in report.runtimeMissing {
            var gone: [String] = []
            if row.runtimeMissing { gone.append("its runtime \(row.runtime)") }
            if row.deviceTypeMissing { gone.append("its device type") }
            let held = row.held.map { " It is \($0), so `simflock doctor --fix` leaves it; release it first." } ?? ""
            report.problems.append(.init(
                check: "runtime_missing",
                message: "The pool simulator \(row.name) (\(row.udid)) cannot boot: \(gone.joined(separator: " and ")) "
                    + "\(gone.count == 1 ? "is" : "are") no longer installed. No claim matches it, and it takes a place under "
                    + "maxSimulators until it is deleted.\(held)",
                fix: row.held == nil ? "simflock doctor --fix" : nil
            ))
        }
        for record in snapshot.state.simulators {
            guard let project = record.dedicatedProject, let udid = record.udid else { continue }
            if let missing = Dedicated.missing(record, listed: listed[udid], catalog: catalog) {
                report.problems.append(.init(check: "dedicated_runtime", error: Dedicated.runtimeMissing(record, missing, project: project)))
            } else if let newest = catalog.runtimes(supporting: record.deviceType).first, newest.identifier != record.runtime {
                let runtime = catalog.runtime(identifier: record.runtime)?.version ?? StatusReport.shortName(record.runtime)
                report.warnings.append(.init(
                    check: "older_runtime",
                    message: "\(project)'s dedicated \(record.set) simulator, \(record.name) (\(udid)), is on runtime \(runtime); "
                        + "the newest for its device is \(newest.version). It stays there, with its sign-in. To move it, the "
                        + "owner deletes it (`xcrun simctl delete \(udid)`): the next claim creates it on the newest runtime "
                        + "and says \"needsSignIn\": true."
                ))
            }
        }
        report.strays = DoctorRepair.strays(in: snapshot.state, listing: snapshot.listings.devices)
        for stray in report.strays {
            report.problems.append(.init(
                check: "stray",
                message: "A simulator named \"\(stray.name)\" (\(stray.udid)) exists that simflock has no record of. Until it "
                    + "is adopted, renamed or deleted, a claim of \(stray.project)'s \(stray.set) set fails with "
                    + "prepare_failed. It may be that project's signed-in simulator whose record was lost (for example, the "
                    + "state folder was removed): adopting it keeps the sign-in, deleting it loses it. simflock never "
                    + "deletes it.",
                fix: stray.adopt
            ))
        }
    }

    // MARK: Setup items

    private static func setup(_ dependencies: Dependencies, _ found: Preflight.Findings, fix: Bool, _ report: inout DoctorReport) {
        let environment = dependencies.environment
        let files = AgentFiles(home: environment.homeDirectory)
        let planner = SetupPlanner(
            files: files, configFile: dependencies.paths.configFile,
            agents: AgentDetection.agents(environment: environment, files: files),
            skillTarget: SkillFolder.target(environment: environment, executableURL: dependencies.executableURL),
            sandboxPatterns: SetupTexts.claudeSandboxPatterns(wrappers: SetupTexts.installedWrappers(environment: environment)),
            catalog: found.catalog ?? DeviceCatalog(deviceTypes: [], runtimes: [])
        )
        report.agents = planner.agents
        report.sandboxText = SetupTexts.sandbox(wrappers: SetupTexts.installedWrappers(environment: environment))
        for item in planner.allItems {
            let path = planner.path(item).path(percentEncoded: false)
            switch item.kind {
            case .config:
                report.setup.append(configRow(found.config, item: item, path: path))
            case .skill:
                report.setup.append(skillRow(item, planner: planner, fix: fix, &report))
            case .hooks, .sandbox:
                report.setup.append(settingsRow(item, planner: planner, path: path, &report))
            }
        }
        for agent in planner.agents where agent.sandboxOn == true {
            let item = SetupItemID(.sandbox, agent.harness)
            guard let row = report.setup.first(where: { $0.item == item }), row.state == "not_set_up" else { continue }
            report.warnings.append(.init(
                check: "sandbox",
                message: "\(agent.harness.displayName) sandboxes commands and has no rule that lets simflock out, so there "
                    + "simflock fails with sandboxed unless the owner approves each call.",
                command: item.command
            ))
        }
    }

    /// The config file is set up when it pins a `defaultDevice`; whether that device resolves is
    /// preflight's `default_request` check.
    private static func configRow(_ config: Config?, item: SetupItemID, path: String) -> DoctorReport.SetupRow {
        guard let config else {
            return .init(item: item, path: path, state: "unreadable", detail: "the file does not read; see the config problem")
        }
        guard let device = config.defaultDevice else {
            return .init(item: item, path: path, state: "not_set_up", command: item.command)
        }
        return .init(item: item, path: path, state: "set_up", detail: "defaultDevice \"\(device)\"")
    }

    private static func skillRow(
        _ item: SetupItemID, planner: SetupPlanner, fix: Bool, _ report: inout DoctorReport
    ) -> DoctorReport.SetupRow {
        let url = planner.path(item)
        let path = url.path(percentEncoded: false)
        let who = item.harness?.displayName ?? ""
        if case let .link(destination) = SetupFiles.entry(at: url), !exists(destination, from: url) {
            let cannot = SkillFolder.problem(planner.skillTarget)
            if fix, cannot == nil, let target = planner.skillTarget {
                do {
                    try SetupFiles.link(url, to: target)
                    report.fixed?.append(.init(fix: "relink", subject: path, result: "relinked", message: nil))
                    return settingsRow(item, planner: planner, path: path, &report)
                } catch {
                    report.fixed?.append(.init(fix: "relink", subject: path, result: "failed", message: error.message))
                }
            }
            let repair = cannot.map { "simflock cannot repair it: \($0)." }
                ?? "`simflock doctor --fix` points it at \(planner.skillTarget?.path(percentEncoded: false) ?? "the skill folder") again."
            report.problems.append(.init(
                check: "skill_link",
                message: "\(who)'s skill link \(path) points at \(destination), which does not exist (a `brew uninstall` "
                    + "without `simflock uninstall`, or a moved folder, leaves it so), so \(who) has no simflock skill. \(repair)",
                fix: cannot == nil ? "simflock doctor --fix" : nil
            ))
            return .init(
                item: item, path: path, state: "broken", detail: "a link to \(destination), which does not exist",
                command: cannot == nil ? "simflock doctor --fix" : nil
            )
        }
        return settingsRow(item, planner: planner, path: path, &report)
    }

    private static func exists(_ destination: String, from link: URL) -> Bool {
        let resolved = URL(filePath: destination, relativeTo: link.deletingLastPathComponent()).standardizedFileURL
        return FileManager.default.fileExists(atPath: resolved.path(percentEncoded: false))
    }

    /// An item's state as `setup` reads it. A file `setup` could not edit is a warning.
    private static func settingsRow(
        _ item: SetupItemID, planner: SetupPlanner, path: String, _ report: inout DoctorReport
    ) -> DoctorReport.SetupRow {
        // The device matters only to the config item, which `configRow` reads.
        let none = DeviceType(identifier: "", name: "", productFamily: "", modelIdentifier: "")
        do {
            switch try planner.state(item, device: none) {
            case .notSetUp:
                return .init(item: item, path: path, state: "not_set_up", command: item.command)
            case .setUp:
                guard item == SetupItemID(.hooks, .codex) else { return .init(item: item, path: path, state: "set_up") }
                return .init(item: item, path: path, state: "set_up", detail: codexTrust(planner.files, &report))
            case let .different(what):
                return .init(item: item, path: path, state: "different", detail: what, command: item.command + " --overwrite")
            case let .unavailable(why):
                return .init(item: item, path: path, state: "unavailable", detail: why)
            }
        } catch {
            let reason = (error.extras.first { $0.0 == "path" } != nil)
                ? "\(path) does not read as simflock expects, so its \(item.title.lowercased()) cannot be told: \(error.message)"
                : error.message
            report.warnings.append(.init(check: "settings", message: reason))
            return .init(item: item, path: path, state: "unreadable", detail: error.message)
        }
    }

    /// Codex runs its hook only once `/hooks` has trusted it; an untrusted one is a warning.
    private static func codexTrust(_ files: AgentFiles, _ report: inout DoctorReport) -> String {
        let hooks = files.codexHooks.path(percentEncoded: false)
        let config = files.codexConfig.path(percentEncoded: false)
        func warn(_ why: String, _ fix: String) {
            report.warnings.append(.init(
                check: "codex_hook_trust",
                message: "Codex does not run the simflock hook in \(hooks): \(why), so ending a Codex session does not "
                    + "release its claims. \(fix)"
            ))
        }
        switch CodexHookTrust.read(files: files) {
        case .trusted:
            return "trusted in Codex's /hooks"
        case .untrusted:
            warn("\(config) records no trust for it", "In Codex, open /hooks and trust it.")
            return "not trusted in Codex's /hooks yet, so Codex does not run it"
        case .modified:
            warn(
                "the trust \(config) records at its place is for another entry (it changed since, or another hook was "
                    + "trusted there)",
                "In Codex, open /hooks and trust it again."
            )
            return "trusted in Codex's /hooks for another entry, so Codex asks again and does not run it"
        case .disabled:
            warn("it is turned off in Codex's /hooks", "In Codex, open /hooks and turn it on.")
            return "turned off in Codex's /hooks, so Codex does not run it"
        case let .unknown(why):
            return "it runs only once it is trusted in Codex's /hooks; \(files.codexConfig.path(percentEncoded: false)) "
                + "does not read, so simflock cannot tell: \(why)"
        case nil:
            return "it runs only once it is trusted in Codex's /hooks"
        }
    }

    // MARK: Manifest drift

    private static func driftWarning(_ drift: ManifestDrift, manifest: Manifest, catalog: DeviceCatalog?) -> DoctorReport.Warning {
        var parts: [String] = []
        if let device = drift.device {
            let name: (String) -> String = { catalog?.deviceType(identifier: $0)?.name ?? $0 }
            parts.append("--device \"\(name(device.flag))\" where the manifest says \"\(name(device.manifest))\"")
        }
        if let runtime = drift.runtime {
            let version: (String) -> String = { catalog?.runtime(identifier: $0)?.version ?? $0 }
            parts.append("--runtime \(version(runtime.flag)) where the manifest says \(version(runtime.manifest))")
        }
        let fix = drift.fix(catalog: catalog)
        return .init(
            check: "manifest_differs",
            message: "\(drift.count) claim\(drift.count == 1 ? "" : "s") of this project passed \(parts.joined(separator: " and ")) "
                + "(\(manifest.file.path(percentEncoded: false)); last on \(drift.last)). Flags win, so only plain claims and a "
                + "new dedicated simulator get the manifest's values. If the manifest is the stale one, `\(fix)` updates it.",
            command: fix
        )
    }
}
