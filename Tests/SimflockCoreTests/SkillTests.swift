import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// The installed skill, `skills/simflock/SKILL.md`: its body is
/// `SkillText.body`, so the loop and the catalog have one source.
@Suite struct SkillTests {
    static let skill = Fixture.folder.deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "skills/simflock/SKILL.md")

    static func lines(_ text: String) -> [Substring] {
        text.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
    }

    /// The front matter and the body after it.
    static func parts() throws -> (front: String, body: String) {
        let text = try String(contentsOf: skill, encoding: .utf8)
        let parts = text.components(separatedBy: "---\n")
        try #require(parts.count == 3 && parts[0].isEmpty)
        return (parts[1], parts[2])
    }

    /// To write the file again after changing `SkillText` or a set's `when` line:
    /// `SIMFLOCK_RECORD_SKILL=1 swift test --filter skillFileHoldsTheSkillText`.
    @Test func skillFileHoldsTheSkillText() throws {
        let (front, body) = try Self.parts()
        if ProcessInfo.processInfo.environment["SIMFLOCK_RECORD_SKILL"] == "1" {
            try ("---\n" + front + "---\n\n" + SkillText.body).write(to: Self.skill, atomically: true, encoding: .utf8)
            return
        }
        #expect(body == "\n" + SkillText.body, "SKILL.md is out of date: SIMFLOCK_RECORD_SKILL=1 swift test --filter skillFileHoldsTheSkillText")
    }

    @Test func frontMatterNamesTheTriggers() throws {
        let front = try Self.parts().front
        #expect(front.contains("name: simflock\n"))
        let description = try #require(front.split(separator: "\n").first { $0.hasPrefix("description: ") })
        for trigger in ["simulator", "UI tests", "`xcodebuild test`", "`simctl`", "the Xcode MCP", "screenshots", "RocketSim"] {
            #expect(description.contains(trigger), "missing trigger: \(trigger)")
        }
    }

    @Test func bodyIsMarkdownUnderThirtyLines() {
        let text = SkillText.body
        #expect(text.hasPrefix("# simflock\n"))
        #expect(text.hasSuffix("\n"))
        #expect(Self.lines(text).count <= SkillText.maxLines)
    }

    @Test func namesEverySetWithItsWhenLine() {
        for set in ServiceSet.allCases {
            #expect(SkillText.body.contains("- `\(set.rawValue)`: \(set.when)."))
        }
    }

    /// `--agent` and the hook's rewrite are the hook's business, not the skill's. Nor does the
    /// skill name the version: the file would change
    /// on every release. `uninstall` is the owner's, never an agent's step.
    @Test func neverNamesDoctorAgentFlagHookOrVersion() throws {
        let text = SkillText.body
        #expect(!text.contains("doctor"))
        #expect(!text.contains("uninstall"))
        #expect(!text.contains("--agent"))
        #expect(!text.lowercased().contains("hook"))
        #expect(!text.contains(SimflockVersion.current))
        #expect(!(try Self.parts().front).contains("--agent"))
    }

    @Test func taskLoopCarriesTheRulesAgentsMissedInTheSpike() {
        let text = SkillText.body
        #expect(text.contains("its own `--name`"))
        #expect(text.contains("`simflock status` before reporting"))
        // Codex 0.171 and 0.177 offer no `close_agent`, and an interrupt leaves the command
        // running (E3, M3.5 1b).
        #expect(text.contains("`interrupt_agent` does not stop a subagent's running command"))
        #expect(text.contains("`wait_agent`") && !text.contains("close_agent"))
        #expect(text.contains("not chained with `&&`, `;` or `|`"))
        #expect(text.contains("-parallel-testing-enabled NO"))
        #expect(text.contains("ARCHS=arm64 ONLY_ACTIVE_ARCH=NO"))
        #expect(text.contains("`simflock setup --sandbox`"))
        #expect(text.contains("`XcodeSwitchRunDestination` to the claim's `name`"))
        #expect(text.contains("add `--device '<model>' --runtime <version>`"))
        #expect(text.contains("add `--app <bundle-id>`"))
        #expect(text.contains("A UDID your parent handed you is its claim"))
        // A refused claim must not send agents to a stock simulator.
        #expect(text.contains("A simflock error never means use a simulator outside the pool"))
        #expect(text.contains("`retry` up to 3 times, then stop and tell the owner"))
        #expect(text.contains("`overBudget: true` is for the owner"))
        #expect(text.contains("only for these, use a stock simulator outside the pool"))
        for action in ErrorAction.allCases where action != .reportBug {
            #expect(text.contains("`\(action.rawValue)`"))
        }
    }

    @Test func accountLineSaysWhatADedicatedClaimMeans() throws {
        let line = try #require(Self.lines(SkillText.body).first { $0.hasPrefix("- `account`:") })
        for phrase in ["one simulator per project", "a second claim waits", "`release` it", "`project`", "`name` in `.simflock.json`",
                       "`needsSignIn: true`", "`false` only means not newly created", "`--erase`, `--device` and `--runtime` are refused"] {
            #expect(line.contains(phrase), "missing: \(phrase)")
        }
        #expect(!Self.lines(SkillText.body).contains { !$0.hasPrefix("- `account`:") && $0.contains("needsSignIn") })
    }
}
