import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// `simflock setup`, headless, in a temporary home against the fake `simctl` (tier 2).
@Suite struct SetupProcessTests {
    /// One temporary HOME with simflock's state and config inside it, and a skill folder.
    final class World: @unchecked Sendable {
        let backend: FakeBackend
        let root: URL
        let skill: URL
        let configFile: URL
        init() throws {
            backend = try FakeBackend()
            root = FileManager.default.temporaryDirectory.appending(path: "setup-home-\(UUID().uuidString)")
            skill = root.appending(path: "skill-source/simflock", directoryHint: .isDirectory)
            configFile = root.appending(path: ".config/simflock/config.json")
            try FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
            try Data("---\nname: simflock\n---\n".utf8).write(to: skill.appending(path: "SKILL.md"))
        }
        deinit { try? FileManager.default.removeItem(at: root) }

        func url(_ path: String) -> URL { root.appending(path: path) }
        func make(_ folder: String) throws {
            try FileManager.default.createDirectory(at: url(folder), withIntermediateDirectories: true)
        }
        func write(_ text: String, to path: String) throws {
            try FileManager.default.createDirectory(at: url(path).deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url(path))
        }
        func text(_ path: String) throws -> String { try String(contentsOf: url(path), encoding: .utf8) }

        func run(_ arguments: [String]) throws -> ProcessResult {
            let hermetic = SimflockLauncher.Hermetic(
                home: root.appending(path: ".simflock"), config: configFile, simctl: backend.simctlPath,
                simslim: backend.simslimPath
            )
            let extra = [
                "HOME": root.path(percentEncoded: false), "PATH": "/usr/bin:/bin",
                "SIMFLOCK_SKILL": skill.path(percentEncoded: false), "SIMFLOCK_APPLICATIONS": "/nonexistent",
            ].merging(backend.fakeVariables) { $1 }
            return try SimflockLauncher.run(["setup"] + arguments, hermetic, extra: extra)
        }

        /// Every file and link under the home except simflock's own state, with its bytes or target.
        func snapshot() -> [String: String] {
            var result: [String: String] = [:]
            let manager = FileManager.default
            let base = root.path(percentEncoded: false)
            for case let path as String in manager.enumerator(atPath: base) ?? FileManager.default.enumerator(atPath: "/nonexistent")! {
                guard !path.hasPrefix("skill-source") else { continue }
                let full = root.appending(path: path)
                if let target = try? manager.destinationOfSymbolicLink(atPath: full.path(percentEncoded: false)) {
                    result[path] = "link:" + target
                } else if let data = try? Data(contentsOf: full) {
                    result[path] = data.base64EncodedString()
                }
            }
            return result
        }
    }

    struct Item {
        var item: String
        var harness: String?
        var path: String
        var result: String
        var found: String?
        var next: String?
    }

    struct Summary {
        var items: [Item]
        var next: [String]
        func results() -> Set<String> { Set(items.map(\.result)) }
        func item(_ name: String, _ harness: String?) -> Item? { items.first { $0.item == name && $0.harness == harness } }
    }

    static func summary(_ result: ProcessResult) throws -> Summary {
        #expect(result.status == 0, "\(result.stderrText)")
        let object = try #require(try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
        let items = try #require(object["items"] as? [[String: Any]]).map {
            Item(
                item: $0["item"] as? String ?? "", harness: $0["harness"] as? String, path: $0["path"] as? String ?? "",
                result: $0["result"] as? String ?? "", found: $0["found"] as? String, next: $0["next"] as? String
            )
        }
        return Summary(items: items, next: try #require(object["next"] as? [String]))
    }

