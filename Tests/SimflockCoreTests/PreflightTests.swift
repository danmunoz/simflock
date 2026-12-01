import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// What would stop a `claim` here, for `doctor`.
@Suite struct PreflightTests {
    /// The bench's dependencies with every call answered by `handler`.
    static func dependencies(_ bench: ClaimBench, handler: @escaping FakeProcessRunner.Handler) -> Dependencies {
        var dependencies = bench.dependencies
        dependencies.runner = FakeProcessRunner(handler: handler)
        return dependencies
    }

    @Test func cleanMacHasNoProblems() {
        let bench = ClaimBench()
        let report = Preflight.run(bench.dependencies)
        #expect(report.problems == [])
        #expect(report.isClean)
        #expect(!report.isSandboxed)
    }

    @Test func itListsDeviceTypesAndRuntimesOnlyAndWritesNoState() {
        let bench = ClaimBench()
        _ = Preflight.run(bench.dependencies)
        #expect(bench.sims.log.withLock { $0 } == ["simctl list devicetypes", "simctl list runtimes"])
        #expect(!FileManager.default.fileExists(atPath: bench.scratch.path("home")))
    }

    @Test func missingSimSlimIsSetup() {
        var bench = ClaimBench()
        bench.variables[SimSlim.overrideVariable] = bench.scratch.path("no-simslim")
        let report = Preflight.run(bench.dependencies)
        #expect(report.problems.map(\.check) == [.simslim])
        #expect(report.problems.first?.error.id == .setup)
    }

    @Test(arguments: ["simctl/sandbox-claude.stderr.txt", "simctl/sandbox-device-set.stderr.txt"])
    func sandboxedSimctlIsSandboxed(fixture: String) {
        let bench = ClaimBench()
        let report = Preflight.run(Self.dependencies(bench) { _ in ProcessResult(status: 1, stderr: Fixture.data(fixture)) })
        #expect(report.problems.map(\.check) == [.simctl])
        #expect(report.problems.first?.error.id == .sandboxed)
        #expect(report.isSandboxed)
    }

    @Test func slowListingIsNotAProblem() {
        let bench = ClaimBench()
        let report = Preflight.run(Self.dependencies(bench) { _ in ProcessResult(status: SIGKILL, signaled: true, timedOut: true) })
        #expect(report.isClean)
    }

    @Test func invalidConfigIsSetupAndSkipsTheDefaultRequest() {
        let bench = ClaimBench()
        bench.scratch.write("config.json", "{not json")
        let report = Preflight.run(bench.dependencies)
        #expect(report.problems.map(\.check) == [.config])
        #expect(report.problems.first?.error.id == .setup)
    }

