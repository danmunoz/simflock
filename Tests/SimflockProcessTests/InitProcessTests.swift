import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// `simflock init`, headless, in scratch repositories built with the real `git`, against the fake
/// `simctl` (tier 2).
@Suite struct InitProcessTests {
    let world: CommandWorld
    let scratch = ScratchFolder(prefix: "simflock-init")

    init() throws {
        world = try CommandWorld()
    }

    @discardableResult
    func git(_ arguments: [String], in relative: String = "") throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/git")
        process.arguments = ["-c", "init.defaultBranch=main"] + arguments
        process.currentDirectoryURL = URL(filePath: scratch.path(relative), directoryHint: .isDirectory)
        process.environment = [
            "PATH": "/usr/bin:/bin", "HOME": scratch.path, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.invalid",
            "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.invalid",
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "git \(arguments.joined(separator: " "))")
        return process.terminationStatus
    }

    /// `app` with one commit and a linked worktree `wt`.
    func repository() throws {
        scratch.folder("app")
        try git(["init", "-q"], in: "app")
        try git(["commit", "-q", "--allow-empty", "-m", "init"], in: "app")
        try git(["worktree", "add", "-q", "../wt", "-b", "wt"], in: "app")
    }

    func run(_ arguments: [String], in relative: String = "wt") throws -> ProcessResult {
        try world.run(arguments, in: URL(filePath: scratch.path(relative), directoryHint: .isDirectory))
    }

    func object(_ result: ProcessResult) throws -> [String: Any] {
        #expect(result.status == 0, "\(result.stderrText)")
        return try #require(try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
    }

    func read(_ relative: String) -> String? {
        try? String(contentsOfFile: scratch.path(relative), encoding: .utf8)
    }

    @Test func aLinkedWorktreeWritesTheMainWorktreesFileAndAClaimTakesIt() throws {
        try repository()
        let result = try object(run(["init", "--device", "iPhone 18 Pro Max", "--runtime", "27.2"]))
        #expect(result["location"] as? String == "main")
        #expect(result["result"] as? String == "written")
        #expect(result["file"] as? String == scratch.path("app/.simflock.json"))
        #expect(read("app/.simflock.json") == "{\n  \"device\": \"iPhone 18 Pro Max\",\n  \"runtime\": \"27.2\"\n}\n")
        #expect(read("wt/.simflock.json") == nil)
        #expect(read("app/.simflock.json.bak") == nil)

        let claim = try object(run(["claim"]))
        #expect(claim["device"] as? String == "iPhone 18 Pro Max")
        let plain = try #require(world.events().last { $0["event"] as? String == "claim" })
        #expect(plain["manifestDiffers"] == nil, "a plain claim follows the manifest")

        // An agent following the project's own constants, which have moved on.
        _ = try object(run(["claim", "--device", "iPhone 18 Pro", "--name", "second"]))
        let drift = try #require(world.events().last { $0["event"] as? String == "claim" })
        let differs = try #require(drift["manifestDiffers"] as? [String: Any])
        #expect(differs["file"] as? String == scratch.path("app/.simflock.json"))
        let device = try #require(differs["device"] as? [String: String])
        #expect(device["manifest"] == "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro-Max")
        #expect(device["flag"] == CommandWorld.deviceType)
        #expect(differs["runtime"] == nil)
    }

    @Test func hereWritesTheCheckoutsOwnFile() throws {
        try repository()
        let result = try object(run(["init", "--here", "--device", "iPhone 18 Pro Max"]))
        #expect(result["location"] as? String == "here")
        #expect(read("wt/.simflock.json") == "{\n  \"device\": \"iPhone 18 Pro Max\"\n}\n")
        #expect(read("app/.simflock.json") == nil)
    }

    @Test func theSameCommandTwiceIsUnchanged() throws {
        try repository()
        let arguments = ["init", "--device", "iPhone 18 Pro Max", "--runtime", "27.2"]
        #expect(try object(run(arguments))["result"] as? String == "written")
        let before = read("app/.simflock.json")
        let again = try object(run(arguments))
        #expect(again["result"] as? String == "unchanged")
        #expect((again["next"] as? [String])?.isEmpty == true)
        #expect(read("app/.simflock.json") == before)
    }

    @Test func dryRunAnUninstalledDeviceAndNoFlagWriteNothing() throws {
        try repository()
        let dry = try object(run(["init", "--device", "iPhone 18 Pro Max", "--dry-run"]))
        #expect(dry["result"] as? String == "would_write")

        let bad = try run(["init", "--device", "iPhone 99"])
        #expect(bad.status == ErrorID.usage.exitCode)
        let error = try #require(try JSONSerialization.jsonObject(with: bad.stderr) as? [String: Any])
        #expect(error["error"] as? String == "usage")
        #expect(error["next"] as? String == "simflock init --help")

        let none = try object(run(["init"]))
        #expect(none["result"] as? String == "unchanged")
        #expect((none["next"] as? [String])?.first?.contains("simflock init --device") == true)

        #expect(read("app/.simflock.json") == nil)
        #expect(read("wt/.simflock.json") == nil)
    }

    @Test func anInvalidManifestIsReportedAndUntouched() throws {
        try repository()
        let text = "{\"device\": \"iPhone 18 Pro\", \"locale\": \"fr_FR\"}\n"
        try Data(text.utf8).write(to: URL(filePath: scratch.path("app/.simflock.json")))
        let result = try run(["init", "--runtime", "27.2"])
        #expect(result.status == ErrorID.manifestInvalid.exitCode)
        #expect(result.stderrText.contains("locale"))
        #expect(read("app/.simflock.json") == text)
    }
}
