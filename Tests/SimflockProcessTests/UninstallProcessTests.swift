import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 2: `simflock uninstall`, the built binary, in a temporary home against the fake
/// simulator backend. Nothing here has a terminal, so every run is headless.
@Suite struct UninstallProcessTests {
    /// A temporary HOME laid out as on a Mac: the config file in `.config/simflock/`, the state
    /// folder in `Library/Application Support/simflock/`, a skill folder, and a checkout of the
    /// project `sample-app` with a manifest.
    final class World: @unchecked Sendable {
        let backend: FakeBackend
        let root = ScratchFolder(prefix: "simflock-uninstall-home")
        var skill: String { root.path("skill-source/simflock") }
        var configFile: String { root.path(".config/simflock/config.json") }
        var stateFolder: String { root.path("Library/Application Support/simflock") }
        var checkout: String { root.path("Repos/sample-app") }
        static let dedicatedName = "simflock sample-app account"

        init() throws {
            backend = try FakeBackend()
            root.write("skill-source/simflock/SKILL.md", "---\nname: simflock\n---\n")
            root.write(".config/simflock/config.json", #"{"memoryBudgetGB": 64}"# + "\n")
            root.write("Repos/sample-app/.simflock.json", #"{"name": "sample-app"}"# + "\n")
        }

        func run(_ arguments: [String], agent: [String: String] = [:]) throws -> ProcessResult {
            let hermetic = SimflockLauncher.Hermetic(
                home: URL(filePath: stateFolder), config: URL(filePath: configFile), simctl: backend.simctlPath,
                simslim: backend.simslimPath
            )
            let extra = ["HOME": root.path, "PATH": "/usr/bin:/bin", "SIMFLOCK_SKILL": skill, "SIMFLOCK_APPLICATIONS": "/nonexistent"]
                .merging(backend.fakeVariables) { $1 }.merging(agent) { $1 }
            return try SimflockLauncher.run(arguments, hermetic, extra: extra, currentDirectory: URL(filePath: checkout))
        }

        func object(_ arguments: [String]) throws -> [String: Any] {
            let result = try run(arguments)
            #expect(result.status == 0, "\(arguments): \(result.stderrText)")
            return try CommandWorld.object(result)
        }

        /// Both agents set up with `setup --recommended`, beside entries of the owner's own.
        func setUp() throws {
            root.write(".claude/settings.json", #"{"model": "opus", "hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "rtk hook"}]}]}}"# + "\n")
            root.write(".codex/rules/default.rules", "prefix_rule(pattern=[\"git\"], decision=\"allow\")\n")
            root.folder("elsewhere")
            root.folder(".claude/skills")
            root.link(".claude/skills/other", to: root.path("elsewhere"))
            let setup = try run(["setup", "--recommended"])
            #expect(setup.status == 0, "\(setup.stderrText)")
        }

        /// A claim of `set`, released again; returns its simulator's UDID.
        @discardableResult
        func claimAndRelease(_ set: String) throws -> String {
            let claim = try object(["claim", set])
            let release = try #require((claim["release"] as? String)?.split(separator: " ").map(String.init))
            _ = try object(Array(release.dropFirst()))
            return try #require(claim["udid"] as? String)
        }

        func createSimulator(_ name: String, booted: Bool) throws -> String {
            let created = try backend.runSimctl(["create", name, CommandWorld.deviceType, CommandWorld.runtime])
            let udid = created.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
            if booted { try backend.runSimctl(["boot", udid]) }
            return udid
        }

        /// The fake's simulators, by name.
        func names() throws -> [String] {
            try backend.stateDevices().compactMap { $0["name"] as? String }.sorted()
        }

        func deletes() -> Int {
            backend.log("calls.jsonl").filter { $0["step"] as? String == "delete" && $0["by"] as? String != "test" }.count
        }

        /// Every file, link and folder under the home with its bytes or destination (the lock file's
        /// holder line is cleared after every lock), and the fake's devices.
        func snapshot() throws -> [String: String] {
            var result: [String: String] = [:]
            let manager = FileManager.default
            for case let relative as String in manager.enumerator(atPath: root.path) ?? NSEnumerator() {
                let full = root.path(relative)
                if let destination = try? manager.destinationOfSymbolicLink(atPath: full) {
                    result[relative] = "link:" + destination
                } else if let data = try? Data(contentsOf: URL(filePath: full)) {
                    result[relative] = data.base64EncodedString()
                } else {
                    result[relative] = "folder"
                }
            }
            result["<devices>"] = try JSONSerialization.data(withJSONObject: backend.stateDevices(), options: [.sortedKeys])
                .base64EncodedString()
            return result
        }

        func exists(_ relative: String) -> Bool { SetupFiles.entry(at: root.url(relative)) != .none }
        func text(_ relative: String) throws -> String { try String(contentsOfFile: root.path(relative), encoding: .utf8) }
    }

    /// Setup done and its Codex hook trusted in `/hooks` beside another hook's trust, a pool and a
    /// dedicated simulator claimed and released, two strays, and two simulators that are not simflock's.
    static func populated() throws -> (world: World, pool: String, dedicated: String) {
        let world = try World()
        try world.setUp()
        world.root.write(".codex/config.toml", trustedConfig(world))
        let pool = try world.claimAndRelease("base")
        let dedicated = try world.claimAndRelease("account")
        _ = try world.createSimulator("simflock base 5", booted: true)
        _ = try world.createSimulator("simflock other-app account", booted: false)
        _ = try world.createSimulator("iPhone 18 Pro", booted: true)
        _ = try world.createSimulator("simflock base x", booted: false)
        return (world, pool, dedicated)
    }

    /// Codex's config.toml after the owner trusted simflock's hook (`setup`'s entry, first in
    /// SessionEnd; the hash is `CodexHookTrustTests.setupEntryHash`) and another one in `/hooks`.
    static func trustedConfig(_ world: World) -> String {
        let hooks = world.root.path(".codex/hooks.json")
        return "model = \"gpt-5\"\n\n[hooks.state.\"\(hooks):session_end:0:0\"]\n"
            + "trusted_hash = \"sha256:cf56a9f63ff0375e84877fa5306c000f0406f124d3199a03f7e98fcc24a47a70\"\n\n"
            + "[hooks.state.\"\(hooks):pre_tool_use:0:0\"]\ntrusted_hash = \"sha256:another\"\n"
    }

    static func rows(_ object: [String: Any], _ key: String) -> [[String: Any]] {
        object[key] as? [[String: Any]] ?? []
    }

    static func file(_ object: [String: Any], _ item: String, _ harness: String? = nil) -> [String: Any]? {
        rows(object, "files").first { $0["item"] as? String == item && $0["harness"] as? String == harness }
    }

    // MARK: Changing nothing

    @Test func aDryRunAndARunWithoutYesChangeNothingAndTheDryRunListsDedicatedFirstAndStraysApart() throws {
        let (world, pool, dedicated) = try Self.populated()
        let before = try world.snapshot()

        let listed = try world.object(["uninstall", "--dry-run"])
        #expect(listed["result"] as? String == "would_delete")
        let simulators = Self.rows(listed, "simulators")
        #expect(simulators.map { $0["name"] as? String } == [
            World.dedicatedName, "simflock base 1", "simflock other-app account", "simflock base 5",
        ])
        #expect(simulators.map { $0["group"] as? String } == ["dedicated", "pool", "stray", "stray"])
        #expect(simulators.map { $0["udid"] as? String }.prefix(2) == [dedicated, pool])
        #expect(Set(simulators.map { $0["result"] as? String }) == ["would_delete"])
        for (item, harness) in [
            ("skill", "claude"), ("hooks", "claude"), ("sandbox", "claude"), ("skill", "codex"), ("hooks", "codex"), ("hook_trust", "codex"),
            ("sandbox", "codex"),
        ] {
            #expect(Self.file(listed, item, harness)?["result"] as? String == "would_remove", "\(item) \(harness)")
        }
        for item in ["config", "config_folder", "state_folder"] {
            #expect(Self.file(listed, item)?["result"] as? String == "would_remove", "\(item)")
        }
        #expect(listed["manifests"] as? [String] == [world.root.path("Repos/sample-app/.simflock.json")])
        #expect((listed["notes"] as? [String])?.contains { $0.hasPrefix("Named like simflock's, not recorded") } == true)
        #expect(try world.snapshot() == before)

        let refused = try world.run(["uninstall"])
        #expect(refused.status == 64, "\(refused.stderrText)")
        #expect(refused.stdout.isEmpty)
        let error = LimitsProcessTests.error(refused.stderrText)
        #expect(error["error"] as? String == "usage" && error["next"] as? String == "simflock uninstall --dry-run")
        #expect(try world.snapshot() == before)
        #expect(world.deletes() == 0)
    }