    @Test func noFlagWritesTheConfigFileOnly() throws {
        let world = try World()
        try world.make(".claude")
        try world.make(".codex")
        let summary = try Self.summary(world.run([]))
        #expect(summary.items.map(\.item) == ["config"])
        #expect(summary.items.first?.result == "written")
        let config = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: world.configFile)) as? [String: Any])
        #expect(config["defaultDevice"] is String)
        for folder in [".claude", ".codex", ".agents"] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: world.url(folder).path(percentEncoded: false))) ?? []
            #expect(names.isEmpty, "\(folder) has \(names)")
        }
    }

    @Test func recommendedTwiceWritesThenChangesNothing() throws {
        let world = try World()
        try world.make(".claude")
        try world.make(".codex")
        let first = try Self.summary(world.run(["--recommended"]))
        #expect(first.results() == ["written"])
        #expect(Set(first.items.map { "\($0.item)/\($0.harness ?? "-")" }) == [
            "config/-", "skill/claude", "hooks/claude", "sandbox/claude", "skill/codex", "hooks/codex", "sandbox/codex",
        ])
        let before = world.snapshot()
        #expect(before[".claude/settings.json"] != nil)
        #expect(before[".codex/hooks.json"] != nil)
        #expect(before[".codex/rules/default.rules"] != nil)
        #expect(before[".claude/skills/simflock"]?.hasPrefix("link:") == true)
        #expect(before[".agents/skills/simflock"]?.hasPrefix("link:") == true)
        #expect(try world.text(".codex/rules/default.rules").contains(#"prefix_rule(pattern=["simflock"], decision="allow")"#))
        #expect(try world.text(".claude/settings.json").contains(#""simflock *""#))

        let second = try Self.summary(world.run(["--recommended"]))
        #expect(second.results() == ["unchanged"])
        #expect(world.snapshot() == before)
        #expect(second.next.isEmpty)
    }

    @Test func aDifferentItemIsAConflictUntilOverwrite() throws {
        let world = try World()
        try world.make(".claude")
        try world.make("elsewhere")
        let other = world.url("elsewhere").path(percentEncoded: false)
        try world.make(".claude/skills")
        try FileManager.default.createSymbolicLink(
            atPath: world.url(".claude/skills/simflock").path(percentEncoded: false), withDestinationPath: other
        )
        try world.write(#"{"defaultDevice":"Some Other Device"}"#, to: ".config/simflock/config.json")
        let before = world.snapshot()

        let conflicted = try Self.summary(world.run(["--skill", "--harness", "claude", "--default-device", "iPhone 17 Pro"]))
        #expect(conflicted.item("skill", "claude")?.result == "conflict")
        #expect(conflicted.item("skill", "claude")?.found?.isEmpty == false)
        #expect(conflicted.item("skill", "claude")?.next?.hasSuffix("--overwrite") == true)
        #expect(world.snapshot() == before)

        let configConflict = try Self.summary(world.run(["--recommended", "--harness", "claude", "--default-device", "iPhone 17 Pro"]))
        #expect(configConflict.item("config", nil)?.result == "conflict")
        #expect(configConflict.item("config", nil)?.found?.isEmpty == false)
        #expect(world.snapshot().filter { $0.key == ".config/simflock/config.json" } == before.filter { $0.key == ".config/simflock/config.json" })

        let replaced = try Self.summary(world.run([
            "--recommended", "--harness", "claude", "--default-device", "iPhone 17 Pro", "--overwrite",
        ]))
        #expect(replaced.item("skill", "claude")?.result == "written")
        #expect(replaced.item("config", nil)?.result == "written")
        let target = try FileManager.default.destinationOfSymbolicLink(
            atPath: world.url(".claude/skills/simflock").path(percentEncoded: false)
        )
        #expect(target != other)
        #expect(try world.text(".config/simflock/config.json").contains("iPhone 17 Pro"))
    }

    @Test func anAgentNotFoundIsNotOfferedAndNamingItFails() throws {
        let world = try World()
        try world.make(".claude")
        let summary = try Self.summary(world.run(["--recommended"]))
        #expect(summary.items.contains { $0.harness == "codex" } == false)
        #expect(summary.items.contains { $0.harness == "claude" })

        let result = try world.run(["--recommended", "--harness", "codex"])
        #expect(result.status == 12)
        #expect(result.stdout.isEmpty)
        #expect(try SimflockBinary.errorObject(result)["error"] as? String == "setup")
    }

    @Test func dryRunWritesNothing() throws {
        let world = try World()
        try world.make(".claude")
        try world.make(".codex")
        let before = world.snapshot()
        let summary = try Self.summary(world.run(["--recommended", "--dry-run"]))
        #expect(summary.items.isEmpty == false)
        #expect(summary.results() == ["would_write"])
        #expect(world.snapshot() == before)
        #expect(FileManager.default.fileExists(atPath: world.configFile.path(percentEncoded: false)) == false)
    }

    @Test func existingSettingsKeepTheirKeysOrderIndentAndAreBackedUp() throws {
        let world = try World()
        let original = """
        {
            "model": "opus",
            "hooks": {
                "PreToolUse": [
                    {
                        "matcher": "Edit",
                        "hooks": [
                            {
                                "type": "command",
                                "command": "other-tool check"
                            }
                        ]
                    }
                ]
            },
            "theme": "dark"
        }

        """
        try world.write(original, to: ".claude/settings.json")
        let summary = try Self.summary(world.run(["--hooks", "--sandbox", "--harness", "claude"]))
        #expect(summary.results() == ["written"])

        let updated = try world.text(".claude/settings.json")
        #expect(try world.text(".claude/settings.json.bak") == original)
        let model = try #require(updated.range(of: "\"model\""))
        let hooks = try #require(updated.range(of: "\"hooks\""))
        let theme = try #require(updated.range(of: "\"theme\""))
        #expect(model.lowerBound < hooks.lowerBound && hooks.lowerBound < theme.lowerBound)
        #expect(updated.contains("\n    \"model\": \"opus\""))
        #expect(updated.contains("other-tool check"))
        #expect(updated.contains("simflock hook"))
        #expect(updated.contains("SessionEnd"))
        #expect(updated.contains("excludedCommands"))
        #expect(updated.contains("\"simflock *\""))
        #expect(updated.contains("rtk proxy simflock *") == false)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(updated.utf8)) as? [String: Any])
        let pre = try #require((object["hooks"] as? [String: Any])?["PreToolUse"] as? [[String: Any]])
        #expect(pre.first?["matcher"] as? String == "Edit")
        #expect(pre.contains { $0["matcher"] as? String == "Bash" })
    }
    @Test func removeUndoesSetupKeepsOtherContentAndIsIdempotent() throws {
        let world = try World()
        let settings = "{\n    \"model\": \"opus\",\n    \"sandbox\": {\n        \"excludedCommands\": [\n            \"git *\"\n        ]\n    }\n}\n"
        let rules = "# mine\nprefix_rule(pattern=[\"git\"], decision=\"allow\")\n"
        try world.write(settings, to: ".claude/settings.json")
        try world.write(rules, to: ".codex/rules/default.rules")
        try world.make(".codex")
        _ = try Self.summary(world.run(["--recommended"]))
        #expect(try world.text(".claude/settings.json").contains("simflock"))
        #expect(try world.text(".codex/hooks.json").contains("simflock"))
        let config = try world.text(".config/simflock/config.json")

        let dry = try Self.summary(world.run(["--remove", "--dry-run"]))
        #expect(dry.results() == ["would_remove"])
        #expect(try world.text(".claude/settings.json").contains("simflock"))

        let removed = try Self.summary(world.run(["--remove"]))
        #expect(removed.results() == ["removed"])
        #expect(removed.items.count == 6)
        #expect(try world.text(".claude/settings.json").contains("simflock") == false)
        #expect(try world.text(".claude/settings.json").contains("\n    \"model\": \"opus\""))
        #expect(try world.text(".claude/settings.json").contains("git *"))
        #expect(try world.text(".codex/hooks.json").contains("simflock") == false)
        #expect(try world.text(".codex/rules/default.rules") == rules)
        #expect(try world.text(".claude/settings.json.bak").contains("simflock hook"))
        let snapshot = world.snapshot()
        #expect(snapshot[".claude/skills/simflock"] == nil)
        #expect(snapshot[".agents/skills/simflock"] == nil)
        #expect(try world.text(".config/simflock/config.json") == config)
        let object = try #require(try JSONSerialization.jsonObject(with: world.run(["--remove", "--dry-run"]).stdout) as? [String: Any])
        #expect((object["kept"] as? [String])?.count == 2)

        let again = try Self.summary(world.run(["--remove"]))
        #expect(again.results() == ["unchanged"])
        #expect(again.next.isEmpty)
        #expect(world.snapshot() == snapshot)
    }

    @Test func removeLeavesARealSkillFolderAndRefusesOverwrite() throws {
        let world = try World()
        try world.make(".claude/skills/simflock")
        let summary = try Self.summary(world.run(["--remove", "--skill", "--harness", "claude"]))
        #expect(summary.item("skill", "claude")?.result == "left")
        #expect(summary.item("skill", "claude")?.found?.isEmpty == false)
        #expect(FileManager.default.fileExists(atPath: world.url(".claude/skills/simflock").path(percentEncoded: false)))

        let result = try world.run(["--remove", "--overwrite"])
        #expect(result.status == 64)
        #expect(try SimflockBinary.errorObject(result)["error"] as? String == "usage")
    }
}
