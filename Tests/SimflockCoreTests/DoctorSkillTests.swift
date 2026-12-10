import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 1: an agent's skill link whose destination is gone, and the links `doctor --fix` leaves alone.
@Suite struct DoctorSkillTests {
    /// A bench with `SIMFLOCK_SKILL` at a folder holding a `SKILL.md`, and both agents present.
    static func bench() -> ClaimBench {
        var bench = ClaimBench()
        bench.scratch.write("skill/SKILL.md", "---\nname: simflock\n---\n")
        bench.variables[SkillFolder.overrideVariable] = bench.scratch.path("skill")
        bench.scratch.folder(".claude/skills")
        bench.scratch.folder(".codex")
        bench.scratch.folder(".agents/skills")
        return bench
    }

    static func entry(_ bench: ClaimBench, _ relative: String) -> SetupFiles.Entry {
        SetupFiles.entry(at: bench.scratch.url(relative))
    }

    /// Where the link at `relative` points, as `realpath` resolves it (the planner standardizes
    /// the skill folder's path, which drops `/private`).
    static func resolvedDestination(_ bench: ClaimBench, _ relative: String) -> String? {
        guard case let .link(destination) = entry(bench, relative), let resolved = realpath(destination, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    @Test func aLinkToAGoneDestinationIsBrokenAndASkillLinkProblem() throws {
        let bench = Self.bench()
        bench.scratch.link(".claude/skills/simflock", to: bench.scratch.path("gone/simflock"))
        let report = try Doc.run(bench)
        let row = try #require(Doc.row(report, .skill, .claude))
        #expect(row.state == "broken" && row.command == "simflock doctor --fix")
        let problem = try #require(report.problems.first { $0.check == "skill_link" })
        #expect(problem.fix == "simflock doctor --fix" && problem.message.contains(bench.scratch.path("gone/simflock")))
        #expect(!report.isOK)
        #expect(report.fixed == nil)
        #expect(Self.entry(bench, ".claude/skills/simflock") == .link(bench.scratch.path("gone/simflock")))
        let items = try #require((try Doc.object(report)["setup"] as? [String: Any])?["items"] as? [[String: Any]])
        #expect(items.contains { $0["item"] as? String == "skill" && $0["harness"] as? String == "claude" && $0["state"] as? String == "broken" })
    }

    @Test func fixRelinksItToTheSkillFolder() throws {
        let bench = Self.bench()
        bench.scratch.link(".claude/skills/simflock", to: bench.scratch.path("gone/simflock"))
        let report = try Doc.run(bench, DoctorCommand.Request(fix: true))
        #expect(Self.resolvedDestination(bench, ".claude/skills/simflock") == bench.scratch.path("skill"))
        #expect(report.fixed?.count == 1 && report.fixed?.first?.fix == "relink" && report.fixed?.first?.result == "relinked")
        #expect(report.fixed?.first?.subject == bench.scratch.path(".claude/skills/simflock"))
        #expect(Doc.row(report, .skill, .claude)?.state == "set_up")
        #expect(report.problems.filter { $0.check == "skill_link" }.isEmpty)
        // The next run has nothing to repair.
        let again = try Doc.run(bench, DoctorCommand.Request(fix: true))
        #expect(again.fixed == [])
    }

    @Test func fixCannotRelinkWithoutASkillMarkdownAndSaysSo() throws {
        let bench = Self.bench()
        try FileManager.default.removeItem(atPath: bench.scratch.path("skill/SKILL.md"))
        bench.scratch.link(".claude/skills/simflock", to: bench.scratch.path("gone/simflock"))
        let report = try Doc.run(bench, DoctorCommand.Request(fix: true))
        #expect(report.fixed == [])
        let problem = try #require(report.problems.first { $0.check == "skill_link" })
        #expect(problem.fix == nil && problem.message.contains("has no SKILL.md"))
        #expect(Self.entry(bench, ".claude/skills/simflock") == .link(bench.scratch.path("gone/simflock")))
        #expect(Doc.row(report, .skill, .claude)?.state == "broken")
    }

    @Test func aMissingLinkStaysNotSetUpAndFixDoesNotCreateIt() throws {
        let bench = Self.bench()
        let plain = try Doc.run(bench)
        #expect(Doc.row(plain, .skill, .claude)?.state == "not_set_up")
        #expect(Doc.row(plain, .skill, .claude)?.command == "simflock setup --skill --harness claude")
        #expect(plain.problems.filter { $0.check == "skill_link" }.isEmpty)
        let fixed = try Doc.run(bench, DoctorCommand.Request(fix: true))
        #expect(fixed.fixed == [])
        #expect(Doc.row(fixed, .skill, .claude)?.state == "not_set_up")
        #expect(Self.entry(bench, ".claude/skills/simflock") == .none)
        #expect(Self.entry(bench, ".agents/skills/simflock") == .none)
    }

    @Test func aLinkToAnotherExistingFolderStaysDifferentAndIsNotTouched() throws {
        let bench = Self.bench()
        bench.scratch.folder("elsewhere")
        bench.scratch.link(".agents/skills/simflock", to: bench.scratch.path("elsewhere"))
        for request in [DoctorCommand.Request(), DoctorCommand.Request(fix: true)] {
            let report = try Doc.run(bench, request)
            let row = try #require(Doc.row(report, .skill, .codex))
            #expect(row.state == "different" && row.command == "simflock setup --skill --harness codex --overwrite")
            #expect(report.problems.filter { $0.check == "skill_link" }.isEmpty)
            #expect(Self.entry(bench, ".agents/skills/simflock") == .link(bench.scratch.path("elsewhere")))
        }
    }

    @Test func aRelativeLinkWhoseDestinationExistsIsNotBroken() throws {
        let bench = Self.bench()
        bench.scratch.folder("mine")
        bench.scratch.link(".claude/skills/simflock", to: "../../mine")
        let report = try Doc.run(bench, DoctorCommand.Request(fix: true))
        #expect(Doc.row(report, .skill, .claude)?.state == "different")
        #expect(report.fixed == [])
        #expect(Self.entry(bench, ".claude/skills/simflock") == .link("../../mine"))
    }
}
