import Foundation

/// Display helpers for human screens: widths that ignore ANSI colour, cutting, padding, wrapping.
public enum TerminalText {
    private enum Token {
        case escape(String)
        case glyph(Character)
    }

    /// Splits text into SGR (`ESC [ … m`, any CSI) sequences and visible characters.
    private static func tokens(_ text: String) -> [Token] {
        let characters = Array(text)
        var tokens: [Token] = []
        var index = 0
        while index < characters.count {
            if characters[index] == "\u{1B}", index + 1 < characters.count, characters[index + 1] == "[" {
                var end = index + 2
                while end < characters.count, let value = characters[end].asciiValue, (0x20...0x3F).contains(value) { end += 1 }
                if end < characters.count {
                    tokens.append(.escape(String(characters[index...end])))
                    index = end + 1
                    continue
                }
            }
            tokens.append(.glyph(characters[index]))
            index += 1
        }
        return tokens
    }

    /// The number of columns the text takes, ignoring ANSI sequences.
    public static func visibleWidth(_ text: String) -> Int {
        tokens(text).reduce(0) { count, token in
            if case .glyph = token { return count + 1 }
            return count
        }
    }

    /// The text without ANSI sequences.
    public static func stripped(_ text: String) -> String {
        String(tokens(text).compactMap { token -> Character? in
            if case let .glyph(character) = token { return character }
            return nil
        })
    }

    /// The text cut to `columns`, ending in `…` when something was cut. Colour sequences are kept
    /// and closed with a reset when a cut dropped the text that would have closed them.
    public static func truncate(_ text: String, to columns: Int) -> String {
        guard columns > 0 else { return "" }
        guard visibleWidth(text) > columns else { return text }
        var result = ""
        var shown = 0
        var sawEscape = false
        for token in tokens(text) {
            switch token {
            case let .escape(sequence):
                result += sequence
                sawEscape = true
            case let .glyph(character):
                guard shown < columns - 1 else { continue }
                result.append(character)
                shown += 1
            }
        }
        if sawEscape { result += "\u{1B}[0m" }
        return result + "…"
    }

    /// The text padded with spaces on the right to `width` columns (never cut).
    public static func pad(_ text: String, to width: Int) -> String {
        text + String(repeating: " ", count: max(0, width - visibleWidth(text)))
    }

    /// The text broken at spaces into lines of at most `width` columns: the first line indented
    /// `indent` spaces, the rest `hanging`. A word longer than a line stands alone on its own.
    public static func wrap(_ text: String, width: Int, indent: Int = 0, hanging: Int? = nil) -> [String] {
        let hanging = hanging ?? indent
        var lines: [String] = []
        var line = String(repeating: " ", count: indent)
        var hasWord = false
        for word in text.split(separator: " ", omittingEmptySubsequences: true) {
            let word = String(word)
            if hasWord, visibleWidth(line) + 1 + visibleWidth(word) > width {
                lines.append(line)
                line = String(repeating: " ", count: hanging)
                hasWord = false
            }
            line += (hasWord ? " " : "") + word
            hasWord = true
        }
        if hasWord || lines.isEmpty { lines.append(hasWord ? line : "") }
        return lines
    }

    /// `path` with the home folder written as `~`; any other path as it is.
    public static func abbreviate(_ path: String, home: String) -> String {
        var home = home
        while home.count > 1, home.hasSuffix("/") { home.removeLast() }
        guard !home.isEmpty, home != "/" else { return path }
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }
}
