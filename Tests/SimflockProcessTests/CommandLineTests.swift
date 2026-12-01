import Foundation
import SimflockCore
import Testing

/// Tier 2: the built `simflock` binary, run as a separate process.
@Suite struct CommandLineTests {
    static let stubCommands = ["doctor", "uninstall"]

    @Test func badFlagIsUsageOnStderr() throws {
        let result = try SimflockBinary.run(["--no-such-flag"])
        #expect(result.status == 64)
        #expect(result.stdout.isEmpty)
        let object = try SimflockBinary.errorObject(result)
        #expect(object["error"] as? String == "usage")
        #expect(object["action"] as? String == "fix_command")
        #expect((object["message"] as? String)?.contains("--no-such-flag") == true)
        #expect(object["next"] as? String == "simflock --help")
    }

    @Test func badSubcommandFlagPointsAtThatCommandsHelp() throws {
        let result = try SimflockBinary.run(["claim", "base", "--no-such-flag"])
        #expect(result.status == 64)
        let object = try SimflockBinary.errorObject(result)
        #expect(object["error"] as? String == "usage")
        #expect(object["next"] as? String == "simflock claim --help")
    }

    @Test func unknownCommandIsUsage() throws {
        let result = try SimflockBinary.run(["frobnicate"])
        #expect(result.status == 64)
        #expect(try SimflockBinary.errorObject(result)["error"] as? String == "usage")
    }

    @Test(arguments: stubCommands)
    func stubCommandFailsWithInternal(_ command: String) throws {
        let result = try SimflockBinary.run([command])
        #expect(result.status == 1)
        #expect(result.stdout.isEmpty)
        let object = try SimflockBinary.errorObject(result)
        #expect(object["error"] as? String == "internal")
        #expect(object["action"] as? String == "report_bug")
        #expect(object["message"] as? String == "simflock \(command) is not built yet.")
    }

    @Test func versionPrintsTheVersion() throws {
        let result = try SimflockBinary.run(["--version"])
        #expect(result.status == 0)
        #expect(result.stdoutText == SimflockVersion.current + "\n")
        #expect(result.stderr.isEmpty)
    }

    @Test(arguments: [["--help"], ["-h"], ["help"], [], ["claim", "--help"], ["help", "release"]])
    func helpPrintsTextAndExitsZero(_ arguments: [String]) throws {
        let result = try SimflockBinary.run(arguments)
        #expect(result.status == 0)
        #expect(result.stdoutText.contains("USAGE: simflock"))
        #expect(result.stderr.isEmpty)
    }
}

/// Runs the built binary with `SIMFLOCK_HOME` in a fresh temporary folder.
enum SimflockBinary {
    /// Runs `simflock` in a temporary state folder with a config of its own. `simctl` and
    /// SimSlim are `/usr/bin/false`: a command built since its stub test was written never
    /// reaches this Mac's simulators from here.
    static func run(_ arguments: [String], extra: [String: String] = [:]) throws -> ProcessResult {
        let home = FileManager.default.temporaryDirectory.appending(path: "simflock-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let fail = URL(filePath: "/usr/bin/false")
        let hermetic = SimflockLauncher.Hermetic(home: home, config: home.appending(path: "config.json"), simctl: fail, simslim: fail)
        return try SimflockLauncher.run(arguments, hermetic, extra: extra, timeout: 30)
    }

    static func errorObject(_ result: ProcessResult) throws -> [String: Any] {
        let text = result.stderrText
        #expect(text.hasSuffix("\n"))
        #expect(text.dropLast().contains("\n") == false)
        let object = try JSONSerialization.jsonObject(with: result.stderr)
        return try #require(object as? [String: Any])
    }
}
