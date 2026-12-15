import SimflockCore

/// The PreToolUse rewrite's command lines and what each becomes, shared by the grammar tests
/// (tier 1, `HookRewriteTests`) and the shell differential test (tier 2,
/// `HookShellDifferentialTests`), which runs each rewritten pair in bash and zsh.
public enum RewriteTable {
    /// A command line and what the rewrite makes of it; nil: left alone.
    public struct Case: CustomStringConvertible, Sendable {
        public let command: String
        public let expected: String?
        public var description: String { command.debugDescription }

        public init(_ command: String, _ expected: String?) {
            self.command = command
            self.expected = expected
        }
    }

    /// What every rewritten case appends: the agent `s1/a1`.
    public static let flag = " --agent s1/a1"
    static let f = flag

    public static let rewritten: [Case] = [
        // Each subcommand that takes --agent.
        Case("simflock claim", "simflock claim\(f)"),
        Case("simflock claim base", "simflock claim base\(f)"),
        Case("simflock release app --name ui", "simflock release app --name ui\(f)"),
        Case("simflock status", "simflock status\(f)"),
        Case("simflock status --human", "simflock status --human\(f)"),
        // Paths to the binary.
        Case("./.build/debug/simflock claim base", "./.build/debug/simflock claim base\(f)"),
        Case("/opt/homebrew/bin/simflock claim base", "/opt/homebrew/bin/simflock claim base\(f)"),
        // Whitespace and quoting inside the simflock command.
        Case("  simflock   claim   base  ", "  simflock   claim   base\(f)  "),
        Case("simflock\tclaim\tbase", "simflock\tclaim\tbase\(f)"),
        Case("simflock claim base --name 'ui tests'", "simflock claim base --name 'ui tests'\(f)"),
        Case(#"simflock claim base --name "ui tests""#, #"simflock claim base --name "ui tests"\#(f)"#),
        Case(#"simflock claim base --name ui\ tests"#, #"simflock claim base --name ui\ tests\#(f)"#),
        Case(#"simflock claim base --device "iPhone 18 Pro""#, #"simflock claim base --device "iPhone 18 Pro"\#(f)"#),
        // Redirections: the flag goes before them.
        Case("simflock claim base > out.json", "simflock claim base\(f) > out.json"),
        Case("simflock claim base > out.json 2>&1", "simflock claim base\(f) > out.json 2>&1"),
        Case("simflock claim base >out.json 2>/dev/null", "simflock claim base\(f) >out.json 2>/dev/null"),
        Case("simflock claim base &> log", "simflock claim base\(f) &> log"),
        Case("simflock claim base >> log", "simflock claim base\(f) >> log"),
        Case("simflock claim base 2>> log", "simflock claim base\(f) 2>> log"),
        Case("simflock claim base 2>&1 | jq .udid", "simflock claim base\(f) 2>&1 | jq .udid"),
        Case("simflock claim > out.json base", "simflock claim > out.json base\(f)"),
        Case("simflock claim base</dev/null", "simflock claim base\(f)</dev/null"),
        Case("simflock claim base2>&1", "simflock claim base2\(f)>&1"),
        // Pipes and chains.
        Case("simflock claim base | jq .udid", "simflock claim base\(f) | jq .udid"),
        Case("simflock claim base | jq -r '.udid'", "simflock claim base\(f) | jq -r '.udid'"),
        Case("cd app && simflock claim base", "cd app && simflock claim base\(f)"),
        Case("cd /tmp; simflock claim base; echo done", "cd /tmp; simflock claim base\(f); echo done"),
        Case("a && simflock claim base ; b", "a && simflock claim base\(f) ; b"),
        Case("simflock claim base || echo failed", "simflock claim base\(f) || echo failed"),
        Case("simflock claim base&&echo ok", "simflock claim base\(f)&&echo ok"),
        Case("simflock claim base && simflock status", "simflock claim base\(f) && simflock status\(f)"),
        Case("simflock claim base\nsimflock status\n", "simflock claim base\(f)\nsimflock status\(f)\n"),
        Case("simflock claim base &&\n  xcodebuild test", "simflock claim base\(f) &&\n  xcodebuild test"),
        // Assignments and the wrapper list.
        Case("FOO=1 simflock claim base", "FOO=1 simflock claim base\(f)"),
        Case("A=1 B='x y' simflock claim base", "A=1 B='x y' simflock claim base\(f)"),
        Case("rtk proxy simflock claim base", "rtk proxy simflock claim base\(f)"),
        Case("FOO=1 rtk proxy simflock status", "FOO=1 rtk proxy simflock status\(f)"),
        // Comments and line continuations.
        Case("simflock claim base # one simulator", "simflock claim base\(f) # one simulator"),
        Case("simflock claim base #", "simflock claim base\(f) #"),
        Case("# a comment\nsimflock claim base", "# a comment\nsimflock claim base\(f)"),
        Case("simflock claim base \\\n  --name ui", "simflock claim base \\\n  --name ui\(f)"),
        Case("simflock claim base\\\n", "simflock claim base\(f)\\\n"),
        Case("simflock claim base --name a#b", "simflock claim base --name a#b\(f)"),
        // A bystander word that only mentions simflock.
        Case("echo simflock && simflock claim base", "echo simflock && simflock claim base\(f)"),
        // Quoting in the command word: the shell still runs simflock.
        Case("sim'flock' claim base", "sim'flock' claim base\(f)"),
        Case(#""simflock" claim base"#, #""simflock" claim base\#(f)"#),
        Case(#"\simflock claim base"#, #"\simflock claim base\#(f)"#),
        Case(#"FOO="a b" simflock claim base"#, #"FOO="a b" simflock claim base\#(f)"#),
        // A comment character inside quotes; redirections with no space, with a number, quoted.
        Case(#"simflock claim base; echo "x # y""#, #"simflock claim base\#(f); echo "x # y""#),
        Case("simflock claim base>out", "simflock claim base\(f)>out"),
        Case("simflock claim 2>x", "simflock claim\(f) 2>x"),
        Case(#"simflock claim "2">x"#, #"simflock claim "2"\#(f)>x"#),
        Case("simflock claim base >| out", "simflock claim base\(f) >| out"),
        // Help is harmless with --agent; simflock as the second command of a pipe.
        Case("simflock claim --help", "simflock claim --help\(f)"),
        Case("echo hi | simflock claim", "echo hi | simflock claim\(f)"),
        // A glob in an argument (not the command word).
        Case("simflock claim ba*", "simflock claim ba*\(f)"),
    ]

    /// An `--agent` of another session, the value replaced by `s1/a1` and nothing else.
    public static let replaced: [Case] = [
        Case("simflock claim base --agent s2/main", "simflock claim base --agent s1/a1"),
        Case("simflock claim --agent=s2/main base", "simflock claim --agent=s1/a1 base"),
        Case("simflock claim widgets --agent 's2/main' > out.json", "simflock claim widgets --agent s1/a1 > out.json"),
        Case("simflock release --agent s2/main && simflock status", "simflock release --agent s1/a1 && simflock status --agent s1/a1"),
        Case("simflock status --agent s2/a9 --agent s1/a1", "simflock status --agent s1/a1 --agent s1/a1"),
        Case("rtk proxy simflock claim --agent s2/main base # again", "rtk proxy simflock claim --agent s1/a1 base # again"),
    ]

    public static let leftAlone: [Case] = [
        // Not simflock, or simflock only as an argument.
        Case("", nil),
        Case("   ", nil),
        Case("git status", nil),
        Case("echo simflock claim", nil),
        Case("echo 'simflock claim base'", nil),
        Case(#"git commit -m "simflock claim""#, nil),
        Case(#"git commit -m "fix: simflock claim base" && git push"#, nil),
        Case("grep -r simflock .", nil),
        Case("cat simflock", nil),
        Case("simflock-testhelper hold 5", nil),
        Case("mysimflock claim base", nil),
        Case("/opt/simflock/bin/tool claim", nil),
        // simflock with a subcommand that takes no --agent, or none.
        Case("simflock", nil),
        Case("simflock hook", nil),
        Case("simflock doctor --fix", nil),
        Case("simflock setup --recommended", nil),
        Case("simflock uninstall --yes", nil),
        Case("simflock --version", nil),
        Case("simflock --help claim", nil),
        Case("simflock Claim base", nil),
        // Already has this session's --agent, one that does not read, or ends options.
        Case("simflock claim base --agent s1/a1", nil),
        Case("simflock claim base --agent s1/main", nil),
        Case("simflock claim --agent=s1/a2 base", nil),
        Case("simflock claim base --agent s2", nil),
        Case("simflock claim base --agent", nil),
        Case("simflock claim base --agent s2/main --agent s2", nil),
        Case("simflock claim -- base", nil),
        Case("simflock claim -- --agent s2/main", nil),
        // Wrappers and prefixes not on the list.
        Case("command simflock claim base", nil),
        Case("exec simflock claim base", nil),
        Case("env FOO=1 simflock claim base", nil),
        Case("time simflock claim base", nil),
        Case("nohup simflock claim base", nil),
        Case("sudo simflock claim base", nil),
        Case("rtk simflock status", nil),
        Case("rtk run simflock status", nil),
        Case("xargs simflock release", nil),
        Case("echo base | xargs simflock claim", nil),
        Case("bash -c 'simflock claim base'", nil),
        Case(#"sh -c "simflock claim base""#, nil),
        Case("eval simflock claim base", nil),
        Case("if simflock status; then echo ok; fi", nil),
        Case("! simflock status", nil),
        // Expansions and substitutions anywhere on the line.
        Case("$(simflock claim base)", nil),
        Case("UDID=$(simflock claim base | jq -r .udid)", nil),
        Case("echo `simflock claim base`", nil),
        Case("simflock claim $SET", nil),
        Case("simflock claim ${SET}", nil),
        Case(#"simflock claim base --name "$NAME""#, nil),
        Case(#"simflock claim base --name "a\"b""#, nil),
        Case("cd $HOME && simflock claim base", nil),
        Case("simflock claim base; echo $?", nil),
        // Subshells, groups by parentheses, process substitution, arrays.
        Case("(simflock claim base)", nil),
        Case("(cd app && simflock claim base)", nil),
        Case("diff <(simflock status) x", nil),
        Case("simflock claim base > >(tee log)", nil),
        Case("a=(1 2) simflock claim base", nil),
        // Here-documents and here-strings.
        Case("cat <<EOF\nsimflock claim base\nEOF", nil),
        Case("simflock claim base <<< x", nil),
        Case("simflock claim base <<-EOF\nx\nEOF", nil),
        // Background, case, syntax errors.
        Case("simflock claim base &", nil),
        Case("simflock claim base & simflock status", nil),
        Case("case x in a) simflock claim;; esac", nil),
        Case("simflock claim base &&", nil),
        Case("simflock claim base |", nil),
        Case("&& simflock claim base", nil),
        Case("; simflock claim base", nil),
        Case("simflock claim base ;; x", nil),
        Case("simflock claim base >", nil),
        Case("simflock claim base > # x", nil),
        Case("simflock claim base && ; x", nil),
        Case("simflock claim 'base", nil),
        Case(#"simflock claim "base"#, nil),
        Case("simflock claim base\\", nil),
        Case("simflock claim {fd}>log", nil),
        // Control characters.
        Case("simflock claim base\r", nil),
        Case("simflock claim base\u{0}", nil),
        Case("simflock claim 'ba\u{1b}se'", nil),
        // ANSI-C quoting, reserved words, groups (zsh ends a group at a bare `}`).
        Case("simflock claim $'base'", nil),
        Case("time simflock claim base", nil),
        Case("coproc simflock claim base", nil),
        Case("repeat 2 simflock status", nil),
        Case("[[ -x simflock ]] && simflock claim base", nil),
        Case("{ cd app; simflock claim base; }", nil),
        Case("{ cd app; simflock claim base }", nil),
        Case("function f { true; simflock claim base }", nil),
        Case("while true; do simflock claim base; done", nil),
        Case("for x in a b; do simflock claim base; done", nil),
        Case("if true; then\nsimflock claim base\nfi", nil),
        Case("if true\nthen\nsimflock claim base\nfi", nil),
        Case("true; then simflock claim base", nil),
        // Exactly --agent=, a subcommand that is not one, help before the subcommand.
        Case("simflock claim base --agent=", nil),
        Case("simflock help claim", nil),
        // A command word the shell may expand: globs, a leading tilde.
        Case("*/simflock claim base", nil),
        Case("simf?ock claim base", nil),
        Case("[s]imflock claim base", nil),
        Case("~/bin/simflock release", nil),
        // Brace expansion anywhere.
        Case("simflock claim {a,b}", nil),
        Case("simflock claim base{1,2}", nil),
        // zsh's clobber redirections.
        Case("simflock claim base >! out", nil),
        Case("simflock claim base >>! out", nil),
        Case("simflock claim base &>! out", nil),
        Case("simflock claim base &>>! out", nil),
        // Shells disagree: bash 3.2 (macOS's /bin/bash) lacks `|&` and `&>>`; zsh reads `10>x`
        // as an argument and a redirection.
        Case("simflock claim base |& tee log", nil),
        Case("simflock claim base &>> log", nil),
        Case("simflock claim 10>x", nil),
    ]
}
