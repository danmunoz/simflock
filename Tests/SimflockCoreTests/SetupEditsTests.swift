import Foundation
import SimflockCore
import Testing

/// The settings merge: entries added, every other key and its order unchanged; an
/// existing entry unchanged; a different one a conflict unless replaced.
@Suite struct SetupEditsTests {
    static let settings = #"""
        {
          "model": "opus",
          "hooks": {
            "PreToolUse": [
              {"matcher": "Edit", "hooks": [{"type": "command", "command": "lint"}]}
            ],
            "Stop": [{"hooks": [{"type": "command", "command": "notify"}]}]
          },
          "theme": "dark"
        }
        """#

    @Test func theEntriesAreTheBlocksSetupTextsPrints() throws {
        let claude = try OrderedJSON.parse(SetupTexts.claudeHooks)
        let codex = try OrderedJSON.parse(SetupTexts.codexHooks)
        #expect(try SetupEdits.addHooks(.object([]), SetupEdits.claudeEvents, replace: false).content == claude)
        #expect(try SetupEdits.addHooks(.object([]), SetupEdits.codexEvents, replace: false).content == codex)
    }

    @Test func hooksAreAddedAndEveryOtherKeyAndItsOrderIsKept() throws {
        let before = try OrderedJSON.parse(Self.settings)
        #expect(try SetupEdits.hookState(before, SetupEdits.claudeEvents) == .notSetUp)
        let edited = try SetupEdits.addHooks(before, SetupEdits.claudeEvents, replace: false)
        guard case let .object(pairs) = edited.content, case let .object(hooks)? = edited.content["hooks"] else {
            Issue.record("not objects"); return
        }
        #expect(pairs.map(\.0) == ["model", "hooks", "theme"])
        #expect(hooks.map(\.0) == ["PreToolUse", "Stop", "SessionEnd"])
        let pre = try #require(edited.content["hooks"]?["PreToolUse"]?.arrayValue)
        #expect(pre.count == 2)
        #expect(pre[0] == before["hooks"]?["PreToolUse"]?.arrayValue?[0])
        #expect(edited.content["hooks"]?["Stop"] == before["hooks"]?["Stop"])
        #expect(edited.lines.count == 2)
        #expect(try SetupEdits.hookState(edited.content, SetupEdits.claudeEvents) == .setUp)
    }

    @Test func anExistingEntryIsLeftAsItIs() throws {
        let set = try SetupEdits.addHooks(try OrderedJSON.parse(Self.settings), SetupEdits.claudeEvents, replace: false).content
        let again = try SetupEdits.addHooks(set, SetupEdits.claudeEvents, replace: true)
        #expect(again.content == set)
        #expect(again.lines.isEmpty)
    }

    @Test func theBinarysAbsolutePathCountsAsSetUp() throws {
        let value = try OrderedJSON.parse(#"{"hooks":{"SessionEnd":[{"hooks":[{"type":"command","command":"/opt/homebrew/bin/simflock hook"}]}]}}"#)
        #expect(try SetupEdits.hookState(value, SetupEdits.codexEvents) == .setUp)
    }

    @Test func aDifferentEntryIsAConflictUntilReplaced() throws {
        let value = try OrderedJSON.parse(
            #"{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"simflock hook --x"},{"type":"command","command":"other"}]}]}}"#
        )
        guard case let .different(what) = try SetupEdits.hookState(value, SetupEdits.claudeEvents) else {
            Issue.record("not different"); return
        }
        #expect(what.contains("simflock hook --x"))

        let kept = try SetupEdits.addHooks(value, SetupEdits.claudeEvents, replace: false)
        #expect(kept.content["hooks"]?["PreToolUse"] == value["hooks"]?["PreToolUse"], "the different event is left alone")
        #expect(kept.content["hooks"]?["SessionEnd"] != nil, "the missing event is still added")

        let replaced = try SetupEdits.addHooks(value, SetupEdits.claudeEvents, replace: true)
        let pre = try #require(replaced.content["hooks"]?["PreToolUse"]?.arrayValue)
        #expect(pre.count == 2)
        #expect(pre[0]["hooks"] == [.object([("type", "command"), ("command", "other")])], "the other command in the group stays")
        #expect(try SetupEdits.hookState(replaced.content, SetupEdits.claudeEvents) == .setUp)
        #expect(replaced.lines.contains { $0.hasPrefix("remove from hooks.PreToolUse") })
    }

    @Test func aGroupLeftEmptyByAReplaceIsDropped() throws {
        let value = try OrderedJSON.parse(#"{"hooks":{"SessionEnd":[{"matcher":"clear","hooks":[{"type":"command","command":"simflock hook"}]}]}}"#)
        #expect(try SetupEdits.hookState(value, SetupEdits.codexEvents) != .setUp, "a SessionEnd entry with a matcher differs")
        let replaced = try SetupEdits.addHooks(value, SetupEdits.codexEvents, replace: true)
        #expect(replaced.content == (try OrderedJSON.parse(SetupTexts.codexHooks)), "\(replaced.content.compact)")
    }

    @Test func anEmptyHooksListIsReadAsNoHooks() throws {
        let value = try OrderedJSON.parse(#"{"hooks": []}"#)
        #expect(try SetupEdits.hookState(value, SetupEdits.codexEvents) == .notSetUp)
        #expect(try SetupEdits.addHooks(value, SetupEdits.codexEvents, replace: false).content
            == (try OrderedJSON.parse(SetupTexts.codexHooks)))
    }

    @Test(arguments: [#"[]"#, #"{"hooks": [1]}"#, #"{"hooks": {"SessionEnd": {}}}"#, #"{"hooks": {"SessionEnd": [1]}}"#])
    func aShapeItCannotEditIsMalformed(_ text: String) throws {
        let value = try OrderedJSON.parse(text)
        #expect(throws: SetupEdits.Malformed.self) { try SetupEdits.addHooks(value, SetupEdits.codexEvents, replace: false) }
    }

    @Test func sandboxPatternsAreAppendedOnce() throws {
        let value = try OrderedJSON.parse(#"{"sandbox":{"enabled":true,"excludedCommands":["git *"]}}"#)
        let patterns = SetupTexts.claudeSandboxPatterns(wrappers: [["rtk", "proxy"]])
        #expect(try SetupEdits.sandboxState(value, patterns: patterns) == .notSetUp)
        let edited = try SetupEdits.addSandboxPatterns(value, patterns: patterns)
        #expect(edited.content == (try OrderedJSON.parse(
            #"{"sandbox":{"enabled":true,"excludedCommands":["git *","simflock *","rtk proxy simflock *"]}}"#
        )))
        #expect(try SetupEdits.sandboxState(edited.content, patterns: patterns) == .setUp)
        #expect(try SetupEdits.addSandboxPatterns(edited.content, patterns: patterns).lines.isEmpty)
        #expect(throws: SetupEdits.Malformed.self) {
            try SetupEdits.addSandboxPatterns(try OrderedJSON.parse(#"{"sandbox":{"excludedCommands":"x"}}"#), patterns: patterns)
        }
    }

    @Test func theCodexRuleIsAppendedOrAConflictUntilReplaced() {
        let rule = SetupTexts.codexSandboxRule
        #expect(SetupEdits.ruleState("") == .notSetUp)
        #expect(SetupEdits.addRule("", replace: false).text == rule + "\n")
        #expect(SetupEdits.addRule("prefix_rule(pattern=[\"git\"], decision=\"allow\")", replace: false).text
            == "prefix_rule(pattern=[\"git\"], decision=\"allow\")\n\(rule)\n")
        #expect(SetupEdits.ruleState("x\n  \(rule)\n") == .setUp)

        let forbidden = #"prefix_rule(pattern = ["simflock"], decision = "forbidden")"#
        #expect(SetupEdits.ruleState("a\n\(forbidden)\nb\n") == .different(forbidden))
        #expect(SetupEdits.addRule("a\n\(forbidden)\nb\n", replace: false).text == "a\n\(forbidden)\nb\n")
        #expect(SetupEdits.addRule("a\n\(forbidden)\nb\n", replace: true).text == "a\n\(rule)\nb\n")
    }

    @Test func theConfigFileGetsDefaultDeviceAndKeepsItsOtherKeys() throws {
        let value = try OrderedJSON.parse(#"{"maxSimulators": 4}"#)
        let wanted: (String) -> Bool = { $0 == "iPhone 18 Pro" }
        #expect(try SetupEdits.configState(value, isWanted: wanted) == .notSetUp)
        let edited = SetupEdits.setDefaultDevice(value, to: "iPhone 18 Pro")
        #expect(edited.content == .object([("maxSimulators", 4), ("defaultDevice", "iPhone 18 Pro")]))
        #expect(try SetupEdits.configState(edited.content, isWanted: wanted) == .setUp)
        #expect(try SetupEdits.configState(.object([("defaultDevice", "iPhone 17")]), isWanted: wanted)
            == .different(#"defaultDevice is "iPhone 17""#))
    }
}
