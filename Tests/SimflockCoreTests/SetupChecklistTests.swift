import Foundation
import SimflockCore
import Testing

/// Step 1 of `setup` in a terminal: pre-ticks, keys, the content lines and the recap.
@Suite struct SetupChecklistTests {
    static let claude = AgentFound(harness: .claude, sandboxOn: false)
    static let codex = AgentFound(harness: .codex, sandboxOn: true)
    static let home = "/Users/me"

    static func states(_ state: SetupState = .notSetUp, _ overrides: [SetupItemID: SetupState] = [:]) -> [SetupItemID: SetupState] {
        var states: [SetupItemID: SetupState] = [:]
        for harness in Harness.allCases {
            for kind in [SetupItemID.Kind.skill, .hooks, .sandbox] { states[SetupItemID(kind, harness)] = state }
        }
        return states.merging(overrides) { $1 }
    }

    static func paths() -> [SetupItemID: String] {
        [
            SetupItemID(.skill, .claude): "/Users/me/.claude/skills/simflock", SetupItemID(.hooks, .claude): "/Users/me/.claude/settings.json",
            SetupItemID(.sandbox, .claude): "/Users/me/.claude/settings.json", SetupItemID(.skill, .codex): "/Users/me/.agents/skills/simflock",
            SetupItemID(.hooks, .codex): "/Users/me/.codex/hooks.json", SetupItemID(.sandbox, .codex): "/Users/me/.codex/rules/default.rules",
        ]
    }

    static func checklist(
        agents: [AgentFound] = [claude, codex], _ states: [SetupItemID: SetupState] = states()
    ) -> SetupChecklist {
        SetupChecklist(agents: agents, states: states, paths: paths())
    }

    static func text(_ list: SetupChecklist, rows: Int = 20, width: Int = 120) -> String {
        list.lines(home: home, width: width, rows: rows).joined(separator: "\n")
    }