    @Test func invalidManifestIsManifestInvalid() {
        let bench = ClaimBench()
        bench.scratch.write("checkout/\(Manifest.fileName)", #"{"default": "nope"}"#)
        let report = Preflight.run(bench.dependencies)
        #expect(report.problems.map(\.check) == [.manifest])
        #expect(report.problems.first?.error.id == .manifestInvalid)
    }

    @Test func unknownDefaultDeviceIsSetup() {
        let bench = ClaimBench()
        bench.scratch.write("config.json", #"{"defaultDevice": "iPhone 1"}"#)
        let report = Preflight.run(bench.dependencies)
        #expect(report.problems.map(\.check) == [.defaultRequest])
        #expect(report.problems.first?.error.id == .setup)
    }

    @Test func everyFailingCheckIsListed() {
        var bench = ClaimBench()
        bench.variables[SimSlim.overrideVariable] = bench.scratch.path("no-simslim")
        bench.scratch.write("config.json", "[]")
        bench.scratch.write("checkout/\(Manifest.fileName)", "[]")
        let report = Preflight.run(Self.dependencies(bench) { _ in
            ProcessResult(status: 1, stderr: Fixture.data("simctl/sandbox-claude.stderr.txt"))
        })
        #expect(report.problems.map(\.check) == [.simslim, .config, .manifest, .simctl])
    }
}

/// The texts a user sets simflock up from.
@Suite struct SetupTextsTests {
    @Test func hookBlocksAreTheOnesTheHookExpects() throws {
        for block in [SetupTexts.claudeHooks, SetupTexts.codexHooks] {
            let object = try #require(try JSONSerialization.jsonObject(with: Data(block.utf8)) as? [String: Any])
            let hooks = try #require(object["hooks"] as? [String: Any])
            let sessionEnd = try #require(hooks["SessionEnd"] as? [[String: Any]])
            let entry = try #require((sessionEnd.first?["hooks"] as? [[String: Any]])?.first)
            #expect(entry["command"] as? String == SetupTexts.hookCommand)
        }
        let claude = try #require(try JSONSerialization.jsonObject(with: Data(SetupTexts.claudeHooks.utf8)) as? [String: Any])
        let pre = try #require((claude["hooks"] as? [String: Any])?["PreToolUse"] as? [[String: Any]])
        #expect(pre.first?["matcher"] as? String == "Bash")
    }

    /// The pretty blocks in the user's text are the compact ones.
    @Test func hooksTextHoldsBothBlocks() {
        let squeezed = SetupTexts.hooks.filter { !$0.isWhitespace }
        #expect(squeezed.contains(SetupTexts.claudeHooks.filter { !$0.isWhitespace }))
        #expect(squeezed.contains(SetupTexts.codexHooks.filter { !$0.isWhitespace }))
    }

    @Test func claudePatternsAddOnePerWrapper() {
        #expect(SetupTexts.claudeSandboxPatterns(wrappers: []) == ["simflock *"])
        #expect(SetupTexts.claudeSandboxPatterns(wrappers: AgentRewrite.wrappers) == ["simflock *", "rtk proxy simflock *"])
    }

    @Test func installedWrappersAreTheKnownOnesOnPath() throws {
        let scratch = ScratchFolder()
        let bin = scratch.folder("bin")
        let none = FakeEnvironment(variables: ["PATH": "\(scratch.folder("empty")):\(bin)"])
        #expect(SetupTexts.installedWrappers(environment: none) == [])
        scratch.write("bin/rtk", "#!/bin/sh\n")
        #expect(SetupTexts.installedWrappers(environment: none) == [])
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scratch.path("bin/rtk"))
        #expect(SetupTexts.installedWrappers(environment: none) == [["rtk", "proxy"]])
        #expect(SetupTexts.installedWrappers(environment: FakeEnvironment()) == [])
    }

    @Test func sandboxTextNamesEachAgentsRule() {
        let text = SetupTexts.sandbox(wrappers: [["rtk", "proxy"]])
        #expect(text.contains(#""simflock *", "rtk proxy simflock *""#))
        #expect(text.contains("sandbox.excludedCommands"))
        #expect(text.contains(SetupTexts.codexSandboxRule))
        #expect(text.contains("com.apple.CoreSimulator.simdiskimaged"))
    }

    @Test func sandboxedErrorsSayHowToGetOut() {
        let errors = [
            SandboxErrors.simulatorAccess(tool: "simctl"),
            SandboxErrors.stateFolder("open", path: "/state/state.lock", errno: EPERM),
        ]
        for error in errors {
            #expect(error.message.hasSuffix(SetupTexts.sandboxAllow))
            #expect(error.message.contains("simflock setup --sandbox"))
            #expect(error.message.contains(#""simflock *""#))
            #expect(error.message.contains(SetupTexts.codexSandboxRule))
        }
    }

    @Test func allJoinsEveryPart() {
        let text = SetupTexts.all(wrappers: [])
        #expect(text.contains("Sandbox"))
        #expect(text.contains("Hooks"))
        #expect(text.contains("Stop simulators on quit"))
        #expect(text.contains(".simflock.json"))
    }
}
