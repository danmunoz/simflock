import SimflockCore
import Testing

@Suite struct TerminalFrameTests {
    let frame = TerminalFrame(
        title: "simflock setup", step: "step 1 of 3 · Agents",
        instruction: "Choose what simflock adds to each agent. Recommended items are ticked.",
        hints: "↑/↓ move · Space toggle · Return next · Esc cancel"
    )
    let content = ["   Claude Code", " > [x] Skill          teaches the agent to claim, use and release simulators"]
    let rule78 = String(repeating: "─", count: 78)

    @Test func rendersTheFrameAtWidth78() {
        let lines = frame.render(content, size: TerminalSize(columns: 100, rows: 40))
        #expect(lines == [
            " simflock setup                                           step 1 of 3 · Agents",
            " Choose what simflock adds to each agent. Recommended items are ticked.",
            rule78,
            "",
            "   Claude Code",
            " > [x] Skill          teaches the agent to claim, use and release simulators",
            "",
            rule78,
            " ↑/↓ move · Space toggle · Return next · Esc cancel",
        ])
        #expect(lines[0].count == 78)
    }

    @Test func noLineIsWiderThanANarrowTerminal() {
        let lines = frame.render(content, size: TerminalSize(columns: 40, rows: 24))
        #expect(lines[2] == String(repeating: "─", count: 40))
        for line in lines { #expect(TerminalText.visibleWidth(line) <= 40, "\(line)") }
        #expect(lines[1].hasSuffix("…"))
        #expect(lines[0] == " simflock setup     step 1 of 3 · Agents")
        #expect(lines[5].hasSuffix("…"))
    }

    @Test func theStepLabelIsDroppedWhenItDoesNotFit() {
        let lines = frame.render(content, size: TerminalSize(columns: 30, rows: 24))
        #expect(lines[0] == " simflock setup")
    }

    @Test func colouredLinesAreCutAnsiAware() {
        let lines = frame.render(content, size: TerminalSize(columns: 30, rows: 24), style: .coloured)
        for line in lines { #expect(TerminalText.visibleWidth(line) <= 30) }
    }

    @Test func theHeadingVariantIsALineAndARule() {
        #expect(TerminalFrame.heading(title: "simflock setup", step: "step 3 of 3 · Review", columns: 120) == [
            " simflock setup                                           step 3 of 3 · Review", rule78,
        ])
        #expect(TerminalFrame.heading(title: "simflock doctor", columns: 20).map { TerminalText.visibleWidth($0) } == [16, 20])
    }

    @Test func contentRowsLeaveTheChromeAndOneFreeLine() {
        #expect(TerminalFrame.contentRows(terminalRows: 24) == 16)
        #expect(TerminalFrame.contentRows(terminalRows: 3) == 1)
        #expect(TerminalFrame.width(columns: 200) == 78)
        #expect(TerminalFrame.width(columns: 50) == 50)
    }
}
