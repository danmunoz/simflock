/// The PreToolUse rewrite: `--agent <session>/<agent>` appended to each `simflock claim`,
/// `release` or `status` in a Bash command.
public enum AgentRewrite {
    /// The subcommands that take `--agent`.
    public static let subcommands: Set<String> = ["claim", "release", "status"]

    /// Wrappers that run the rest of the line as a command, as word sequences.
    public static let wrappers: [[String]] = [["rtk", "proxy"]]

    /// Words bash or zsh reads as reserved at the start of a command: a line with one there is a
    /// compound command (`if`, a loop, a function, `time`, …) and is left alone.
    public static let reservedWords: Set<String> = [
        "if", "then", "elif", "else", "fi", "for", "while", "until", "do", "done", "case", "esac", "select",
        "function", "time", "coproc", "!", "[[", "]]", "{", "}", "in",
        "repeat", "foreach", "end",
    ]

    /// `command` with `--agent <agent>` inserted after the last argument of each simflock
    /// simple command that takes it, before its redirections and any comment; the rest of the
    /// line byte for byte. Nil when nothing changes: no such simflock command, one that already
    /// has `--agent` or `--`, a line `ShellLine` does not read, a line with a reserved word
    /// starting a command, or a command word the shell may expand (a glob character, a leading
    /// `~`).
    public static func rewrite(_ command: String, agent: AgentArgument) -> String? {
        // A leading '-' would read as a flag to ArgumentParser.
        guard !agent.session.hasPrefix("-"), let line = ShellLine(command) else { return nil }
        for simple in line.commands {
            let words = simple.words
            let start = words.firstIndex { !$0.isAssignment } ?? words.endIndex
            for word in [words.first, start < words.endIndex ? words[start] : nil].compactMap({ $0 })
            where !word.quoted && reservedWords.contains(word.value) {
                return nil
            }
            if start < words.endIndex, words[start].unquotedGlob || words[start].raw.first == UInt8(ascii: "~") {
                return nil
            }
        }
        let insertion = Array(" --agent \(agent)".utf8)
        let offsets = line.commands.compactMap(insertionOffset)
        guard !offsets.isEmpty else { return nil }
        var bytes = line.bytes
        for offset in offsets.sorted(by: >) {
            bytes.insert(contentsOf: insertion, at: offset)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// True when `command` runs `simflock claim` in any of its simple commands, as the rewrite
    /// reads them (wrappers included). Unlike `rewrite`, a compound line counts: nothing is
    /// inserted, the caller only changes the tool call around it.
    public static func runsClaim(_ command: String) -> Bool {
        guard let line = ShellLine(command) else { return false }
        return line.commands.contains { simflockSubcommand($0, afterReservedWords: true)?.name == "claim" }
    }

    /// The simflock subcommand a simple command runs, with the index of its word, or nil.
    /// `afterReservedWords` reads past leading reserved words (`then`, `do`, `!`, …) first.
    static func simflockSubcommand(
        _ command: ShellLine.Command, afterReservedWords: Bool = false
    ) -> (name: String, index: Int)? {
        let words = command.words
        var start = words.startIndex
        while afterReservedWords, start < words.endIndex, !words[start].quoted, reservedWords.contains(words[start].value) {
            start += 1
        }
        var index = words[start...].firstIndex { !$0.isAssignment } ?? words.endIndex
        for wrapper in wrappers where words[index...].map(\.value).starts(with: wrapper) {
            index += wrapper.count
            break
        }
        guard index + 1 < words.count, !words[index].unquotedGlob, words[index].raw.first != UInt8(ascii: "~"),
              isSimflock(words[index].value)
        else { return nil }
        return (words[index + 1].value, index + 1)
    }

    /// Where `--agent` goes in `command`, or nil when it is not a simflock command to rewrite.
    static func insertionOffset(_ command: ShellLine.Command) -> Int? {
        let words = command.words
        guard let (name, index) = simflockSubcommand(command), subcommands.contains(name) else { return nil }
        let arguments = words[(index + 1)...].map(\.value)
        guard !arguments.contains(where: { $0 == "--" || $0 == "--agent" || $0.hasPrefix("--agent=") }) else { return nil }
        return words[words.count - 1].end
    }

    /// `simflock`, or a path whose last component is `simflock`.
    static func isSimflock(_ word: String) -> Bool {
        word == "simflock" || word.hasSuffix("/simflock")
    }
}
