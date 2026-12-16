import Foundation

/// What `setup` would do and does: each item's state, the plan for the items chosen, and the
/// writes. It takes no lock and touches no simulator; it lists device types and runtimes once, for
/// the default device.
public struct SetupPlanner: Sendable {
    public let files: AgentFiles
    public let configFile: URL
    public let agents: [AgentFound]
    public let skillTarget: URL?
    /// Claude Code's `sandbox.excludedCommands` patterns: simflock alone and each installed wrapper.
    public let sandboxPatterns: [String]
    public let catalog: DeviceCatalog

    public init(
        files: AgentFiles, configFile: URL, agents: [AgentFound], skillTarget: URL?, sandboxPatterns: [String],
        catalog: DeviceCatalog
    ) {
        self.files = files
        self.configFile = configFile
        self.agents = agents
        self.skillTarget = skillTarget
        self.sandboxPatterns = sandboxPatterns
        self.catalog = catalog
    }

    public init(_ dependencies: Dependencies) throws(SimflockError) {
        let environment = dependencies.environment
        let files = AgentFiles(home: environment.homeDirectory)
        self.init(
            files: files, configFile: dependencies.paths.configFile,
            agents: AgentDetection.agents(environment: environment, files: files),
            skillTarget: SkillFolder.target(environment: environment, executableURL: dependencies.executableURL),
            sandboxPatterns: SetupTexts.claudeSandboxPatterns(wrappers: SetupTexts.installedWrappers(environment: environment)),
            catalog: try dependencies.simctl.catalog()
        )
    }

    // MARK: Items

    /// The config file, then each agent found with its skill, hooks and sandbox rule.
    public var allItems: [SetupItemID] {
        [.config] + agents.flatMap { agent in [.skill, .hooks, .sandbox].map { SetupItemID($0, agent.harness) } }
    }

    public func path(_ item: SetupItemID) -> URL {
        files.path(item, config: configFile)
    }

    /// iPhone device types with a usable runtime, the automatic one first, then the newest model
    /// first, for the device step.
    public var deviceChoices: [DeviceType] {
        let supported = Set(catalog.usableRuntimes.flatMap(\.supportedDeviceTypes))
        let phones = catalog.deviceTypes.filter { $0.productFamily == "iPhone" && supported.contains($0.identifier) }
        let automatic = catalog.automaticDefaultDevice()
        let rest = phones.filter { $0 != automatic }.sorted { lhs, rhs in
            let left = lhs.modelNumbers ?? (0, 0)
            let right = rhs.modelNumbers ?? (0, 0)
            if left.major != right.major { return left.major > right.major }
            if left.minor != right.minor { return left.minor > right.minor }
            return lhs.name < rhs.name
        }
        return (automatic.map { [$0] } ?? []) + rest
    }

    /// `--default-device` by identifier or name, else the automatic default device.
    public func device(_ text: String?) throws(SimflockError) -> DeviceType {
        if let text {
            if let type = catalog.deviceType(identifier: text) ?? catalog.deviceTypes.first(where: { $0.name == text }) {
                return type
            }
            throw SimflockError(
                .usage,
                message: "--default-device \"\(text)\" is not an installed device type. Use a name from "
                    + "`xcrun simctl list devicetypes`, such as \"iPhone 18 Pro\".",
                next: "simflock setup --help"
            )
        }
        guard let automatic = catalog.automaticDefaultDevice() else {
            throw SimflockError(
                .setup,
                message: "No iPhone device type has a usable runtime (iOS \(DeviceCatalog.minimumRuntimeVersion) or later, "
                    + "available). Install an iOS runtime in Xcode, Settings, Components."
            )
        }
        return automatic
    }

