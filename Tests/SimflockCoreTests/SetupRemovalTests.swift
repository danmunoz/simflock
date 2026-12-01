import Foundation
import SimflockCore
import Testing

/// `setup --remove`: only what setup wrote goes; every other entry, key and the file's order stay.
@Suite struct SetupRemovalTests {
    static let settings = #"""
        {
          "model": "opus",
          "hooks": {
            "PreToolUse": [
              {"matcher": "Edit", "hooks": [{"type": "command", "command": "lint"}]},
              {"matcher": "Bash", "hooks": [{"type": "command", "command": "simflock hook"}, {"type": "command", "command": "audit"}]},
              {"matcher": "Bash", "hooks": [{"type": "command", "command": "/opt/bin/simflock hook"}]}
            ],
            "Stop": [{"hooks": [{"type": "command", "command": "notify"}]}],
            "SessionEnd": [{"hooks": [{"type": "command", "command": "simflock hook"}]}]
          },
          "sandbox": {"enabled": true, "excludedCommands": ["git *", "simflock *", "rtk proxy simflock *"]},
          "theme": "dark"
        }
        """#

    func remover(_ home: SetupPlannerTests.Home) -> SetupRemover {
        SetupRemover(
            files: AgentFiles(home: home.url), configFile: home.url.appending(path: ".config/simflock/config.json"),
            stateFolder: home.url.appending(path: "state"), sandboxPatterns: ["simflock *", "rtk proxy simflock *"]
        )
    }

    @Test func hooksGoAndOtherHooksKeysAndOrderStay() throws {
        let before = try OrderedJSON.parse(Self.settings)
        let edited = try SetupEdits.removeHooks(before, SetupEdits.claudeEvents)
        let hooks = try #require(edited.content["hooks"])
        guard case let .object(pairs) = edited.content, case let .object(events) = hooks else {
            Issue.record("not objects"); return
        }
        #expect(pairs.map(\.0) == ["model", "hooks", "sandbox", "theme"])
        #expect(events.map(\.0) == ["PreToolUse", "Stop"])
        let pre = try #require(hooks["PreToolUse"]?.arrayValue)
        #expect(pre.count == 2)
        #expect(pre[0] == before["hooks"]?["PreToolUse"]?.arrayValue?[0])
        #expect(pre[1]["hooks"]?.arrayValue?.count == 1)
        #expect(pre[1]["hooks"]?.arrayValue?[0]["command"]?.stringValue == "audit")
        #expect(hooks["Stop"] == before["hooks"]?["Stop"])
        #expect(edited.lines.count == 3)
        #expect(try SetupEdits.hookState(edited.content, SetupEdits.claudeEvents) == .notSetUp)
    }

    @Test func aGroupAndAnEventAndTheHooksObjectLeftEmptyAreDropped() throws {
        let added = try SetupEdits.addHooks(.object([("model", "opus")]), SetupEdits.claudeEvents, replace: false).content
        let edited = try SetupEdits.removeHooks(added, SetupEdits.claudeEvents)
        #expect(edited.content == .object([("model", "opus")]))
    }

    @Test func removingTwiceChangesNothing() throws {
        let once = try SetupEdits.removeHooks(try OrderedJSON.parse(Self.settings), SetupEdits.claudeEvents).content
        let twice = try SetupEdits.removeHooks(once, SetupEdits.claudeEvents)
        #expect(twice.content == once)
        #expect(twice.lines.isEmpty)
        let patterns = ["simflock *", "rtk proxy simflock *"]
        let sandboxed = try SetupEdits.removeSandboxPatterns(once, patterns: patterns).content
        let again = try SetupEdits.removeSandboxPatterns(sandboxed, patterns: patterns)
        #expect(again.content == sandboxed)
        #expect(again.lines.isEmpty)
    }

    @Test func sandboxPatternsGoAndOthersStay() throws {
        let before = try OrderedJSON.parse(Self.settings)
        let edited = try SetupEdits.removeSandboxPatterns(before, patterns: ["simflock *", "rtk proxy simflock *"])
        #expect(edited.content["sandbox"]?["excludedCommands"] == ["git *"])
        #expect(edited.content["sandbox"]?["enabled"] == .bool(true))
        #expect(edited.lines.count == 2)
    }

    @Test func anEmptiedSandboxListAndObjectAreDropped() throws {
        let added = try SetupEdits.addSandboxPatterns(.object([("model", "opus")]), patterns: ["simflock *"]).content
        let edited = try SetupEdits.removeSandboxPatterns(added, patterns: ["simflock *"])
        #expect(edited.content == .object([("model", "opus")]))
        let kept = try SetupEdits.removeSandboxPatterns(
            try OrderedJSON.parse(#"{"sandbox":{"enabled":true,"excludedCommands":["simflock *"]}}"#), patterns: ["simflock *"]
        )
        #expect(kept.content == (try OrderedJSON.parse(#"{"sandbox":{"enabled":true}}"#)))
    }

    @Test func aMalformedFileIsRefused() {
        #expect(throws: SetupEdits.Malformed.self) {
            try SetupEdits.removeHooks(.array([]), SetupEdits.claudeEvents)
        }
        #expect(throws: SetupEdits.Malformed.self) {
            try SetupEdits.removeSandboxPatterns(.object([("sandbox", "yes")]), patterns: ["simflock *"])
        }
    }

    @Test func theRuleLineGoesAndOtherLinesStay() {
        let other = #"prefix_rule(pattern=["git"], decision="allow")"#
        let text = "# mine\n\(other)\n\(SetupTexts.codexSandboxRule)\n"
        let edited = SetupEdits.removeRule(text)
        #expect(edited.text == "# mine\n\(other)\n")
        #expect(edited.lines == ["remove \(SetupTexts.codexSandboxRule)"])
        #expect(SetupEdits.removeRule(edited.text).lines.isEmpty)
        #expect(SetupEdits.removeRule(edited.text).text == edited.text)
    }

    @Test func removalReversesASetupAndASecondRunChangesNothing() throws {
        let home = try SetupPlannerTests.Home()
        let original = "{\n    \"model\": \"opus\"\n}\n"
        let rules = "# mine\nprefix_rule(pattern=[\"git\"], decision=\"allow\")\n"
        try home.write(original, ".claude/settings.json")
        try home.write(rules, ".codex/rules/default.rules")
        _ = try SetupCommand.headless(.init(recommended: true), planner: try home.planner())
        #expect(home.read(".claude/settings.json") != original)

        let remover = remover(home)
        let request = SetupCommand.Request(remove: true)
        let first = try SetupCommand.remove(request, remover: remover)
        #expect(first.entries.filter { $0.result == .removed }.count == 6)
        #expect(home.read(".claude/settings.json") == original)
        #expect(home.read(".codex/rules/default.rules") == rules)
        #expect(home.read(".codex/hooks.json")?.contains("simflock") == false)
        for harness in Harness.allCases {
            #expect(SetupFiles.entry(at: AgentFiles(home: home.url).skillLink(harness)) == .none)
        }
        #expect(home.read(".config/simflock/config.json") != nil)
        #expect(first.kept.count == 2)

        let second = try SetupCommand.remove(request, remover: remover)
        #expect(second.entries.allSatisfy { $0.result == .unchanged })
        #expect(second.next.isEmpty)
        #expect(home.read(".claude/settings.json") == original)
    }

    @Test func dryRunWritesNothing() throws {
        let home = try SetupPlannerTests.Home()
        _ = try SetupCommand.headless(.init(recommended: true), planner: try home.planner())
        let before = home.read(".claude/settings.json")
        let plan = try SetupCommand.remove(.init(dryRun: true, remove: true), remover: remover(home))
        #expect(plan.entries.contains { $0.result == .wouldRemove })
        #expect(home.read(".claude/settings.json") == before)
        #expect(SetupFiles.entry(at: AgentFiles(home: home.url).skillLink(.claude)) != .none)
    }

    @Test func aRealFolderAtTheSkillPathIsLeftAndASymbolicLinkGoes() throws {
        let home = try SetupPlannerTests.Home()
        let files = AgentFiles(home: home.url)
        let folder = files.skillLink(.claude)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let link = files.skillLink(.codex)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link.path(percentEncoded: false), withDestinationPath: home.skill.path(percentEncoded: false))

        let plan = try SetupCommand.remove(.init(skill: true, remove: true), remover: remover(home))
        #expect(plan.entries.first { $0.item == SetupItemID(.skill, .claude) }?.result == .left)
        #expect(plan.entries.first { $0.item == SetupItemID(.skill, .claude) }?.found == "a folder, not a link")
        #expect(plan.entries.first { $0.item == SetupItemID(.skill, .codex) }?.result == .removed)
        #expect(SetupFiles.entry(at: folder) == .folder)
        #expect(SetupFiles.entry(at: link) == .none)
        #expect(FileManager.default.fileExists(atPath: home.skill.appending(path: "SKILL.md").path(percentEncoded: false)))
    }

    @Test func itemFlagsAndHarnessNarrowTheRemoval() throws {
        let home = try SetupPlannerTests.Home()
        _ = try SetupCommand.headless(.init(recommended: true), planner: try home.planner())
        let plan = try SetupCommand.remove(.init(hooks: true, harnesses: [.claude], remove: true), remover: remover(home))
        #expect(plan.entries.map(\.item) == [SetupItemID(.hooks, .claude)])
        #expect(home.read(".claude/settings.json")?.contains("simflock hook") == false)
        #expect(home.read(".claude/settings.json")?.contains("simflock *") == true)
        #expect(home.read(".codex/hooks.json")?.contains("simflock hook") == true)
    }

    @Test func overwriteAndDefaultDeviceAreUsageErrors() throws {
        let home = try SetupPlannerTests.Home()
        #expect(throws: SimflockError.self) { try SetupCommand.remove(.init(overwrite: true, remove: true), remover: remover(home)) }
        #expect(throws: SimflockError.self) { try SetupCommand.remove(.init(defaultDevice: "x", remove: true), remover: remover(home)) }
    }

    @Test func aMalformedSettingsFileChangesNothing() throws {
        let home = try SetupPlannerTests.Home()
        try home.write("{not json", ".claude/settings.json")
        _ = try SetupCommand.headless(.init(hooks: true, harnesses: [.codex]), planner: try home.planner())
        do {
            _ = try SetupCommand.remove(.init(remove: true), remover: remover(home))
            Issue.record("expected an error")
        } catch {
            #expect(error.id == .setup)
        }
        #expect(home.read(".claude/settings.json") == "{not json")
    }
}
