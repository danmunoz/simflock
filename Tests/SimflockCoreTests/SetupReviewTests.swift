import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// Step 3 of `setup` (the review and the result) and the same for `setup --remove`, as text.
@Suite struct SetupReviewTests {
    func planner(_ home: SetupPlannerTests.Home, claudeSandbox: Bool? = false) throws -> SetupPlanner {
        SetupPlanner(
            files: AgentFiles(home: home.url), configFile: home.url.appending(path: ".config/simflock/config.json"),
            agents: [AgentFound(harness: .claude, sandboxOn: claudeSandbox), AgentFound(harness: .codex, sandboxOn: true)],
            skillTarget: home.skill, sandboxPatterns: ["simflock *"], catalog: try Fixture.catalog()
        )
    }

    func home(_ home: SetupPlannerTests.Home) -> String { home.url.path(percentEncoded: false) }

    /// The review lines with the temporary home written out as `~`.
    func review(_ plan: SetupPlan, _ h: SetupPlannerTests.Home, nothingChosen: Bool = false) -> [String] {
        SetupReview.lines(plan, home: home(h), nothingChosen: nothingChosen)
    }

    @Test func theReviewGroupsByFileWithNewAndNewLinkAndRewritesTheLines() throws {
        let h = try SetupPlannerTests.Home()
        let planner = try planner(h)
        let device = try planner.device(nil)
        let chosen = planner.allItems.filter { $0 != SetupItemID(.sandbox, .claude) }
        let plan = try planner.plan(chosen, device: device, replace: [])
        #expect(review(plan, h) == [
            "",
            " 7 changes in 6 files.",
            "",
            "   ~/.config/simflock/config.json   new",
            "     + defaultDevice: \"iPhone 18 Pro\"",
            "   ~/.claude/skills/simflock   new link",
            "     + link to ~/share/skills/simflock",
            "   ~/.claude/settings.json   new",
            "     + hooks.PreToolUse: {\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"simflock hook\"}]}",
            "     + hooks.SessionEnd: {\"hooks\":[{\"type\":\"command\",\"command\":\"simflock hook\"}]}",
            "   ~/.agents/skills/simflock   new link",
            "     + link to ~/share/skills/simflock",
            "   ~/.codex/hooks.json   new",
            "     + hooks.SessionEnd: {\"hooks\":[{\"type\":\"command\",\"command\":\"simflock hook\"}]}",
            "   ~/.codex/rules/default.rules   new",
            "     + prefix_rule(pattern=[\"simflock\"], decision=\"allow\")",
            "",
        ])
        #expect(plan.entries.first { $0.item == .config }?.lines == ["add defaultDevice: \"iPhone 18 Pro\""], "the JSON-facing line is unchanged")
    }

    @Test func aFileSharedByTwoItemsIsOneGroupAndAnExistingFileHasNoNewTagAndMentionsTheBackup() throws {
        let h = try SetupPlannerTests.Home()
        try h.write("{\"model\": \"opus\"}", ".claude/settings.json")
        let planner = try planner(h, claudeSandbox: true)
        let plan = try planner.plan([SetupItemID(.hooks, .claude), SetupItemID(.sandbox, .claude)], device: try planner.device(nil), replace: [])
        let lines = review(plan, h)
        #expect(lines[1] == " 3 changes in 1 file. Each file changed is copied to <file>.bak first.")
        #expect(lines[3] == "   ~/.claude/settings.json")
        #expect(lines.last(where: { !$0.isEmpty }) == "     + sandbox.excludedCommands: \"simflock *\"")
        #expect(SetupReview.changeCount(plan, home: home(h)) == 3)
        #expect(SetupReview.fileCount(plan, home: home(h)) == 1)
    }

    @Test func aDeclinedConflictIsListedUnderLeftAsItIs() throws {
        let h = try SetupPlannerTests.Home()
        try h.write("x", ".claude/skills/simflock/other.txt")
        try? FileManager.default.removeItem(at: h.url.appending(path: ".claude/skills/simflock/other.txt"))
        try FileManager.default.createDirectory(at: h.url.appending(path: ".claude/skills/simflock"), withIntermediateDirectories: true)
        let planner = try planner(h)
        let items = [SetupItemID(.skill, .claude), SetupItemID(.hooks, .codex)]
        let plan = try planner.plan(items, device: try planner.device(nil), replace: [])
        let lines = review(plan, h)
        #expect(lines.contains("   ! Left as it is: Claude Code skill, ~/.claude/skills/simflock (a folder)"))
        #expect(lines.contains("   ~/.codex/hooks.json   new"))
        let replaced = try planner.plan(items, device: try planner.device(nil), replace: [items[0]])
        #expect(review(replaced, h).contains("   ~/.claude/skills/simflock   replaces a folder (kept as .bak)"))
    }

    @Test func replacingAHookShowsMinusAndPlusLines() {
        #expect(SetupReview.display("remove from hooks.SessionEnd: {\"a\":1}", home: "/h") == ["- hooks.SessionEnd: {\"a\":1}"])
        #expect(SetupReview.display("add to hooks.SessionEnd: {\"b\":2}", home: "/h") == ["+ hooks.SessionEnd: {\"b\":2}"])
        #expect(SetupReview.display("replace A with B", home: "/h") == ["- A", "+ B"])
        #expect(SetupReview.display("set defaultDevice: \"x\"", home: "/h") == ["+ defaultDevice: \"x\""])
        #expect(SetupReview.display("link /h/a to /h/b", home: "/h") == ["+ link to ~/b"])
        #expect(SetupReview.display("something else", home: "/h") == ["something else"])
    }

    @Test func nothingToChangeSaysSoWithoutACount() throws {
        let h = try SetupPlannerTests.Home()
        let planner = try planner(h)
        _ = try SetupCommand.headless(.init(recommended: true), planner: planner)
        let device = try planner.device(nil)
        let plan = try planner.plan(planner.allItems, device: device, replace: [])
        #expect(review(plan, h) == ["", " Nothing to change: everything chosen is already set up.", ""])
        let empty = try planner.plan([], device: device, replace: [])
        #expect(review(empty, h, nothingChosen: true) == ["", " Nothing to change: nothing was chosen.", ""])
        #expect(SetupReview.changeCount(plan, home: home(h)) == 0)
    }

    @Test func theHeadingNamesStepThree() {
        let lines = SetupReview.heading(columns: 100)
        #expect(lines[0] == " simflock setup                                           step 3 of 3 · Review")
        #expect(lines[1] == String(repeating: "─", count: 78))
    }

    // MARK: Result

    func result(_ h: SetupPlannerTests.Home, plan: SetupPlan, dryRun: Bool = false, claudeSandbox: Bool? = false) throws -> [String] {
        let planner = try planner(h, claudeSandbox: claudeSandbox)
        let device = try planner.device(nil)
        let saved = try planner.savedDefaultDevice()
        var known = true
        if case let .text(text) = saved { known = planner.deviceType(named: text) != nil }
        return SetupResult(
            plan: plan, dryRun: dryRun, agents: planner.agents, states: try SetupCommand.states(planner: planner, device: device),
            saved: saved, savedIsKnown: known, device: device
        ).lines(home: home(h), width: 78)
    }

    @Test func theResultAfterWritingEverything() throws {
        let h = try SetupPlannerTests.Home()
        let planner = try planner(h)
        let plan = try SetupCommand.headless(.init(recommended: true), planner: planner)
        let lines = try result(h, plan: plan)
        #expect(lines == [
            "",
            " Done: 8 changes written.",
            "",
            "   ✓ Default device   iPhone 18 Pro",
            "   ✓ Claude Code      skill, hooks, sandbox rule",
            "   ✓ Codex            skill, hooks, sandbox rule",
            "",
            " Next",
            "   1. Start a new agent session; the skill, hooks and sandbox rule load at",
            "      session start.",
            "   2. In Codex, run /hooks and trust the simflock hook.",
            "   3. If you use Device Hub, turn off Settings › \"Stop simulators on quit\".",
            "",
            " Check any time: simflock doctor --human",
            " Per project (optional): simflock init",
            "",
        ])
    }

    @Test func aDryRunHeadsTheBlockAndCountsTheWritesAsDone() throws {
        let h = try SetupPlannerTests.Home()
        let planner = try planner(h)
        let plan = try SetupCommand.headless(.init(recommended: true, dryRun: true), planner: planner)
        let lines = try result(h, plan: plan, dryRun: true)
        #expect(lines[1] == " Dry run: nothing written.")
        #expect(lines.contains("   ✓ Codex            skill, hooks, sandbox rule"))
        #expect(!lines.contains { $0.contains("Done:") })
        #expect(h.read(".claude/settings.json") == nil)
    }

    @Test func anItemThatDiffersOrIsNotSetUpShowsTheCommandThatFixesIt() throws {
        let h = try SetupPlannerTests.Home()
        try FileManager.default.createDirectory(at: h.url.appending(path: ".claude/skills/simflock"), withIntermediateDirectories: true)
        let planner = try planner(h, claudeSandbox: true)
        let items = [SetupItemID(.hooks, .claude), SetupItemID(.skill, .claude)]
        let plan = try planner.plan(items, device: try planner.device(nil), replace: [])
        _ = try planner.apply(plan)
        let lines = try result(h, plan: plan, claudeSandbox: true)
        #expect(lines.contains("   ! Claude Code      hooks"))
        #expect(lines.contains("       skill differs (a folder): simflock setup --skill --harness claude --overwrite"))
        #expect(lines.contains("       sandbox rule not set up: simflock setup --sandbox --harness claude"))
        #expect(lines.contains("   ! Codex            nothing set up"))
        #expect(lines.contains("       hooks not set up: simflock setup --hooks --harness codex"))
        #expect(lines.contains("   – Default device   not saved (the newest iPhone is used)"))
    }

    @Test func aSandboxRuleThatIsNotNeededIsNotAProblem() throws {
        let h = try SetupPlannerTests.Home()
        let planner = try planner(h)
        let items = [SetupItemID(.hooks, .claude), SetupItemID(.skill, .claude)]
        let plan = try planner.apply(try planner.plan(items, device: try planner.device(nil), replace: []))
        let lines = try result(h, plan: plan)
        #expect(lines.contains("   ✓ Claude Code      skill, hooks    (sandbox rule not needed)"))
    }

    @Test func nothingChangedOmitsTheHeadlineAndTheCodexStepWhenCodexTrustsTheHook() throws {
        let h = try SetupPlannerTests.Home()
        let planner = try planner(h)
        _ = try SetupCommand.headless(.init(recommended: true), planner: planner)
        let plan = try planner.plan(planner.allItems, device: try planner.device(nil), replace: [])
        let lines = try result(h, plan: plan)
        #expect(lines[1] == "   ✓ Default device   iPhone 18 Pro")
        #expect(lines.contains("   1. If you use Device Hub, turn off Settings › \"Stop simulators on quit\"."))
        var trusted = plan
        trusted.entries[3].result = .written
        trusted.codexHookTrusted = true
        let steps = SetupResult(plan: trusted, dryRun: false, agents: [], states: [:], saved: .none, savedIsKnown: true, device: nil).nextSteps
        #expect(steps.count == 2)
        #expect(!steps.contains { $0.contains("/hooks") })
    }

    // MARK: Removal

    func remover(_ h: SetupPlannerTests.Home) -> SetupRemover {
        SetupRemover(
            files: AgentFiles(home: h.url), configFile: h.url.appending(path: ".config/simflock/config.json"),
            stateFolder: h.url.appending(path: "state"), sandboxPatterns: ["simflock *"]
        )
    }

    @Test func theRemovalReviewGroupsMinusLinesByFile() throws {
        let h = try SetupPlannerTests.Home()
        _ = try SetupCommand.headless(.init(recommended: true), planner: try planner(h))
        let plan = try remover(h).plan(try SetupCommand.removalItems(.init(remove: true)))
        #expect(SetupReview.lines(plan, home: home(h)) == [
            "",
            " 7 entries in 5 files. Each file changed is copied to <file>.bak first.",
            "",
            "   ~/.claude/skills/simflock",
            "     - link",
            "   ~/.claude/settings.json",
            "     - hooks.PreToolUse: {\"type\":\"command\",\"command\":\"simflock hook\"}",
            "     - hooks.SessionEnd: {\"type\":\"command\",\"command\":\"simflock hook\"}",
            "     - sandbox.excludedCommands: \"simflock *\"",
            "   ~/.agents/skills/simflock",
            "     - link",
            "   ~/.codex/hooks.json",
            "     - hooks.SessionEnd: {\"type\":\"command\",\"command\":\"simflock hook\"}",
            "   ~/.codex/rules/default.rules",
            "     - prefix_rule(pattern=[\"simflock\"], decision=\"allow\")",
            "",
        ])
        #expect(SetupReview.removalHeading(columns: 100)[0].hasPrefix(" simflock setup --remove"))
    }

    @Test func aFolderWhereTheLinkWasIsLeftAndNothingToRemoveSaysSo() throws {
        let h = try SetupPlannerTests.Home()
        try FileManager.default.createDirectory(at: h.url.appending(path: ".claude/skills/simflock"), withIntermediateDirectories: true)
        let plan = try remover(h).plan(try SetupCommand.removalItems(.init(skill: true, harnesses: [.claude], remove: true)))
        #expect(SetupReview.lines(plan, home: home(h)) == [
            "", " Nothing to remove: simflock set nothing up here.", "",
            "   ! Left as it is: Claude Code skill, ~/.claude/skills/simflock (a folder, not a link)", "",
        ])
    }

    @Test func theRemovalResultCountsWhatWasRemovedAndListsWhatIsKept() throws {
        let h = try SetupPlannerTests.Home()
        _ = try SetupCommand.headless(.init(recommended: true), planner: try planner(h))
        let remover = remover(h)
        let plan = try remover.plan(try SetupCommand.removalItems(.init(remove: true)))
        let done = try remover.apply(plan)
        let lines = SetupRemovalResult.lines(done, dryRun: false, home: home(h), width: 78)
        #expect(lines == [
            "", " Removed: 7 entries in 5 files.", "", " Next",
            "   1. Restart running agent sessions: they keep the hooks and rules they",
            "      started with.",
            "", " Kept (simflock never removes these; delete them by hand if you want)",
            "   ~/.config/simflock/config.json (config file)", "   ~/state (state folder)", "",
        ])
        let dry = SetupRemovalResult.lines(plan, dryRun: true, home: home(h), width: 78)
        #expect(dry[1] == " Dry run: nothing removed.")
        #expect(!dry.contains(" Next"))
        let none = SetupRemovalResult.lines(try remover.plan([]), dryRun: false, home: home(h), width: 78)
        #expect(!none.contains(" Nothing removed."), "the review has said there is nothing to remove")
        #expect(none.first == "")
        #expect(none[1].hasPrefix(" Kept"))
    }
}
