/// The PreToolUse rewrite: `--agent <session>/<agent>` appended to each `simflock claim`,
/// `release` or `status` in a Bash command, or put in place of an `--agent` of another session.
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
    /// line byte for byte. Nil when nothing changes: no such simflock command, one with `--`, a
    /// line `ShellLine` does not read, a line with a reserved word starting a command, or a
    /// command word the shell may expand (a glob character, a leading `~`).
    ///
    /// Only the hook writes `--agent`, so one already there was copied: from an earlier tool
    /// call, a background-task notice or an error. One of another session (copied after a
    /// `/clear`, M3.5) gets `agent` in its place: kept, its claim would belong to the ended
    /// session, which no later SessionEnd releases. One of this session is left as it is, and so
    /// is one that does not read as `<session>/<agent>` (the command fails on it).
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
        let edits = line.commands.flatMap { edits($0, agent: agent) }
        guard !edits.isEmpty else { return nil }
        var bytes = line.bytes
        for edit in edits.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            bytes.replaceSubrange(edit.range, with: edit.bytes)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// A change to the line's bytes: `bytes` in place of `range` (empty for an insertion).
    struct Edit: Equatable {
        var range: Range<Int>
        var bytes: [UInt8]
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

    /// The changes `command` needs: `--agent` inserted after its last word when it has none, or
    /// each `--agent` value of another session replaced. None when it is not a simflock command
    /// to rewrite, has `--`, or has an `--agent` with no value or one that does not read.
    static func edits(_ command: ShellLine.Command, agent: AgentArgument) -> [Edit] {
        let words = command.words
        guard let (name, index) = simflockSubcommand(command), subcommands.contains(name) else { return [] }
        let arguments = (index + 1)..<words.count
        guard !arguments.contains(where: { words[$0].value == "--" }) else { return [] }
        let flags = arguments.filter { words[$0].value == "--agent" || words[$0].value.hasPrefix("--agent=") }
        guard !flags.isEmpty else {
            let end = words[words.count - 1].end
            return [Edit(range: end..<end, bytes: Array(" --agent \(agent)".utf8))]
        }
        var edits: [Edit] = []
        for flag in flags {
            let joined = words[flag].value != "--agent"
            let valueIndex = joined ? flag : flag + 1
            guard valueIndex < words.count else { return [] }
            let text = joined ? String(words[flag].value.dropFirst("--agent=".count)) : words[valueIndex].value
            guard let given = try? AgentArgument(parsing: text) else { return [] }
            guard given.session != agent.session else { continue }
            let word = words[valueIndex]
            edits.append(Edit(range: word.start..<word.end, bytes: Array("\(joined ? "--agent=" : "")\(agent)".utf8)))
        }
        return edits
    }

    /// `simflock`, or a path whose last component is `simflock`.
    static func isSimflock(_ word: String) -> Bool {
        word == "simflock" || word.hasSuffix("/simflock")
    }
}
