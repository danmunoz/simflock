import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 1: `doctor --human` as text at width 78 with colour off, from reports built field by field.
@Suite struct DoctorTextTests {
    static let home = "/Users/tester"

    /// A real clean report with every machine-dependent field replaced, so the text is the same everywhere.
    static func sample() throws -> DoctorReport {
        var report = try Doc.run(ClaimBench())
        report.problems = []
        report.warnings = []
        report.fixed = nil
        report.sandboxText = ""
        report.host = .init(version: "0.1.0", architecture: "arm64", macOS: "27.2.1")
        report.xcode = XcodeInfo(developerDirectory: "/Applications/Xcode.app/Contents/Developer", version: "27.2", fromEnvironment: false)
        report.simslimPath = "/opt/homebrew/Cellar/simflock/0.1.0/libexec/simslim"
        report.simslimVersion = "0.15.0"
        report.runtimes = [.init(identifier: "iOS-27-2", version: "27.2", usable: true, available: true)]
        report.project = .init(
            checkout: "/Users/tester/scratchpad", project: "scratchpad", mainWorktree: nil, manifest: nil, set: "base",
            device: "iPhone 18 Pro", runtime: "27.2"
        )
        report.config = Config()
        report.configPath = "/Users/tester/.config/simflock/config.json"
        report.physicalGB = 32
        report.budgetGB = 16
        report.ceilingGB = 24
        report.pressure = .normal
        report.freeDiskGB = 75.7
        report.agents = [AgentFound(harness: .claude, sandboxOn: false), AgentFound(harness: .codex, sandboxOn: true)]
        let claude = ["skill": "/Users/tester/.claude/skills/simflock", "hooks": "/Users/tester/.claude/settings.json", "sandbox": "/Users/tester/.claude/settings.json"]
        let codex = ["skill": "/Users/tester/.agents/skills/simflock", "hooks": "/Users/tester/.codex/hooks.json", "sandbox": "/Users/tester/.codex/rules/default.rules"]
        report.setup = [.init(item: .config, path: report.configPath, state: "not_set_up", command: "simflock setup")]
        for (harness, paths) in [(Harness.claude, claude), (.codex, codex)] {
            for kind in [SetupItemID.Kind.skill, .hooks, .sandbox] {
                let item = SetupItemID(kind, harness)
                let missing = harness == .codex && kind == .sandbox
                report.setup.append(.init(
                    item: item, path: paths[kind.rawValue]!, state: missing ? "not_set_up" : (kind == .sandbox && harness == .claude ? "not_set_up" : "set_up"),
                    command: missing || (kind == .sandbox && harness == .claude) ? item.command : nil
                ))
            }
        }
        report.setup[0] = .init(item: .config, path: report.configPath, state: "set_up", detail: "defaultDevice \"iPhone 18 Pro\"")
        report.config = Config(defaultDevice: "iPhone 18 Pro")
        return report
    }


    static func text(_ report: DoctorReport, width: Int = 78, style: TerminalStyle = .plain) -> String {
        report.text(home: home, width: width, style: style)
    }

    /// The warning `doctor` gives when Codex's sandbox has no rule.
    static let codexSandbox = DoctorReport.Warning(
        check: "sandbox",
        message: "Codex sandboxes commands and has no rule that lets simflock out, so there simflock fails with sandboxed "
            + "unless the owner approves each call.",
        command: "simflock setup --sandbox --harness codex"
    )

