import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// States, plans and writes against a temporary home, on the recorded catalog.
@Suite struct SetupPlannerTests {
    final class Home {
        let url: URL
        let skill: URL

        init() throws {
            url = FileManager.default.temporaryDirectory.appending(path: "setup-\(UUID().uuidString)")
            skill = url.appending(path: "share/skills/simflock")
            try FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
            try Data("---\nname: simflock\n---\n".utf8).write(to: skill.appending(path: "SKILL.md"))
        }

        deinit { try? FileManager.default.removeItem(at: url) }

        func planner(agents: [Harness] = [.claude, .codex], skill: URL? = nil) throws -> SetupPlanner {
            SetupPlanner(
                files: AgentFiles(home: url), configFile: url.appending(path: ".config/simflock/config.json"),
                agents: agents.map { AgentFound(harness: $0, sandboxOn: nil) }, skillTarget: skill ?? self.skill,
                sandboxPatterns: ["simflock *"], catalog: try Fixture.catalog()
            )
        }

        func write(_ text: String, _ relative: String) throws {
            let file = url.appending(path: relative)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }

        func read(_ relative: String) -> String? {
            try? String(contentsOf: url.appending(path: relative), encoding: .utf8)
        }
    }

    @Test func noItemFlagIsTheConfigFileOnly() throws {
        let home = try Home()
        let planner = try home.planner()
        #expect(try SetupCommand.items(.init(), planner: planner) == [.config])
        let plan = try SetupCommand.headless(.init(), planner: planner)
        #expect(plan.entries.map(\.result) == [.written])
        #expect(home.read(".config/simflock/config.json") == "{\n  \"defaultDevice\": \"iPhone 18 Pro\"\n}\n")
        #expect(home.read(".claude/settings.json") == nil)
    }

