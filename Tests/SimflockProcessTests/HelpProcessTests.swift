import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Every `--help`, from the built binary (tier 2).
@Suite struct HelpProcessTests {
    /// Every command's `--help` and the root's, byte for byte at 100 columns. To re-record after
    /// changing a help text: `SIMFLOCK_RECORD_HELP=1 swift test --filter helpMatchesItsSnapshot`.
    @Test(arguments: ["simflock", "claim", "release", "status", "doctor", "setup", "init", "hook", "uninstall"])
    func helpMatchesItsSnapshot(_ command: String) throws {
        let arguments = command == "simflock" ? ["--help"] : [command, "--help"]
        let result = try SimflockBinary.run(arguments, extra: ["COLUMNS": "100"])
        #expect(result.status == 0)
        #expect(result.stderr.isEmpty)
        let fixture = Fixture.url("help/\(command).txt")
        if ProcessInfo.processInfo.environment["SIMFLOCK_RECORD_HELP"] == "1" {
            try result.stdout.write(to: fixture)
        }
        #expect(result.stdoutText == Fixture.text("help/\(command).txt"))
    }

    /// `--agent` is the hook's: accepted, never shown.
    @Test(arguments: [["--help"], ["claim", "--help"], ["release", "--help"], ["status", "--help"], ["help", "claim"]])
    func helpNeverShowsAgent(_ arguments: [String]) throws {
        let result = try SimflockBinary.run(arguments)
        #expect(result.status == 0)
        #expect(!result.stdoutText.contains("--agent"))
        #expect(!result.stdoutText.contains("session/agent"))
    }
}