    @Test func aPopulatedReportWithAWarning() throws {
        var report = try Self.sample()
        report.warnings = [Self.codexSandbox]
        report.sandboxText = SetupTexts.sandbox(wrappers: [])
        #expect(Self.text(report) == """
         simflock doctor                                     ✓ no problems · 1 warning
        ──────────────────────────────────────────────────────────────────────────────

         Warnings
           ! Codex sandboxes commands and has no rule that lets simflock out, so there
             simflock fails with sandboxed unless the owner approves each call.
             Run: simflock setup --sandbox --harness codex

           Sandbox (needed only where the agent sandboxes commands; `simflock setup
           --sandbox` writes it):
           - Claude Code: add "simflock *" to sandbox.excludedCommands in
             ~/.claude/settings.json. Only simflock run alone leaves the sandbox:
             `simflock … && echo` and `cd … && simflock …` stay inside and fail,
             except a `cd` into the session's own folder, which leaves too. The
             alternative that also covers chains: sandbox.network.allowMachLookup with
             com.apple.CoreSimulator.CoreSimulatorService and
             com.apple.CoreSimulator.simdiskimaged.
           - Codex: append prefix_rule(pattern=["simflock"], decision="allow") to
             ~/.codex/rules/default.rules (or a project's .codex/rules/). Threads with
             danger-full-access need no rule.

         This Mac
           simflock    0.1.0 (arm64, macOS 27.2.1)
           Xcode       27.2  /Applications/Xcode.app/Contents/Developer (xcode-select)
           SimSlim     0.15.0  /opt/homebrew/Cellar/simflock/0.1.0/libexec/simslim
           Runtimes    iOS 27.2
           Memory      budget 16.0 of 32.0 GB · ceiling 24.0 GB · pressure normal
           Disk        75.7 GB free · the pool takes 0.0 GB
           Pool        0 of 8 simulators · 0 dedicated

         This project
           Project     scratchpad  ~/scratchpad · no manifest
           A claim     base on iPhone 18 Pro, iOS 27.2
           Config      ~/.config/simflock/config.json (defaultDevice "iPhone 18 Pro")

         Setup
           ✓ Default device   iPhone 18 Pro
           ✓ Claude Code      skill, hooks · sandbox off, rule not needed
               ~/.claude/skills/simflock · ~/.claude/settings.json
           ! Codex            skill, hooks · sandbox on, rule not set up
               sandbox rule not set up: simflock setup --sandbox --harness codex
               ~/.agents/skills/simflock · ~/.codex/hooks.json ·
               ~/.codex/rules/default.rules

           If you use Device Hub, turn off Settings › "Stop simulators on quit".

        """)
    }

    @Test func aCleanReportHasNoProblemsOrWarningsSections() throws {
        var report = try Self.sample()
        report.setup[report.setup.count - 1].state = "set_up"
        report.setup[report.setup.count - 1].command = nil
        let text = Self.text(report)
        #expect(text == """
         simflock doctor                                                 ✓ no problems
        ──────────────────────────────────────────────────────────────────────────────

         This Mac
           simflock    0.1.0 (arm64, macOS 27.2.1)
           Xcode       27.2  /Applications/Xcode.app/Contents/Developer (xcode-select)
           SimSlim     0.15.0  /opt/homebrew/Cellar/simflock/0.1.0/libexec/simslim
           Runtimes    iOS 27.2
           Memory      budget 16.0 of 32.0 GB · ceiling 24.0 GB · pressure normal
           Disk        75.7 GB free · the pool takes 0.0 GB
           Pool        0 of 8 simulators · 0 dedicated

         This project
           Project     scratchpad  ~/scratchpad · no manifest
           A claim     base on iPhone 18 Pro, iOS 27.2
           Config      ~/.config/simflock/config.json (defaultDevice "iPhone 18 Pro")

         Setup
           ✓ Default device   iPhone 18 Pro
           ✓ Claude Code      skill, hooks · sandbox off, rule not needed
               ~/.claude/skills/simflock · ~/.claude/settings.json
           ✓ Codex            skill, hooks · sandbox on, rule set up
               ~/.agents/skills/simflock · ~/.codex/hooks.json ·
               ~/.codex/rules/default.rules

           If you use Device Hub, turn off Settings › "Stop simulators on quit".

        """)
        #expect(!text.contains("Problems") && !text.contains("Warnings") && !text.contains("Repaired"))
    }

    @Test func problemsWarningsAndRepairsComeFirstWithTheirCommands() throws {
        var report = try Self.sample()
        report.problems = [
            .init(check: "stray", message: "A simulator named \"simflock app account\" (UDID-1) exists that simflock has no record of.", fix: "simflock doctor --adopt 'simflock app account'"),
            .init(check: "simctl", error: SimflockError(.setup, message: "simctl is not found in /Users/tester/bin.", next: "simflock doctor")),
        ]
        report.warnings = [.init(check: "budget", message: "Memory budget 8.0 GB on a 16 GB Mac.")]
        report.fixed = [
            .init(fix: "delete", subject: "simflock base 1", result: "deleted", message: nil),
            .init(fix: "relink", subject: "/Users/tester/.claude/skills/simflock", result: "failed", message: "no such folder"),
        ]
        #expect(Self.text(report) == """
         simflock doctor                                      ✗ 2 problems · 1 warning
        ──────────────────────────────────────────────────────────────────────────────

         Problems
           ! A simulator named "simflock app account" (UDID-1) exists that simflock
             has no record of.
             Run: simflock doctor --adopt 'simflock app account'
           ! simctl is not found in ~/bin.
             Run: simflock doctor

         Warnings
           ! Memory budget 8.0 GB on a 16 GB Mac.

         Repaired
           ✓ delete simflock base 1: deleted
           ! relink ~/.claude/skills/simflock: failed (no such folder)

         This Mac
           simflock    0.1.0 (arm64, macOS 27.2.1)
           Xcode       27.2  /Applications/Xcode.app/Contents/Developer (xcode-select)
           SimSlim     0.15.0  /opt/homebrew/Cellar/simflock/0.1.0/libexec/simslim
           Runtimes    iOS 27.2
           Memory      budget 16.0 of 32.0 GB · ceiling 24.0 GB · pressure normal
           Disk        75.7 GB free · the pool takes 0.0 GB
           Pool        0 of 8 simulators · 0 dedicated

         This project
           Project     scratchpad  ~/scratchpad · no manifest
           A claim     base on iPhone 18 Pro, iOS 27.2
           Config      ~/.config/simflock/config.json (defaultDevice "iPhone 18 Pro")

         Setup
           ✓ Default device   iPhone 18 Pro
           ✓ Claude Code      skill, hooks · sandbox off, rule not needed
               ~/.claude/skills/simflock · ~/.claude/settings.json
           ! Codex            skill, hooks · sandbox on, rule not set up
               sandbox rule not set up: simflock setup --sandbox --harness codex
               ~/.agents/skills/simflock · ~/.codex/hooks.json ·
               ~/.codex/rules/default.rules

           If you use Device Hub, turn off Settings › "Stop simulators on quit".

        """)
        #expect(Self.text(report, style: .coloured).split(separator: "\n").first?.contains("\u{1B}[31m✗ 2 problems") == true)
        report.fixed = []
        #expect(Self.text(report).contains(" Repaired\n   Nothing to repair.\n"))
    }

    @Test func whatIsNotFoundAndNotReadIsSaidSo() throws {
        var report = try Self.sample()
        report.xcode = nil
        report.simslimPath = nil
        report.runtimes = [
            .init(identifier: "iOS-18-0", version: "18.0", usable: false, available: true),
            .init(identifier: "iOS-17-0", version: "17.0", usable: false, available: false),
        ]
        report.status = nil
        report.config = nil
        report.freeDiskGB = nil
        report.budgetGB = nil
        report.ceilingGB = nil
        report.pressure = nil
        report.project = .init(
            checkout: "/Users/tester/proj", project: "proj", mainWorktree: nil, manifest: "/Users/tester/proj/.simflock.json", set: nil,
            device: nil, runtime: nil
        )
        report.agents = []
        report.setup = [.init(item: .config, path: report.configPath, state: "unreadable", detail: "the file does not read; see the config problem")]
        #expect(Self.text(report) == """
         simflock doctor                                                 ✓ no problems
        ──────────────────────────────────────────────────────────────────────────────

         This Mac
           simflock    0.1.0 (arm64, macOS 27.2.1)
           Xcode       not found
           SimSlim     not found
           Runtimes    none usable
                       not usable (below 18.5 or unavailable): iOS 18.0; iOS 17.0,
                       unavailable
           Memory      budget ? of 32.0 GB · ceiling ? GB · pressure unknown
           Disk        free space unknown
           Pool        not read

         This project
           Project     proj  ~/proj · manifest ~/proj/.simflock.json
           Config      ~/.config/simflock/config.json (does not read)

         Setup
           ! Default device   unreadable: the file does not read; see the config problem
           No coding agent found.

           If you use Device Hub, turn off Settings › "Stop simulators on quit".

        """)
    }

    @Test func everyKindOfSetupRowPrintsItsStateDetailCommandAndPath() throws {
        var report = try Self.sample()
        report.warnings = [.init(check: "codex_hook_trust", message: "Codex does not run the simflock hook in /Users/tester/.codex/hooks.json: it is turned off in Codex's /hooks.")]
        report.setup = [
            .init(item: .config, path: report.configPath, state: "not_set_up", command: "simflock setup"),
            .init(item: SetupItemID(.skill, .claude), path: "/Users/tester/.claude/skills/simflock", state: "different", detail: "a folder", command: "simflock setup --skill --harness claude --overwrite"),
            .init(item: SetupItemID(.hooks, .claude), path: "/Users/tester/.claude/settings.json", state: "unavailable", detail: "hooks are managed by policy"),
            .init(item: SetupItemID(.sandbox, .claude), path: "/Users/tester/.claude/settings.json", state: "unreadable", detail: "not JSON"),
            .init(item: SetupItemID(.skill, .codex), path: "/Users/tester/.agents/skills/simflock", state: "broken", detail: "a link to /gone, which does not exist", command: "simflock doctor --fix"),
            .init(item: SetupItemID(.hooks, .codex), path: "/Users/tester/.codex/hooks.json", state: "set_up", detail: "turned off in Codex's /hooks, so Codex does not run it"),
            .init(item: SetupItemID(.sandbox, .codex), path: "/Users/tester/.codex/rules/default.rules", state: "set_up"),
        ]
        #expect(Self.text(report) == """
         simflock doctor                                     ✓ no problems · 1 warning
        ──────────────────────────────────────────────────────────────────────────────

         Warnings
           ! Codex does not run the simflock hook in ~/.codex/hooks.json: it is turned
             off in Codex's /hooks.

         This Mac
           simflock    0.1.0 (arm64, macOS 27.2.1)
           Xcode       27.2  /Applications/Xcode.app/Contents/Developer (xcode-select)
           SimSlim     0.15.0  /opt/homebrew/Cellar/simflock/0.1.0/libexec/simslim
           Runtimes    iOS 27.2
           Memory      budget 16.0 of 32.0 GB · ceiling 24.0 GB · pressure normal
           Disk        75.7 GB free · the pool takes 0.0 GB
           Pool        0 of 8 simulators · 0 dedicated

         This project
           Project     scratchpad  ~/scratchpad · no manifest
           A claim     base on iPhone 18 Pro, iOS 27.2
           Config      ~/.config/simflock/config.json (defaultDevice "iPhone 18 Pro")

         Setup
           – Default device   not saved (the newest iPhone is used)
               simflock setup
           ! Claude Code      nothing set up · sandbox off, rule unreadable
               skill differs (a folder):
               simflock setup --skill --harness claude --overwrite
               hooks unavailable (hooks are managed by policy)
               sandbox rule: not JSON
               ~/.claude/skills/simflock · ~/.claude/settings.json
           ! Codex            hooks · sandbox on, rule set up
               skill broken (a link to /gone, which does not exist):
               simflock doctor --fix
               hooks: turned off in Codex's /hooks, so Codex does not run it
               ~/.agents/skills/simflock · ~/.codex/hooks.json ·
               ~/.codex/rules/default.rules

           If you use Device Hub, turn off Settings › "Stop simulators on quit".

        """)
    }

    /// With no room beside the title, the verdict takes a line of its own; nothing is dropped.
    @Test func aNarrowWidthKeepsTheVerdict() throws {
        var report = try Self.sample()
        report.problems = [.init(check: "x", message: "It broke.")]
        let lines = Self.text(report, width: 20).split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.prefix(3).joined(separator: "|") == " simflock doctor|────────────────────| ✗ 1 problem")
        #expect(lines.contains(" Problems") && lines.contains("   ! It broke."))
    }

    /// Every message the report carries is printed, whole, however it wraps.
    @Test func everyProblemAndWarningMessageIsPrintedWhole() throws {
        var report = try Self.sample()
        let long = (1...40).map { "word\($0)" }.joined(separator: " ")
        report.problems = [.init(check: "a", message: long, fix: "simflock doctor --fix")]
        report.warnings = [.init(check: "b", message: long, command: "simflock setup")]
        let flat = Self.text(report, width: 40).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
        #expect(flat.components(separatedBy: long).count == 3)
        #expect(flat.contains("Run: simflock doctor --fix") && flat.contains("Run: simflock setup"))
    }

    @Test func noColourMeansNoEscapeCodes() throws {
        var report = try Self.sample()
        report.warnings = [Self.codexSandbox]
        #expect(!Self.text(report).contains("\u{1B}"))
        #expect(Self.text(report, style: .coloured).contains("\u{1B}[33m"))
        #expect(TerminalText.stripped(Self.text(report, style: .coloured)) == Self.text(report))
    }
}
