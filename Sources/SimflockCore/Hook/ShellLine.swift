/// A conservative reading of the shell command a Bash tool call runs, for the PreToolUse hook's
/// `--agent` rewrite.
///
/// It splits a command line into simple commands and their argument words, and gives up
/// (`parse` returns nil) on anything whose word or command boundaries it cannot be sure of: the
/// rewrite must never change the meaning of a command it does not fully understand. What it
/// reads:
///
/// - Words of plain characters, `\`-escapes, `'…'` and `"…"` (a double-quoted part holding no
///   `$`, `` ` `` or `\`). A backslash-newline outside quotes is a line continuation.
/// - Separators `;`, newline, `&&`, `||`, `|`.
/// - Redirections `<`, `>`, `>>`, `>|`, `<>`, `<&`, `>&`, `&>`, with an optional one-digit file
///   descriptor number (`2>&1`), each followed by its target word.
/// - Comments: `#` at the start of a word, to the end of the line.
///
/// It gives up on: `$` and `` ` `` outside single quotes (expansions and command substitutions),
/// `(` and `)` (subshells, process substitution, arrays, `case` patterns), `{` and `}` outside
/// quotes (groups, which zsh closes at a bare `}`; brace expansion; `{name}>` descriptors), `<<`
/// and `<<<` (here-documents and here-strings), zsh's `>!`, `>>!`, `&>!` and `&>>!`, `|&` and
/// `&>>` (not in bash 3.2), a descriptor number of two digits or more, a lone `&`
/// (background), `;;`, an empty command between separators, a separator or redirection with
/// nothing after it, an unterminated quote, a control character other than tab and newline, and a
/// line longer than `maxBytes`. Reserved words and globs are the caller's (`AgentRewrite`).
///
/// The agent runs the line in the user's shell: bash or zsh (zsh on macOS by default), so every
/// rule holds for both.
struct ShellLine {
    /// A command line longer than this is left alone, unread.
    static let maxBytes = 64 * 1024

    struct Word: Equatable {
        /// The word after quote removal.
        var value: String
        var start: Int
        /// Byte offset just past its last byte (a trailing line continuation not included).
        var end: Int
        var raw: [UInt8]
        /// Some part of it was quoted or escaped: never a reserved word.
        var quoted = false
        /// It holds `*`, `?`, `[` or `]` outside quotes: the shell may expand it.
        var unquotedGlob = false
    }

    /// One simple command: its words in order, without redirections and their targets.
    struct Command: Equatable {
        var words: [Word] = []
        /// True until it has a word or a redirection.
        var isEmpty = true
    }

    let bytes: [UInt8]
    let commands: [Command]

    /// Nil when the line holds anything the grammar above does not cover.
    init?(_ line: String) {
        let bytes = Array(line.utf8)
        guard bytes.count <= Self.maxBytes, let commands = Self.parse(bytes) else { return nil }
        self.bytes = bytes
        self.commands = commands
    }

    private static let space = UInt8(ascii: " "), tab = UInt8(ascii: "\t"), newline = UInt8(ascii: "\n")
    private static let semicolon = UInt8(ascii: ";"), ampersand = UInt8(ascii: "&"), bar = UInt8(ascii: "|")
    private static let less = UInt8(ascii: "<"), greater = UInt8(ascii: ">"), hash = UInt8(ascii: "#")
    private static let backslash = UInt8(ascii: "\\"), single = UInt8(ascii: "'"), double = UInt8(ascii: "\"")
    private static let dollar = UInt8(ascii: "$"), backtick = UInt8(ascii: "`")
    private static let open = UInt8(ascii: "("), close = UInt8(ascii: ")")
    private static let brace = UInt8(ascii: "{"), closingBrace = UInt8(ascii: "}"), bang = UInt8(ascii: "!")

    /// Bytes that end a word.
    private static func endsWord(_ byte: UInt8) -> Bool {
        byte == space || byte == tab || byte == newline || byte == semicolon || byte == ampersand || byte == bar
            || byte == less || byte == greater
    }

