import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 1: `uninstall`'s files: the skill links that are simflock's and the ones it keeps, the
/// agent settings entries, the config file and its folder, the state folder, and the manifests
/// and project settings it lists in the recorded checkouts.
@Suite struct UninstallFilesTests {
    // MARK: Skill links

    @Test func theLinksToTheSkillFolderGoAndEverythingElseThereIsKeptAndListed() throws {
        let bench = Un.bench()
        Un.setUp(bench)
        let report = try Un.run(bench)
        #expect(Un.item(report, "skill", .claude)?.result == "removed")
        #expect(Un.item(report, "skill", .codex)?.result == "removed")
        #expect(!Un.exists(bench, ".claude/skills/simflock") && !Un.exists(bench, ".agents/skills/simflock"))
        #expect(Un.exists(bench, "skill-source/simflock/SKILL.md"))
    }

    @Test func aFolderAFileOrALinkElsewhereAtTheSkillPathIsKept() throws {
        let bench = Un.bench()
        bench.scratch.write(".claude/skills/simflock/SKILL.md", "mine\n")
        bench.scratch.folder(".agents/skills")
        bench.scratch.folder("my-skill")
        bench.scratch.link(".agents/skills/simflock", to: bench.scratch.path("my-skill"))
        let report = try Un.run(bench)
        #expect(Un.item(report, "skill", .claude)?.result == "left")
        #expect(Un.item(report, "skill", .claude)?.found == "a folder, not a link")
        #expect(Un.item(report, "skill", .codex)?.result == "left")
        #expect(Un.item(report, "skill", .codex)?.found?.contains("not simflock's skill folder") == true)
        #expect(Un.exists(bench, ".claude/skills/simflock/SKILL.md") && Un.exists(bench, ".agents/skills/simflock"))
        #expect(report.result == .done)
    }

    @Test func aDanglingLinkGoesOnlyWhenItNamedASimflockSkillFolder() throws {
        let bench = Un.bench()
        bench.scratch.folder(".claude/skills")
        bench.scratch.folder(".agents/skills")
        // What `brew uninstall` leaves: the `opt` path is gone. Under the scratch folder, so a
        // Homebrew install of simflock on this Mac does not make the link resolve.
        bench.scratch.link(
            ".claude/skills/simflock", to: bench.scratch.path("homebrew/opt/simflock/share/simflock/skills/simflock")
        )
        bench.scratch.link(".agents/skills/simflock", to: bench.scratch.path("gone/someone-elses-skill"))
        let report = try Un.run(bench)
        #expect(Un.item(report, "skill", .claude)?.result == "removed")
        #expect(Un.item(report, "skill", .codex)?.result == "left")
        #expect(!Un.exists(bench, ".claude/skills/simflock") && Un.exists(bench, ".agents/skills/simflock"))
    }

    @Test func whichLinksAreSimflocks() {
        let link = URL(filePath: "/Users/tester/.claude/skills/simflock")
        let target = URL(filePath: "/opt/homebrew/opt/simflock/share/simflock/skills/simflock", directoryHint: .isDirectory)
        #expect(UninstallFiles.isSimflocks(target.path, from: link, target: target) != nil)
        #expect(UninstallFiles.isSimflocks("/nonexistent/Cellar/simflock/0.1.0/share/simflock/skills/simflock", from: link, target: nil) != nil)
        #expect(UninstallFiles.isSimflocks("/nonexistent/Repos/simflock/skills/simflock/", from: link, target: nil) != nil)
        #expect(UninstallFiles.isSimflocks("/nonexistent/skills/simflock-fork", from: link, target: nil) == nil)
        #expect(UninstallFiles.isSimflocks("/nonexistent/simflock", from: link, target: nil) == nil)
        // A folder that exists is simflock's only when it is this simflock's.
        #expect(UninstallFiles.isSimflocks(FileManager.default.temporaryDirectory.path, from: link, target: target) == nil)
    }

    // MARK: Agent settings

