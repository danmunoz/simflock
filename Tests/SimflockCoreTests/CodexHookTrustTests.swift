import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 1: whether Codex's `/hooks` trusted simflock's SessionEnd hook, read from
/// `[hooks.state]` in `~/.codex/config.toml`, and what `doctor` says about it.
@Suite struct CodexHookTrustTests {
    static let simflockHook = #"{"hooks": {"SessionEnd": [{"hooks": [{"type": "command", "command": "simflock hook"}]}]}}"#
    /// Another SessionEnd hook first, so simflock's is group 1.
    static let secondGroup = #"""
        {"hooks": {"SessionEnd": [
          {"hooks": [{"type": "command", "command": "other"}]},
          {"hooks": [{"type": "command", "command": "simflock hook"}]}
        ]}}
        """#
    /// The hash of `setup`'s entry with no matcher, by the formula `hashFollowsCodexsFormula` checks.
    static let setupEntryHash = "sha256:cf56a9f63ff0375e84877fa5306c000f0406f124d3199a03f7e98fcc24a47a70"

    static func bench(hooks: String = simflockHook, config: ((String) -> String)? = nil) -> ClaimBench {
        let bench = ClaimBench()
        bench.scratch.write(".codex/hooks.json", hooks)
        if let config {
            let path = AgentFiles(home: bench.scratch.url).codexHooks.path(percentEncoded: false)
            bench.scratch.write(".codex/config.toml", config(path))
        }
        return bench
    }

    static func table(_ key: String, hash: String = setupEntryHash, enabled: Bool? = nil) -> String {
        "[hooks.state]\n\n[hooks.state.\"\(key)\"]\ntrusted_hash = \"\(hash)\"\n" + (enabled.map { "enabled = \($0)\n" } ?? "")
    }

    static func codexRow(_ report: DoctorReport) -> DoctorReport.SetupRow? { Doc.row(report, .hooks, .codex) }

    static func warnings(_ report: DoctorReport) -> [DoctorReport.Warning] {
        report.warnings.filter { $0.check == "codex_hook_trust" }
    }

    // MARK: The hash and config.toml

    /// The formula reproduced all eight hashes Codex 0.171.0's `/hooks` recorded in the M2.3 spike
    /// (one per event, matcher ""); these vectors are that formula's, for a neutral command with
    /// quotes in it.
    @Test func hashFollowsCodexsFormula() {
        #expect(CodexHookTrust.hash(command: #"/usr/bin/python3 -I /opt/hooks/log.py "end""#, matcher: "")
            == "sha256:bd6876d626a2d51bd3915aa28d6a222a15e640b7ba0d04ba69d376ea3cd34b7f")
        #expect(CodexHookTrust.hash(command: "simflock hook", matcher: nil) == Self.setupEntryHash)
    }

    @Test func aStringEscapesAsSerdeJSONWritesIt() {
        #expect(CodexHookTrust.json("a\"b\\c/é\n\u{1}") == #""a\"b\\c/é\n\u0001""#)
    }

    @Test func bothShapesOfTheStateTableRead() {
        let toml = """
            model = "x"
            [hooks.state]
            "/a/hooks.json:session_end:0:0" = { trusted_hash = "sha256:1" }
            '/b/hooks.json:session_end:0:0' = { trusted_hash = "sha256:2", enabled = false }

            [hooks.state."/c/hooks.json:session_end:0:0"]
            trusted_hash = "sha256:3"

            [hooks.state."/d/hooks.json:session_end:0:0"]
            trusted_hash = "sha256:4"
            enabled = false

            [hooks.state."/e/hooks.json:session_end:0:0"]

