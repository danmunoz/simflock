import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 1: `doctor`'s report on a clean world, what it passes through from preflight, its
/// memory, SimSlim and setup findings, and that it writes no setup item.
@Suite struct DoctorTests {
    static let keys: Set<String> = [
        "ok", "problems", "warnings", "simflock", "xcode", "simslim", "runtimes", "project", "config", "memory", "disk", "pool",
        "setup", "manifestDiffers", "byHand",
    ]

    static func check(_ report: DoctorReport, _ check: String) -> [DoctorReport.Problem] {
        report.problems.filter { $0.check == check }
    }

    static func warnings(_ report: DoctorReport, _ check: String) -> [DoctorReport.Warning] {
        report.warnings.filter { $0.check == check }
    }

    static func sandboxed(_ bench: ClaimBench) -> Dependencies {
        PreflightTests.dependencies(bench) { _ in ProcessResult(status: 1, stderr: Fixture.data("simctl/sandbox-claude.stderr.txt")) }
    }

    // MARK: A clean world

    @Test func aCleanWorldIsOKWithEveryKeyAndNoFixed() throws {
        let bench = ClaimBench()
        let report = try Doc.run(bench)
        #expect(report.isOK && report.problems.isEmpty, "\(report.problems.map(\.message))")
        #expect(report.fixed == nil)
        #expect(report.simslimVersion == "0.15.0")
        let object = try Doc.object(report)
        #expect(Set(object.keys) == Self.keys)
        #expect(object["ok"] as? Bool == true)
        #expect((object["problems"] as? [Any])?.isEmpty == true)
        #expect(!report.json.compact.contains("\n"))
        let pool = try #require(object["pool"] as? [String: Any])
        #expect(pool["size"] as? Int == 0)
        #expect((pool["runtimeMissing"] as? [Any])?.isEmpty == true && (pool["strays"] as? [Any])?.isEmpty == true)
    }

    @Test func fixWithNothingToRepairHasAnEmptyFixed() throws {
        let bench = ClaimBench()
        let report = try Doc.run(bench, DoctorCommand.Request(fix: true))
        #expect(report.isOK)
        #expect(report.fixed == [])
        let object = try Doc.object(report)
        #expect(Set(object.keys) == Self.keys.union(["fixed"]))
        #expect((object["fixed"] as? [Any])?.isEmpty == true)
        #expect(bench.sims.calls("simctl delete").isEmpty)
    }

    @Test func theTextViewOpensWithTheVerdictAndEndsWithTheDeviceHubLine() throws {
        let bench = ClaimBench()
        let text = try Doc.run(bench).text(home: "/Users/tester", width: 78)
        #expect(text.hasPrefix(" simflock doctor"))
        #expect(text.split(separator: "\n").first?.hasSuffix("✓ no problems") == true)
        #expect(text.contains("   simflock    0.1.0 (arm64, macOS 27.2)\n"))
        #expect(text.hasSuffix("   If you use Device Hub, turn off Settings › \"Stop simulators on quit\".\n"))
        #expect(!text.contains("By hand"))
    }

    @Test func anIntelBuildIsAnArchitectureProblem() throws {
        let bench = ClaimBench()
        let host = DoctorCommand.Host(version: "0.1.0", architecture: "x86_64", macOS: "27.2")
        let report = try DoctorCommand.run(bench.dependencies, host: host)
        #expect(Self.check(report, "architecture").count == 1 && !report.isOK)
    }

    // MARK: Preflight passes through

    @Test func aSandboxedSimctlIsASimctlProblemAndThePoolIsNull() throws {
        let bench = ClaimBench()
        let report = try Doc.run(bench, dependencies: Self.sandboxed(bench))
        let simctl = try #require(Self.check(report, "simctl").first)
        #expect(simctl.error?.id == .sandboxed && !report.isOK)
        let object = try Doc.object(report)
        #expect(object["pool"] is NSNull)
        #expect(object["runtimes"] is NSNull)
        #expect(!FileManager.default.fileExists(atPath: bench.scratch.path("home/state.json")))
        let problems = try #require(object["problems"] as? [[String: Any]])
        let first = try #require(problems.first { $0["check"] as? String == "simctl" })
        #expect(first["error"] as? String == "sandboxed")
    }