    /// simflock's parent is this test process, so `CLAUDE_PID` naming it makes the caller a
    /// Claude Code session, as an agent's Bash tool is. No flag gets it past `owner_only`.
    @Test func anAgentSessionCannotUninstallWhateverTheFlagsButCanDryRun() throws {
        let (world, _, _) = try Self.populated()
        let before = try world.snapshot()
        let agent = [AgentIdentity.claudePIDVariable: String(getpid()), UninstallCommand.ownerOverrideVariable: "0"]
        for arguments in [["uninstall"], ["uninstall", "--yes"], ["uninstall", "--yes", "--force"]] {
            let refused = try world.run(arguments, agent: agent)
            #expect(refused.status == 12, "\(arguments): \(refused.stderrText)")
            #expect(refused.stdout.isEmpty)
            let error = LimitsProcessTests.error(refused.stderrText)
            #expect(error["error"] as? String == "owner_only" && error["action"] as? String == "tell_owner")
            #expect(error["next"] == nil)
        }
        #expect(try world.snapshot() == before)
        #expect(world.deletes() == 0)

        let listed = try world.run(["uninstall", "--dry-run"], agent: agent)
        #expect(listed.status == 0, "\(listed.stderrText)")
        #expect(try CommandWorld.object(listed)["result"] as? String == "would_delete")
        #expect(world.deletes() == 0)
    }