    private static func parse(_ b: [UInt8]) -> [Command]? {
        var commands: [Command] = []
        var current = Command()
        var wantTarget = false
        // Set after `&&`, `||` and `|`; newlines may come first.
        var wantCommand = false
        var i = 0
        let n = b.count

        func at(_ index: Int) -> UInt8? { index < n ? b[index] : nil }

        /// Ends the current simple command at a separator; nil when that is a syntax error.
        func finish(allowEmpty: Bool) -> Bool {
            if wantTarget { return false }
            if current.isEmpty {
                return allowEmpty
            }
            commands.append(current)
            current = Command()
            return true
        }

        while i < n {
            let c = b[i]
            switch c {
            case space, tab:
                i += 1
            case backslash where at(i + 1) == newline:
                i += 2
            case newline:
                guard finish(allowEmpty: true) else { return nil }
                i += 1
            case semicolon:
                guard at(i + 1) != semicolon, !wantCommand, finish(allowEmpty: false) else { return nil }
                i += 1
            case ampersand:
                if at(i + 1) == ampersand {
                    guard !wantCommand, finish(allowEmpty: false) else { return nil }
                    wantCommand = true
                    i += 2
                } else if at(i + 1) == greater {
                    // Not `&>>` (bash 3.2 reads it as `&` then `>>`) nor zsh's `&>!`.
                    guard !wantTarget, at(i + 2) != greater, at(i + 2) != bang else { return nil }
                    i += 2
                    wantTarget = true
                    current.isEmpty = false
                } else {
                    return nil
                }
            case bar:
                // Not `|&`: bash 3.2 does not have it.
                guard at(i + 1) != ampersand, !wantCommand, finish(allowEmpty: false) else { return nil }
                i += at(i + 1) == bar ? 2 : 1
                wantCommand = true
            case less, greater:
                guard !wantTarget else { return nil }
                if c == less {
                    guard at(i + 1) != less else { return nil }
                    i += (at(i + 1) == ampersand || at(i + 1) == greater) ? 2 : 1
                } else {
                    let next = at(i + 1)
                    i += (next == greater || next == ampersand || next == bar) ? 2 : 1
                    // zsh's `>!` and `>>!`: bash reads `!` as the target's start.
                    guard next == ampersand || next == bar || at(i) != bang else { return nil }
                }
                wantTarget = true
                current.isEmpty = false
                wantCommand = false
            case hash:
                guard !wantTarget else { return nil }
                while i < n, b[i] != newline { i += 1 }
            default:
                guard let (word, next, isNumber) = readWord(b, from: i) else { return nil }
                i = next
                if isNumber {
                    current.isEmpty = false
                } else if wantTarget {
                    wantTarget = false
                } else {
                    current.words.append(word)
                    current.isEmpty = false
                    wantCommand = false
                }
            }
        }
        guard !wantCommand, finish(allowEmpty: true) else { return nil }
        return commands
    }

    /// Reads one word from `start`. Returns the word, the offset after it, and whether it is a
    /// file descriptor number directly before a redirection (`2` of `2>&1`); nil to give up.
    private static func readWord(_ b: [UInt8], from start: Int) -> (Word, Int, Bool)? {
        var value: [UInt8] = []
        var quoted = false
        var glob = false
        var j = start
        var end = start
        let n = b.count
        while j < n {
            let c = b[j]
            if endsWord(c) { break }
            switch c {
            case backslash:
                guard j + 1 < n else { return nil }
                if b[j + 1] == newline {
                    j += 2
                    continue
                }
                guard b[j + 1] >= 0x20 || b[j + 1] == tab else { return nil }
                value.append(b[j + 1])
                quoted = true
                j += 2
            case single:
                guard let closing = b[(j + 1)...].firstIndex(of: single) else { return nil }
                let inner = b[(j + 1)..<closing]
                guard inner.allSatisfy({ $0 >= 0x20 || $0 == tab || $0 == newline }) else { return nil }
                value.append(contentsOf: inner)
                quoted = true
                j = closing + 1
            case double:
                guard let closing = b[(j + 1)...].firstIndex(of: double) else { return nil }
                let inner = b[(j + 1)..<closing]
                guard inner.allSatisfy({ ($0 >= 0x20 || $0 == tab || $0 == newline) && $0 != dollar && $0 != backtick && $0 != backslash })
                else { return nil }
                value.append(contentsOf: inner)
                quoted = true
                j = closing + 1
            case dollar, backtick, open, close, brace, closingBrace:
                return nil
            default:
                guard c >= 0x20 else { return nil }
                if c == UInt8(ascii: "*") || c == UInt8(ascii: "?") || c == UInt8(ascii: "[") || c == UInt8(ascii: "]") {
                    glob = true
                }
                value.append(c)
                j += 1
            }
            end = j
        }
        let raw = Array(b[start..<end])
        let next = j < n ? b[j] : nil
        // A file descriptor number, one digit only: zsh reads `10>x` as the word `10` and `>x`,
        // bash as descriptor 10.
        if next == less || next == greater, !quoted, !value.isEmpty,
           value.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }) {
            guard value.count == 1 else { return nil }
            return (Word(value: "", start: start, end: end, raw: raw), j, true)
        }
        let word = Word(
            value: String(decoding: value, as: UTF8.self), start: start, end: end, raw: raw, quoted: quoted, unquotedGlob: glob
        )
        return (word, j, false)
    }
}

extension ShellLine.Word {
    /// `NAME=…` with a plain name: an assignment before the command word.
    var isAssignment: Bool {
        guard let equals = raw.firstIndex(of: UInt8(ascii: "=")), equals > 0 else { return false }
        return raw[..<equals].enumerated().allSatisfy { index, byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "_"): true
            case UInt8(ascii: "0")...UInt8(ascii: "9"): index > 0
            default: false
            }
        }
    }
}