    @Test func skillAndHooksAreTickedWhenNotSetUpAndTheSandboxRuleWhenTheSandboxIsOnOrUnknown() {
        let unknown = AgentFound(harness: .codex, sandboxOn: nil)
        #expect(Self.checklist(agents: [Self.claude, Self.codex]).selected == [
            SetupItemID(.skill, .claude), SetupItemID(.hooks, .claude),
            SetupItemID(.skill, .codex), SetupItemID(.hooks, .codex), SetupItemID(.sandbox, .codex),
        ])
        #expect(Self.checklist(agents: [Self.claude, unknown]).selected.contains(SetupItemID(.sandbox, .codex)))
        #expect(!Self.checklist(agents: [Self.claude]).selected.contains(SetupItemID(.sandbox, .claude)))
    }

    @Test func aDifferentOrSetUpOrUnavailableItemIsNeverPreTicked() {
        let states = Self.states(.notSetUp, [
            SetupItemID(.skill, .claude): .different("a folder"), SetupItemID(.hooks, .claude): .setUp,
            SetupItemID(.sandbox, .codex): .different("x"), SetupItemID(.skill, .codex): .unavailable("no folder"),
        ])
        #expect(Self.checklist(states).selected == [SetupItemID(.hooks, .codex)])
    }

    @Test func setUpAndUnavailableRowsAreSkippedAndCannotBeToggled() {
        let states = Self.states(.notSetUp, [SetupItemID(.skill, .claude): .setUp, SetupItemID(.sandbox, .claude): .unavailable("x")])
        var list = Self.checklist(states)
        #expect(list.current == SetupItemID(.hooks, .claude), "the cursor starts on the first row that can be ticked")
        _ = list.handle(.down)
        #expect(list.current == SetupItemID(.skill, .codex), "the sandbox row and the Codex header are skipped")
        _ = list.handle(.up)
        _ = list.handle(.up)
        #expect(list.current == SetupItemID(.hooks, .claude), "set-up skill is skipped going up")
        #expect(!list.selected.contains(SetupItemID(.skill, .claude)))
        let text = Self.text(list)
        #expect(text.contains("[✓] Skill          set up"))
        #expect(text.contains("[–] Sandbox rule   unavailable: x"))
    }

    @Test func spaceTogglesAndMovingStopsAtTheEnds() {
        var list = Self.checklist()
        #expect(list.current == SetupItemID(.skill, .claude))
        _ = list.handle(.character(" "))
        #expect(!list.selected.contains(SetupItemID(.skill, .claude)))
        _ = list.handle(.character(" "))
        #expect(list.selected.contains(SetupItemID(.skill, .claude)))
        _ = list.handle(.up)
        #expect(list.current == SetupItemID(.skill, .claude))
        for _ in 0..<12 { _ = list.handle(.character("j")) }
        #expect(list.current == SetupItemID(.sandbox, .codex))
        _ = list.handle(.character("k"))
        #expect(list.current == SetupItemID(.hooks, .codex))
    }

    @Test func aTicksEverythingTickableAndNClears() {
        let states = Self.states(.notSetUp, [SetupItemID(.hooks, .claude): .setUp, SetupItemID(.skill, .codex): .different("a file")])
        var list = Self.checklist(states)
        _ = list.handle(.character("n"))
        #expect(list.selected.isEmpty)
        _ = list.handle(.character("a"))
        #expect(list.selected == [
            SetupItemID(.skill, .claude), SetupItemID(.sandbox, .claude), SetupItemID(.skill, .codex),
            SetupItemID(.hooks, .codex), SetupItemID(.sandbox, .codex),
        ])
    }

    @Test func returnGoesOnEscapeGoesBackAndQAndCtrlCCancel() {
        var list = Self.checklist()
        #expect(list.handle(.enter) == .confirmed)
        #expect(list.handle(.escape) == .back)
        #expect(list.handle(.character("q")) == .cancelled)
        #expect(list.handle(.interrupt) == .cancelled)
        #expect(list.handle(.character("x")) == .pending)
        #expect(list.handle(.left) == .pending)
        #expect(list.handle(.backspace) == .pending)
    }

    @Test func stepOneForTwoAgents() {
        let expected = [
            "   Claude Code",
            " > [x] Skill          teaches the agent to claim, use and release simulators",
            "   [x] Hooks          releases a session's simulators when it ends",
            "   [ ] Sandbox rule   not needed: Claude Code's sandbox is off",
            "",
            "   Codex",
            "   [x] Skill          teaches the agent to claim, use and release simulators",
            "   [x] Hooks          releases a session's simulators when it ends",
            "   [x] Sandbox rule   needed: Codex's sandbox is on",
            "",
            "   Links ~/.claude/skills/simflock to simflock's skill folder",
        ]
        #expect(Self.checklist().lines(home: Self.home, width: 78, rows: 20) == expected)
    }

    @Test func theDetailLineFollowsTheCursor() {
        var list = Self.checklist()
        _ = list.handle(.down)
        #expect(Self.text(list).hasSuffix("Adds the simflock hook to ~/.claude/settings.json"))
        for _ in 0..<2 { _ = list.handle(.down) }
        #expect(Self.text(list).hasSuffix("Links ~/.agents/skills/simflock to simflock's skill folder"))
        for _ in 0..<2 { _ = list.handle(.down) }
        #expect(Self.text(list).hasSuffix("Lets simflock out of the sandbox, in ~/.codex/rules/default.rules"))
    }

    @Test func aSandboxRuleSaysWhatItKnowsAboutTheSandbox() {
        let unknown = AgentFound(harness: .codex, sandboxOn: nil)
        #expect(Self.text(Self.checklist(agents: [unknown])).contains("recommended: cannot tell whether Codex's sandbox is on"))
    }

    @Test func aDifferentItemSaysWhatDiffers() {
        let list = Self.checklist(agents: [Self.claude], Self.states(.notSetUp, [SetupItemID(.skill, .claude): .different("a folder")]))
        #expect(Self.text(list).contains("[ ] Skill          ! differs: a folder"))
        #expect(list.current == SetupItemID(.skill, .claude))
    }

    @Test func aShortTerminalDropsTheDetailLineThenTheBlankLines() {
        let list = Self.checklist()
        #expect(list.lines(home: Self.home, width: 78, rows: 10).count == 9, "the detail line and its blank line go first")
        #expect(list.lines(home: Self.home, width: 78, rows: 10).contains(""))
        let tight = list.lines(home: Self.home, width: 78, rows: 8)
        #expect(tight.count == 8)
        #expect(!tight.contains(""))
        let tiny = list.lines(home: Self.home, width: 78, rows: 4)
        #expect(tiny.count == 4)
        #expect(tiny.contains { $0.hasPrefix(" > ") }, "the highlighted row stays in view")
    }

    @Test func noAgentFoundSaysSoAndReturnGoesOn() {
        var list = Self.checklist(agents: [], [:])
        #expect(list.lines(home: Self.home, width: 78, rows: 20) == [
            "   No coding agent found (looked for ~/.claude, claude, ~/.codex, codex and",
            "   Codex.app).",
        ])
        #expect(list.current == nil)
        #expect(list.handle(.down) == .pending)
        #expect(list.handle(.character(" ")) == .pending)
        #expect(list.handle(.enter) == .confirmed)
        #expect(list.recap() == "– Agents   none found")
    }

    @Test func theRecapListsTheTickedItemsPerAgent() {
        var list = Self.checklist()
        #expect(list.recap() == "✓ Agents   Claude Code: skill, hooks · Codex: skill, hooks, sandbox rule")
        _ = list.handle(.character("n"))
        #expect(list.recap() == "✓ Agents   Claude Code: nothing · Codex: nothing")
        let done = Self.checklist(Self.states(.setUp))
        #expect(done.recap() == "✓ Agents   Claude Code: already set up · Codex: already set up")
    }
}