    @Test func recommendedTwiceChangesNothingTheSecondTime() throws {
        let home = try Home()
        try home.write("{\n    \"model\": \"opus\"\n}\n", ".claude/settings.json")
        let planner = try home.planner()
        let first = try SetupCommand.headless(.init(recommended: true), planner: planner)
        #expect(first.entries.count == 7)
        #expect(first.entries.allSatisfy { $0.result == .written })
        #expect(first.next == [
            "Start a new agent session: the skill, the hooks and the sandbox rule apply from the next one.",
            "In Codex, trust the simflock hook in /hooks.",
        ])
        let files = [".config/simflock/config.json", ".claude/settings.json", ".codex/hooks.json", ".codex/rules/default.rules"]
        let written = files.map(home.read)
        #expect(home.read(".claude/settings.json.bak") == "{\n    \"model\": \"opus\"\n}\n")
        #expect(home.read(".claude/settings.json")?.hasPrefix("{\n    \"model\": \"opus\",\n    \"hooks\"") == true)
        #expect(SetupFiles.entry(at: home.url.appending(path: ".claude/skills/simflock")) == .link(home.skill.path(percentEncoded: false)))

        let second = try SetupCommand.headless(.init(recommended: true), planner: planner)
        #expect(second.entries.allSatisfy { $0.result == .unchanged })
        #expect(second.files.isEmpty && second.links.isEmpty)
        #expect(files.map(home.read) == written)
        #expect(second.next.isEmpty)
    }

    /// After `setup --remove`, which keeps Codex's trust in config.toml, `setup` writes the same
    /// Codex hook again and the trust still holds for it: no "trust it in /hooks" (M3.5 1d).
    /// `uninstall` removes that trust (`UninstallHookTrustTests`).
    @Test func aCodexHookCodexAlreadyTrustsAsksForNoTrust() throws {
        let home = try Home()
        let key = home.url.appending(path: ".codex/hooks.json").path(percentEncoded: false) + ":session_end:0:0"
        let hash = CodexHookTrust.hash(command: "simflock hook", matcher: nil)
        try home.write("[hooks.state.\"\(key)\"]\ntrusted_hash = \"\(hash)\"\n", ".codex/config.toml")
        let planner = try home.planner()
        let dry = try SetupCommand.headless(.init(recommended: true, dryRun: true), planner: planner)
        #expect(dry.codexHookTrusted && !dry.next.contains { $0.contains("/hooks") }, "\(dry.next)")
        let done = try SetupCommand.headless(.init(recommended: true), planner: planner)
        #expect(done.next == ["Start a new agent session: the skill, the hooks and the sandbox rule apply from the next one."])
        #expect(CodexHookTrust.read(files: planner.files) == .trusted)
    }

    @Test func aDifferentItemIsSkippedWithoutOverwriteAndReplacedWithIt() throws {
        let home = try Home()
        try home.write(#"{"defaultDevice": "iPhone 17", "maxSimulators": 3}"#, ".config/simflock/config.json")
        let other = home.url.appending(path: "elsewhere")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.url.appending(path: ".claude/skills"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.url.appending(path: ".claude/skills/simflock"), withDestinationURL: other)
        let planner = try home.planner(agents: [.claude])

        let skipped = try SetupCommand.headless(.init(recommended: true), planner: planner)
        #expect(skipped.entries.first { $0.item == .config }?.result == .conflict)
        #expect(skipped.entries.first { $0.item == SetupItemID(.skill, .claude) }?.result == .conflict)
        #expect(home.read(".config/simflock/config.json") == #"{"defaultDevice": "iPhone 17", "maxSimulators": 3}"#)
        let json = skipped.json().compact
        #expect(json.contains(#""result":"conflict","found":"defaultDevice is \"iPhone 17\"","next":"simflock setup --overwrite""#))

        let replaced = try SetupCommand.headless(.init(recommended: true, overwrite: true), planner: planner)
        #expect(replaced.entries.first { $0.item == .config }?.result == .written)
        #expect(home.read(".config/simflock/config.json") == "{\n  \"defaultDevice\": \"iPhone 18 Pro\",\n  \"maxSimulators\": 3\n}\n")
        #expect(SetupFiles.entry(at: home.url.appending(path: ".claude/skills/simflock")) == .link(home.skill.path(percentEncoded: false)))
    }

    @Test func aFolderAtTheSkillPathIsMovedAsideNeverDeleted() throws {
        let home = try Home()
        try home.write("mine", ".agents/skills/simflock/notes.md")
        let planner = try home.planner(agents: [.codex])
        let plan = try SetupCommand.headless(.init(skill: true, overwrite: true), planner: planner)
        #expect(plan.entries.map(\.result) == [.written])
        #expect(home.read(".agents/skills/simflock.bak/notes.md") == "mine")
        #expect(SetupFiles.entry(at: home.url.appending(path: ".agents/skills/simflock")) == .link(home.skill.path(percentEncoded: false)))
    }

    @Test func dryRunWritesNothing() throws {
        let home = try Home()
        let plan = try SetupCommand.headless(.init(recommended: true, dryRun: true), planner: try home.planner())
        #expect(plan.entries.allSatisfy { $0.result == .wouldWrite })
        #expect(!plan.files.isEmpty)
        #expect((try? FileManager.default.contentsOfDirectory(atPath: home.url.path(percentEncoded: false))) == ["share"])
    }

    @Test func anAgentNotFoundIsNotOfferedAndNamingItIsSetup() throws {
        let home = try Home()
        let planner = try home.planner(agents: [.claude])
        #expect(!planner.allItems.contains { $0.harness == .codex })
        let error = #expect(throws: SimflockError.self) {
            try SetupCommand.headless(.init(hooks: true, harnesses: [.codex]), planner: planner)
        }
        #expect(error?.id == .setup)
        #expect(error?.message.contains("Codex is not installed") == true)
    }

    @Test func aMissingSkillFolderIsUnavailableAndChoosingItIsSetup() throws {
        let home = try Home()
        let planner = try home.planner(agents: [.claude], skill: home.url.appending(path: "nowhere"))
        guard case .unavailable = try planner.state(SetupItemID(.skill, .claude), device: try planner.device(nil)) else {
            Issue.record("not unavailable"); return
        }
        #expect(throws: SimflockError.self) { try SetupCommand.headless(.init(skill: true), planner: planner) }
        #expect(home.read(".claude/skills/simflock") == nil)
    }

    @Test func aSettingsFileThatIsNotJSONStopsSetupBeforeAnyWrite() throws {
        let home = try Home()
        try home.write("{ not json", ".claude/settings.json")
        let error = #expect(throws: SimflockError.self) {
            try SetupCommand.headless(.init(recommended: true), planner: try home.planner(agents: [.claude]))
        }
        #expect(error?.id == .setup)
        #expect(home.read(".config/simflock/config.json") == nil)
        #expect(home.read(".claude/settings.json") == "{ not json")
    }

    @Test func defaultDeviceByNameOrIdentifierAndAnUnknownOneIsUsage() throws {
        let planner = try Home().planner()
        #expect(try planner.device("iPhone 17").name == "iPhone 17")
        #expect(try planner.device("com.apple.CoreSimulator.SimDeviceType.iPhone-17").name == "iPhone 17")
        #expect(throws: SimflockError.self) { try planner.device("iPhone 3G") }
        #expect(planner.deviceChoices.first?.name == "iPhone 18 Pro")
    }

    @Test func theSkillFolderComesFromHomebrewsOptPathOrBesideTheBinary() {
        let none = FakeEnvironment(variables: [:])
        #expect(SkillFolder.target(environment: none, executableURL: URL(filePath: "/opt/homebrew/Cellar/simflock/0.1.0/bin/simflock"))
            == URL(filePath: "/opt/homebrew/opt/simflock/share/simflock/skills/simflock"))
        #expect(SkillFolder.target(environment: none, executableURL: URL(filePath: "/usr/local/bin/simflock"))?.path(percentEncoded: false)
            == "/usr/local/share/simflock/skills/simflock/")
        let local = FakeEnvironment(variables: [SkillFolder.overrideVariable: "/repo/skills/simflock"])
        #expect(SkillFolder.target(environment: local, executableURL: nil)?.path(percentEncoded: false) == "/repo/skills/simflock/")
    }
}
