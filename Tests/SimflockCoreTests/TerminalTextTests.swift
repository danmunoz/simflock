import SimflockCore
import Testing

@Suite struct TerminalTextTests {
    let on = TerminalStyle.coloured
    let off = TerminalStyle.plain

    @Test func styleOffReturnsTextUnchanged() {
        for text in [off.bold("a"), off.dim("a"), off.green("a"), off.yellow("a"), off.red("a")] { #expect(text == "a") }
    }

    @Test func styleOnWrapsInSGR() {
        #expect(on.bold("a") == "\u{1B}[1ma\u{1B}[0m")
        #expect(on.green("a") == "\u{1B}[32ma\u{1B}[0m")
        #expect(on.red("") == "")
        #expect(TerminalText.stripped(on.yellow("a")) == "a")
    }

    @Test func colourDecision() {
        #expect(TerminalStyle.colourEnabled(isTerminal: true, noColor: nil, term: "xterm-256color"))
        #expect(TerminalStyle.colourEnabled(isTerminal: true, noColor: "", term: nil))
        #expect(!TerminalStyle.colourEnabled(isTerminal: false, noColor: nil, term: "xterm"))
        #expect(!TerminalStyle.colourEnabled(isTerminal: true, noColor: "1", term: "xterm"))
        #expect(!TerminalStyle.colourEnabled(isTerminal: true, noColor: nil, term: "dumb"))
    }

    @Test func visibleWidthIgnoresColour() {
        #expect(TerminalText.visibleWidth("abc") == 3)
        #expect(TerminalText.visibleWidth(on.bold("abc") + on.dim("↑ 2")) == 6)
        #expect(TerminalText.visibleWidth("") == 0)
    }

    @Test func truncateCutsWithAnEllipsis() {
        #expect(TerminalText.truncate("abcdef", to: 6) == "abcdef")
        #expect(TerminalText.truncate("abcdef", to: 4) == "abc…")
        #expect(TerminalText.truncate("abcdef", to: 1) == "…")
        #expect(TerminalText.truncate("abcdef", to: 0) == "")
    }

    @Test func truncateKeepsColourBalanced() {
        let cut = TerminalText.truncate(on.red("abcdef") + "ghi", to: 4)
        #expect(TerminalText.stripped(cut) == "abc…")
        #expect(TerminalText.visibleWidth(cut) == 4)
        #expect(cut.hasPrefix("\u{1B}[31m"))
        #expect(cut.contains("\u{1B}[0m"))
        #expect(TerminalText.truncate(on.dim("ab"), to: 5) == on.dim("ab"))
    }

    @Test func padFillsToWidth() {
        #expect(TerminalText.pad("ab", to: 5) == "ab   ")
        #expect(TerminalText.pad("abcdef", to: 3) == "abcdef")
        #expect(TerminalText.visibleWidth(TerminalText.pad(on.bold("ab"), to: 5)) == 5)
    }

    @Test func wrapUsesAHangingIndent() {
        let lines = TerminalText.wrap("one two three four five", width: 13, indent: 2, hanging: 4)
        #expect(lines == ["  one two", "    three", "    four five"])
        #expect(TerminalText.wrap("", width: 10) == [""])
        #expect(TerminalText.wrap("supercalifragilistic is", width: 8) == ["supercalifragilistic", "is"])
        let coloured = TerminalText.wrap(on.dim("aaa bbb ccc"), width: 7)
        #expect(coloured.map(TerminalText.stripped) == ["aaa bbb", "ccc"].map { $0 })
    }

    @Test func abbreviateWritesHomeAsTilde() {
        #expect(TerminalText.abbreviate("/Users/a/.claude/x", home: "/Users/a") == "~/.claude/x")
        #expect(TerminalText.abbreviate("/Users/a", home: "/Users/a/") == "~")
        #expect(TerminalText.abbreviate("/Users/ab/x", home: "/Users/a") == "/Users/ab/x")
        #expect(TerminalText.abbreviate("/opt/x", home: "/Users/a") == "/opt/x")
        #expect(TerminalText.abbreviate("/opt/x", home: "/") == "/opt/x")
    }
}
