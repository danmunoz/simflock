import Foundation

/// An agent `setup` can configure.
public enum Harness: String, Sendable, CaseIterable, Comparable {
    case claude
    case codex

    public var displayName: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        }
    }

    public static func < (lhs: Harness, rhs: Harness) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }
}

/// One thing `setup` writes: the config file, or one agent's skill link, hooks or sandbox rule.
public struct SetupItemID: Sendable, Hashable, Comparable, CustomStringConvertible {
    public enum Kind: String, Sendable, CaseIterable {
        case config
        case skill
        case hooks
        case sandbox
    }

    public var kind: Kind
    /// Nil for the config file.
    public var harness: Harness?

    public init(_ kind: Kind, _ harness: Harness? = nil) {
        self.kind = kind
        self.harness = harness
    }

    public static let config = SetupItemID(.config)

    public static func < (lhs: SetupItemID, rhs: SetupItemID) -> Bool {
        let left = (lhs.harness.map { Harness.allCases.firstIndex(of: $0)! + 1 } ?? 0, Kind.allCases.firstIndex(of: lhs.kind)!)
        let right = (rhs.harness.map { Harness.allCases.firstIndex(of: $0)! + 1 } ?? 0, Kind.allCases.firstIndex(of: rhs.kind)!)
        return left < right
    }

    public var description: String { harness.map { "\(kind.rawValue) (\($0.rawValue))" } ?? kind.rawValue }

    /// How the checklist and the summary name it.
    public var title: String {
        switch kind {
        case .config: "Config file"
        case .skill: "Skill"
        case .hooks: "Hooks"
        case .sandbox: "Sandbox rule"
        }
    }

    /// The headless command that sets this item up.
    public var command: String {
        switch kind {
        case .config: "simflock setup"
        case .skill, .hooks, .sandbox: "simflock setup --\(kind.rawValue)" + (harness.map { " --harness \($0.rawValue)" } ?? "")
        }
    }
}

/// An item's state.
public enum SetupState: Sendable, Equatable {
    case notSetUp
    /// The same content is there: choosing it changes nothing.
    case setUp
    /// Something else is there, described for the user. Replaced only with consent.
    case different(String)
    /// It cannot be set up here, and why (the skill folder is missing).
    case unavailable(String)

    public var label: String {
        switch self {
        case .notSetUp: "not set up"
        case .setUp: "set up"
        case let .different(what): "different: \(what)"
        case let .unavailable(why): "unavailable: \(why)"
        }
    }
}

/// An agent found on this Mac, and whether it sandboxes commands (nil: cannot tell).
public struct AgentFound: Sendable, Equatable {
    public var harness: Harness
    public var sandboxOn: Bool?

    public init(harness: Harness, sandboxOn: Bool?) {
        self.harness = harness
        self.sandboxOn = sandboxOn
    }
}

/// Where each agent keeps what `setup` writes.
public struct AgentFiles: Sendable, Equatable {
    public var home: URL

    public init(home: URL) {
        self.home = home
    }

    public var claudeFolder: URL { home.appending(path: ".claude", directoryHint: .isDirectory) }
    public var claudeSettings: URL { claudeFolder.appending(path: "settings.json") }
    public var codexFolder: URL { home.appending(path: ".codex", directoryHint: .isDirectory) }
    public var codexHooks: URL { codexFolder.appending(path: "hooks.json") }
    public var codexRules: URL { codexFolder.appending(path: "rules/default.rules") }
    public var codexConfig: URL { codexFolder.appending(path: "config.toml") }

    public func skillLink(_ harness: Harness) -> URL {
        switch harness {
        case .claude: claudeFolder.appending(path: "skills/simflock", directoryHint: .notDirectory)
        case .codex: home.appending(path: ".agents/skills/simflock", directoryHint: .notDirectory)
        }
    }

    /// The file an item writes.
    public func path(_ item: SetupItemID, config: URL) -> URL {
        switch (item.kind, item.harness) {
        case (.config, _), (_, nil): config
        case let (.skill, harness?): skillLink(harness)
        case (.hooks, .claude?), (.sandbox, .claude?): claudeSettings
        case (.hooks, .codex?): codexHooks
        case (.sandbox, .codex?): codexRules
        }
    }
}