    @Test func onlySimflocksSettingsEntriesGoWithABakCopy() throws {
        let bench = Un.bench()
        Un.setUp(bench)
        let report = try Un.run(bench)
        for item in ["hooks", "sandbox"] {
            for harness in Harness.allCases { #expect(Un.item(report, item, harness)?.result == "removed", "\(item) \(harness)") }
        }
        let settings = try OrderedJSON.parse(String(contentsOfFile: bench.scratch.path(".claude/settings.json"), encoding: .utf8))
        #expect(settings.compact == #"{"model":"opus","hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"rtk hook"}]}]},"sandbox":{"enabled":true,"excludedCommands":["git *"]}}"#)
        #expect(try String(contentsOfFile: bench.scratch.path(".claude/settings.json.bak"), encoding: .utf8) == Un.claudeSettings)
        #expect(try String(contentsOfFile: bench.scratch.path(".codex/rules/default.rules"), encoding: .utf8) == "prefix_rule(pattern=[\"git\"], decision=\"allow\")\n")
        #expect(!(try String(contentsOfFile: bench.scratch.path(".codex/hooks.json"), encoding: .utf8)).contains("simflock"))
        #expect(report.next.first?.hasPrefix("Restart running agent sessions") == true)
    }

    @Test func aSettingsFileThatDoesNotReadIsLeftAndTheRestStillGoes() throws {
        let bench = Un.bench()
        Un.setUp(bench)
        bench.scratch.write(".claude/settings.json", "{ not json\n")
        let report = try Un.run(bench)
        #expect(report.result == .incomplete)
        let hooks = try #require(Un.item(report, "hooks", .claude))
        #expect(hooks.result == "unreadable" && hooks.message?.contains("not valid JSON") == true)
        #expect(try String(contentsOfFile: bench.scratch.path(".claude/settings.json"), encoding: .utf8) == "{ not json\n")
        #expect(Un.item(report, "hooks", .codex)?.result == "removed")
        #expect(!Un.exists(bench, ".config/simflock/config.json"))
    }

    @Test func anAgentTheOwnerKeepsIsDeclinedAndItsFileUntouched() throws {
        let bench = Un.bench()
        Un.setUp(bench)
        let report = try Un.run(bench) { _ in .init(proceed: true, settings: [.codex]) }
        #expect(Un.item(report, "hooks", .claude)?.result == "declined")
        #expect(try String(contentsOfFile: bench.scratch.path(".claude/settings.json"), encoding: .utf8) == Un.claudeSettings)
        #expect(!Un.exists(bench, ".claude/settings.json.bak"))
        #expect(Un.item(report, "hooks", .codex)?.result == "removed")
    }

    // MARK: Config and state folders

    @Test func theConfigFolderStaysWithAnotherFileInItListed() throws {
        let bench = Un.bench()
        bench.scratch.write(".config/simflock/notes.txt", "mine\n")
        let listed = try Un.run(bench, .init(dryRun: true))
        #expect(Un.item(listed, "config")?.result == "would_remove")
        #expect(Un.item(listed, "config_folder")?.result == "left")
        let report = try Un.run(bench)
        #expect(Un.item(report, "config")?.result == "removed")
        let folder = try #require(Un.item(report, "config_folder"))
        // The config path is standardized (`/var/…`, not `/private/var/…`), as `Paths` reads it.
        #expect(folder.result == "left" && folder.kept.map(Self.real) == [bench.scratch.path(".config/simflock/notes.txt")])
        #expect(Un.exists(bench, ".config/simflock/notes.txt") && !Un.exists(bench, ".config/simflock/config.json"))
    }

    @Test func theBakCopySetupMadeOfTheConfigFileGoesWithItAndSoDoesTheFolder() throws {
        let bench = Un.bench()
        bench.scratch.write(".config/simflock/config.json.bak", "{}\n")
        let report = try Un.run(bench)
        #expect(report.files.filter { $0.item == "config" }.map(\.result) == ["removed", "removed"])
        #expect(Un.item(report, "config_folder")?.result == "removed")
        #expect(!Un.exists(bench, ".config/simflock"))
    }

    @Test func aConfigFileMovedElsewhereLeavesItsFolderAlone() throws {
        var bench = Un.bench()
        bench.variables[Paths.configVariable] = bench.scratch.path("elsewhere/config.json")
        bench.scratch.write("elsewhere/config.json", "{}\n")
        let report = try Un.run(bench)
        #expect(Un.item(report, "config")?.result == "removed")
        #expect(Un.item(report, "config_folder") == nil)
        #expect(Un.exists(bench, "elsewhere"))
    }

    @Test func theStateFolderKeepsAFileThatIsNotSimflocks() throws {
        let bench = Un.bench()
        try bench.write(State())
        bench.scratch.write("home/profiles/base.json", "{}\n")
        bench.scratch.write("home/events.jsonl", "")
        bench.scratch.write("home/mine.txt", "mine\n")
        let report = try Un.run(bench)
        let item = try #require(Un.item(report, "state_folder"))
        #expect(item.result == "removed" && item.kept.map(Self.real) == [bench.scratch.path("home/mine.txt")])
        #expect(report.result == .done)
        #expect(UninstallFiles.entries(bench.scratch.url("home")) == ["mine.txt"])
    }

    /// With nothing else to remove, simflock's files beside a file that is not its own are
    /// still work: the owner is shown them and asked.
    @Test func simflocksFilesBesideAnotherFileAreListedAsWork() throws {
        let bench = ClaimBench()
        try bench.write(State())
        bench.scratch.write("home/mine.txt", "mine\n")
        let report = try UninstallCommand.run(bench.dependencies, request: .init(dryRun: true))
        let item = try #require(Un.item(report, "state_folder"))
        #expect(item.result == "would_remove" && item.kept.count == 1 && !item.lines.isEmpty)
        #expect(report.hasWork)
        let text = report.text(home: "/Users/tester", width: 78)
        #expect(text.contains("kept: ") && !text.contains("Nothing of simflock's to delete."))
    }

    @Test func aStateFolderWithOnlyAnotherFileIsLeftUntouched() throws {
        let bench = ClaimBench()
        bench.scratch.write("home/mine.txt", "mine\n")
        let report = try UninstallCommand.run(bench.dependencies, request: .init())
        #expect(Un.item(report, "state_folder")?.result == "left" && !report.hasWork)
        #expect(UninstallFiles.entries(bench.scratch.url("home")) == ["mine.txt"])
    }

    /// A folder that could not be removed is a failure, not `done`.
    @Test func aStateFolderThatCannotBeRemovedIsFailedAndTheRunIncomplete() throws {
        let bench = ClaimBench()
        try bench.write(State())
        let root = bench.scratch.path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root) }
        let report = try UninstallCommand.run(bench.dependencies, request: .init())
        let item = try #require(Un.item(report, "state_folder"))
        #expect(item.result == "failed" && item.message?.contains("rmdir") == true, "\(item)")
        #expect(report.result == .incomplete)
        #expect(Un.exists(bench, "home"))
    }

    @Test func aConfigFolderThatCannotBeRemovedIsFailed() throws {
        let bench = Un.bench()
        let parent = bench.scratch.path(".config")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent) }
        let report = try Un.run(bench)
        let item = try #require(Un.item(report, "config_folder"))
        #expect(item.result == "failed" && item.message?.contains("rmdir") == true, "\(item)")
        #expect(report.result == .incomplete && !Un.exists(bench, ".config/simflock/config.json"))
    }

    // MARK: Checkouts, manifests, project settings

    @Test func itListsTheManifestsOfRecordedCheckoutsAndTheirMainWorktreesAndKeepsThem() throws {
        let bench = Un.bench()
        let git = HandMadeGit(scratch: bench.scratch)
        git.clone("repo")
        git.worktree("repo-wt", common: "repo/.git", name: "wt")
        bench.scratch.write("repo/.simflock.json", "{}\n")
        bench.scratch.write("repo-wt/.simflock.json", "{}\n")
        bench.scratch.write("from-events/.simflock.json", "{}\n")
        bench.scratch.write("never/.simflock.json", "{}\n")
        bench.scratch.write("repo/.claude/settings.json", #"{"hooks": {"SessionEnd": [{"hooks": [{"type": "command", "command": "simflock hook"}]}]}}"#)
        bench.scratch.write("repo/.codex/rules/project.rules", SetupTexts.codexSandboxRule + "\n")
        var record = Pool.record(1)
        record.lastCheckout = bench.scratch.path("repo-wt")
        try bench.write(State(simulators: [record]))
        bench.sims.devices.withLock { $0 = [B.device(1, .shutdown)] }
        let line = #"{"time":"2026-12-01T10:00:00.000Z","event":"claim","pid":1,"checkout":"\#(bench.scratch.path("from-events"))"}"#
        bench.scratch.write("home/events.jsonl", line + "\n")

        let report = try Un.run(bench)
        #expect(report.manifests == [
            bench.scratch.path("from-events/.simflock.json"), bench.scratch.path("repo-wt/.simflock.json"),
            bench.scratch.path("repo/.simflock.json"),
        ].sorted())
        #expect(Un.exists(bench, "repo/.simflock.json") && Un.exists(bench, "repo-wt/.simflock.json"))
        #expect(report.projectSettings.map(\.path) == [bench.scratch.path("repo/.claude/settings.json"), bench.scratch.path("repo/.codex/rules/project.rules")])
        #expect(report.projectSettings.first?.entries.first?.hasPrefix("hooks.SessionEnd: ") == true)
        #expect(!Un.exists(bench, "repo/.claude/settings.json.bak"))
        #expect(report.notes.contains(UninstallReport.manifestText) && report.notes.contains(UninstallReport.projectSettingsText))
        #expect(!Un.exists(bench, "home"))
    }

    private typealias B = ClaimBench

    static func real(_ path: String) -> String { GitFiles.realPath(path) ?? path }
}