    @Test func liveClaimsRefuseWithoutForceAndForceReleasesThem() throws {
        let world = try World()
        let claim = try world.object(["claim", "base"])
        let udid = try #require(claim["udid"] as? String)
        let before = try world.snapshot()

        let refused = try world.run(["uninstall", "--yes"])
        #expect(refused.status == 12, "\(refused.stderrText)")
        let error = LimitsProcessTests.error(refused.stderrText)
        #expect(error["error"] as? String == "claims_live" && error["action"] as? String == "tell_owner" && error["next"] == nil)
        let id = (claim["release"] as? String)?.split(separator: " ").last.map(String.init)
        #expect((error["claims"] as? [[String: Any]])?.first?["claimId"] as? String == id)
        #expect(try world.snapshot() == before)

        let forced = try world.object(["uninstall", "--yes", "--force"])
        #expect(forced["result"] as? String == "done")
        #expect(Self.rows(forced, "claims").map { $0["result"] as? String } == ["released"])
        #expect(Self.rows(forced, "simulators").map { $0["udid"] as? String } == [udid])
        #expect(try world.names().isEmpty)
        #expect(!world.exists("Library/Application Support/simflock"))
    }

    // MARK: A real run

    @Test func aRealRunRemovesEverythingSimflockMadeAndTouchesNothingElseThenASecondRunDeletesNothing() throws {
        let (world, _, _) = try Self.populated()
        let report = try world.object(["uninstall", "--yes"])
        #expect(report["result"] as? String == "done", "\(report)")
        #expect(Set(Self.rows(report, "simulators").map { $0["result"] as? String }) == ["deleted"])
        #expect(Set(Self.rows(report, "files").map { $0["result"] as? String }) == ["removed"], "\(Self.rows(report, "files"))")

        // Every simflock simulator, recorded or a stray, is gone; no other one was touched.
        #expect(try world.names() == ["iPhone 18 Pro", "simflock base x"])
        #expect(!world.exists("Library/Application Support/simflock"))
        #expect(!world.exists(".claude/skills/simflock") && !world.exists(".agents/skills/simflock"))
        #expect(world.exists(".claude/skills/other") && world.exists("skill-source/simflock/SKILL.md"))
        #expect(!world.exists(".config/simflock"))
        let claude = try world.text(".claude/settings.json")
        #expect(!claude.contains("simflock") && claude.contains("\"model\": \"opus\"") && claude.contains("rtk hook"))
        #expect(world.exists(".claude/settings.json.bak"))
        #expect(!(try world.text(".codex/hooks.json")).contains("simflock"))
        #expect(try world.text(".codex/rules/default.rules") == "prefix_rule(pattern=[\"git\"], decision=\"allow\")\n")
        // Codex's trust of simflock's hook goes; the other hook's stays, and so does the rest.
        let hooks = world.root.path(".codex/hooks.json")
        #expect(try world.text(".codex/config.toml") == "model = \"gpt-5\"\n\n[hooks.state.\"\(hooks):pre_tool_use:0:0\"]\ntrusted_hash = \"sha256:another\"\n")
        #expect(try world.text(".codex/config.toml.bak") == Self.trustedConfig(world))
        // The manifests it keeps are named, and kept.
        #expect(report["manifests"] as? [String] == [world.root.path("Repos/sample-app/.simflock.json")])
        #expect(world.exists("Repos/sample-app/.simflock.json"))

        let deletes = world.deletes()
        let before = try world.snapshot()
        let again = try world.object(["uninstall", "--yes"])
        #expect(again["result"] as? String == "done")
        #expect(Self.rows(again, "simulators").isEmpty && Self.rows(again, "claims").isEmpty)
        #expect(Set(Self.rows(again, "files").map { $0["result"] as? String }) == ["unchanged"], "\(Self.rows(again, "files"))")
        #expect(world.deletes() == deletes)
        #expect(try world.snapshot() == before)
    }