    public func state(_ item: SetupItemID, device: DeviceType) throws(SimflockError) -> SetupState {
        let url = path(item)
        switch (item.kind, item.harness) {
        case (.config, _), (_, nil):
            return try Self.edit(url) { (config) throws(SetupEdits.Malformed) in
                try SetupEdits.configState(config) { self.names($0, device) }
            }
        case (.skill, _):
            if let problem = SkillFolder.problem(skillTarget) { return .unavailable(problem) }
            switch SetupFiles.entry(at: url) {
            case .none: return .notSetUp
            case let .link(destination):
                return SetupFiles.points(destination, from: url, at: skillTarget!) ? .setUp : .different("a link to \(destination)")
            case .folder: return .different("a folder")
            case .file: return .different("a file")
            }
        case let (.hooks, harness?):
            let events = harness == .claude ? SetupEdits.claudeEvents : SetupEdits.codexEvents
            return try Self.edit(url) { (settings) throws(SetupEdits.Malformed) in try SetupEdits.hookState(settings, events) }
        case (.sandbox, .claude?):
            return try Self.edit(url) { (settings) throws(SetupEdits.Malformed) in
                try SetupEdits.sandboxState(settings, patterns: sandboxPatterns)
            }
        case (.sandbox, .codex?):
            return SetupEdits.ruleState(try SetupFiles.read(url) ?? "")
        }
    }

    /// Whether the config file's `defaultDevice` text names `device`.
    func names(_ text: String, _ device: DeviceType) -> Bool {
        text == device.identifier || text == device.name
    }

    static func edit<T>(_ url: URL, _ body: (JSONValue) throws(SetupEdits.Malformed) -> T) throws(SimflockError) -> T {
        let text = try SetupFiles.read(url)
        let value: JSONValue
        do {
            value = try text.map { (text) throws(OrderedJSON.ParseError) in try OrderedJSON.parse(text) } ?? .object([])
        } catch {
            throw Self.malformed(url, "it is not valid JSON (at byte \(error.offset): \(error.reason))")
        }
        do {
            return try body(value)
        } catch {
            throw Self.malformed(url, error.reason)
        }
    }

    static func malformed(_ url: URL, _ reason: String) -> SimflockError {
        SimflockError(
            .setup,
            message: "simflock setup cannot edit \(url.path(percentEncoded: false)): \(reason). It changed nothing; "
                + "fix the file, then run it again.",
            extras: [("path", .string(url.path(percentEncoded: false)))]
        )
    }

    // MARK: Plan

    /// The plan for `chosen`: each item's state and what writing does. A different item is
    /// replaced only when it is in `replace`; otherwise it is a `conflict`.
    public func plan(_ chosen: [SetupItemID], device: DeviceType, replace: Set<SetupItemID>) throws(SimflockError) -> SetupPlan {
        var entries: [SetupPlan.Entry] = []
        for item in chosen.sorted() {
            let state = try state(item, device: device)
            let result: SetupPlan.Result
            switch state {
            case .setUp: result = .unchanged
            case .notSetUp: result = .wouldWrite
            case .different: result = replace.contains(item) ? .wouldWrite : .conflict
            case let .unavailable(reason):
                throw SimflockError(.setup, message: "simflock setup cannot link the skill: \(reason).")
            }
            entries.append(SetupPlan.Entry(item: item, path: path(item), state: state, result: result))
        }
        var plan = SetupPlan(entries: entries)
        let writing = entries.filter { $0.result == .wouldWrite }
        for url in Set(writing.map(\.path)).sorted(by: { $0.path < $1.path }) {
            let items = writing.filter { $0.path == url }.map(\.item)
            if items.first?.kind == .skill, let target = skillTarget {
                plan.links.append(SetupPlan.Link(url: url, target: target, existing: SetupFiles.entry(at: url)))
                plan.setLines(["link \(url.path(percentEncoded: false)) to \(target.path(percentEncoded: false).trimmingSuffix("/"))"], for: items[0])
                continue
            }
            let before = try SetupFiles.read(url)
            var after: String
            if items == [SetupItemID(.sandbox, .codex)] {
                let edited = SetupEdits.addRule(before ?? "", replace: replace.contains(items[0]))
                after = edited.text
                plan.setLines(edited.lines, for: items[0])
            } else {
                var value = try Self.edit(url) { $0 }
                for item in items {
                    do {
                        let edited = try change(item, value, device, replace)
                        value = edited.content
                        plan.setLines(edited.lines, for: item)
                    } catch {
                        throw Self.malformed(url, error.reason)
                    }
                }
                after = OrderedJSON.pretty(value, indent: before.map(OrderedJSON.indent) ?? "  ")
            }
            if after != before { plan.files.append(SetupPlan.File(url: url, before: before, after: after)) }
        }
        // Codex keeps a trust for the same entry (the hash is of the entry, not the file), so
        // putting back the hook it trusted needs no new trust in /hooks.
        if writing.contains(where: { $0.item == SetupItemID(.hooks, .codex) }) {
            let text = plan.files.first { $0.url == files.codexHooks }?.after
            plan.codexHookTrusted = CodexHookTrust.read(files: files, hooks: text) == .trusted
        }
        return plan
    }

