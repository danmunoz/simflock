import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 2: `simflock doctor`, the built binary, against the fake simulator backend.
@Suite struct DoctorProcessTests {
    typealias W = CommandWorld

    static let name = "simflock sample-app account"

    /// A world whose checkout is the project `sample-app`.
    static func world() throws -> W {
        let world = try W()
        world.checkout.write(".simflock.json", #"{"name": "sample-app"}"#)
        return world
    }

    static func problems(_ object: [String: Any], _ check: String) -> [[String: Any]] {
        (object["problems"] as? [[String: Any]] ?? []).filter { $0["check"] as? String == check }
    }

    /// A pool simulator on a runtime the fake no longer has, recorded in the state.
    static func poolSimulatorOnAGoneRuntime(_ world: W) throws -> String {
        let udid = try world.createSimulator("simflock base 1", booted: false)
        try world.writeState(State(simulators: [W.record(udid: udid, name: "simflock base 1")]))
        try DedicatedProcessTests.replaceRuntime(world, W.runtime, with: "iOS-28-0", version: "28.0")
        return udid
    }

    // MARK: The report

    @Test func aCleanWorldPrintsOneJSONObjectAndExitsZero() throws {
        let world = try W()
        let result = try world.run(["doctor"])
        #expect(result.status == 0, "\(result.stderrText)")
        #expect(result.stderr.isEmpty)
        let object = try W.object(result)
        #expect(object["ok"] as? Bool == true, "\(object["problems"] ?? "")")
        #expect(object["fixed"] == nil)
        #expect((object["problems"] as? [Any])?.isEmpty == true)
        #expect((object["simslim"] as? [String: Any])?["version"] is String)
        let config = try #require(object["config"] as? [String: Any])
        #expect(config["path"] as? String == world.configFile.path(percentEncoded: false))
        #expect((object["pool"] as? [String: Any])?["size"] as? Int == 0)
        // Reading the pool made no state.
        #expect(world.calls("create").isEmpty && world.calls("delete").isEmpty)
    }

    @Test func humanPrintsTheHeadingWithTheVerdict() throws {
        let world = try W()
        let result = try world.run(["doctor", "--human"])
        #expect(result.status == 0, "\(result.stderrText)")
        #expect(result.stderr.isEmpty)
        #expect(result.stdoutText.hasPrefix(" simflock doctor"))
        #expect(result.stdoutText.split(separator: "\n").first?.contains("✓ no problems") == true)
        #expect(!result.stdoutText.contains("\u{1B}"))
        #expect(!result.stdoutText.hasPrefix("{"))
    }

    @Test func aProblemStillExitsZero() throws {
        let world = try W(config: "{not json")
        let result = try world.run(["doctor"])
        #expect(result.status == 0, "\(result.stderrText)")
        let object = try W.object(result)
        #expect(object["ok"] as? Bool == false)
        #expect(Self.problems(object, "config").count == 1)
        #expect(object["pool"] is NSNull)
    }

    // MARK: Fix

    @Test func fixTwiceDeletesThePoolSimulatorOnAMissingRuntimeThenChangesNothing() throws {
        let world = try W()
        let udid = try Self.poolSimulatorOnAGoneRuntime(world)

        let report = try W.object(world.run(["doctor"]))
        #expect(report["ok"] as? Bool == false)
        #expect(Self.problems(report, "runtime_missing").first?["fix"] as? String == "simflock doctor --fix")
        #expect(try world.simulatorState(udid) != nil)

        let first = try world.run(["doctor", "--fix"])
        #expect(first.status == 0, "\(first.stderrText)")
        let object = try W.object(first)
        let fixed = try #require(object["fixed"] as? [[String: Any]])
        #expect(fixed.count == 1 && fixed.first?["fix"] as? String == "delete" && fixed.first?["result"] as? String == "deleted")
        #expect(try world.simulatorState(udid) == nil)
        #expect(try world.readState().simulators.isEmpty)
        let event = try #require(world.events().last { $0["event"] as? String == "delete" })
        #expect(event["reason"] as? String == "runtime_missing" && event["udid"] as? String == udid)

        let stateBefore = try Data(contentsOf: world.stateFile)
        let devicesBefore = try JSONSerialization.data(withJSONObject: world.backend.stateDevices(), options: [.sortedKeys])
        let second = try world.run(["doctor", "--fix"])
        #expect(second.status == 0, "\(second.stderrText)")
        #expect((try W.object(second)["fixed"] as? [Any])?.isEmpty == true)
        #expect(try Data(contentsOf: world.stateFile) == stateBefore)
        #expect(try JSONSerialization.data(withJSONObject: world.backend.stateDevices(), options: [.sortedKeys]) == devicesBefore)
        #expect(world.calls("delete").count == 1)
    }

    // MARK: Writes nothing a setup item owns

    @Test func neitherRunWritesTheConfigAnAgentSettingsFileOrASkillLink() throws {
        let world = try W()
        let home = ScratchFolder(prefix: "simflock-doctor-home")
        home.write("skill/SKILL.md", "---\nname: simflock\n---\n")
        home.write(".claude/settings.json", "{\n  \"sandbox\": {\"enabled\": true}\n}\n")
        home.write(".codex/hooks.json", "{}\n")
        home.write(".codex/rules/default.rules", "# mine\n")
        home.folder(".claude/skills")
        home.folder("elsewhere")
        home.folder(".agents/skills")
        home.link(".agents/skills/simflock", to: home.path("elsewhere"))
        let extra = [
            "HOME": home.path, "PATH": "/usr/bin:/bin", "SIMFLOCK_SKILL": home.path("skill"), "SIMFLOCK_APPLICATIONS": "/nonexistent",
        ]
        func snapshot() throws -> [String: String] {
            var result: [String: String] = [:]
            let manager = FileManager.default
            for case let relative as String in manager.enumerator(atPath: home.path) ?? NSEnumerator() {
                let full = home.path(relative)
                if let destination = try? manager.destinationOfSymbolicLink(atPath: full) {
                    result[relative] = "link:" + destination
                } else if let data = try? Data(contentsOf: URL(filePath: full)) {
                    result[relative] = data.base64EncodedString()
                }
            }
            result["<config>"] = try Data(contentsOf: world.configFile).base64EncodedString()
            return result
        }
        let before = try snapshot()
        #expect(before[".claude/skills/simflock"] == nil)

        let plain = try world.run(["doctor"], extra: extra)
        #expect(plain.status == 0, "\(plain.stderrText)")
        #expect(try snapshot() == before)
        let fixed = try world.run(["doctor", "--fix"], extra: extra)
        #expect(fixed.status == 0, "\(fixed.stderrText)")
        #expect(try snapshot() == before)

        let object = try W.object(fixed)
        #expect((object["fixed"] as? [Any])?.isEmpty == true)
        let items = try #require((object["setup"] as? [String: Any])?["items"] as? [[String: Any]])
        func state(_ item: String, _ harness: String) -> String? {
            items.first { $0["item"] as? String == item && $0["harness"] as? String == harness }?["state"] as? String
        }
        #expect(state("skill", "claude") == "not_set_up" && state("skill", "codex") == "different")
        #expect(!FileManager.default.fileExists(atPath: home.path(".claude/skills/simflock")))
    }

    // MARK: Adopt

    @Test func adoptMakesAStrayTheProjectsDedicatedSimulator() throws {
        let world = try Self.world()
        let udid = try world.createSimulator(Self.name, booted: false)

        // With no record, a claim neither takes it nor makes a second.
        let refused = try world.run(["claim", "account"])
        #expect(refused.status != 0)
        #expect(DedicatedProcessTests.error(refused)["error"] as? String == "prepare_failed", "\(refused.stderrText)")

        let found = try W.object(world.run(["doctor"]))
        let strays = try #require((found["pool"] as? [String: Any])?["strays"] as? [[String: Any]])
        #expect(strays.map { $0["udid"] as? String } == [udid])
        #expect(Self.problems(found, "stray").first?["fix"] as? String == "simflock doctor --adopt '\(Self.name)'")

        let adopted = try world.run(["doctor", "--adopt", Self.name])
        #expect(adopted.status == 0, "\(adopted.stderrText)")
        let object = try W.object(adopted)
        let fixed = try #require(object["fixed"] as? [[String: Any]])
        #expect(fixed.count == 1 && fixed.first?["fix"] as? String == "adopt" && fixed.first?["result"] as? String == "adopted")
        #expect(Self.problems(object, "stray").isEmpty)
        let record = try #require(world.readState().simulators.first)
        #expect(record.udid == udid && record.dedicatedProject == "sample-app" && record.set == "account")
        let event = try #require(world.events().last { $0["event"] as? String == "create" })
        #expect(event["reason"] as? String == "adopt")
        #expect(world.calls("create").count == 1, "doctor created no simulator")

        let claim = try world.run(["claim", "account"])
        #expect(claim.status == 0, "\(claim.stderrText)")
        #expect(try W.object(claim)["udid"] as? String == udid)
        #expect(world.calls("create").count == 1)
        try world.expectSoundPool()
    }

    @Test func adoptingAnUnknownNameIsAUsageError() throws {
        let world = try W()
        let result = try world.run(["doctor", "--adopt", "nosuch"])
        #expect(result.status == 64, "\(result.stderrText)")
        #expect(result.stdout.isEmpty)
        let text = result.stderrText
        #expect(text.hasSuffix("\n") && !text.dropLast().contains("\n"))
        let error = LimitsProcessTests.error(text)
        #expect(error["error"] as? String == "usage")
        #expect(error["action"] as? String != nil)
        #expect(world.calls("create").isEmpty && world.calls("delete").isEmpty)
    }

    @Test func adoptingANameWithNoListedSimulatorIsAUsageError() throws {
        let world = try Self.world()
        let result = try world.run(["doctor", "--adopt", Self.name])
        #expect(result.status == 64, "\(result.stderrText)")
        #expect(LimitsProcessTests.error(result.stderrText)["error"] as? String == "usage")
    }
}
