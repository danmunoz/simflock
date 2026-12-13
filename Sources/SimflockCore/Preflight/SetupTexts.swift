import Foundation

/// The single source of the sandbox, hook and Device Hub texts printed by the `sandboxed` error,
/// `setup --help`, and of the entries `setup` writes.
public enum SetupTexts {
    /// The command each hook entry runs. Exactly this (or its absolute path): extra arguments are `usage`.
    public static let hookCommand = "simflock hook"

    /// The block for `~/.claude/settings.json` (or a project's `.claude/settings.json`).
    public static let claudeHooks = #"{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"simflock hook"}]}],"SessionEnd":[{"hooks":[{"type":"command","command":"simflock hook"}]}]}}"#

    /// The block for `~/.codex/hooks.json`, trusted afterwards in Codex's `/hooks`.
    public static let codexHooks = #"{"hooks":{"SessionEnd":[{"hooks":[{"type":"command","command":"simflock hook"}]}]}}"#

    /// The line for `~/.codex/rules/default.rules` (or a project's `.codex/rules/`).
    public static let codexSandboxRule = #"prefix_rule(pattern=["simflock"], decision="allow")"#

    /// Claude Code's `sandbox.excludedCommands` patterns: simflock alone, and one per wrapper
    /// given, since a wrapped command needs its own pattern.
    public static func claudeSandboxPatterns(wrappers: [[String]]) -> [String] {
        ["simflock *"] + wrappers.map { ($0 + ["simflock *"]).joined(separator: " ") }
    }

    /// The known wrappers (`AgentRewrite.wrappers`) whose program is an executable file in a
    /// folder of `PATH`.
    public static func installedWrappers(environment: some Environment) -> [[String]] {
        let folders = (environment.value("PATH") ?? "").split(separator: ":").map(String.init).filter { !$0.isEmpty }
        return AgentRewrite.wrappers.filter { wrapper in
            guard let program = wrapper.first else { return false }
            return folders.contains { FileManager.default.isExecutableFile(atPath: "\($0)/\(program)") }
        }
    }

    /// The end of every `sandboxed` message: how to run simflock, and what lets it out of each
    /// agent's sandbox. Static, so it names the known wrapper rather than the ones installed.
    public static let sandboxAllow = "Run simflock as a command of its own, not chained with && or ; and not behind a "
        + "wrapper. For now, run the same command outside the sandbox with the owner's approval; "
        + "`simflock setup --sandbox` makes that permanent. It adds, in Claude Code, \"simflock *\" to "
        + "sandbox.excludedCommands (and \"rtk proxy simflock *\" when rtk is installed), and in Codex "
        + "\(codexSandboxRule) to ~/.codex/rules/default.rules."

    /// The sandbox instructions, with a Claude Code pattern for each wrapper given.
    public static func sandbox(wrappers: [[String]]) -> String {
        let patterns = claudeSandboxPatterns(wrappers: wrappers).map { "\"\($0)\"" }.joined(separator: ", ")
        return """
        Sandbox (needed only where the agent sandboxes commands; `simflock setup --sandbox` writes it):
        - Claude Code: add \(patterns) to sandbox.excludedCommands in ~/.claude/settings.json. Only simflock \
        run alone leaves the sandbox: `simflock … && echo` and `cd … && simflock …` stay inside \
        and fail, except a `cd` into the session's own folder, which leaves too. \
        The alternative that also covers chains: sandbox.network.allowMachLookup with \
        com.apple.CoreSimulator.CoreSimulatorService and com.apple.CoreSimulator.simdiskimaged.
        - Codex: append \(codexSandboxRule) to ~/.codex/rules/default.rules (or a project's \
        .codex/rules/). Threads with danger-full-access need no rule.
        """
    }

    public static let hooks = """
        Hooks (optional; `simflock setup --hooks` writes them; they apply from the agent's next session):
        - Claude Code, in ~/.claude/settings.json or a project's .claude/settings.json:
          {"hooks": {
            "PreToolUse": [{"matcher": "Bash",
              "hooks": [{"type": "command", "command": "simflock hook"}]}],
            "SessionEnd": [{
              "hooks": [{"type": "command", "command": "simflock hook"}]}]
          }}
        - Codex, in ~/.codex/hooks.json, then trust it in /hooks:
          {"hooks": {
            "SessionEnd": [{
              "hooks": [{"type": "command", "command": "simflock hook"}]}]
          }}
        """

    /// What `setup` does not write: Device Hub's setting, and a project's manifest (`init`'s).
    public static let byHand = """
        By hand:
        - Device Hub: turn off Settings > "Stop simulators on quit", or quit it with Option held \
        ("Quit and Keep Simulators Running"); otherwise quitting it shuts down every agent's simulator.
        - Once per project, only if the defaults do not fit: `simflock init` writes .simflock.json \
        (device, runtime, default set); add project routing to AGENTS.md, and show the owner before committing.
        """

    /// Everything above: the sandbox with `wrappers`' patterns, the hooks, and what
    /// is set up by hand.
    public static func all(wrappers: [[String]]) -> String {
        [sandbox(wrappers: wrappers), hooks, byHand].joined(separator: "\n\n")
    }
}
