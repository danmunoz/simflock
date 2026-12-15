import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// The PreToolUse rewrite's command grammar: what each rule rewrites and what it leaves alone.
@Suite struct HookRewriteTests {
    static let agent = try! AgentArgument(session: "s1", agent: "a1")
    static let flag = " --agent s1/a1"

    typealias Case = RewriteTable.Case
    static let rewritten = RewriteTable.rewritten
    static let leftAlone = RewriteTable.leftAlone

    @Test(arguments: rewritten)
    func rewrites(_ test: Case) {
        #expect(AgentRewrite.rewrite(test.command, agent: Self.agent) == test.expected)
    }

    @Test(arguments: leftAlone)
    func leavesAlone(_ test: Case) {
        #expect(AgentRewrite.rewrite(test.command, agent: Self.agent) == nil)
    }

    @Test(arguments: RewriteTable.replaced)
    func replacesAnAgentOfAnotherSession(_ test: Case) throws {
        let result = AgentRewrite.rewrite(test.command, agent: Self.agent)
        #expect(result == test.expected)
        // Once replaced, it is this session's: nothing more to change.
        #expect(AgentRewrite.rewrite(try #require(result), agent: Self.agent) == nil)
    }

    @Test(arguments: rewritten)
    func onlyInserts(_ test: Case) throws {
        let result = try #require(AgentRewrite.rewrite(test.command, agent: Self.agent))
        #expect(result.replacingOccurrences(of: Self.flag, with: "") == test.command)
        let firstFlag = try #require(result.range(of: Self.flag))
        #expect(test.command.hasPrefix(result[..<firstFlag.lowerBound]))
    }

    @Test(arguments: rewritten)
    func rewrittenLineKeepsItsCommands(_ test: Case) throws {
        let before = try #require(ShellLine(test.command)).commands.map { $0.words.map(\.value) }
        let rewritten = try #require(AgentRewrite.rewrite(test.command, agent: Self.agent))
        let after = try #require(ShellLine(rewritten)).commands.map { $0.words.map(\.value) }
        #expect(before.count == after.count)
        for (old, new) in zip(before, after) {
            #expect(new == old || new == old + ["--agent", "s1/a1"])
        }
        #expect(AgentRewrite.rewrite(rewritten, agent: Self.agent) == nil)
    }

    @Test func aWordsValueIsItsShellValue() throws {
        let line = try #require(ShellLine(#"FOO='a b' x"y z"\ w 2>&1 > out"#))
        #expect(line.commands.map { $0.words.map(\.value) } == [["FOO=a b", "xy z w"]])
        #expect(line.commands[0].words[0].isAssignment)
        #expect(!line.commands[0].words[1].isAssignment)
        #expect(!(try #require(ShellLine("'A'=1 x"))).commands[0].words[0].isAssignment)
        #expect(!(try #require(ShellLine("1A=1 x"))).commands[0].words[0].isAssignment)
    }

    @Test func aLineOverTheLimitIsLeftAlone() {
        let long = "simflock claim base --name " + String(repeating: "x", count: ShellLine.maxBytes)
        #expect(AgentRewrite.rewrite(long, agent: Self.agent) == nil)
        let fits = "simflock claim base --name " + String(repeating: "x", count: ShellLine.maxBytes - 40)
        #expect(AgentRewrite.rewrite(fits, agent: Self.agent) == fits + Self.flag)
    }

    @Test func nonASCIITextIsKept() {
        #expect(AgentRewrite.rewrite("simflock claim base --name 'prüfung ✓'", agent: Self.agent)
            == "simflock claim base --name 'prüfung ✓'\(Self.flag)")
    }

    @Test func aSessionThatLooksLikeAFlagIsNeverAppended() throws {
        let agent = try AgentArgument(session: "-x", agent: "main")
        #expect(AgentRewrite.rewrite("simflock claim base", agent: agent) == nil)
    }
}