public enum AgentDetection {
    /// Test-only, like `SIMFLOCK_SIMCTL`: the folders searched for `Codex.app`, colon-separated,
    /// in place of `/Applications` and `~/Applications`. Not documented for users.
    public static let applicationsVariable = "SIMFLOCK_APPLICATIONS"

    /// Claude Code when `~/.claude/` exists or `claude` is on the PATH; Codex when `~/.codex/`
    /// exists, `codex` is on the PATH or `Codex.app` is installed.
    public static func agents(environment: some Environment, files: AgentFiles) -> [AgentFound] {
        let manager = FileManager.default
        func isFolder(_ url: URL) -> Bool {
            var folder: ObjCBool = false
            return manager.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &folder) && folder.boolValue
        }
        var found: [AgentFound] = []
        if isFolder(files.claudeFolder) || onPath("claude", environment: environment) {
            found.append(AgentFound(harness: .claude, sandboxOn: claudeSandboxOn(files: files)))
        }
        let applications = environment.value(applicationsVariable).map { $0.split(separator: ":").map(String.init) }
            ?? ["/Applications", files.home.appending(path: "Applications").path(percentEncoded: false)]
        if isFolder(files.codexFolder) || onPath("codex", environment: environment)
            || applications.contains(where: { isFolder(URL(filePath: $0).appending(path: "Codex.app")) })
        {
            found.append(AgentFound(harness: .codex, sandboxOn: codexSandboxOn(files: files)))
        }
        return found
    }

    static func onPath(_ program: String, environment: some Environment) -> Bool {
        (environment.value("PATH") ?? "").split(separator: ":").contains {
            FileManager.default.isExecutableFile(atPath: "\($0)/\(program)")
        }
    }

    /// `sandbox.enabled` in the user settings; nil when the file cannot be read.
    static func claudeSandboxOn(files: AgentFiles) -> Bool? {
        guard let text = try? String(contentsOf: files.claudeSettings, encoding: .utf8) else { return false }
        guard let settings = try? OrderedJSON.parse(text) else { return nil }
        if case .bool(true)? = settings["sandbox"]?["enabled"] { return true }
        return false
    }

    /// Codex sandboxes unless the top-level `sandbox_mode` is `danger-full-access`.
    static func codexSandboxOn(files: AgentFiles) -> Bool? {
        guard let text = try? String(contentsOf: files.codexConfig, encoding: .utf8) else { return true }
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") { break }
            guard trimmed.hasPrefix("sandbox_mode") else { continue }
            let value = trimmed.drop { $0 != "=" }.dropFirst().trimmingCharacters(in: .whitespaces)
            return value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) != "danger-full-access"
        }
        return true
    }
}

/// The skill folder the links point at.
public enum SkillFolder {
    public static let overrideVariable = "SIMFLOCK_SKILL"

    /// `SIMFLOCK_SKILL`, else from the real path of the running binary: under
    /// `<prefix>/Cellar/simflock/<version>/bin/` Homebrew's stable `<prefix>/opt/simflock/…`
    /// path, else `../share/simflock/skills/simflock` beside the binary. Nil when neither is known.
    public static func target(environment: some Environment, executableURL: URL?) -> URL? {
        if let override = environment.value(overrideVariable), !override.isEmpty {
            let expanded = (override as NSString).expandingTildeInPath
            return URL(filePath: expanded, directoryHint: .isDirectory, relativeTo: environment.currentDirectory).standardizedFileURL
        }
        guard let executableURL else { return nil }
        let binary = executableURL.resolvingSymlinksInPath()
        let components = binary.pathComponents
        if let cellar = components.lastIndex(of: "Cellar"), cellar + 2 < components.count, components[cellar + 1] == "simflock" {
            let prefix = NSString.path(withComponents: Array(components[..<cellar]))
            return URL(filePath: prefix, directoryHint: .isDirectory).appending(path: "opt/simflock/share/simflock/skills/simflock")
        }
        return binary.deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "share/simflock/skills/simflock", directoryHint: .isDirectory)
    }

    /// Why the folder cannot be linked; nil when it holds a `SKILL.md`.
    public static func problem(_ folder: URL?) -> String? {
        guard let folder else { return "no skill folder is known; install simflock again (Scripts/install-local.sh)" }
        let skill = folder.appending(path: "SKILL.md").path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: skill) else {
            return "\(folder.path(percentEncoded: false)) has no SKILL.md; install simflock again (Scripts/install-local.sh)"
        }
        return nil
    }
}
