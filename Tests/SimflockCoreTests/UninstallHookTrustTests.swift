import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 1: `uninstall` takes Codex's `/hooks` trust of simflock's SessionEnd hook out of
/// `~/.codex/config.toml`, and only that, so a `setup` after it is asked about again in Codex.
@Suite struct UninstallHookTrustTests {
    static let setupHash = CodexHookTrustTests.setupEntryHash

    static func hooksPath(_ bench: ClaimBench) -> String {
        AgentFiles(home: bench.scratch.url).codexHooks.path(percentEncoded: false)
    }

    /// The owner's config.toml: simflock's record among others that are not simflock's.
    static func config(hooks: String, simflock: String) -> String {
        """
        model = "gpt-5"

        [projects."/Users/me/Repos/app"]
        trust_level = "trusted"

        [hooks.state]

        [hooks.state."\(hooks):pre_tool_use:0:0"]
        trusted_hash = "\(setupHash)"

        \(simflock)[hooks.state."\(hooks):session_end:1:0"]
        trusted_hash = "sha256:another"

        [hooks.state."/Users/me/Repos/app/.codex/hooks.json:session_end:0:0"]
        trusted_hash = "\(setupHash)"

        # Codex's plugin hooks
        [hooks.state."vercel@claude-plugins-official:hooks/hooks.json:session_end:0:0"]
        trusted_hash = "sha256:plugin"

        [mcp_servers.matte]
        command = "matte"

        """
    }

    static func record(_ key: String, hash: String = setupHash, enabled: Bool? = nil) -> String {
        "[hooks.state.\"\(key)\"]\ntrusted_hash = \"\(hash)\"\n" + (enabled.map { "enabled = \($0)\n" } ?? "") + "\n"
    }

    static func read(_ bench: ClaimBench, _ relative: String = ".codex/config.toml") throws -> String {
        try String(contentsOfFile: bench.scratch.path(relative), encoding: .utf8)
    }

    // MARK: Through uninstall

    /// The case the owner met: after `uninstall` and `setup`, Codex ran the hook on the old trust.
    @Test func simflocksRecordGoesWithABakCopyAndEveryOtherLineStays() throws {
        let bench = Un.bench()
        Un.setUp(bench)
        let path = Self.hooksPath(bench)
        let before = Self.config(hooks: path, simflock: Self.record("\(path):session_end:0:0", enabled: false))
        bench.scratch.write(".codex/config.toml", before)
        let report = try Un.run(bench)
        let item = try #require(Un.item(report, "hook_trust", .codex))
        #expect(item.result == "removed" && item.lines == ["remove [hooks.state.\"\(path):session_end:0:0\"]"])
        #expect(try Self.read(bench) == Self.config(hooks: path, simflock: ""))
        #expect(try Self.read(bench, ".codex/config.toml.bak") == before)
        #expect(Un.item(report, "hooks", .codex)?.result == "removed")
        // A `setup` now writes a hook that Codex has not trusted: setup and doctor say to trust it.
        #expect(CodexHookTrust.read(files: AgentFiles(home: bench.scratch.url), hooks: SetupTexts.codexHooks) == .untrusted)
    }

    /// `hooks.json` without the hook (`setup --remove` ran, or it was edited by hand): the record
    /// is still found by the hash of `setup`'s entry.
    @Test func aRecordLeftAfterTheHookWentIsFoundByItsHash() throws {
        let bench = Un.bench()
        bench.scratch.write(".codex/hooks.json", "{}\n")
        let path = Self.hooksPath(bench)
        bench.scratch.write(".codex/config.toml", Self.config(hooks: path, simflock: Self.record("\(path):session_end:0:0")))
        let report = try Un.run(bench)
        #expect(Un.item(report, "hook_trust", .codex)?.result == "removed")
        #expect(try Self.read(bench) == Self.config(hooks: path, simflock: ""))
    }

    /// An entry with more than `setup` writes has another hash: its record goes by its place.
    @Test func anEntryOfItsOwnShapeLosesTheRecordAtItsPlace() throws {
        let bench = Un.bench()
        let hooks = #"{"hooks": {"SessionEnd": [{"hooks": [{"type": "command", "command": "other"}]}, "#
            + #"{"hooks": [{"type": "command", "command": "simflock hook", "timeout": 5}]}]}}"#
        bench.scratch.write(".codex/hooks.json", hooks)
        let path = Self.hooksPath(bench)
        bench.scratch.write(".codex/config.toml", Self.record("\(path):session_end:1:0", hash: "sha256:own")
            + Self.record("\(path):session_end:0:0", hash: "sha256:other"))
        let report = try Un.run(bench)
        #expect(Un.item(report, "hook_trust", .codex)?.result == "removed")
        #expect(try Self.read(bench) == Self.record("\(path):session_end:0:0", hash: "sha256:other"))
        #expect(try Self.read(bench, ".codex/hooks.json").contains("other"))
    }