            [mcp_servers.x]
            "/f/hooks.json:session_end:0:0" = { trusted_hash = "sha256:5" }
            """
        typealias State = CodexHookTrust.State
        #expect(CodexHookTrust.states(toml: toml) == [
            "/a/hooks.json:session_end:0:0": State(trustedHash: "sha256:1"),
            "/b/hooks.json:session_end:0:0": State(trustedHash: "sha256:2", enabled: false),
            "/c/hooks.json:session_end:0:0": State(trustedHash: "sha256:3"),
            "/d/hooks.json:session_end:0:0": State(trustedHash: "sha256:4", enabled: false),
            "/e/hooks.json:session_end:0:0": State(),
        ])
    }

    @Test func aBasicStringUnescapes() {
        #expect(CodexHookTrust.quoted(#""a\"b\\c" = 1"#)?.value == #"a"b\c"#)
        #expect(CodexHookTrust.quoted("'a\\b'")?.value == "a\\b")
        #expect(CodexHookTrust.quoted("\"open") == nil)
    }

    @Test func theKeyCarriesTheGroupAndHookIndex() {
        let bench = Self.bench(hooks: Self.secondGroup)
        let entries = CodexHookTrust.entries(files: AgentFiles(home: bench.scratch.url))
        #expect(!entries.isEmpty && entries.allSatisfy { $0.key.hasSuffix("/.codex/hooks.json:session_end:1:0") })
        #expect(entries.allSatisfy { $0.hash == Self.setupEntryHash })
    }

    /// An entry with more than `type` and `command` has no hash here, so a record reads as trusted.
    @Test func anEntryWithMoreFieldsIsTrustedOnItsRecordAlone() throws {
        let hooks = #"{"hooks": {"SessionEnd": [{"hooks": [{"type": "command", "command": "simflock hook", "timeout": 5}]}]}}"#
        let report = try Doc.run(Self.bench(hooks: hooks) { Self.table("\($0):session_end:0:0", hash: "sha256:other") })
        #expect(Self.codexRow(report)?.detail == "trusted in Codex's /hooks")
        #expect(Self.warnings(report).isEmpty)
    }

    // MARK: Doctor

    @Test func aTrustedHookIsSetUpWithoutAWarning() throws {
        let report = try Doc.run(Self.bench { Self.table("\($0):session_end:0:0") })
        let row = try #require(Self.codexRow(report))
        #expect(row.state == "set_up" && row.detail == "trusted in Codex's /hooks")
        #expect(Self.warnings(report).isEmpty)
    }

    /// Codex trusts each entry on its own: another event's or another place's record is not simflock's.
    @Test func anUntrustedHookWarns() throws {
        let cases: [ClaimBench] = [
            Self.bench(),
            Self.bench { _ in "model = \"x\"\n" },
            Self.bench { Self.table("\($0):pre_tool_use:0:0") },
            Self.bench(hooks: Self.secondGroup) { Self.table("\($0):session_end:0:0") },
        ]
        for bench in cases {
            let report = try Doc.run(bench)
            let row = try #require(Self.codexRow(report))
            #expect(row.state == "set_up")
            #expect(row.detail == "not trusted in Codex's /hooks yet, so Codex does not run it")
            #expect(try #require(Self.warnings(report).first).message.hasSuffix("In Codex, open /hooks and trust it."))
            #expect(report.isOK)
        }
    }

    @Test func aRecordForAnotherEntryWarns() throws {
        let report = try Doc.run(Self.bench { Self.table("\($0):session_end:0:0", hash: "sha256:other") })
        #expect(Self.codexRow(report)?.detail?.hasPrefix("trusted in Codex's /hooks for another entry") == true)
        #expect(try #require(Self.warnings(report).first).message.hasSuffix("trust it again."))
    }

    @Test func aTurnedOffHookWarns() throws {
        let report = try Doc.run(Self.bench { Self.table("\($0):session_end:0:0", enabled: false) })
        #expect(Self.codexRow(report)?.detail == "turned off in Codex's /hooks, so Codex does not run it")
        #expect(try #require(Self.warnings(report).first).message.hasSuffix("turn it on."))
    }

    @Test func noHookIsNotLookedUp() throws {
        let bench = ClaimBench()
        bench.scratch.write(".codex/hooks.json", "{}\n")
        let report = try Doc.run(bench)
        #expect(Self.codexRow(report)?.state == "not_set_up")
        #expect(Self.warnings(report).isEmpty)
    }
}
