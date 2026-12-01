import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 2: each rewritten line of `RewriteTable` run for real in bash and zsh, the original and
/// the rewrite side by side, with a stub `simflock` that records its arguments. The rewrite must
/// add `--agent s1/a1` to each simflock invocation and change nothing else: the same exit status,
/// output and files. Hermetic: a temporary folder, a scrubbed environment whose `PATH` starts
/// with stubs, no real simflock (a line naming a path outside the folder is skipped).
@Suite struct HookShellDifferentialTests {
    static let shells: [(name: String, arguments: [String])] = [
        ("/bin/bash", ["--noprofile", "--norc", "-c"]),
        ("/bin/zsh", ["-f", "-c"]),
    ]

    /// Every rewritten line whose simflock is the stub: on `PATH`, or `./.build/debug/simflock`.
    static let cases = RewriteTable.rewritten.filter { !$0.command.contains("/opt/") }

    /// What one run left behind.
    struct Run: Equatable {
        var status: Int32
        var stdout: String
        var stderr: String
        /// Each simflock invocation's arguments.
        var calls: [[String]]
        /// Every other file in the folder, by relative path, with its contents.
        var files: [String: Data]
    }

    static let stubs: [String: String] = [
        "simflock": #"""
            #!/bin/sh
            { printf 'CALL'; for a in "$@"; do printf '\037%s' "$a"; done; printf '\n'; } >> "$STUB_LOG"
            """#,
        "rtk": "#!/bin/sh\nshift\nexec \"$@\"\n",
        "jq": "#!/bin/sh\ncat >/dev/null\n",
        "xcodebuild": "#!/bin/sh\nexit 0\n",
        "a": "#!/bin/sh\nexit 0\n",
        "b": "#!/bin/sh\nexit 0\n",
    ]

    /// Runs `line` with `shell` in a fresh folder.
    static func run(_ line: String, shell: (name: String, arguments: [String])) throws -> Run {
        let root = ScratchFolder(prefix: "simflock-differential")
        let bin = root.folder("bin")
        let work = root.folder("work")
        _ = root.folder("work/app")
        _ = root.folder("work/.build/debug")
        for (name, script) in stubs {
            let path = "\(bin)/\(name)"
            try Data(script.utf8).write(to: URL(filePath: path))
            chmod(path, 0o755)
        }
        let debug = "\(work)/.build/debug/simflock"
        try Data(stubs["simflock"]!.utf8).write(to: URL(filePath: debug))
        chmod(debug, 0o755)
        let log = root.path("calls.log")
        let result = try FoundationProcessRunner().run(ProcessRequest(
            executable: URL(filePath: shell.name), arguments: shell.arguments + [line],
            environment: ["PATH": "\(bin):/usr/bin:/bin", "HOME": root.path, "STUB_LOG": log, "LANG": "C"],
            timeout: 30, currentDirectory: URL(filePath: work)
        ))
        #expect(!result.timedOut, "\(line)")
        let calls = ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n").map { line in
            line.split(separator: "\u{1F}", omittingEmptySubsequences: false).dropFirst().map(String.init)
        }
        var files: [String: Data] = [:]
        let base = URL(filePath: work)
        if let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let url as URL in walker where (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                let relative = String(url.path(percentEncoded: false).dropFirst(base.path(percentEncoded: false).count))
                files[relative] = try Data(contentsOf: url)
            }
        }
        return Run(status: result.status, stdout: result.stdoutText, stderr: result.stderrText, calls: calls, files: files)
    }

    /// The original run's calls, each simflock `claim`, `release` or `status` with the flag added.
    static func expectedCalls(_ calls: [[String]]) -> [[String]] {
        calls.map { call in
            AgentRewrite.subcommands.contains(call.first ?? "") && !call.contains("--agent") ? call + ["--agent", "s1/a1"] : call
        }
    }

    @Test(arguments: cases)
    func theRewriteAddsTheFlagAndChangesNothingElse(_ test: RewriteTable.Case) throws {
        let rewritten = try #require(test.expected)
        for shell in Self.shells {
            let original = try Self.run(test.command, shell: shell)
            let changed = try Self.run(rewritten, shell: shell)
            let label = "\(shell.name): \(test.command.debugDescription)"
            #expect(changed.status == original.status, "\(label)")
            #expect(changed.stdout == original.stdout, "\(label)")
            #expect(changed.stderr == original.stderr, "\(label)")
            #expect(changed.files == original.files, "\(label)")
            #expect(changed.calls == Self.expectedCalls(original.calls), "\(label): \(original.calls) → \(changed.calls)")
        }
    }

    /// The differential means something: most lines run simflock in both shells.
    @Test func mostLinesInvokeTheStub() throws {
        var invoked: [String: Int] = [:]
        for test in Self.cases {
            for shell in Self.shells where try !Self.run(test.command, shell: shell).calls.isEmpty {
                invoked[shell.name, default: 0] += 1
            }
        }
        for shell in Self.shells {
            #expect((invoked[shell.name] ?? 0) >= Self.cases.count - 4, "\(shell.name): \(invoked[shell.name] ?? 0) of \(Self.cases.count)")
        }
    }
}