    @Test func aLinkedHooksFileLosesTheRecordUnderTheFileItPointsAt() throws {
        let bench = Un.bench()
        bench.scratch.write("dotfiles/codex/hooks.json", #"{"hooks": {"SessionEnd": [{"hooks": [{"type": "command", "command": "simflock hook"}]}]}}"#)
        bench.scratch.folder(".codex")
        bench.scratch.link(".codex/hooks.json", to: bench.scratch.path("dotfiles/codex/hooks.json"))
        let resolved = AgentFiles(home: bench.scratch.url).codexHooks.resolvingSymlinksInPath().path(percentEncoded: false)
        bench.scratch.write(".codex/config.toml", Self.record("\(resolved):session_end:0:0"))
        let report = try Un.run(bench)
        #expect(Un.item(report, "hook_trust", .codex)?.result == "removed")
        #expect(try Self.read(bench) == "")
    }

    @Test func aDryRunListsTheRecordAndChangesNothing() throws {
        let bench = Un.bench()
        Un.setUp(bench)
        let path = Self.hooksPath(bench)
        let before = Self.config(hooks: path, simflock: Self.record("\(path):session_end:0:0"))
        bench.scratch.write(".codex/config.toml", before)
        let report = try Un.run(bench, .init(dryRun: true))
        #expect(Un.item(report, "hook_trust", .codex)?.result == "would_remove")
        let text = report.text(home: "/Users/tester", width: 78)
        #expect(text.contains("Codex hook trust in /hooks") && text.contains(bench.scratch.path(".codex/config.toml")) && text.contains(": remove"))
        #expect(try Self.read(bench) == before)
        #expect(!Un.exists(bench, ".codex/config.toml.bak"))
    }

    @Test func keepingCodexsSettingsKeepsTheRecordToo() throws {
        let bench = Un.bench()
        Un.setUp(bench)
        let path = Self.hooksPath(bench)
        let before = Self.config(hooks: path, simflock: Self.record("\(path):session_end:0:0"))
        bench.scratch.write(".codex/config.toml", before)
        let report = try Un.run(bench) { _ in .init(proceed: true, settings: [.claude]) }
        #expect(Un.item(report, "hook_trust", .codex)?.result == "declined")
        #expect(try Self.read(bench) == before)
        #expect(!Un.exists(bench, ".codex/config.toml.bak"))
    }

    @Test func withNoConfigFileThereIsNothingToRemoveAndNoFileIsMade() throws {
        let bench = Un.bench()
        Un.setUp(bench)
        let report = try Un.run(bench)
        #expect(Un.item(report, "hook_trust", .codex)?.result == "unchanged")
        #expect(!Un.exists(bench, ".codex/config.toml"))
        #expect(report.result == .done)
    }

    @Test func aConfigFileWithNoRecordOfSimflocksIsUntouched() throws {
        let bench = Un.bench()
        Un.setUp(bench)
        let before = Self.config(hooks: Self.hooksPath(bench), simflock: "")
        bench.scratch.write(".codex/config.toml", before)
        let report = try Un.run(bench)
        #expect(Un.item(report, "hook_trust", .codex)?.result == "unchanged")
        #expect(try Self.read(bench) == before)
        #expect(!Un.exists(bench, ".codex/config.toml.bak"))
    }

    // MARK: The edit

    @Test func theInlineShapeLosesOnlyItsLine() {
        let toml = """
            [hooks.state]
            "/h/hooks.json:session_end:0:0" = { trusted_hash = "\(Self.setupHash)" }
            '/h/hooks.json:session_end:1:0' = { trusted_hash = "sha256:other" }
            [mcp_servers.x]
            "/h/hooks.json:session_end:0:0" = 1

            """
        let edited = CodexHookTrust.removeRecords(toml, keys: ["/h/hooks.json:session_end:0:0"])
        #expect(edited.text == """
            [hooks.state]
            '/h/hooks.json:session_end:1:0' = { trusted_hash = "sha256:other" }
            [mcp_servers.x]
            "/h/hooks.json:session_end:0:0" = 1

            """)
        #expect(edited.lines == [#"remove "/h/hooks.json:session_end:0:0" under [hooks.state]"#])
    }

    @Test func aRecordAtTheEndKeepsTheFilesLastLineBreak() {
        let toml = "model = \"x\"\n\n[hooks.state.\"/h/hooks.json:session_end:0:0\"]\ntrusted_hash = \"sha256:1\"\n"
        #expect(CodexHookTrust.removeRecords(toml, keys: ["/h/hooks.json:session_end:0:0"]).text == "model = \"x\"\n")
        #expect(CodexHookTrust.removeRecords(toml, keys: []).text == toml)
    }

    @Test func onlySessionEndKeysUnderTheHooksFileWithSetupsHashAreSimflocks() {
        let files = AgentFiles(home: URL(filePath: "/nonexistent-home"))
        let path = files.codexHooks.path(percentEncoded: false)
        let toml = [
            "\(path):session_end:0:0", "\(path):session_end:3:1", "\(path):pre_tool_use:0:0", "\(path):session_end:x:0",
            "/elsewhere/hooks.json:session_end:0:0",
        ].map { Self.record($0) }.joined() + Self.record("\(path):session_end:2:0", hash: "sha256:other")
        #expect(CodexHookTrust.simflockKeys(files: files, toml: toml) == ["\(path):session_end:0:0", "\(path):session_end:3:1"])
    }
}