    // MARK: Kept and listed

    @Test func aConfigFolderHoldingAnotherFileAndAFolderAtASkillPathAreKeptAndListed() throws {
        let world = try World()
        world.root.write(".config/simflock/notes.txt", "mine\n")
        world.root.write(".agents/skills/simflock/SKILL.md", "my own\n")
        world.root.folder(".claude")
        world.root.folder(".codex")
        _ = try world.run(["setup", "--recommended"])

        let report = try world.object(["uninstall", "--yes"])
        #expect(report["result"] as? String == "done")
        #expect(Self.file(report, "config")?["result"] as? String == "removed")
        let folder = try #require(Self.file(report, "config_folder"))
        #expect(folder["result"] as? String == "left")
        #expect((folder["kept"] as? [String])?.map { ($0 as NSString).lastPathComponent } == ["notes.txt"])
        #expect(try world.text(".config/simflock/notes.txt") == "mine\n" && !world.exists(".config/simflock/config.json"))
        let skill = try #require(Self.file(report, "skill", "codex"))
        #expect(skill["result"] as? String == "left" && skill["found"] as? String == "a folder, not a link")
        #expect(try world.text(".agents/skills/simflock/SKILL.md") == "my own\n")
        #expect(Self.file(report, "skill", "claude")?["result"] as? String == "removed")
    }
}
