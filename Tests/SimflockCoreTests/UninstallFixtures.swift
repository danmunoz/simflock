import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// What the `uninstall` tests share: a `ClaimBench` whose home holds what `setup` writes (a skill
/// folder, the config file in `.config/simflock/`), one run of the command, its JSON read back.
enum Un {
    static let project = "app"
    static let dedicatedName = "simflock app account"

    static func bench(_ devices: [SimWorld.Device] = []) -> ClaimBench {
        var bench = ClaimBench(devices)
        bench.variables[Paths.configVariable] = bench.scratch.path(".config/simflock/config.json")
        bench.variables[SkillFolder.overrideVariable] = bench.scratch.path("skill-source/simflock")
        bench.scratch.write("skill-source/simflock/SKILL.md", "---\nname: simflock\n---\n")
        bench.scratch.write(".config/simflock/config.json", "{\n  \"defaultDevice\": \"iPhone 18 Pro\"\n}\n")
        return bench
    }

    /// Claude Code's settings with simflock's hooks and sandbox pattern beside the owner's own.
    static let claudeSettings = """
        {
          "model": "opus",
          "hooks": {
            "PreToolUse": [
              {"matcher": "Bash", "hooks": [{"type": "command", "command": "simflock hook"}]},
              {"matcher": "Bash", "hooks": [{"type": "command", "command": "rtk hook"}]}
            ],
            "SessionEnd": [{"hooks": [{"type": "command", "command": "simflock hook"}]}]
          },
          "sandbox": {"enabled": true, "excludedCommands": ["simflock *", "git *"]}
        }

        """

    /// Every setup item set up: both skill links, both agents' hooks and sandbox rules.
    static func setUp(_ bench: ClaimBench) {
        let scratch = bench.scratch
        scratch.folder(".claude/skills")
        scratch.folder(".agents/skills")
        scratch.link(".claude/skills/simflock", to: scratch.path("skill-source/simflock"))
        scratch.link(".agents/skills/simflock", to: scratch.path("skill-source/simflock"))
        scratch.write(".claude/settings.json", claudeSettings)
        scratch.write(".codex/hooks.json", #"{"hooks": {"SessionEnd": [{"hooks": [{"type": "command", "command": "simflock hook"}]}]}}"# + "\n")
        scratch.write(".codex/rules/default.rules", "prefix_rule(pattern=[\"git\"], decision=\"allow\")\n\(SetupTexts.codexSandboxRule)\n")
    }

    static func run(
        _ bench: ClaimBench, _ request: UninstallCommand.Request = .init(),
        decide: (UninstallReport) -> UninstallCommand.Decision = { _ in .yes }
    ) throws -> UninstallReport {
        try UninstallCommand.run(bench.dependencies, request: request, commandLine: "simflock uninstall --yes", decide: decide)
    }

    static func thrown(_ body: () throws -> Void) -> SimflockError? {
        DedicatedTests.thrown(body)
    }

    static func object(_ report: UninstallReport) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(report.json.compact.utf8)) as? [String: Any])
    }

    static func item(_ report: UninstallReport, _ item: String, _ harness: Harness? = nil) -> UninstallItem? {
        report.files.first { $0.item == item && $0.harness == harness }
    }

    static func row(_ report: UninstallReport, _ name: String) -> UninstallSimulator? {
        report.simulators.first { $0.name == name }
    }

    /// A dedicated simulator of `project`, listed and recorded.
    static func dedicated(_ number: Int, state: SimulatorState = .shutdown) -> (device: SimWorld.Device, record: SimulatorRecord) {
        let device = SimWorld.Device(udid: Pool.udid(number), name: dedicatedName, state: state, services: .slim)
        return (device, DedicatedTests.record(device, project: project))
    }

    /// A listed simulator with this name and no record.
    static func listed(_ number: Int, _ name: String, state: SimulatorState = .shutdown) -> SimWorld.Device {
        SimWorld.Device(udid: Pool.udid(number), name: name, state: state, services: .slim)
    }

    /// Every file and link under the bench's folder, with its bytes or link destination.
    static func snapshot(_ bench: ClaimBench) -> [String: String] {
        var result: [String: String] = [:]
        let manager = FileManager.default
        for case let relative as String in manager.enumerator(atPath: bench.scratch.path) ?? NSEnumerator() {
            let full = bench.scratch.path(relative)
            if let destination = try? manager.destinationOfSymbolicLink(atPath: full) {
                result[relative] = "link:" + destination
            } else if let data = try? Data(contentsOf: URL(filePath: full)) {
                result[relative] = data.base64EncodedString()
            } else {
                result[relative] = "folder"
            }
        }
        return result
    }

    static func exists(_ bench: ClaimBench, _ relative: String) -> Bool {
        SetupFiles.entry(at: bench.scratch.url(relative)) != .none
    }
}