    @Test func adoptInThatSituationThrowsThePreflightError() throws {
        let bench = ClaimBench()
        #expect(throws: Thrown(.sandboxed)) {
            try catchID { _ = try Doc.run(bench, DoctorCommand.Request(adopt: Doc.strayName), dependencies: Self.sandboxed(bench)) }
        }
    }

    @Test func aBrokenConfigIsAConfigProblemAndSkipsThePool() throws {
        let bench = ClaimBench()
        bench.scratch.write("config.json", "{not json")
        let report = try Doc.run(bench)
        #expect(Self.check(report, "config").first?.error?.id == .setup)
        #expect(try Doc.object(report)["pool"] is NSNull)
        #expect(Doc.row(report, .config)?.state == "unreadable")
    }

    // MARK: Memory

    @Test func sixteenGBWithTheAutoBudgetWarns() throws {
        var bench = ClaimBench()
        bench.physicalMemoryBytes = 16 << 30
        let report = try Doc.run(bench)
        #expect(report.isOK)
        let warning = try #require(Self.warnings(report, "budget").first)
        #expect(warning.message.contains("8.0 GB"))
        #expect(report.budgetGB == 8)
    }

    @Test func thirtyTwoGBHasNoBudgetWarning() throws {
        let bench = ClaimBench()
        let report = try Doc.run(bench)
        #expect(Self.warnings(report, "budget").isEmpty)
        #expect(report.budgetGB == 16)
    }

    @Test func aBudgetSetInTheConfigIsNotWarnedAboutWhenItIsEnough() throws {
        var bench = ClaimBench()
        bench.physicalMemoryBytes = 16 << 30
        bench.scratch.write("config.json", #"{"memoryBudgetGB": 14}"#)
        #expect(try Self.warnings(Doc.run(bench), "budget").isEmpty)
    }

    // MARK: SimSlim

    @Test func anUntestedSimSlimIsASimslimProblem() throws {
        let bench = ClaimBench()
        let dependencies = Doc.dependencies(bench) { request in
            request.arguments == ["--version"] ? ProcessResult(stdout: Data("simslim 0.14.2\n".utf8)) : nil
        }
        let report = try Doc.run(bench, dependencies: dependencies)
        let problem = try #require(Self.check(report, "simslim").first)
        #expect(problem.error?.id == .setup)
        #expect(problem.message.contains("0.14.2"))
        #expect(report.simslimVersion == nil)
    }

    /// `on` runs the same check, so a claim that slims would fail the same way.
    @Test func aSimSlimVersionThatTimesOutIsTheProblemAClaimWouldPrint() throws {
        let bench = ClaimBench()
        let dependencies = Doc.dependencies(bench) { request in
            request.arguments == ["--version"] ? ProcessResult(status: SIGKILL, signaled: true, timedOut: true) : nil
        }
        let report = try Doc.run(bench, dependencies: dependencies)
        let problem = try #require(Self.check(report, "simslim").first)
        #expect(problem.error?.id == .setup)
        #expect(problem.message.contains("--version"))
        #expect(report.simslimVersion == nil)
    }

    // MARK: Setup findings

    @Test func aSandboxOnWithoutItsRuleWarnsWithTheSetupCommand() throws {
        let bench = ClaimBench()
        bench.scratch.write(".claude/settings.json", #"{"sandbox": {"enabled": true}}"#)
        let report = try Doc.run(bench)
        let warning = try #require(Self.warnings(report, "sandbox").first)
        #expect(warning.command == "simflock setup --sandbox --harness claude")
        #expect(warning.message.contains("Claude Code"))
        #expect(Doc.row(report, .sandbox, .claude)?.state == "not_set_up")
        #expect(report.isOK)
        let agents = try #require((try Doc.object(report)["setup"] as? [String: Any])?["agents"] as? [[String: Any]])
        #expect(agents.first?["sandbox"] as? String == "on")
    }

    /// The entries by hand follow the warning in the text view only.
    @Test func theTextViewPrintsTheSandboxEntriesOnlyWithTheWarning() throws {
        let bench = ClaimBench()
        #expect(try !Doc.run(bench).text(home: "/Users/tester", width: 78).contains("sandbox.excludedCommands"))
        bench.scratch.write(".claude/settings.json", #"{"sandbox": {"enabled": true}}"#)
        let text = try Doc.run(bench).text(home: "/Users/tester", width: 78)
        #expect(text.contains("sandbox.excludedCommands") && text.contains("Run: simflock setup --sandbox --harness claude"))
    }

    /// As `status`: three slims with a median over 90 s in the last week.
    @Test func aSlowEventLogIsASlowWarningAndInThePool() throws {
        let bench = ClaimBench()
        let time = Milliseconds.format(Pool.now.addingTimeInterval(-60))
        let lines = [100, 95, 120].map {
            #"{"time":"\#(time)","event":"slim","pid":1,"name":"simflock base 1","result":"done","seconds":\#($0)}"#
        }
        bench.scratch.write("home/events.jsonl", lines.joined(separator: "\n") + "\n")
        let report = try Doc.run(bench)
        let warning = try #require(Self.warnings(report, "slow").first)
        #expect(warning.message.contains("median slim took 100.0 s over 3 runs"))
        #expect(report.isOK)
        let pool = try #require(try Doc.object(report)["pool"] as? [String: Any])
        #expect((pool["slow"] as? [String: Any])?["slimRuns"] as? Int == 3)
        #expect(try Self.warnings(Doc.run(ClaimBench()), "slow").isEmpty)
    }

    @Test func noSandboxWarningWhenTheSandboxIsOffOrTheRuleIsThere() throws {
        let off = ClaimBench()
        off.scratch.write(".claude/settings.json", #"{"model": "opus"}"#)
        #expect(try Self.warnings(Doc.run(off), "sandbox").isEmpty)

        let covered = ClaimBench()
        covered.scratch.write(".claude/settings.json", #"{"sandbox": {"enabled": true, "excludedCommands": ["simflock *"]}}"#)
        let report = try Doc.run(covered)
        #expect(Doc.row(report, .sandbox, .claude)?.state == "set_up")
        #expect(Self.warnings(report, "sandbox").isEmpty)
    }

    @Test func anUnreadableSettingsFileIsASettingsWarningNotAProblem() throws {
        let bench = ClaimBench()
        bench.scratch.write(".claude/settings.json", "{not json")
        let report = try Doc.run(bench)
        #expect(!Self.warnings(report, "settings").isEmpty)
        #expect(report.isOK)
        #expect(Doc.row(report, .hooks, .claude)?.state == "unreadable")
    }

    @Test func aDedicatedSimulatorOnAnOlderRuntimeWarns() throws {
        let older = "com.apple.CoreSimulator.SimRuntime.iOS-26-5"
        let device = DedicatedTests.device(1, .shutdown, runtime: older)
        let newest = DedicatedTests.device(2, .shutdown, name: "simflock other account")
        let bench = ClaimBench([device, newest])
        try bench.write(State(simulators: [DedicatedTests.record(device), DedicatedTests.record(newest, project: "other")]))
        let dependencies = Doc.dependencies(bench) { request in
            request.arguments.last == "runtimes" ? ProcessResult(stdout: Self.runtimes(adding: older, version: "26.5")) : nil
        }
        let report = try Doc.run(bench, dependencies: dependencies)
        let warnings = Self.warnings(report, "older_runtime")
        #expect(warnings.count == 1, "\(report.warnings.map(\.check))")
        #expect(warnings.first?.message.contains("checkout's dedicated account simulator") == true)
        #expect(warnings.first?.message.contains("26.5") == true && warnings.first?.message.contains("27.2") == true)
        #expect(report.isOK, "\(report.problems.map(\.message))")
    }

    /// The recorded runtimes plus an older one that supports the same device types as the stock one.
    static func runtimes(adding identifier: String, version: String) -> Data {
        var object = (try? JSONSerialization.jsonObject(with: Fixture.data("simctl/runtimes.json")) as? [String: Any]) ?? [:]
        var runtimes = object["runtimes"] as? [[String: Any]] ?? []
        if var copy = runtimes.first(where: { ($0["identifier"] as? String)?.hasSuffix("iOS-27-2") == true }) {
            copy["identifier"] = identifier
            copy["version"] = version
            copy["name"] = "iOS \(version)"
            runtimes.append(copy)
        }
        object["runtimes"] = runtimes
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    // MARK: Never writes a setup item

    @Test func doctorWritesNoConfigNoSettingsAndNoSkillLink() throws {
        var bench = ClaimBench()
        bench.scratch.write("skill/SKILL.md", "---\nname: simflock\n---\n")
        bench.variables[SkillFolder.overrideVariable] = bench.scratch.path("skill")
        bench.scratch.write(".claude/settings.json", #"{"sandbox": {"enabled": true}}"#)
        bench.scratch.write(".codex/hooks.json", "{}\n")
        bench.scratch.write(".codex/rules/default.rules", "# mine\n")
        bench.scratch.folder(".claude/skills")
        bench.scratch.folder("elsewhere")
        bench.scratch.folder(".agents/skills")
        bench.scratch.link(".agents/skills/simflock", to: bench.scratch.path("elsewhere"))

        let before = Doc.snapshot(bench)
        #expect(before[".claude/skills/simflock"] == nil && before["config.json"] == nil)
        let plain = try Doc.run(bench)
        #expect(Doc.snapshot(bench) == before)
        #expect(plain.fixed == nil)
        let fixed = try Doc.run(bench, DoctorCommand.Request(fix: true))
        #expect(fixed.fixed == [])
        #expect(Doc.snapshot(bench) == before)
        #expect(!FileManager.default.fileExists(atPath: bench.scratch.path("config.json")))
        #expect(Doc.row(fixed, .skill, .claude)?.state == "not_set_up")
        #expect(Doc.row(fixed, .skill, .codex)?.state == "different")
    }
}