    private func change(
        _ item: SetupItemID, _ value: JSONValue, _ device: DeviceType, _ replace: Set<SetupItemID>
    ) throws(SetupEdits.Malformed) -> SetupEdits.Edited {
        switch (item.kind, item.harness) {
        case (.hooks, let harness?):
            return try SetupEdits.addHooks(
                value, harness == .claude ? SetupEdits.claudeEvents : SetupEdits.codexEvents, replace: replace.contains(item)
            )
        case (.sandbox, .claude?):
            return try SetupEdits.addSandboxPatterns(value, patterns: sandboxPatterns)
        default:
            return SetupEdits.setDefaultDevice(value, to: device.name)
        }
    }

    /// Writes the plan's files and links; every entry that was to be written becomes `written`.
    public func apply(_ plan: SetupPlan) throws(SimflockError) -> SetupPlan {
        for file in plan.files { try SetupFiles.write(file.after, to: file.url) }
        for link in plan.links { try SetupFiles.link(link.url, to: link.target) }
        var done = plan
        for index in done.entries.indices where done.entries[index].result == .wouldWrite {
            done.entries[index].result = .written
        }
        return done
    }
}

/// What `setup` will do, item by item, and the file contents and links that do it.
public struct SetupPlan: Sendable, Equatable {
    public enum Result: String, Sendable {
        case written
        case unchanged
        case conflict
        case wouldWrite = "would_write"
    }

    public struct Entry: Sendable, Equatable {
        public var item: SetupItemID
        public var path: URL
        public var state: SetupState
        public var result: Result
        /// The exact change, one line each, for the user.
        public var lines: [String] = []
    }

    public struct File: Sendable, Equatable {
        public var url: URL
        public var before: String?
        public var after: String
    }

    public struct Link: Sendable, Equatable {
        public var url: URL
        public var target: URL
        public var existing: SetupFiles.Entry
    }

    public var entries: [Entry]
    public var files: [File] = []
    public var links: [Link] = []
    /// The Codex hook this plan writes is one Codex's `/hooks` already trusts.
    public var codexHookTrusted = false

    mutating func setLines(_ lines: [String], for item: SetupItemID) {
        if let index = entries.firstIndex(where: { $0.item == item }) { entries[index].lines = lines }
    }

    /// One JSON object: `items` (each with `item`, `harness`, `path`, `result`, and for a
/// conflict what is there) and `next`, what is left for the user.
    public func json() -> JSONValue {
        let items: [JSONValue] = entries.map { entry in
            var pairs: [(String, JSONValue)] = [
                ("item", .string(entry.item.kind.rawValue)),
                ("harness", entry.item.harness.map { .string($0.rawValue) } ?? .null),
                ("path", .string(entry.path.path(percentEncoded: false))),
                ("result", .string(entry.result.rawValue)),
            ]
            if entry.result == .conflict, case let .different(what) = entry.state {
                pairs.append(("found", .string(what)))
                pairs.append(("next", .string(entry.item.command + " --overwrite")))
            }
            return .object(pairs)
        }
        return .object([("items", .array(items)), ("next", .array(next.map(JSONValue.string)))])
    }

    /// What is left: a new session for the skill, hooks and sandbox rule; trusting the Codex
    /// hook, unless Codex already trusts it. Nothing when setup changed nothing for an agent.
    public var next: [String] {
        let changed = entries.filter { $0.result == .written || $0.result == .wouldWrite }.map(\.item)
        var steps: [String] = []
        if changed.contains(where: { $0.kind != .config }) {
            steps.append("Start a new agent session: the skill, the hooks and the sandbox rule apply from the next one.")
        }
        if changed.contains(SetupItemID(.hooks, .codex)), !codexHookTrusted {
            steps.append("In Codex, trust the simflock hook in /hooks.")
        }
        return steps
    }
}
